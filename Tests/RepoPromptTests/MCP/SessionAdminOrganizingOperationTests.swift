import Combine
import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptPersistence
import RepoPromptSettingsCore
import RepoPromptTestSupport
import RepoPromptVCS
import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class SessionAdminOrganizingOperationTests: XCTestCase {
    typealias FakeProvenance = SessionAdminScopeLifecycleTests.FakeProvenance

    @MainActor
    final class FakeOrganizer: AgentSessionOrganizingReadBackend, AgentSessionOrganizingMetadataBackend, AgentSessionOrganizingLifecycleBackend {
        var states: [UUID: AgentSessionOrganizeState] = [:]
        var stopped: [UUID] = []
        /// Distinguishes cancellation admission from its terminal outcome in receipt regressions.
        var stopOutcomeOverride: AgentSessionRunStopOutcome?
        /// Every session whose stored state any write touched, in order.
        var written: [UUID] = []
        /// Archive calls; each re-checks authorization inside the stash's mutation context.
        var archiveAuthorizationChecks = 0
        /// Fail archive after the normal commit-time authority check, without changing stored state.
        var rejectedArchiveSessionIDs: Set<UUID> = []
        /// Models the production carrier rejecting a write while its mutation context is closed.
        var rejectedRenameSessionIDs: Set<UUID> = []
        var carrierTabs: [UUID: UUID] = [:]
        /// Run state of the same session in another window (production aggregates every window).
        var otherWindowRunStates: [UUID: DomainDelegationScopeTargetState] = [:]
        /// Runs inside each per-session stash, at its suspension point before the commit-time check.
        var onStashSuspension: (@MainActor (UUID) -> Void)?
        var beforeGroupOrderCommit: (@MainActor () async -> Void)?

        func add(
            _ id: UUID, workspace: UUID, name: String, pinned: Bool = false, pinnedOrder: Int? = nil,
            group: String? = nil, archived: Bool = false, run: DomainDelegationScopeTargetState = .idle
        ) {
            states[id] = AgentSessionOrganizeState(
                sessionID: id, workspaceID: workspace, tabID: carrierTabs[id] ?? UUID(), name: name, isArchived: archived,
                isPinned: pinned, pinnedOrder: pinnedOrder, sidebarGroup: group, sidebarGroupOrder: group == nil ? nil : 0,
                runState: run
            )
        }

        func state(of sessionID: UUID) -> AgentSessionOrganizeState? {
            states[sessionID]
        }

        func pinnedSessionOrder(workspaceID: UUID, applyingTabRanks ranks: [UUID: Int]) -> [UUID]? {
            func key(_ state: AgentSessionOrganizeState) -> (Int, Int, String) {
                (state.sidebarGroup == nil ? 0 : 1, ranks[state.tabID] ?? state.pinnedOrder ?? .max, state.sessionID.uuidString)
            }
            return states.values
                .filter { $0.workspaceID == workspaceID && $0.isPinned && !$0.isArchived }
                .sorted { key($0) < key($1) }
                .map(\.sessionID)
        }

        func groupEntries(workspaceID: UUID) -> [(sessionID: UUID, group: String, order: Int?)]? {
            states.values.compactMap { state in
                guard state.workspaceID == workspaceID, !state.isArchived, let group = state.sidebarGroup else { return nil }
                return (state.sessionID, group, state.sidebarGroupOrder)
            }
        }

        func rename(_ sessionID: UUID, to name: String) -> Bool {
            guard !rejectedRenameSessionIDs.contains(sessionID) else { return false }
            states[sessionID]?.name = name
            return true
        }

        func setPinned(_ pinned: Bool, sessionIDs: [UUID]) -> Set<UUID> {
            var changed: Set<UUID> = []
            for id in sessionIDs where states[id]?.isPinned != pinned {
                states[id]?.isPinned = pinned
                if !pinned { states[id]?.pinnedOrder = nil }
                changed.insert(id)
            }
            return changed
        }

        func setPinnedRanks(_ ranks: [UUID: Int?]) -> Set<UUID> {
            var changed: Set<UUID> = []
            for (id, rank) in ranks where states[id]?.isPinned == true && states[id]?.isArchived == false {
                guard states[id]?.pinnedOrder != rank else { continue }
                states[id]?.pinnedOrder = rank
                written.append(id)
                changed.insert(id)
            }
            return changed
        }

        func setGroup(_ group: String?, order: Int?, sessionIDs: [UUID]) -> Set<UUID> {
            var changed: Set<UUID> = []
            for id in sessionIDs
                where states[id]?.sidebarGroup != group || states[id]?.sidebarGroupOrder != (group == nil ? nil : order)
            {
                if states[id]?.sidebarGroup != group { states[id]?.sidebarGroupItemOrder = nil }
                states[id]?.sidebarGroup = group
                states[id]?.sidebarGroupOrder = group == nil ? nil : order
                written.append(id)
                changed.insert(id)
            }
            return changed
        }

        func setGroups(_ groups: [UUID: (name: String?, order: Int?, itemOrder: Int?)]) -> Set<UUID> {
            var changed: Set<UUID> = []
            for (id, group) in groups {
                changed.formUnion(setGroup(group.name, order: group.order, sessionIDs: [id]))
                states[id]?.sidebarGroupItemOrder = group.itemOrder
            }
            return changed
        }

        private func setGroupOrderValues(_ values: [UUID: Int?]) -> Set<UUID> {
            var changed: Set<UUID> = []
            for (id, value) in values where states[id]?.sidebarGroup != nil && states[id]?.sidebarGroupOrder != value {
                states[id]?.sidebarGroupOrder = value
                written.append(id)
                changed.insert(id)
            }
            return changed
        }

        func commitGroupOrderValues(
            _ values: [UUID: Int?], workspaceID: UUID,
            expected: Set<AgentSessionGroupOrderEntry>, affectedSessionIDs: Set<UUID>,
            isAuthorized: @escaping @MainActor (UUID) -> Bool
        ) async -> AgentSessionGroupOrderWriteOutcome {
            await beforeGroupOrderCommit?()
            guard !Task.isCancelled, affectedSessionIDs.allSatisfy(isAuthorized) else {
                return .init(failure: "scope_no_longer_current")
            }
            let entries = groupEntries(workspaceID: workspaceID) ?? []
            guard Set(entries.map { AgentSessionGroupOrderEntry(sessionID: $0.sessionID, group: $0.group, order: $0.order) }) == expected
            else { return .init(failure: "group_state_changed") }
            return .init(changed: setGroupOrderValues(values))
        }

        func runState(of sessionID: UUID) -> DomainDelegationScopeTargetState {
            let observed = [states[sessionID]?.runState ?? .unknown, otherWindowRunStates[sessionID] ?? .idle]
            if observed.contains(.running) { return .running }
            return observed.contains(.unknown) ? .unknown : .idle
        }

        func archive(_ sessionIDs: [UUID], isAuthorized: @escaping @MainActor (UUID) -> Bool) async -> AgentSessionArchiveOutcome {
            var changed: Set<UUID> = []
            for id in sessionIDs where states[id]?.isArchived == false {
                // Like the real stash: a suspension (preflight), then the commit-time context check.
                onStashSuspension?(id)
                await Task.yield()
                archiveAuthorizationChecks += 1
                guard isAuthorized(id), !rejectedArchiveSessionIDs.contains(id) else { continue }
                states[id]?.isArchived = true
                changed.insert(id)
            }
            return .init(archived: changed)
        }

        func unarchive(
            _ sessionIDs: [UUID], isAuthorized: @escaping @MainActor (UUID) -> Bool
        ) async -> AgentSessionUnarchiveOutcome {
            var outcome = AgentSessionUnarchiveOutcome()
            for id in sessionIDs where states[id]?.isArchived == true && isAuthorized(id) {
                states[id]?.isArchived = false
                outcome.restored.insert(id)
            }
            return outcome
        }

        func stopRun(
            _ sessionID: UUID, isStillAuthorized: @escaping @MainActor () -> Bool
        ) async -> AgentSessionRunStopOutcome {
            guard isStillAuthorized() else {
                return AgentSessionRunStopOutcome(initiatedCancellation: false, stopped: false)
            }
            stopped.append(sessionID)
            states[sessionID]?.runState = .idle
            return stopOutcomeOverride ?? AgentSessionRunStopOutcome(initiatedCancellation: true, stopped: true)
        }
    }

    @MainActor
    final class FakeInventory: AgentSessionInventorySource {
        unowned let organizer: FakeOrganizer
        unowned let provenance: FakeProvenance
        unowned let links: FakeLinks
        var historyOnly: [DomainAgentSessionInventoryRecord] = []
        var idleDays: [UUID: Double] = [:]
        var creators: [UUID: UUID] = [:]
        var recordsComplete = true
        var endpointsComplete = true
        var omittedSessionIDs: Set<UUID> = []
        var unresolvedSessions: [UUID: String] = [:]
        var historyIssue: String?
        var unknownOrganizationSessionIDs: Set<UUID> = []
        var readCount = 0
        let now: Date

        init(organizer: FakeOrganizer, provenance: FakeProvenance, links: FakeLinks, now: Date) {
            self.organizer = organizer
            self.provenance = provenance
            self.links = links
            self.now = now
        }

        func snapshot() async -> DomainAgentSessionInventorySnapshot {
            readCount += 1
            let loaded = organizer.states.values.map { state in
                DomainAgentSessionInventoryRecord(
                    sessionID: state.sessionID, name: state.name, workspaceID: state.workspaceID, isLoaded: true,
                    organizationStateIsKnown: !unknownOrganizationSessionIDs.contains(state.sessionID),
                    isArchived: state.isArchived, isPinned: state.isPinned, pinnedOrder: state.pinnedOrder,
                    sidebarGroup: state.sidebarGroup, sidebarGroupOrder: state.sidebarGroupOrder,
                    runState: state.runState == .idle ? .idle : .running,
                    parentSessionID: provenance.sessions[state.sessionID]?.parentSessionID,
                    createdByOverseerSessionID: creators[state.sessionID],
                    lastActivityAt: now.addingTimeInterval(-(idleDays[state.sessionID] ?? 0) * 86400)
                )
            }
            let edges = DomainAgentSessionInventoryEdge.merge(
                live: links.live.map { ($0.observerSessionID, $0.targetSessionID, $0.linkID, $0.generation) },
                persisted: links.persisted.map { ($0.observerSessionID, $0.targetSessionID) }
            )
            return DomainAgentSessionInventorySnapshot(
                records: (loaded + historyOnly).filter { !omittedSessionIDs.contains($0.sessionID) },
                edges: edges, isComplete: endpointsComplete, recordsComplete: recordsComplete,
                unresolvedSessions: unresolvedSessions, historyIssue: historyIssue
            )
        }
    }

    @MainActor
    final class FakeLinks: AgentSessionLinkReleasing {
        var live: [DomainAgentSessionLinkInventoryItem] = []
        var persisted: [AgentSessionOversightIntent] = []
        var stoppedLinkIDs: [UUID] = []
        /// Links whose stop fails (and stays live), for partial-commit witnesses.
        var failingLinkIDs: Set<UUID> = []
        /// Runs after each stop completes (the stop's suspension), before the next step.
        var afterStop: (@MainActor (DomainAgentSessionLinkInventoryItem) -> Void)?

        func link(_ observer: UUID, _ target: UUID) {
            live.append(DomainAgentSessionLinkInventoryItem(
                linkID: UUID(), generation: 1, observerSessionID: observer, targetSessionID: target,
                displayName: nil, capabilities: [], createdAt: Date()
            ))
            persisted.append(AgentSessionOversightIntent(observerSessionID: observer, targetSessionID: target))
        }

        func oversightInventory() async -> (live: [DomainAgentSessionLinkInventoryItem], persisted: [AgentSessionOversightIntent]) {
            (live, persisted)
        }

        func stopLink(
            _ item: DomainAgentSessionLinkInventoryItem,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async -> AgentMonitorStopOutcome {
            guard isStillAuthorized() else { return .failed(message: "authority ended") }
            if failingLinkIDs.contains(item.linkID) { return .failed(message: "injected stop failure") }
            stoppedLinkIDs.append(item.linkID)
            live.removeAll { $0.linkID == item.linkID }
            persisted.removeAll { $0.observerSessionID == item.observerSessionID && $0.targetSessionID == item.targetSessionID }
            afterStop?(item)
            return .stopped
        }
    }

    /// Live tab → session bindings the front door re-reads when the user acts on a card.
    @MainActor
    final class FakeTabBindings {
        var sessions: [UUID: UUID] = [:]
    }

    @MainActor
    private final class Fixture {
        let window = WindowState()
        let tabBindings = FakeTabBindings()
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let provenance = FakeProvenance()
        let organizer = FakeOrganizer()
        let links = FakeLinks()
        let inventory: FakeInventory
        let core: AgentSessionAdministrationCore
        let frontDoor: AgentSessionAdministrationFrontDoor
        let overseer = UUID()
        let workspace = UUID()
        let tab = UUID()
        let now = Date()

        var physicalObserverEndpoint: (@MainActor () -> DomainAgentSessionLinkEndpointIdentity?)?

        init(liveBoundSessionOverride: (@MainActor (UUID) -> UUID?)? = nil) {
            let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
            core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
            inventory = FakeInventory(organizer: organizer, provenance: provenance, links: links, now: now)
            let tabBindings = tabBindings
            frontDoor = AgentSessionAdministrationFrontDoor(
                core: core, scopes: runtime, projector: projector, inventory: inventory,
                liveBoundSession: liveBoundSessionOverride ?? { tabBindings.sessions[$0] }
            )
            tabBindings.sessions[tab] = overseer
            frontDoor.registerOrganizingHandlers(backend: organizer, links: links)
            provenance.add(overseer, parent: nil, workspace: workspace)
            organizer.carrierTabs[overseer] = tab
            organizer.add(overseer, workspace: workspace, name: "Overseer")
        }

        /// A member session of the overseer's tree.
        @discardableResult
        func member(
            _ name: String, pinned: Bool = false, pinnedOrder: Int? = nil, group: String? = nil,
            archived: Bool = false, run: DomainDelegationScopeTargetState = .idle, parent: UUID? = nil
        ) -> UUID {
            let id = UUID()
            provenance.add(id, parent: parent ?? overseer, workspace: workspace, state: run)
            organizer.add(
                id,
                workspace: workspace,
                name: name,
                pinned: pinned,
                pinnedOrder: pinnedOrder,
                group: group,
                archived: archived,
                run: run
            )
            return id
        }

        func outsider(_ name: String) -> UUID {
            let id = UUID()
            provenance.add(id, parent: UUID(), workspace: workspace)
            organizer.add(id, workspace: workspace, name: name)
            return id
        }

        @discardableResult
        func grant(
            _ capabilities: Set<DomainDelegationScopeCapability> = DomainDelegationScopeCapability.manageTreePreset,
            threshold: Int = 25
        ) throws -> DomainDelegationScopeRecord {
            let request = try runtime.requestScope(
                requesterSessionID: overseer, requesterTabID: tab, kind: .tree(rootSessionID: overseer),
                capabilities: capabilities, guardrails: .init(bulkConfirmationThreshold: threshold),
                reason: nil, idempotencyKey: nil
            ).get()
            return try runtime.approve(requestID: request.id).get()
        }

        func call(_ args: [String: Value]) async throws -> [String: Value] {
            let service = SessionAdminMCPToolService(
                captureRequestMetadata: { .init(connectionID: UUID(), clientName: "organize-test", windowID: self.window.windowID) },
                requireTargetWindow: { self.window },
                resolveObserverEndpoint: { _, _ in
                    if let physical = self.physicalObserverEndpoint { return physical() }
                    return DomainAgentSessionLinkEndpointIdentity(
                        windowID: self.window.windowID, workspaceID: self.workspace, tabID: self.tab,
                        sessionID: self.overseer, persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
                    )
                },
                scopes: { self.runtime },
                administration: { self.frontDoor },
                isToolEnabled: { true }
            )
            let value = try await service.execute(args: args)
            return try XCTUnwrap(value.objectValue)
        }

        /// The user approves the card on the tab that still shows the requesting overseer.
        func approveAndApply(_ cardID: UUID) async {
            await frontDoor.approveAndApply(confirmationID: cardID, presentedTabID: tab, presentedSessionID: overseer)
        }
    }

    private func ids(_ values: [UUID]) -> Value {
        .array(values.map { .string($0.uuidString) })
    }

    private func items(_ reply: [String: Value]) -> [String: String] {
        var result: [String: String] = [:]
        for item in reply["items"]?.arrayValue ?? [] {
            if let object = item.objectValue, let id = object["session_id"]?.stringValue {
                result[id] = object["status"]?.stringValue
            }
        }
        return result
    }

    // MARK: - Authority

    func testReleasePreviewRequiresNoMetadataWriteAccess() throws {
        let fixture = Fixture()
        let session = fixture.member("Deploy")
        let backend: any AgentSessionOrganizingReadBackend & AgentSessionOrganizingLifecycleBackend = fixture.organizer
        let handler = AgentSessionReleaseOperationHandler(
            backend: backend, links: fixture.links,
            isLeaseCurrent: { _ in false }, isMember: { _, _ in false }, holdsControl: { _ in false }
        )
        let request = AgentSessionAdministrationRequest(
            operation: .adminRelease, caller: .agentSession(fixture.overseer), targetSessionIDs: [session]
        )
        let preview = try handler.confirmationItems(for: request, scope: fixture.grant())
        XCTAssertEqual(preview.map(\.sessionID), [session])
        XCTAssertEqual(preview.map(\.title), ["Deploy"])
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        XCTAssertTrue(fixture.organizer.stopped.isEmpty)
    }

    func testSetPinActsOnMembersAndDeniesOutsidersAndMissingCapability() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let outsider = fixture.outsider("X")
        try fixture.grant([.observe, .organize])

        let reply = try await fixture.call(["op": .string("set_pin"), "session_id": .string(a.uuidString), "pinned": .bool(true)])
        XCTAssertEqual(reply["result"], .string("applied"))
        XCTAssertEqual(items(reply)[a.uuidString], "changed")
        XCTAssertEqual(fixture.organizer.states[a]?.isPinned, true)
        XCTAssertNotNil(reply["undo_token"])

        do {
            _ = try await fixture.call(["op": .string("set_pin"), "targets": ids([a, outsider]), "pinned": .bool(false)])
            XCTFail("an outsider is refused with the uniform denial")
        } catch {
            XCTAssertEqual(fixture.organizer.states[a]?.isPinned, true, "a refused batch changes nothing")
        }

        let observeOnly = Fixture()
        let b = observeOnly.member("B")
        try observeOnly.grant([.observe])
        let denied = try await observeOnly.call(["op": .string("rename"), "session_id": .string(b.uuidString), "name": .string("n")])
        XCTAssertEqual(denied["code"], .string("scope_capability_missing"))
        XCTAssertEqual(denied["capability"], .string("organize"))
        XCTAssertEqual(observeOnly.organizer.states[b]?.name, "B")
    }

    // MARK: - Inherent self-rename

    func testUnscopedSelfRenameUsesExactCallerAcrossAuthorityStates() async throws {
        for mode in ["none", "observe", "organize", "full"] {
            let fixture = Fixture()
            switch mode {
            case "observe": _ = try fixture.grant([.observe])
            case "organize": _ = try fixture.grant([.observe, .organize])
            case "full":
                fixture.runtime.isGlobalAutoApproveEnabled = { true }
                _ = fixture.runtime.ensureGlobalAutoApproveScope(for: fixture.overseer)
            default: break
            }
            let name = "Self \(mode)"
            let reply = try await fixture.call([
                "op": .string("rename"), "session_id": .string("self"), "name": .string(name)
            ])
            XCTAssertEqual(reply["result"], .string("applied"), mode)
            XCTAssertEqual(reply["changed_count"], .int(1), mode)
            XCTAssertEqual(items(reply)[fixture.overseer.uuidString], "changed", mode)
            XCTAssertNil(reply["undo_token"], "inherent rename is not scope-generation-bound: \(mode)")
            XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, name, mode)
        }
    }

    func testUnscopedSelfRenameAcceptsOwnUUIDCaseInsensitively() async throws {
        let fixture = Fixture()
        let reply = try await fixture.call([
            "op": .string("rename"),
            "session_id": .string(fixture.overseer.uuidString.lowercased()),
            "name": .string("Lowercase identity")
        ])
        XCTAssertEqual(reply["result"], .string("applied"))
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, "Lowercase identity")
    }

    func testUnscopedSelfRenamePreviewAndValidationHaveNoSideEffects() async throws {
        let fixture = Fixture()
        let preview = try await fixture.call([
            "op": .string("rename"), "session_id": .string("self"), "name": .string("Previewed"),
            "preview": .bool(true)
        ])
        XCTAssertEqual(preview["result"], .string("preview"))
        XCTAssertEqual(preview["item_count"], .int(1))
        XCTAssertEqual(preview["requires_confirmation"], .bool(false))
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, "Overseer")

        for name in [nil, "", "   \n\t  "] {
            var args: [String: Value] = ["op": .string("rename"), "session_id": .string("self")]
            if let name { args["name"] = .string(name) }
            do {
                _ = try await fixture.call(args)
                XCTFail("missing/empty rename name must fail")
            } catch {
                XCTAssertTrue(String(describing: error).contains("rename requires a non-empty name"), "\(error)")
            }
        }
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, "Overseer")
    }

    func testSelfRenamePreviewReportsUnchangedAndSkippedItems() async throws {
        let fixture = Fixture()
        let caller = fixture.overseer
        for reason in [nil, "archived", "workspace_not_loaded"] {
            if reason == "archived" {
                fixture.organizer.add(caller, workspace: fixture.workspace, name: "Archived", archived: true)
            } else if reason == "workspace_not_loaded" {
                fixture.organizer.states.removeValue(forKey: caller)
            }
            let before = fixture.organizer.states[caller]?.name
            let reply = try await fixture.call([
                "op": .string("rename"), "session_id": .string("self"), "name": .string("Overseer"), "preview": .bool(true)
            ])
            XCTAssertEqual(reply["result"], .string("preview"))
            let item = try XCTUnwrap(reply["items"]?.arrayValue?.single?.objectValue)
            XCTAssertEqual(item["status"], .string(reason == nil ? "unchanged" : "skipped"))
            XCTAssertEqual(item["reason"], reason.map(Value.string))
            XCTAssertEqual(fixture.organizer.states[caller]?.name, before)
        }
    }

    func testUnscopedSelfRenameFailsClosedForWorkspaceAndMutationState() async throws {
        let fixture = Fixture()
        let caller = fixture.overseer
        let args: [String: Value] = ["op": .string("rename"), "session_id": .string("self"), "name": .string("Renamed")]

        fixture.organizer.states.removeValue(forKey: caller)
        let unloaded = try await fixture.call(args)
        let unloadedItem = try XCTUnwrap(unloaded["items"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(unloadedItem["status"], .string("skipped"))
        XCTAssertEqual(unloadedItem["reason"], .string("workspace_not_loaded"))

        fixture.organizer.add(caller, workspace: fixture.workspace, name: "Original", archived: true)
        let archived = try await fixture.call(args)
        let archivedItem = try XCTUnwrap(archived["items"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(archivedItem["status"], .string("skipped"))
        XCTAssertEqual(archivedItem["reason"], .string("archived"))

        fixture.organizer.add(caller, workspace: fixture.workspace, name: "Original")
        fixture.organizer.rejectedRenameSessionIDs = [caller]
        let rejected = try await fixture.call(args)
        let rejectedItem = try XCTUnwrap(rejected["items"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(rejectedItem["status"], .string("failed"))
        XCTAssertEqual(rejectedItem["reason"], .string("mutation_rejected"))
        XCTAssertEqual(fixture.organizer.states[caller]?.name, "Original")
    }

    func testUnscopedSelfRenameRejectsAStaleCallerTab() async throws {
        let fixture = Fixture()
        let caller = fixture.overseer
        fixture.organizer.carrierTabs[caller] = UUID()
        fixture.organizer.add(caller, workspace: fixture.workspace, name: "Moved")
        for preview in [true, false] {
            let reply = try await fixture.call([
                "op": .string("rename"), "session_id": .string("self"), "name": .string("New"),
                "preview": .bool(preview)
            ])
            let row = try XCTUnwrap(reply["items"]?.arrayValue?.single?.objectValue)
            XCTAssertEqual(row["reason"], .string("session_moved"))
            if preview { XCTAssertEqual(row["title"], .string(caller.uuidString)) }
            XCTAssertEqual(fixture.organizer.states[caller]?.name, "Moved")
        }
    }

    func testUnscopedSelfRenameIdempotencyReplaysAndConflicts() async throws {
        let fixture = Fixture()
        let args: [String: Value] = [
            "op": .string("rename"), "session_id": .string("self"), "name": .string("Once"),
            "idempotency_key": .string("self-rename-1")
        ]
        let first = try await fixture.call(args)
        XCTAssertEqual(first["result"], .string("applied"))
        fixture.organizer.states[fixture.overseer]?.name = "User edit"
        let replay = try await fixture.call(args)
        XCTAssertEqual(replay["idempotent_replay"], .bool(true))
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, "User edit")
        var conflict = args
        conflict["name"] = .string("Different")
        let conflictReply = try await fixture.call(conflict)
        XCTAssertEqual(conflictReply["result"], .string("idempotency_conflict"))
    }

    func testSelfRenameSelectorsStayExplicitAndNeverBypassScopeValidation() async throws {
        let fixture = Fixture()
        let original = fixture.organizer.states[fixture.overseer]?.name

        do {
            _ = try await fixture.call(["op": .string("rename"), "name": .string("Implicit")])
            XCTFail("rename without a target must fail fast")
        } catch {
            XCTAssertTrue(String(describing: error).contains("session_id"), "\(error)")
            XCTAssertTrue(String(describing: error).contains("set_status"), "\(error)")
        }
        for op in ["get", "archive"] {
            do {
                _ = try await fixture.call(["op": .string(op), "session_id": .string("self")])
                XCTFail("self is rename-only")
            } catch {
                XCTAssertTrue(String(describing: error).contains("session_id"), "\(error)")
            }
        }
        do {
            _ = try await fixture.call([
                "op": .string("rename"), "session_id": .string("self"), "filter": .object([:]), "name": .string("X")
            ])
            XCTFail("session_id and filter remain exclusive")
        } catch {
            XCTAssertTrue(String(describing: error).contains("not both"), "\(error)")
        }

        let targetArray = try await fixture.call([
            "op": .string("rename"), "targets": ids([fixture.overseer]), "name": .string("Array")
        ])
        XCTAssertEqual(targetArray["result"], .string("denied"), "targets never activates the inherent self path")
        let other = try await fixture.call([
            "op": .string("rename"), "session_id": .string(fixture.member("Other").uuidString), "name": .string("Other")
        ])
        XCTAssertEqual(other["result"], .string("denied"), "another session never activates the inherent self path")
        let unknownScope = try await fixture.call([
            "op": .string("rename"), "session_id": .string("self"), "scope_id": .string(UUID().uuidString),
            "name": .string("Scoped")
        ])
        XCTAssertEqual(unknownScope["result"], .string("denied"), "explicit scope identity is still validated normally")
        do {
            _ = try await fixture.call([
                "op": .string("rename"), "session_id": .string("self"), "scope_id": .string("not-a-uuid"),
                "name": .string("Scoped")
            ])
            XCTFail("malformed explicit scope identity must fail closed")
        } catch {
            XCTAssertTrue(String(describing: error).contains("scope_id"), "\(error)")
        }
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, original)
    }

    func testInherentSelfRenameNeverAdmitsAnAdministrativePrincipal() async throws {
        let fixture = Fixture()
        let outcome = try await fixture.frontDoor.perform(.init(
            operation: .adminRename,
            caller: .administrativePrincipal,
            targetSessionIDs: [fixture.overseer],
            arguments: ["name": .string("Forbidden")]
        ))
        guard case .denied(.callerNotAgentSession, _) = outcome else {
            return XCTFail("administrative caller must stay on the core denial path: \(outcome)")
        }
        XCTAssertEqual(fixture.organizer.states[fixture.overseer]?.name, "Overseer")
    }

    // MARK: - Idempotency

    func testIdempotencyKeyReplaysTheFirstResultAndConflictsOnDifferentArguments() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        try fixture.grant()
        let args: [String: Value] = [
            "op": .string("rename"), "session_id": .string(a.uuidString), "name": .string("First"),
            "idempotency_key": .string("rename-1")
        ]
        let first = try await fixture.call(args)
        XCTAssertEqual(items(first)[a.uuidString], "changed")
        fixture.organizer.states[a]?.name = "Changed by user"
        let replay = try await fixture.call(args)
        XCTAssertEqual(replay["idempotent_replay"], .bool(true))
        XCTAssertEqual(replay["undo_token"], first["undo_token"])
        XCTAssertEqual(fixture.organizer.states[a]?.name, "Changed by user", "a replay re-applies nothing")

        var different = args
        different["name"] = .string("Second")
        let conflict = try await fixture.call(different)
        XCTAssertEqual(conflict["result"], .string("idempotency_conflict"))
    }

    // MARK: - CAS

    func testReorderPinsSwapsDisplayedSlotsWithoutMovingUnrelatedPins() async throws {
        let fixture = Fixture()
        let grouped = fixture.member("Grouped", pinned: true, pinnedOrder: 0, group: "Team")
        let outsider = fixture.outsider("Outside")
        fixture.organizer.states[outsider]?.isPinned = true
        fixture.organizer.states[outsider]?.pinnedOrder = 1
        let first = fixture.member("First", pinned: true, pinnedOrder: 2)
        let second = fixture.member("Second", pinned: true, pinnedOrder: 3)
        try fixture.grant()

        let order = [second, first, grouped]
        let result = try await fixture.call([
            "op": .string("reorder_pins"), "order": ids(order), "expected_order": ids([first, second, grouped])
        ])
        XCTAssertEqual(result["result"], .string("applied"))
        XCTAssertEqual(result["pinned_order"], ids(order))
        XCTAssertEqual(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace), [outsider] + order)
        XCTAssertEqual(Set(fixture.organizer.written), [first, second])
    }

    func testReorderPinsRejectsGroupBoundaryBeforeChangingAnyRank() async throws {
        let fixture = Fixture()
        let first = fixture.member("First", pinned: true, pinnedOrder: 0)
        let grouped = fixture.member("Grouped", pinned: true, pinnedOrder: 1, group: "Team")
        try fixture.grant()

        do {
            _ = try await fixture.call([
                "op": .string("reorder_pins"), "order": ids([grouped, first]), "expected_order": ids([first, grouped])
            ])
            XCTFail("The requested order cannot be displayed")
        } catch let MCPError.invalidParams(message) {
            XCTAssertTrue(message?.contains("groups or threads") == true)
        }
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        XCTAssertEqual(fixture.organizer.states[first]?.pinnedOrder, 0)
        XCTAssertEqual(fixture.organizer.states[grouped]?.pinnedOrder, 1)
    }

    func testReorderPinsIsCompareAndSwapAndKeepsOtherPinsInPlace() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", pinned: true, pinnedOrder: 0)
        let x = fixture.outsider("X")
        fixture.organizer.states[x]?.isPinned = true
        fixture.organizer.states[x]?.pinnedOrder = 1
        let b = fixture.member("B", pinned: true, pinnedOrder: 2)
        try fixture.grant()

        let stale = try await fixture.call([
            "op": .string("reorder_pins"), "order": ids([b, a]), "expected_order": ids([b, a])
        ])
        XCTAssertEqual(stale["result"], .string("order_conflict"))
        XCTAssertEqual(stale["current_order"], ids([a, b]))
        XCTAssertEqual(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace), [a, x, b])
        let applied = try await fixture.call([
            "op": .string("reorder_pins"), "order": ids([b, a]), "expected_order": ids([a, b])
        ])
        XCTAssertEqual(applied["result"], .string("applied"))
        XCTAssertEqual(
            fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace),
            [b, x, a],
            "the outsider keeps its slot"
        )
        XCTAssertFalse(fixture.organizer.written.contains(x), "the outsider's rank is never written")

        let token = try XCTUnwrap(applied["undo_token"]?.stringValue)
        let undone = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(undone["result"], .string("undone"))
        XCTAssertEqual(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace), [a, x, b])
        XCTAssertFalse(fixture.organizer.written.contains(x), "undo never writes the outsider either")
    }

    func testReorderGroupsRefusesRankCollisionWithUnnamedGroupWithoutWrites() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "A")
        let b = fixture.outsider("B")
        let z = fixture.member("Z", group: "Z")
        fixture.organizer.states[a]?.sidebarGroupOrder = 0
        fixture.organizer.states[b]?.sidebarGroup = "B"
        fixture.organizer.states[b]?.sidebarGroupOrder = 0
        fixture.organizer.states[z]?.sidebarGroupOrder = 1
        try fixture.grant()
        let reply = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Z"), .string("A")]), "expected_order": .array([.string("A"), .string("Z")])
        ])
        XCTAssertEqual(reply["code"], .string("group_rank_collision"))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 0)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0)
        XCTAssertEqual(fixture.organizer.states[z]?.sidebarGroupOrder, 1)
        XCTAssertNil(reply["undo_token"])
    }

    func testReorderGroupsCASOverEveryMemberOfTheNamedGroups() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let b = fixture.member("B")
        try fixture.grant()
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(a.uuidString), "group": .string("Alpha")])
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(b.uuidString), "group": .string("Beta")])
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 0)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 1, "a new group is appended")

        let conflict = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Beta"), .string("Alpha")]),
            "expected_order": .array([.string("Beta"), .string("Alpha")])
        ])
        XCTAssertEqual(conflict["result"], .string("order_conflict"))
        for key in ["code", "subreason", "detail", "next_call", "retryable"] {
            XCTAssertNotNil(conflict[key], key)
        }
        XCTAssertEqual(conflict["retryable"], .bool(false))
        let applied = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Beta"), .string("Alpha")]),
            "expected_order": .array([.string("Alpha"), .string("Beta")])
        ])
        XCTAssertEqual(applied["group_order"], .array([.string("Beta"), .string("Alpha")]))
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0)
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 1)

        // A group that also holds a session outside the scope is refused without naming it.
        let outsider = fixture.outsider("X")
        fixture.organizer.states[outsider]?.sidebarGroup = "Alpha"
        fixture.organizer.states[outsider]?.sidebarGroupOrder = 1
        let shared = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Alpha"), .string("Beta")]),
            "expected_order": .array([.string("Beta"), .string("Alpha")])
        ])
        XCTAssertEqual(shared["result"], .string("groups_outside_scope"))
        XCTAssertFalse(String(describing: shared).contains(outsider.uuidString))
        XCTAssertEqual(fixture.organizer.states[outsider]?.sidebarGroupOrder, 1)
    }

    func testReplicatedMutationRefusalRequiresAuthorizedTargetBeforeDisclosingWriterConflict() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        OverseerGlobalAutoApprove.isEnabled = { false }
        let fixture = Fixture()
        let member = fixture.member("Member")
        let outsider = fixture.outsider("Private")
        let unknown = UUID()
        for id in [member, outsider, unknown] {
            fixture.provenance.resolutionStates[id] = .replicated
        }
        let noGrant = try await fixture.call([
            "op": .string("rename"), "session_id": .string(member.uuidString), "name": .string("Changed")
        ])
        XCTAssertNotEqual(noGrant["code"], .string("mutation_owner_unavailable"))
        try fixture.grant([.observe, .organize])
        for id in [outsider, unknown] {
            do {
                let refused = try await fixture.call([
                    "op": .string("rename"), "session_id": .string(id.uuidString), "name": .string("Changed")
                ])
                XCTAssertNotEqual(refused["code"], .string("mutation_owner_unavailable"))
            } catch {
                XCTAssertFalse(String(describing: error).contains("mutation_owner_unavailable"))
                XCTAssertFalse(String(describing: error).contains("Private"))
            }
        }
        let refused = try await fixture.call([
            "op": .string("rename"), "session_id": .string(member.uuidString), "name": .string("Changed")
        ])
        XCTAssertEqual(refused["code"], .string("mutation_owner_unavailable"))
        XCTAssertEqual(refused["subreason"], .string("replicated_binding"))
        XCTAssertEqual(refused["retryable"], .bool(false))
        XCTAssertNil(refused["next_call"])
        XCTAssertEqual(fixture.organizer.states[member]?.name, "Member")
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsRechecksAuthorityAndCapturedOrderAfterCommitSuspension() async throws {
        let previous = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previous }
        OverseerGlobalAutoApprove.isEnabled = { false }
        for change in ["revoke", "rank"] {
            let fixture = Fixture()
            let a = fixture.member("A", group: "Alpha")
            let b = fixture.member("B", group: "Beta")
            fixture.organizer.states[a]?.sidebarGroupOrder = 0
            fixture.organizer.states[b]?.sidebarGroupOrder = 1
            let scope = try fixture.grant([.observe, .organize])
            fixture.organizer.beforeGroupOrderCommit = {
                await Task.yield()
                if change == "revoke" { fixture.runtime.revoke(scopeID: scope.id) }
                else { fixture.organizer.states[a]?.sidebarGroupOrder = 9 }
            }
            let reply = try await fixture.call([
                "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
                "order": .array([.string("Beta"), .string("Alpha")]),
                "expected_order": .array([.string("Alpha"), .string("Beta")])
            ])
            XCTAssertEqual(reply["changed_count"], .int(0), change)
            XCTAssertTrue(fixture.organizer.written.isEmpty, change)
            XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 1, change)
            XCTAssertNil(reply["undo_token"], change)
            let reasons = reply["items"]?.arrayValue?.compactMap { $0.objectValue?["reason"]?.stringValue } ?? []
            XCTAssertEqual(Set(reasons), [change == "revoke" ? "scope_no_longer_current" : "group_state_changed"])
            if change == "rank" { XCTAssertNil(reply["next_call"], "A changed workspace is not repaired by requesting scope") }
        }
    }

    func testReorderGroupsMissingOrderReturnsExecutableAuthorizedRecovery() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        let b = fixture.member("B", group: "Beta")
        fixture.organizer.states[a]?.sidebarGroupOrder = nil
        fixture.organizer.states[b]?.sidebarGroupOrder = nil
        let scope = try fixture.grant()
        let reply = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "idempotency_key": .string("incomplete")
        ])
        XCTAssertEqual(reply["result"], .string("order_required"))
        XCTAssertEqual(reply["current_groups"], .array([.string("Alpha"), .string("Beta")]))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        let next = try XCTUnwrap(reply["next_call"]?.objectValue)
        XCTAssertEqual(next["tool"], .string("session_admin"))
        let arguments = try XCTUnwrap(next["arguments"]?.objectValue)
        XCTAssertEqual(arguments["scope_id"], .string(scope.id.uuidString))
        XCTAssertEqual(arguments["expected_order"], reply["current_order"])
        XCTAssertEqual(arguments["order"], reply["current_order"])
        XCTAssertNotEqual(arguments["idempotency_key"], .string("incomplete"))
        XCTAssertNil(arguments["targets"], "derived carriers must be rederived at submission")
        XCTAssertNil(arguments["confirmation_id"])
        let unchanged = try await fixture.call(arguments)
        XCTAssertEqual(unchanged["result"], .string("applied"))
        XCTAssertEqual(unchanged["state_satisfied"], .bool(true))
        XCTAssertEqual(unchanged["changed_count"], .int(0))
        XCTAssertEqual(unchanged["group_order"], reply["current_order"])
        XCTAssertEqual(items(unchanged), [a.uuidString: "unchanged", b.uuidString: "unchanged"])
        XCTAssertNil(unchanged["code"])
        XCTAssertNil(unchanged["next_call"])
        XCTAssertNil(unchanged["undo_token"])
        XCTAssertTrue(fixture.organizer.written.isEmpty, "an identity permutation must not materialize ranks")
        XCTAssertNil(fixture.organizer.states[a]?.sidebarGroupOrder)
        XCTAssertNil(fixture.organizer.states[b]?.sidebarGroupOrder)

        let repeated = try await fixture.call(arguments)
        XCTAssertEqual(repeated["result"], .string("applied"))
        XCTAssertEqual(repeated["changed_count"], .int(0))
        XCTAssertNil(repeated["idempotent_replay"], "A satisfied order must be revalidated while no changes were committed")
        fixture.organizer.states[a]?.sidebarGroupOrder = 1
        fixture.organizer.states[b]?.sidebarGroupOrder = 0
        let stale = try await fixture.call(arguments)
        XCTAssertEqual(stale["result"], .string("order_conflict"))
        XCTAssertNil(stale["state_satisfied"])
        XCTAssertNil(stale["idempotent_replay"])
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 1)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0)
    }

    func testSatisfiedGroupOrderDoesNotHideUnloadedRequestedTarget() async throws {
        let fixture = Fixture()
        let member = fixture.member("Member", group: "Alpha")
        let unloaded = UUID()
        fixture.inventory.historyOnly = [DomainAgentSessionInventoryRecord(
            sessionID: unloaded, name: "Unloaded", workspaceID: fixture.workspace, isLoaded: false,
            parentSessionID: fixture.overseer, lastActivityAt: fixture.now
        )]
        try fixture.grant()
        let reply = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "targets": ids([member, unloaded]),
            "order": .array([.string("Alpha")]), "expected_order": .array([.string("Alpha")])
        ])
        XCTAssertEqual(reply["result"], .string("not_applied"))
        XCTAssertEqual(reply["changed_count"], .int(0))
        XCTAssertEqual(items(reply), [member.uuidString: "unchanged", unloaded.uuidString: "skipped"])
        XCTAssertEqual(reply["code"], .string("workspace_not_loaded"))
        XCTAssertNil(reply["state_satisfied"])
        XCTAssertNil(reply["undo_token"])
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsMissingExpectedOrderUsesRelativeOrderAndStillChecksCAS() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        let x = fixture.outsider("X")
        fixture.organizer.states[x]?.sidebarGroup = "Other"
        fixture.organizer.states[x]?.sidebarGroupOrder = 1
        let b = fixture.member("B", group: "Beta")
        fixture.organizer.states[a]?.sidebarGroupOrder = 0
        fixture.organizer.states[b]?.sidebarGroupOrder = 2
        try fixture.grant()
        let reply = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Beta"), .string("Alpha")])
        ])
        XCTAssertEqual(reply["current_order"], .array([.string("Alpha"), .string("Beta")]))
        let arguments = try XCTUnwrap(reply["next_call"]?.objectValue?["arguments"]?.objectValue)
        let applied = try await fixture.call(arguments)
        XCTAssertEqual(applied["result"], .string("applied"))
        XCTAssertEqual(applied["group_order"], .array([.string("Beta"), .string("Alpha")]))
        XCTAssertFalse(fixture.organizer.written.contains(x))
        fixture.organizer.written.removeAll()
        var staleArguments = arguments
        staleArguments["idempotency_key"] = .string("fresh-stale-expectation")
        let stale = try await fixture.call(staleArguments)
        XCTAssertEqual(stale["result"], .string("order_conflict"))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        XCTAssertNil(stale["undo_token"])
    }

    func testReorderGroupsRecoveryWithExplicitTargetAndMalformedArguments() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        try fixture.grant()
        let input: [String: Value] = [
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "session_id": .string(a.uuidString)
        ]
        let reply = try await fixture.call(input)
        var arguments = try XCTUnwrap(reply["next_call"]?.objectValue?["arguments"]?.objectValue)
        XCTAssertEqual(arguments["session_id"], input["session_id"])
        let unchanged = try await fixture.call(arguments)
        XCTAssertEqual(unchanged["result"], .string("applied"))
        XCTAssertEqual(unchanged["state_satisfied"], .bool(true))
        XCTAssertEqual(unchanged["changed_count"], .int(0))
        for malformed: Value in [.null, .string("Alpha"), .array([.int(1)])] {
            arguments = input
            arguments["expected_order"] = malformed
            do {
                _ = try await fixture.call(arguments)
                XCTFail("A malformed expectation must not become recovery")
            } catch {
                XCTAssertTrue(fixture.organizer.written.isEmpty)
            }
        }
        arguments = input
        arguments["order"] = .array([.string("Alpha"), .string("Alpha")])
        let invalid = try await fixture.call(arguments)
        XCTAssertEqual(invalid["result"], .string("invalid_order"))
        XCTAssertEqual(invalid["subreason"], .string("order_set_mismatch"))
    }

    func testReorderGroupsRecoveryDoesNotDiscloseOutsideScopeGroups() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        let outsider = fixture.outsider("X")
        fixture.organizer.states[outsider]?.sidebarGroup = "Private"
        try fixture.grant()
        for explicit in [false, true] {
            var input: [String: Value] = [
                "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
                "preview": .bool(true)
            ]
            if explicit { input["session_id"] = .string(a.uuidString) }
            let reply = try await fixture.call(input)
            XCTAssertNil(reply["current_groups"])
            XCTAssertFalse(String(describing: reply).contains("Private"))
            XCTAssertFalse(String(describing: reply).contains(outsider.uuidString))
        }
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsRecoveryRequiresObserveForDiscovery() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        try fixture.grant([.organize])
        for explicit in [false, true] {
            var arguments: [String: Value] = [
                "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString)
            ]
            if explicit { arguments["session_id"] = .string(a.uuidString) }
            let denied = try await fixture.call(arguments)
            XCTAssertEqual(denied["result"], .string("denied"))
            XCTAssertEqual(denied["capability"], .string("observe"))
            XCTAssertNil(denied["current_groups"])
            XCTAssertFalse(String(describing: denied).contains("Alpha"))
        }
        let denied = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Unknown")]), "expected_order": .array([.string("Unknown")])
        ])
        XCTAssertEqual(denied["result"], .string("denied"))
        XCTAssertEqual(denied["capability"], .string("observe"))
        XCTAssertNil(denied["current_groups"])
        XCTAssertFalse(String(describing: denied).contains("Alpha"))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsEmptyRecoveryValidatesExpectations() async throws {
        let fixture = Fixture()
        try fixture.grant()
        let input: [String: Value] = [
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString)
        ]
        let reply = try await fixture.call(input)
        XCTAssertEqual(reply["result"], .string("order_required"))
        let arguments = try XCTUnwrap(reply["next_call"]?.objectValue?["arguments"]?.objectValue)
        let empty = try await fixture.call(arguments)
        XCTAssertEqual(empty["result"], .string("no_matching_sessions"))
        for explicitOrder in [false, true] {
            for malformed: Value in [.null, .string("Alpha"), .array([.int(1)])] {
                var invalid = input
                if explicitOrder { invalid["order"] = .array([]) }
                invalid["expected_order"] = malformed
                do {
                    _ = try await fixture.call(invalid)
                    XCTFail("Empty selection must not bypass argument validation")
                } catch {
                    XCTAssertTrue(fixture.organizer.written.isEmpty)
                }
            }
            var mismatch = input
            if explicitOrder { mismatch["order"] = .array([]) }
            mismatch["expected_order"] = .array([.string("Gone")])
            let invalid = try await fixture.call(mismatch)
            XCTAssertEqual(invalid["result"], .string("invalid_order"))
            XCTAssertEqual(invalid["subreason"], .string("order_set_mismatch"))
        }
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsRecoveryPreservesPreviewAndRequiresApproval() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Alpha")
        let b = fixture.member("B", group: "Beta")
        fixture.organizer.states[a]?.sidebarGroupOrder = 0
        fixture.organizer.states[b]?.sidebarGroupOrder = 1
        try fixture.grant(threshold: 1)
        let input: [String: Value] = [
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Beta"), .string("Alpha")]), "preview": .bool(true)
        ]
        let preview = try await fixture.call(input)
        var arguments = try XCTUnwrap(preview["next_call"]?.objectValue?["arguments"]?.objectValue)
        XCTAssertEqual(arguments["preview"], .bool(true))
        _ = try await fixture.call(arguments)
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        arguments.removeValue(forKey: "preview")
        let pending = try await fixture.call(arguments)
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0)
    }

    func testReorderGroupsUnknownNamesOfferAuthorizedCurrentOrderRecovery() async throws {
        let fixture = Fixture()
        fixture.member("A", group: "Alpha")
        try fixture.grant()
        let reply = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Unknown")]), "expected_order": .array([.string("Unknown")])
        ])
        XCTAssertEqual(reply["result"], .string("groups_not_found"))
        let arguments = try XCTUnwrap(reply["next_call"]?.objectValue?["arguments"]?.objectValue)
        XCTAssertEqual(arguments["order"], .array([.string("Alpha")]))
        let unchanged = try await fixture.call(arguments)
        XCTAssertEqual(unchanged["result"], .string("applied"))
        XCTAssertEqual(unchanged["state_satisfied"], .bool(true))
        XCTAssertEqual(unchanged["changed_count"], .int(0))
        XCTAssertTrue(fixture.organizer.written.isEmpty)
    }

    func testReorderGroupsUndoPreservesLaterGroupAssignmentAtSameRank() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let b = fixture.member("B")
        try fixture.grant()
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(a.uuidString), "group": .string("Alpha")])
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(b.uuidString), "group": .string("Beta")])
        let applied = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Beta"), .string("Alpha")]),
            "expected_order": .array([.string("Alpha"), .string("Beta")])
        ])
        let token = try XCTUnwrap(applied["undo_token"]?.stringValue)
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 1)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0)

        // A later user edit moves B to another group with the same numeric order.
        fixture.organizer.states[b]?.sidebarGroup = "Gamma"
        fixture.organizer.written.removeAll()
        let undone = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(undone["result"], .string("partially_undone"))
        XCTAssertEqual(undone["changed_count"], .int(1))
        XCTAssertEqual(items(undone)[a.uuidString], "changed")
        XCTAssertEqual(items(undone)[b.uuidString], "skipped")
        let rows = try XCTUnwrap(undone["items"]?.arrayValue)
        let skipped = try XCTUnwrap(rows.compactMap(\.objectValue).first { $0["session_id"]?.stringValue == b.uuidString })
        XCTAssertEqual(skipped["reason"], .string("changed_since"))
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroup, "Alpha")
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 0, "unchanged group identity remains undoable")
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroup, "Gamma")
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 0, "old undo must preserve the later group's rank")
        XCTAssertEqual(fixture.organizer.written, [a])
    }

    func testMovingGroupsResetsItemRankAndUndoRespectsSubsequentReorder() async throws {
        let fixture = Fixture()
        let id = fixture.member("A")
        try fixture.grant()
        func assign(_ name: String) async throws -> String {
            let result = try await fixture.call([
                "op": .string("set_group"), "session_id": .string(id.uuidString), "group": .string(name)
            ])
            return try XCTUnwrap(result["undo_token"]?.stringValue)
        }
        _ = try await assign("Alpha")
        fixture.organizer.states[id]?.sidebarGroupItemOrder = 5
        let first = try await assign("Beta")
        XCTAssertNil(fixture.organizer.states[id]?.sidebarGroupItemOrder)
        _ = try await fixture.call(["op": .string("undo"), "undo_token": .string(first)])
        XCTAssertEqual(fixture.organizer.states[id]?.sidebarGroup, "Alpha")
        XCTAssertEqual(fixture.organizer.states[id]?.sidebarGroupItemOrder, 5)

        let second = try await assign("Gamma")
        fixture.organizer.states[id]?.sidebarGroupItemOrder = 2
        _ = try await fixture.call(["op": .string("undo"), "undo_token": .string(second)])
        XCTAssertEqual(fixture.organizer.states[id]?.sidebarGroup, "Gamma")
        XCTAssertEqual(fixture.organizer.states[id]?.sidebarGroupItemOrder, 2)
    }

    func testSetGroupWithEmptyStringClearsTheGroup() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        try fixture.grant()
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(a.uuidString), "group": .string("Alpha")])
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroup, "Alpha")

        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(a.uuidString), "group": .string("")])
        XCTAssertNil(fixture.organizer.states[a]?.sidebarGroup, "an empty string ungroups")
    }

    // MARK: - Cards, untick, apply-on-approval

    func testOverThresholdRaisesOneCardAndApprovalAppliesOnlyTickedItems() async throws {
        // Exercise the actual production allWindows presenter predicate, not the fake tab map.
        let fixture = Fixture(liveBoundSessionOverride: { AgentSessionAdministrationFrontDoor.liveExplicitBinding(forTab: $0) })
        let second = WindowState()
        WindowStatesManager.shared.registerWindowState(fixture.window)
        WindowStatesManager.shared.registerWindowState(second)
        addTeardownBlock { @MainActor in
            await second.tearDown()
            await fixture.window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(second)
            WindowStatesManager.shared.unregisterWindowState(fixture.window)
        }
        await fixture.window.workspaceManager.awaitInitialized()
        await second.workspaceManager.awaitInitialized()
        // awaitInitialized joins completion, not successful default activation. Establish our own
        // app-owned nonpersisted presentation explicitly before creating lifecycle carriers.
        let requestedPresentation = fixture.window.workspaceManager.createEphemeralWorkspace(
            name: "Batch physical presenter fixture", repoPaths: []
        )
        let activation = await fixture.window.workspaceManager.requestWorkspaceSwitch(
            to: requestedPresentation, saveState: false, reason: "batch physical presenter fixture"
        )
        guard activation.didSwitch else {
            return XCTFail("Fixture presentation activation failed: \(activation)")
        }
        let presentingWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
        XCTAssertEqual(presentingWorkspace.id, requestedPresentation.id)
        XCTAssertEqual(fixture.window.workspaceManager.activeWorkspaceID, requestedPresentation.id)
        XCTAssertTrue(presentingWorkspace.isEphemeral)
        let presentingIndex = try XCTUnwrap(fixture.window.workspaceManager.workspaces.firstIndex { $0.id == presentingWorkspace.id })
        fixture.window.workspaceManager.workspaces[presentingIndex].composeTabs.append(
            ComposeTabState(id: fixture.tab, name: "Loaded batch presenter", activeAgentSessionID: fixture.overseer)
        )
        let presenter = AgentModeViewModel.TabSession(tabID: fixture.tab)
        fixture.window.agentModeViewModel.test_installLiveSession(presenter)
        _ = try XCTUnwrap(fixture.window.agentModeViewModel.test_installPersistentSessionBinding(
            sessionID: fixture.overseer, on: presenter
        ))
        let endpoint = try XCTUnwrap(fixture.window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: fixture.tab))
        XCTAssertTrue(endpoint.hasResolvedPersistentBinding)
        XCTAssertEqual(endpoint.sessionID, fixture.overseer)
        XCTAssertEqual(endpoint.workspaceID, presentingWorkspace.id)
        XCTAssertEqual(endpoint.windowID, fixture.window.windowID)
        let physicalTab = fixture.tab
        fixture.physicalObserverEndpoint = { [weak window = fixture.window] in
            window?.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: physicalTab)
        }
        var catalog = WorkspaceModel(name: "Non-presenting batch catalog", repoPaths: [], isSavedWorkspace: false)
        catalog.isEphemeral = true
        catalog.composeTabs = [ComposeTabState(id: fixture.tab, name: "Catalog only", activeAgentSessionID: fixture.overseer)]
        let secondActive = second.workspaceManager.activeWorkspaceID
        second.workspaceManager.workspaces.append(catalog)
        XCTAssertEqual(second.workspaceManager.activeWorkspaceID, secondActive)
        XCTAssertNotEqual(second.workspaceManager.activeWorkspaceID, catalog.id)
        XCTAssertNil(second.agentModeViewModel.sessions[fixture.tab])
        XCTAssertEqual(second.agentModeViewModel.explicitActiveSessionID(for: fixture.tab), fixture.overseer)
        XCTAssertEqual(AgentSessionAdministrationFrontDoor.liveExplicitBinding(forTab: fixture.tab), fixture.overseer)
        let members = (0 ..< 3).map { fixture.member("M\($0)") }
        try fixture.grant(threshold: 2)
        let args: [String: Value] = [
            "op": .string("set_group"), "targets": ids(members), "group": .string("Batch"),
            "idempotency_key": .string("group-batch")
        ]

        let preview = try await fixture.call(args.merging(["preview": .bool(true)]) { $1 })
        XCTAssertEqual(preview["result"], .string("preview"))
        XCTAssertEqual(preview["requires_confirmation"], .bool(true))
        XCTAssertEqual(preview["item_count"], .int(3))
        XCTAssertTrue(members.allSatisfy { fixture.organizer.states[$0]?.sidebarGroup == nil }, "a preview mutates nothing")

        let pending = try await fixture.call(args)
        XCTAssertEqual(pending["result"], .string("pending_confirmation"))
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertTrue(members.allSatisfy { fixture.organizer.states[$0]?.sidebarGroup == nil })

        func cardState() -> PendingBatchConfirmation.State? {
            fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state
        }
        _ = try await fixture.call(["op": .string("inventory")])
        XCTAssertEqual(cardState(), .pending, "an inactive catalog copy cannot invalidate a pending card")
        // A genuinely loaded duplicate is still ambiguous, even when its session ID matches.
        let duplicate = AgentModeViewModel.TabSession(tabID: fixture.tab)
        second.agentModeViewModel.test_installLiveSession(duplicate)
        XCTAssertEqual(second.agentModeViewModel.runtimeSessionStore.bindingRejection(fixture.overseer, on: duplicate), .conflictingWriter)
        XCTAssertNil(second.agentModeViewModel.test_installPersistentSessionBinding(sessionID: fixture.overseer, on: duplicate))
        XCTAssertNil(duplicate.persistentSessionBindingIdentity)
        // Exercise legacy corruption only after proving ordinary writer admission refuses it.
        duplicate.testInstallPersistentSessionBinding(sessionID: fixture.overseer)
        XCTAssertNil(AgentSessionAdministrationFrontDoor.liveExplicitBinding(forTab: fixture.tab))
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(cardState(), .pending)
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        _ = second.agentModeViewModel.test_installPersistentSessionBinding(sessionID: nil, on: duplicate)
        XCTAssertNil(duplicate.activeAgentSessionID)
        XCTAssertEqual(AgentSessionAdministrationFrontDoor.liveExplicitBinding(forTab: fixture.tab), fixture.overseer)
        let rebound = UUID()
        _ = try XCTUnwrap(fixture.window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: rebound, on: presenter))
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(cardState(), .pending, "a stale button cannot follow a real rebind")
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        _ = try XCTUnwrap(fixture.window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: fixture.overseer, on: presenter))
        fixture.runtime.confirmations.setItem(members[2], ticked: false, confirmationID: cardID)
        // Separate state-only card: the coordinator is an explicit approval stand-in here.
        // Never route its already-approved state through a pending-only UI callback.
        let stateOnly = try await fixture.call(args.merging([
            "idempotency_key": .string("approved-state-only"), "group": .string("Approved state only")
        ]) { $1 })
        let approvedID = try XCTUnwrap(stateOnly["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertNotEqual(approvedID, cardID)
        XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: approvedID))
        _ = try await fixture.call(["op": .string("inventory")])
        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: approvedID, granteeSessionID: fixture.overseer)?.state,
            .approved, "an inactive catalog copy cannot invalidate an approved card"
        )
        XCTAssertEqual(cardState(), .pending, "the real UI application card must still be pending")
        XCTAssertTrue(fixture.organizer.written.isEmpty)
        let changed = try await fixture.call(args.merging(["group": .string("Changed")]) { $1 })
        XCTAssertEqual(changed["result"], .string("idempotency_conflict"))
        XCTAssertEqual(cardState(), .pending)
        // Actual pending UI path approves, removes its stored request, applies and records result.
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(Set(fixture.organizer.written), Set(members.prefix(2)))
        XCTAssertEqual(fixture.organizer.written.count, 2)
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.organizer.written.count, 2, "approval callback replay applies nothing twice")
        XCTAssertEqual(fixture.organizer.states[members[0]]?.sidebarGroup, "Batch")
        XCTAssertEqual(fixture.organizer.states[members[1]]?.sidebarGroup, "Batch")
        XCTAssertNil(fixture.organizer.states[members[2]]?.sidebarGroup, "an unticked item is never applied")
        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state,
            .consumed,
            "a card applied below the threshold after unticking still ends applied"
        )

        let status = try await fixture.call(["op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)])
        let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
        XCTAssertEqual(applied["changed_count"], .int(2))

        // Re-calling with the same key reports the card, not a second application.
        let again = try await fixture.call(args)
        XCTAssertEqual(again["confirmation_id"], .string(cardID.uuidString))
        XCTAssertNotNil(again["applied_result"])
    }

    func testApprovalAppliesOnlyForTheTabStillShowingTheRequestingSession() async throws {
        let fixture = Fixture()
        let members = (0 ..< 3).map { fixture.member("M\($0)") }
        try fixture.grant(threshold: 2)
        let pending = try await fixture.call([
            "op": .string("set_group"), "targets": ids(members), "group": .string("Batch"),
            "idempotency_key": .string("group-rebind")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let state = { fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state }

        // A presentation for another session or tab acts on nothing.
        await fixture.frontDoor.approveAndApply(confirmationID: cardID, presentedTabID: fixture.tab, presentedSessionID: UUID())
        fixture.frontDoor.denyConfirmation(confirmationID: cardID, presentedTabID: UUID(), presentedSessionID: fixture.overseer)
        XCTAssertEqual(state(), .pending)

        // The tab was rebound after the user's tap but before the deferred apply ran (and before the
        // view's invalidation pass): the front door re-reads the live binding and refuses.
        fixture.tabBindings.sessions[fixture.tab] = UUID()
        await fixture.approveAndApply(cardID)
        fixture.frontDoor.denyConfirmation(confirmationID: cardID, presentedTabID: fixture.tab, presentedSessionID: fixture.overseer)
        XCTAssertEqual(state(), .pending)
        XCTAssertTrue(members.allSatisfy { fixture.organizer.states[$0]?.sidebarGroup == nil })

        // Once the rebind invalidates the card, even its original presentation cannot apply it.
        fixture.tabBindings.sessions[fixture.tab] = fixture.overseer
        fixture.runtime.confirmations.invalidateStaleConfirmations(tabID: fixture.tab, currentSessionID: UUID())
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(state(), .invalidated)
        XCTAssertTrue(members.allSatisfy { fixture.organizer.states[$0]?.sidebarGroup == nil })
    }

    func testCardsOnATabThatNoLongerShowsTheGranteeStopHoldingPendingSlots() async throws {
        let fixture = Fixture()
        let members = (0 ..< 3).map { fixture.member("M\($0)") }
        try fixture.grant(threshold: 2)
        let pending = try await fixture.call([
            "op": .string("set_group"), "targets": ids(members), "group": .string("Batch"),
            "idempotency_key": .string("group-moved")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))

        // The grantee's old tab now shows another session while that tab's view is off screen, so the
        // view's invalidation pass never runs. The grantee's next call releases the hidden card.
        fixture.tabBindings.sessions[fixture.tab] = UUID()
        _ = try await fixture.call(["op": .string("inventory")])
        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state,
            .invalidated
        )
    }

    // MARK: - Undo

    func testUndoRestoresExactPriorStateOnceAndOnlyForTheGrantee() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", group: "Old")
        let b = fixture.member("B")
        try fixture.grant()
        let renamed = try await fixture.call(["op": .string("rename"), "targets": ids([a, b]), "name": .string("Same")])
        let token = try XCTUnwrap(renamed["undo_token"]?.stringValue)
        XCTAssertEqual(fixture.organizer.states[a]?.name, "Same")

        let undone = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(undone["result"], .string("undone"))
        XCTAssertEqual(fixture.organizer.states[a]?.name, "A")
        XCTAssertEqual(fixture.organizer.states[b]?.name, "B")
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroup, "Old")

        let reused = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(reused["result"], .string("undo_unavailable"))

        // One user edit after the original operation must not hide the other target's undo.
        let renamedAgain = try await fixture.call(["op": .string("rename"), "targets": ids([a, b]), "name": .string("Again")])
        let partialToken = try XCTUnwrap(renamedAgain["undo_token"]?.stringValue)
        fixture.organizer.states[b]?.name = "User title"
        let partialUndo = try await fixture.call(["op": .string("undo"), "undo_token": .string(partialToken)])
        XCTAssertEqual(partialUndo["result"], .string("partially_undone"))
        XCTAssertEqual(partialUndo["changed_count"], .int(1))
        XCTAssertEqual(fixture.organizer.states[a]?.name, "A")
        XCTAssertEqual(fixture.organizer.states[b]?.name, "User title")
        let partialReused = try await fixture.call(["op": .string("undo"), "undo_token": .string(partialToken)])
        XCTAssertEqual(partialReused["result"], .string("undo_unavailable"))

        let archived = try await fixture.call(["op": .string("archive"), "session_id": .string(b.uuidString)])
        XCTAssertEqual(fixture.organizer.states[b]?.isArchived, true)
        let archiveToken = try XCTUnwrap(archived["undo_token"]?.stringValue)
        _ = try await fixture.call(["op": .string("undo"), "undo_token": .string(archiveToken)])
        XCTAssertEqual(fixture.organizer.states[b]?.isArchived, false, "undoing archive unarchives")

        // A revoked scope undoes nothing.
        let pinned = try await fixture.call(["op": .string("set_pin"), "session_id": .string(a.uuidString), "pinned": .bool(true)])
        let pinToken = try XCTUnwrap(pinned["undo_token"]?.stringValue)
        for scope in fixture.runtime.liveScopes(grantedTo: fixture.overseer) {
            fixture.runtime.revoke(scopeID: scope.id)
        }
        let refused = try await fixture.call(["op": .string("undo"), "undo_token": .string(pinToken)])
        XCTAssertEqual(refused["result"], .string("denied"), "a revoked scope's undo is refused")
        XCTAssertEqual(refused["code"], .string("scope_revoked"))
        XCTAssertEqual(fixture.organizer.states[a]?.isPinned, true)
    }

    // MARK: - Filters and inventory

    func testHistoryFailureWithoutUnresolvedSessionsReportsActionablePartialAndKeepsRows() async throws {
        for (issue, retryable) in [("history_index_incomplete", false), ("history_lookup_failed", true)] {
            let fixture = Fixture()
            let a = fixture.member("A")
            try fixture.grant(threshold: 25)
            fixture.inventory.recordsComplete = false
            fixture.inventory.historyIssue = issue
            let inventory = try await fixture.call(["op": .string("inventory")])
            XCTAssertEqual(inventory["result"], .string("partial"), issue)
            XCTAssertEqual(inventory["code"], .string("inventory_incomplete"))
            XCTAssertEqual(inventory["subreason"], .string(issue))
            XCTAssertEqual(inventory["retryable"], .bool(retryable))
            XCTAssertNotNil(inventory["next_step"]?.stringValue)
            XCTAssertEqual(inventory["total_complete"], .bool(false))
            let rows = try XCTUnwrap(inventory["sessions"]?.arrayValue).compactMap { $0.objectValue?["session_id"] }
            XCTAssertTrue(rows.contains(.string(a.uuidString)), "healthy open sessions are still listed")
        }
    }

    func testPartialInventoryPreservesFullAccessAndOrdinaryApprovalCards() async throws {
        for fullAccess in [false, true] {
            let fixture = Fixture()
            let a = fixture.member("A"), b = fixture.member("B")
            fixture.inventory.recordsComplete = false
            fixture.inventory.endpointsComplete = false
            fixture.inventory.unresolvedSessions = [UUID(): "replica_mismatch"]
            fixture.runtime.isGlobalAutoApproveEnabled = { fullAccess }
            if !fullAccess { try fixture.grant(threshold: 1) }
            let inventory = try await fixture.call(["op": .string("inventory")])
            XCTAssertEqual(inventory["result"], .string("partial"))
            XCTAssertEqual(inventory["total_complete"], .bool(false))
            let result = try await fixture.call([
                "op": .string("set_pin"), "targets": ids([a, b]), "pinned": .bool(true),
                "idempotency_key": .string("partial-explicit-pin")
            ])
            if fullAccess {
                XCTAssertEqual(result["result"], .string("applied"))
                XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
            } else {
                XCTAssertEqual(result["result"], .string("pending_confirmation"))
                XCTAssertEqual(fixture.organizer.states[a]?.isPinned, false)
                let id = try XCTUnwrap(result["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                await fixture.approveAndApply(id)
                let applied = try await fixture.call(["op": .string("confirmation_status"), "confirmation_id": .string(id.uuidString)])
                XCTAssertEqual(applied["result"], .string("applied"))
            }
            XCTAssertEqual(fixture.organizer.states[a]?.isPinned, true)
            XCTAssertEqual(fixture.organizer.states[b]?.isPinned, true)
        }
    }

    func testUnknownOrganizationFactsIndependentlyRefuseFilteredPreviewAndMutation() async throws {
        let predicates: [[String: Value]] = [
            ["pinned": .bool(false)], ["group": .null], ["archived": .bool(false)], ["query": .string("Known")]
        ]
        for predicate in predicates {
            let fixture = Fixture()
            let unknown = fixture.member("Known unknown sidebar")
            let selectable = fixture.member("Known selectable sidebar")
            fixture.inventory.unknownOrganizationSessionIDs = [unknown]
            fixture.inventory.recordsComplete = false
            fixture.inventory.endpointsComplete = false
            XCTAssertTrue(fixture.inventory.unresolvedSessions.isEmpty, "Do not let unresolved-binding rejection mask the knowledge guard")
            try fixture.grant()
            for preview in [true, false] {
                let result = try await fixture.call([
                    "op": .string("set_pin"), "filter": .object(predicate),
                    "pinned": .bool(true), "preview": .bool(preview)
                ])
                XCTAssertEqual(result["code"], .string("inventory_incomplete"))
                XCTAssertEqual(result["subreason"], .string("organization_state_unknown"))
                XCTAssertEqual(result["retryable"], .bool(false))
                XCTAssertNil(result["items"])
                XCTAssertEqual(fixture.organizer.states[unknown]?.isPinned, false)
                XCTAssertEqual(fixture.organizer.states[selectable]?.isPinned, false, "A known matching row must not turn an unknown selection into a writable subset")
                XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
            }
        }
    }

    func testPartialInventoryCannotWidenFilteredMutationsWithUnknownFacts() async throws {
        let predicates: [[String: Value]] = [
            ["has_links": .bool(false)], ["role": .string("overseer")],
            ["orphaned": .bool(false)], ["pinned": .bool(false)],
            ["group": .null], ["archived": .bool(false)], ["query": .string("Known")]
        ]
        for predicate in predicates {
            let fixture = Fixture()
            let target = fixture.member("Known", group: "Cleanup")
            fixture.inventory.recordsComplete = false
            fixture.inventory.endpointsComplete = false
            fixture.inventory.unresolvedSessions = [target: "ambiguous_binding"]
            try fixture.grant()
            for preview in [true, false] {
                let result = try await fixture.call([
                    "op": .string("set_pin"), "filter": .object(predicate),
                    "pinned": .bool(true), "preview": .bool(preview)
                ])
                XCTAssertEqual(result["code"], .string("inventory_incomplete"), "\(predicate)")
                XCTAssertNotNil(result["subreason"])
                XCTAssertEqual(result["retryable"], .bool(false))
                XCTAssertNil(result["items"])
                XCTAssertEqual(fixture.organizer.states[target]?.isPinned, false)
                XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
            }
        }
    }

    func testArchiveFilterUsesLoadedSidebarFactsWithSavedDescendants() async throws {
        let fixture = Fixture()
        let loaded = fixture.member("Open child")
        let stashed = fixture.member("Stashed child", archived: true)
        let savedOnly = UUID()
        fixture.inventory.historyOnly = [DomainAgentSessionInventoryRecord(
            sessionID: savedOnly, name: "Saved descendant", workspaceID: fixture.workspace, isLoaded: false,
            organizationStateIsKnown: false, parentSessionID: loaded, lastActivityAt: fixture.now
        )]
        try fixture.grant()

        let tree = try await fixture.call(["op": .string("tree")])
        let root = try XCTUnwrap(tree["tree"]?.objectValue)
        XCTAssertEqual(root["session_id"], .string(fixture.overseer.uuidString))

        let result = try await fixture.call([
            "op": .string("archive"), "filter": .object([
                "root_overseer": .string(fixture.overseer.uuidString), "archived": .bool(false)
            ])
        ])
        XCTAssertEqual(Set(items(result).keys), [loaded.uuidString])
        XCTAssertEqual(fixture.organizer.states[loaded]?.isArchived, true)
        XCTAssertEqual(fixture.organizer.states[stashed]?.isArchived, true)
        XCTAssertNil(fixture.organizer.states[savedOnly])
    }

    func testFilterResolvesOnlyLoadedMembersAndInventoryHidesNonMembers() async throws {
        let fixture = Fixture()
        let stale = fixture.member("Stale lane")
        let fresh = fixture.member("Fresh lane")
        let outsider = fixture.outsider("Stale outsider")
        fixture.inventory.idleDays = [stale: 10, outsider: 10]
        let unloaded = UUID()
        fixture.inventory.historyOnly = [DomainAgentSessionInventoryRecord(
            sessionID: unloaded, name: "Unloaded child", workspaceID: UUID(), isLoaded: false,
            parentSessionID: fixture.overseer, lastActivityAt: fixture.now.addingTimeInterval(-20 * 86400)
        )]
        try fixture.grant()

        let archived = try await fixture.call([
            "op": .string("archive"), "filter": .object(["idle_days_gt": .int(5)])
        ])
        XCTAssertEqual(Set(items(archived).keys), [stale.uuidString], "outsiders and unloaded sessions are never resolved")
        XCTAssertEqual(fixture.organizer.states[stale]?.isArchived, true)
        XCTAssertEqual(fixture.organizer.states[outsider]?.isArchived, false)
        XCTAssertEqual(fixture.organizer.states[fresh]?.isArchived, false)

        let inventory = try await fixture.call(["op": .string("inventory"), "filter": .object(["idle_days_gt": .int(5)])])
        let listed = Set((inventory["sessions"]?.arrayValue ?? []).compactMap { $0.objectValue?["session_id"]?.stringValue })
        XCTAssertEqual(listed, [stale.uuidString, unloaded.uuidString], "history-only members are listed, outsiders never")

        let byQuery = try await fixture.call(["op": .string("inventory"), "filter": .object(["query": .string("fresh")])])
        XCTAssertEqual(byQuery["total"], .int(1))

        do {
            _ = try await fixture.call(["op": .string("archive"), "filter": .object(["bogus": .bool(true)])])
            XCTFail("unknown filter keys are rejected")
        } catch {}
    }

    func testFilteredPreviewAndMutationRetainIncompleteCoverageAndExactReplay() async throws {
        let fixture = Fixture()
        let known = fixture.member("Known", group: "Cleanup")
        let omitted = fixture.member("Omitted", group: "Cleanup")
        fixture.inventory.recordsComplete = false
        fixture.inventory.endpointsComplete = false
        fixture.inventory.omittedSessionIDs = [omitted]
        try fixture.grant()
        let args: [String: Value] = [
            "op": .string("set_pin"), "filter": .object(["group": .string("Cleanup")]),
            "pinned": .bool(true), "idempotency_key": .string("partial-filter-pin")
        ]
        let preview = try await fixture.call(args.merging(["preview": .bool(true)]) { $1 })
        XCTAssertEqual(preview["result"], .string("preview"))
        XCTAssertEqual(preview["item_count"], .int(1))
        XCTAssertEqual(preview["selection_complete"], .bool(false))
        let coverage = try XCTUnwrap(preview["selection"]?.objectValue)
        XCTAssertEqual(coverage["domain"], .string("loaded_scope_members"))
        XCTAssertEqual(coverage["read_mode"], .string("loaded_only"))
        XCTAssertEqual(coverage["records_complete"], .bool(false))
        XCTAssertEqual(coverage["endpoints_complete"], .bool(false))
        XCTAssertEqual(fixture.organizer.states[known]?.isPinned, false)
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, false)
        XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)

        let applied = try await fixture.call(args)
        XCTAssertEqual(applied["result"], .string("partial"))
        XCTAssertEqual(applied["selected_result"], .string("applied"))
        XCTAssertEqual(applied["changed_count"], .int(1))
        XCTAssertEqual(Set(items(applied).keys), [known.uuidString])
        XCTAssertEqual(applied["selection"], preview["selection"])
        XCTAssertEqual(fixture.organizer.states[known]?.isPinned, true)
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, false)

        // A later complete scan must not widen an already committed idempotent operation.
        fixture.inventory.recordsComplete = true
        fixture.inventory.endpointsComplete = true
        fixture.inventory.omittedSessionIDs = []
        let reads = fixture.inventory.readCount
        let replay = try await fixture.call(args)
        XCTAssertEqual(replay["idempotent_replay"], .bool(true))
        XCTAssertEqual(replay["result"], .string("partial"))
        XCTAssertEqual(replay["selection"], applied["selection"])
        XCTAssertEqual(fixture.inventory.readCount, reads)
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, false)

        let explicit = try await fixture.call([
            "op": .string("set_pin"), "session_id": .string(omitted.uuidString), "pinned": .bool(true)
        ])
        XCTAssertEqual(explicit["result"], .string("applied"))
        XCTAssertNil(explicit["selection"])
        XCTAssertNil(explicit["selection_complete"])
        XCTAssertEqual(fixture.inventory.readCount, reads, "explicit authorized targets do not enumerate inventory")
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, true)
    }

    func testIncompleteFilteredZeroCannotClaimNoMatchesOrConsumeAnIdempotencyKey() async throws {
        let fixture = Fixture()
        let target = fixture.member("Missing from read", group: "Cleanup")
        fixture.inventory.recordsComplete = false
        fixture.inventory.endpointsComplete = false
        fixture.inventory.omittedSessionIDs = [target]
        try fixture.grant()
        let args: [String: Value] = [
            "op": .string("set_pin"), "filter": .object(["group": .string("Cleanup")]),
            "pinned": .bool(true), "idempotency_key": .string("incomplete-empty")
        ]
        for preview in [true, false] {
            let result = try await fixture.call(args.merging(["preview": .bool(preview)]) { $1 })
            XCTAssertEqual(result["result"], .string("incomplete"))
            XCTAssertEqual(result["code"], .string("inventory_incomplete"))
            XCTAssertEqual(result["retryable"], .bool(false))
            XCTAssertEqual(result["subreason"], .string("no_matches_while_inventory_incomplete"))
            XCTAssertEqual(result["selection_complete"], .bool(false))
            XCTAssertNil(result["items"], "an incomplete zero is not a successful empty target set")
            XCTAssertNil(result["idempotent_replay"])
        }
        XCTAssertEqual(fixture.organizer.states[target]?.isPinned, false)
        XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
        fixture.inventory.omittedSessionIDs = []
        let retry = try await fixture.call(args)
        XCTAssertEqual(retry["result"], .string("partial"))
        XCTAssertEqual(retry["changed_count"], .int(1))
        XCTAssertNil(retry["idempotent_replay"])
        XCTAssertEqual(fixture.organizer.states[target]?.isPinned, true)
    }

    func testFilteredCardRetainsOriginalCoverageAndOnlyApprovedTargets() async throws {
        let fixture = Fixture()
        let selected = [fixture.member("A", group: "Cleanup"), fixture.member("B", group: "Cleanup")]
        let omitted = fixture.member("C", group: "Cleanup")
        fixture.inventory.recordsComplete = false
        fixture.inventory.endpointsComplete = false
        fixture.inventory.omittedSessionIDs = [omitted]
        try fixture.grant(threshold: 1)
        let pending = try await fixture.call([
            "op": .string("set_pin"), "filter": .object(["group": .string("Cleanup")]),
            "pinned": .bool(true), "idempotency_key": .string("partial-filter-card")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertEqual(pending["result"], .string("pending_confirmation"))
        XCTAssertEqual(pending["selection_complete"], .bool(false))
        let before = try await fixture.call([
            "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
        ])
        XCTAssertEqual(before["selection"], pending["selection"])
        fixture.runtime.confirmations.setItem(selected[1], ticked: false, confirmationID: cardID)
        fixture.inventory.recordsComplete = true
        fixture.inventory.endpointsComplete = true
        fixture.inventory.omittedSessionIDs = []
        let reads = fixture.inventory.readCount
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.inventory.readCount, reads, "approval applies the captured selection without a fresh census")
        XCTAssertEqual(fixture.organizer.states[selected[0]]?.isPinned, true)
        XCTAssertEqual(fixture.organizer.states[selected[1]]?.isPinned, false)
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, false)
        let after = try await fixture.call([
            "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
        ])
        XCTAssertEqual(after["result"], .string("partial"))
        XCTAssertEqual(after["selection"], pending["selection"])
        let receipt = try XCTUnwrap(after["applied_result"]?.objectValue)
        XCTAssertEqual(receipt["result"], .string("partial"))
        XCTAssertEqual(receipt["selected_result"], .string("applied"))
        XCTAssertEqual(receipt["changed_count"], .int(1))
        XCTAssertEqual(receipt["selection"], pending["selection"])
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[cardID]?.state, .consumed)
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.organizer.states[selected[1]]?.isPinned, false)
        XCTAssertEqual(fixture.organizer.states[omitted]?.isPinned, false)
    }

    func testFilteredCardRetryAfterHandlerFailureKeepsOriginalCoverage() async throws {
        @MainActor
        final class FailOnce: AgentSessionAdministrationOperationHandler {
            let base: AgentSessionOrganizeOperationHandler
            var shouldFail = true
            var operations: Set<DomainAgentSessionTargetOperation> {
                [.adminSetPin]
            }

            init(base: AgentSessionOrganizeOperationHandler) {
                self.base = base
            }

            func confirmationItems(
                for request: AgentSessionAdministrationRequest, scope: DomainDelegationScopeRecord
            ) -> [BatchConfirmationItem] {
                base.confirmationItems(for: request, scope: scope)
            }

            func perform(_ batch: AgentSessionAdministrationAuthorizedBatch) async throws -> Value {
                if shouldFail {
                    shouldFail = false
                    throw NSError(domain: "FilteredCardRetry", code: 1)
                }
                return try await base.perform(batch)
            }
        }
        let fixture = Fixture()
        let targets = [fixture.member("A", group: "Cleanup"), fixture.member("B", group: "Cleanup")]
        fixture.inventory.recordsComplete = false
        fixture.inventory.endpointsComplete = false
        try fixture.grant(threshold: 1)
        let runtime = fixture.runtime
        fixture.frontDoor.register(FailOnce(base: AgentSessionOrganizeOperationHandler(
            backend: fixture.organizer,
            isLeaseCurrent: { runtime.isCurrent($0) },
            holdsControl: { _ in true }
        )))
        let args: [String: Value] = [
            "op": .string("set_pin"), "filter": .object(["group": .string("Cleanup")]),
            "pinned": .bool(true), "idempotency_key": .string("partial-filter-retry")
        ]
        let pending = try await fixture.call(args)
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[cardID]?.state, .approved)
        XCTAssertTrue(targets.allSatisfy { fixture.organizer.states[$0]?.isPinned == false })
        let failed = try await fixture.call([
            "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
        ])
        XCTAssertEqual(failed["applied_result"]?.objectValue?["result"], .string("not_applied"))
        XCTAssertEqual(failed["selection"], pending["selection"])
        fixture.inventory.recordsComplete = true
        fixture.inventory.endpointsComplete = true
        let retry = try await fixture.call(args.merging(["confirmation_id": .string(cardID.uuidString)]) { $1 })
        XCTAssertEqual(retry["result"], .string("partial"))
        XCTAssertEqual(retry["selected_result"], .string("applied"))
        XCTAssertEqual(retry["changed_count"], .int(2))
        XCTAssertEqual(retry["selection"], pending["selection"])
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[cardID]?.state, .consumed)
        XCTAssertTrue(targets.allSatisfy { fixture.organizer.states[$0]?.isPinned == true })
        let consumed = try await fixture.call([
            "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
        ])
        XCTAssertEqual(consumed["applied_result"]?.objectValue?["selection"], pending["selection"])
        XCTAssertEqual(consumed["result"], .string("partial"))
    }

    func testCompleteWorkspaceRecordCoverageDoesNotRequireGlobalEndpointsForSimpleFilter() async throws {
        let fixture = Fixture()
        let target = fixture.member("A", group: "Cleanup")
        fixture.inventory.recordsComplete = true
        fixture.inventory.endpointsComplete = false
        let request = try fixture.runtime.requestScope(
            requesterSessionID: fixture.overseer, requesterTabID: fixture.tab,
            kind: .workspace(workspaceID: fixture.workspace), capabilities: [.observe, .organize],
            guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        _ = try fixture.runtime.approve(requestID: request.id).get()
        let result = try await fixture.call([
            "op": .string("set_pin"), "filter": .object(["group": .string("Cleanup")]), "pinned": .bool(true)
        ])
        XCTAssertEqual(result["result"], .string("applied"))
        XCTAssertEqual(result["changed_count"], .int(1))
        let coverage = try XCTUnwrap(result["selection"]?.objectValue)
        XCTAssertEqual(coverage["read_mode"], .string("history_and_loaded"))
        XCTAssertEqual(coverage["records_complete"], .bool(true))
        XCTAssertEqual(coverage["endpoints_complete"], .bool(false))
        XCTAssertNil(result["selection_complete"], "complete history alone cannot prove every loaded carrier's identity/membership")
        XCTAssertNil(result["selected_result"])
        XCTAssertEqual(fixture.organizer.states[target]?.isPinned, true)
    }

    func testOrphanFilterAndLinksInventory() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        let watcher = fixture.member("Watcher", archived: true)
        fixture.links.link(watcher, lane)
        let ghost = UUID()
        fixture.links.persisted.append(AgentSessionOversightIntent(observerSessionID: ghost, targetSessionID: lane))
        try fixture.grant()

        let orphans = try await fixture.call(["op": .string("inventory"), "filter": .object(["orphaned": .bool(true)])])
        let row = try XCTUnwrap(orphans["sessions"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(row["session_id"], .string(lane.uuidString))
        XCTAssertEqual(row["orphan_reasons"], .array([
            .string("link_intent_missing_session"), .string("observer_archived_or_deleted")
        ]))

        let links = try await fixture.call(["op": .string("links"), "session_id": .string(lane.uuidString)])
        XCTAssertEqual(links["total"], .int(2))
        let tree = try await fixture.call(["op": .string("tree")])
        let root = try XCTUnwrap(tree["tree"]?.objectValue)
        XCTAssertEqual(root["session_id"], .string(fixture.overseer.uuidString))
        XCTAssertEqual(root["children"]?.arrayValue?.count, 2)
    }

    func testMutationsOnUnloadedWorkspacesReportWorkspaceNotLoaded() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        try fixture.grant()
        fixture.organizer.states.removeValue(forKey: a)
        let reply = try await fixture.call(["op": .string("set_pin"), "session_id": .string(a.uuidString), "pinned": .bool(true)])
        XCTAssertEqual(items(reply)[a.uuidString], "skipped")
        let item = try XCTUnwrap(reply["items"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(item["reason"], .string("workspace_not_loaded"))
    }

    // MARK: - Release and retire

    func testRetireAlreadyArchivedReportsUnchangedAndReplaysConsumedConfirmation() async throws {
        for hasLink in [false, true] {
            let fixture = Fixture()
            let lane = fixture.member("Archived lane", archived: true)
            if hasLink {
                fixture.links.link(fixture.member("Peer"), lane)
            }
            try fixture.grant([.observe, .organize, .restructure])
            let args: [String: Value] = [
                "op": .string("retire"), "session_id": .string(lane.uuidString),
                "idempotency_key": .string("retire-already-archived")
            ]
            let pending = try await fixture.call(args)
            let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            await fixture.approveAndApply(cardID)

            let statusArgs: [String: Value] = [
                "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
            ]
            let status = try await fixture.call(statusArgs)
            let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
            let row = try XCTUnwrap(applied["items"]?.arrayValue?.single?.objectValue)
            let expected: Value = .string(hasLink ? "applied" : "not_applied")
            XCTAssertEqual(status["confirmation_state"], .string("consumed"))
            XCTAssertEqual(status["result"], expected)
            XCTAssertEqual(applied["result"], expected)
            XCTAssertEqual(applied["changed_count"], .int(hasLink ? 1 : 0))
            XCTAssertEqual(row["status"], .string(hasLink ? "changed" : "unchanged"))
            XCTAssertEqual(row["archived"], .bool(true))
            XCTAssertEqual(row["archive_changed"], .bool(false))
            XCTAssertEqual(row["archive_result"], .string("already_archived"))
            XCTAssertNil(row["reason"])
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 0)
            XCTAssertEqual(fixture.links.stoppedLinkIDs.count, hasLink ? 1 : 0)
            XCTAssertTrue(fixture.links.live.isEmpty, "existing archive state does not skip link release")

            // A later user restore must not be undone by retrying this consumed card's request.
            fixture.organizer.states[lane]?.isArchived = false
            let replay = try await fixture.call(args)
            await fixture.approveAndApply(cardID)
            let repeatedStatus = try await fixture.call(statusArgs)
            XCTAssertEqual(replay["confirmation_id"], .string(cardID.uuidString))
            XCTAssertEqual(replay["confirmation_state"], .string("consumed"))
            XCTAssertEqual(replay["result"], expected)
            XCTAssertEqual(replay["applied_result"], status["applied_result"])
            XCTAssertEqual(repeatedStatus["applied_result"], status["applied_result"])
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 0)
            XCTAssertEqual(fixture.links.stoppedLinkIDs.count, hasLink ? 1 : 0)
        }
    }

    func testRetireArchiveFailureRetainsPartialEffectsAndConsumedReceipt() async throws {
        for hasLink in [false, true] {
            let fixture = Fixture()
            let lane = fixture.member("Lane")
            if hasLink {
                fixture.links.link(fixture.member("Peer"), lane)
            }
            fixture.organizer.rejectedArchiveSessionIDs = [lane]
            try fixture.grant([.observe, .organize, .restructure])
            let args: [String: Value] = [
                "op": .string("retire"), "session_id": .string(lane.uuidString),
                "idempotency_key": .string("retire-archive-failure")
            ]
            let pending = try await fixture.call(args)
            let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            await fixture.approveAndApply(cardID)
            let status = try await fixture.call([
                "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
            ])
            let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
            let row = try XCTUnwrap(applied["items"]?.arrayValue?.single?.objectValue)
            let expected: Value = .string(hasLink ? "partial" : "not_applied")
            XCTAssertEqual(status["confirmation_state"], .string("consumed"))
            XCTAssertEqual(status["result"], expected)
            XCTAssertEqual(applied["result"], expected)
            XCTAssertEqual(applied["changed_count"], .int(0))
            XCTAssertEqual(applied["committed_changes"] == .bool(true), hasLink)
            XCTAssertEqual(row["status"], .string("failed"))
            XCTAssertEqual(row["reason"], .string("archive_rejected"))
            XCTAssertEqual(row["archived"], .bool(false))
            XCTAssertEqual(row["archive_changed"], .bool(false))
            XCTAssertEqual(row["archive_result"], .string("rejected"))
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 1)
            XCTAssertEqual(fixture.links.stoppedLinkIDs.count, hasLink ? 1 : 0)

            // Removing the failure does not make the consumed card grant a second attempt.
            fixture.organizer.rejectedArchiveSessionIDs = []
            let replay = try await fixture.call(args)
            await fixture.approveAndApply(cardID)
            XCTAssertEqual(replay["confirmation_id"], .string(cardID.uuidString))
            XCTAssertEqual(replay["result"], expected)
            XCTAssertEqual(replay["applied_result"], status["applied_result"])
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 1)
            XCTAssertEqual(fixture.links.stoppedLinkIDs.count, hasLink ? 1 : 0)

            // A new request still requires a new approval before finishing the archive.
            var freshArgs = args
            freshArgs["idempotency_key"] = .string("retire-archive-failure-new-attempt")
            let fresh = try await fixture.call(freshArgs)
            let freshCardID = try XCTUnwrap(fresh["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            XCTAssertNotEqual(freshCardID, cardID)
            XCTAssertEqual(fresh["result"], .string("pending_confirmation"))
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
            await fixture.approveAndApply(freshCardID)
            let finished = try await fixture.call([
                "op": .string("confirmation_status"), "confirmation_id": .string(freshCardID.uuidString)
            ])
            XCTAssertEqual(finished["confirmation_state"], .string("consumed"))
            XCTAssertEqual(finished["result"], .string("applied"))
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, true)
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 2)
        }
    }

    func testRetireKeepsInitiatedStopReceiptWhenCompletionWinsAndArchiveFails() async throws {
        let fixture = Fixture()
        do {
            let lane = fixture.member("Running lane", run: .running)
            fixture.organizer.stopOutcomeOverride = AgentSessionRunStopOutcome(initiatedCancellation: true, stopped: false)
            fixture.organizer.rejectedArchiveSessionIDs = [lane]
            try fixture.grant([.observe, .organize, .restructure, .control])
            let args: [String: Value] = [
                "op": .string("retire"), "session_id": .string(lane.uuidString),
                "idempotency_key": .string("retire-admitted-stop-archive-failure")
            ]
            let pending = try await fixture.call(args)
            let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            await fixture.approveAndApply(cardID)
            let status = try await fixture.call([
                "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
            ])
            let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
            let row = try XCTUnwrap(applied["items"]?.arrayValue?.single?.objectValue)
            XCTAssertEqual(status["confirmation_state"], .string("consumed"))
            XCTAssertEqual(status["result"], .string("partial"))
            XCTAssertEqual(applied["result"], .string("partial"))
            XCTAssertEqual(applied["committed_changes"], .bool(true))
            XCTAssertEqual(applied["changed_count"], .int(0))
            XCTAssertEqual(row["stop_requested"], .bool(true))
            XCTAssertEqual(row["stopped"], .bool(false), "cancellation admission must not claim the terminal Stop won")
            XCTAssertEqual(row["status"], .string("failed"))
            XCTAssertEqual(row["reason"], .string("archive_rejected"))
            XCTAssertEqual(row["archive_changed"], .bool(false))
            XCTAssertEqual(row["archive_result"], .string("rejected"))
            XCTAssertEqual(row["archived"], .bool(false))
            XCTAssertEqual(fixture.organizer.stopped, [lane])
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 1)

            fixture.organizer.stopOutcomeOverride = nil
            fixture.organizer.rejectedArchiveSessionIDs = []
            let replay = try await fixture.call(args)
            await fixture.approveAndApply(cardID)
            XCTAssertEqual(replay["confirmation_id"], .string(cardID.uuidString))
            XCTAssertEqual(replay["result"], .string("partial"))
            XCTAssertEqual(replay["applied_result"], status["applied_result"])
            XCTAssertEqual(fixture.organizer.stopped, [lane], "replay must not issue a second Stop")
            XCTAssertEqual(fixture.organizer.archiveAuthorizationChecks, 1)
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
            await fixture.window.tearDown()
        } catch {
            await fixture.window.tearDown()
            throw error
        }
    }

    func testRetireUnlinkFailurePreservesArchiveOutcome() async throws {
        for alreadyArchived in [false, true] {
            let fixture = Fixture()
            let lane = fixture.member("Lane", archived: alreadyArchived)
            fixture.links.link(fixture.member("Peer"), lane)
            let failingLink = try XCTUnwrap(fixture.links.live.single?.linkID)
            fixture.links.failingLinkIDs = [failingLink]
            try fixture.grant([.observe, .organize, .restructure])
            let args: [String: Value] = [
                "op": .string("retire"), "session_id": .string(lane.uuidString),
                "idempotency_key": .string("retire-unlink-failure")
            ]
            let pending = try await fixture.call(args)
            let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            await fixture.approveAndApply(cardID)
            let status = try await fixture.call([
                "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
            ])
            let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
            let row = try XCTUnwrap(applied["items"]?.arrayValue?.single?.objectValue)
            let expected: Value = .string(alreadyArchived ? "not_applied" : "partial")
            XCTAssertEqual(status["confirmation_state"], .string("consumed"))
            XCTAssertEqual(status["result"], expected)
            XCTAssertEqual(applied["result"], expected)
            XCTAssertEqual(applied["changed_count"], .int(0))
            XCTAssertEqual(applied["committed_changes"] == .bool(true), !alreadyArchived)
            XCTAssertEqual(row["status"], .string("failed"))
            XCTAssertEqual(row["reason"], .string("unlink_failed"))
            XCTAssertEqual(row["archived"], .bool(true))
            XCTAssertEqual(row["archive_changed"], .bool(!alreadyArchived))
            XCTAssertEqual(row["archive_result"], .string(alreadyArchived ? "already_archived" : "changed"))
            XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, true)
            XCTAssertEqual(fixture.links.live.map(\.linkID), [failingLink])
            XCTAssertTrue(fixture.links.stoppedLinkIDs.isEmpty)

            fixture.links.failingLinkIDs = []
            let replay = try await fixture.call(args)
            XCTAssertEqual(replay["applied_result"], status["applied_result"])
            XCTAssertEqual(fixture.links.live.map(\.linkID), [failingLink], "a consumed card does not retry its failed link")
        }
    }

    func testReleaseInterruptedTraversalRetainsReceiptButCompletedTraversalRemainsApplied() async throws {
        for hasRemainingLink in [true, false] {
            let fixture = Fixture()
            addTeardownBlock { @MainActor in
                fixture.links.afterStop = nil
                await fixture.window.tearDown()
            }
            let completedFirst = fixture.member("No links")
            let lane = fixture.member("Lane")
            let first = fixture.member("First")
            let second = fixture.member("Second")
            fixture.links.link(first, lane)
            let firstLink = try XCTUnwrap(fixture.links.live.single?.linkID)
            if hasRemainingLink { fixture.links.link(second, lane) }
            let remainingLink = hasRemainingLink ? fixture.links.live.last?.linkID : nil
            try fixture.grant([.observe, .organize, .restructure], threshold: 1)
            let args: [String: Value] = [
                "op": .string("release"), "targets": ids([completedFirst, lane]),
                "idempotency_key": .string("release-interrupted")
            ]
            let pending = try await fixture.call(args)
            let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            // Both the target and the remaining counterpart leave the tree after the first commit.
            // Checking the counterpart first would hide the interruption as an outside-scope link.
            fixture.links.afterStop = { _ in
                fixture.provenance.add(lane, parent: UUID(), workspace: fixture.workspace)
                fixture.provenance.add(second, parent: UUID(), workspace: fixture.workspace)
            }
            await fixture.approveAndApply(cardID)
            let statusArgs: [String: Value] = [
                "op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)
            ]
            let status = try await fixture.call(statusArgs)
            let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
            let row = try XCTUnwrap(
                applied["items"]?.arrayValue?.compactMap(\.objectValue)
                    .first { $0["session_id"] == .string(lane.uuidString) }
            )
            let expected: Value = .string(hasRemainingLink ? "partial" : "applied")
            XCTAssertEqual(status["confirmation_state"], .string("consumed"))
            XCTAssertEqual(status["result"], expected)
            XCTAssertEqual(applied["result"], expected)
            XCTAssertEqual(applied["committed_changes"], .bool(true))
            XCTAssertEqual(applied["changed_count"], .int(hasRemainingLink ? 0 : 1))
            XCTAssertEqual(applied["unlinked_total"], .int(1))
            XCTAssertEqual(items(applied)[completedFirst.uuidString], "unchanged")
            XCTAssertEqual(row["status"], .string(hasRemainingLink ? "failed" : "changed"))
            XCTAssertEqual(row["reason"]?.stringValue, hasRemainingLink ? "scope_no_longer_current" : nil)
            XCTAssertEqual(row["unlinked"], .int(1))
            XCTAssertNil(row["links_outside_scope"], "authority loss is not an ordinary outsider filter")
            XCTAssertEqual(fixture.links.stoppedLinkIDs, [firstLink])
            XCTAssertEqual(fixture.links.live.map(\.linkID), remainingLink.map { [$0] } ?? [])

            // Restoring membership does not let the consumed approval retry the unfinished link.
            fixture.provenance.add(lane, parent: fixture.overseer, workspace: fixture.workspace)
            fixture.provenance.add(second, parent: fixture.overseer, workspace: fixture.workspace)
            fixture.links.afterStop = nil
            let replay = try await fixture.call(args)
            await fixture.approveAndApply(cardID)
            let repeatedStatus = try await fixture.call(statusArgs)
            XCTAssertEqual(replay["confirmation_id"], .string(cardID.uuidString))
            XCTAssertEqual(replay["confirmation_state"], .string("consumed"))
            XCTAssertEqual(replay["result"], expected)
            XCTAssertEqual(replay["applied_result"], status["applied_result"])
            XCTAssertEqual(repeatedStatus["applied_result"], status["applied_result"])
            XCTAssertEqual(fixture.links.stoppedLinkIDs, [firstLink])
            XCTAssertEqual(fixture.links.live.map(\.linkID), remainingLink.map { [$0] } ?? [])
        }
    }

    func testPartiallyCommittedReleaseIsRecordedAndReplayedUnderItsKey() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let b = fixture.member("B")
        let c = fixture.member("C")
        fixture.links.link(a, b)
        fixture.links.link(a, c)
        let failing = try XCTUnwrap(fixture.links.live.last?.linkID)
        fixture.links.failingLinkIDs = [failing]
        try fixture.grant([.observe, .organize, .restructure])
        let args: [String: Value] = [
            "op": .string("release"), "session_id": .string(a.uuidString), "idempotency_key": .string("release-partial")
        ]

        let first = try await fixture.call(args)
        XCTAssertEqual(items(first)[a.uuidString], "failed", "a later unlink failed")
        XCTAssertEqual(first["changed_count"], .int(0))
        XCTAssertEqual(first["result"], .string("partial"))
        XCTAssertEqual(first["committed_changes"], .bool(true), "the first unlink still took effect")
        XCTAssertEqual(fixture.links.stoppedLinkIDs.count, 1)

        // The same key replays the partial receipt; it never re-runs the release.
        fixture.links.failingLinkIDs = []
        let retry = try await fixture.call(args)
        XCTAssertEqual(retry["idempotent_replay"], .bool(true))
        XCTAssertEqual(retry["result"], .string("partial"))
        XCTAssertEqual(fixture.links.stoppedLinkIDs.count, 1, "a replay unlinks nothing further")
        XCTAssertEqual(fixture.links.live.map(\.linkID), [failing])

        // A new key is a new release and finishes the remaining link.
        var fresh = args
        fresh["idempotency_key"] = .string("release-partial-2")
        let finished = try await fixture.call(fresh)
        XCTAssertEqual(items(finished)[a.uuidString], "changed")
        XCTAssertTrue(fixture.links.live.isEmpty)
    }

    func testReleaseUnlinksOnlyAmongMembersAndRetireReportsRunningWithoutControl() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let b = fixture.member("B")
        let running = fixture.member("Running", run: .running)
        let outsider = fixture.outsider("X")
        fixture.links.link(a, b)
        fixture.links.link(outsider, a)
        try fixture.grant([.observe, .organize, .restructure])

        let released = try await fixture.call(["op": .string("release"), "session_id": .string(a.uuidString)])
        XCTAssertEqual(items(released)[a.uuidString], "changed")
        XCTAssertEqual(fixture.links.stoppedLinkIDs.count, 1, "the outsider's link is outside the scope")
        XCTAssertEqual(fixture.links.live.map(\.observerSessionID), [outsider])

        let retire = try await fixture.call([
            "op": .string("retire"), "targets": ids([b, running]), "idempotency_key": .string("retire-1")
        ])
        XCTAssertEqual(retire["result"], .string("pending_confirmation"), "retire is always carded")
        XCTAssertEqual(retire["requires_control"], ids([running]))
        let cardID = try XCTUnwrap(retire["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        await fixture.approveAndApply(cardID)
        XCTAssertEqual(fixture.organizer.states[b]?.isArchived, true)
        XCTAssertEqual(fixture.organizer.states[running]?.isArchived, false, "a running member needs control")
        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state,
            .consumed,
            "an always-carded op is claimed by the core and ends applied"
        )
        XCTAssertTrue(fixture.organizer.stopped.isEmpty)
    }

    // MARK: - Review fixes

    func testApprovedRetireWhoseTargetsAllStartedRunningSettlesAndReportsRequiresControl() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        try fixture.grant([.observe, .organize, .restructure])
        let retire = try await fixture.call([
            "op": .string("retire"), "session_id": .string(lane.uuidString), "idempotency_key": .string("retire-raced")
        ])
        let cardID = try XCTUnwrap(retire["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))

        // The only approved item starts running before the approval is applied; there is no `control`.
        fixture.provenance.add(lane, parent: fixture.overseer, workspace: fixture.workspace, state: .running)
        fixture.organizer.states[lane]?.runState = .running
        await fixture.approveAndApply(cardID)

        XCTAssertEqual(
            fixture.runtime.confirmations.confirmation(id: cardID, granteeSessionID: fixture.overseer)?.state,
            .consumed,
            "the card is settled rather than stranded as approved"
        )
        XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
        let status = try await fixture.call(["op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)])
        let applied = try XCTUnwrap(status["applied_result"]?.objectValue)
        XCTAssertEqual(status["confirmation_state"], .string("consumed"))
        XCTAssertEqual(status["result"], .string("not_applied"))
        XCTAssertEqual(applied["result"], .string("not_applied"))
        XCTAssertEqual(applied["requires_control"], ids([lane]), "reported as requires_control, not confirmation_mismatch")
    }

    /// M1: archive stashes the tab (cancelling a run), so a non-idle target needs `control`, both as
    /// authorized and as re-read by the handler; undo of unarchive follows the same rule.
    func testArchiveRequiresControlForNonIdleTargetsIncludingFreshStateAndUndo() async throws {
        let fixture = Fixture()
        let running = fixture.member("Running", run: .running)
        let turnedRunning = fixture.member("Turned running")
        let idle = fixture.member("Idle")
        try fixture.grant([.observe, .organize, .restructure])
        // Authorized as idle (projector) but running when the handler re-reads it.
        fixture.organizer.states[turnedRunning]?.runState = .running

        let reply = try await fixture.call(["op": .string("archive"), "targets": ids([running, turnedRunning, idle])])
        XCTAssertEqual(reply["result"], .string("partial"))
        XCTAssertEqual(reply["requires_control"], ids([running]))
        XCTAssertEqual(items(reply)[turnedRunning.uuidString], "skipped")
        XCTAssertEqual(items(reply)[idle.uuidString], "changed")
        XCTAssertEqual(fixture.organizer.states[running]?.isArchived, false)
        XCTAssertEqual(fixture.organizer.states[turnedRunning]?.isArchived, false)
        XCTAssertEqual(fixture.organizer.states[idle]?.isArchived, true)

        // Undo of unarchive is an archive: re-authorized and re-checked the same way.
        let unarchived = try await fixture.call(["op": .string("unarchive"), "session_id": .string(idle.uuidString)])
        let token = try XCTUnwrap(unarchived["undo_token"]?.stringValue)
        fixture.provenance.add(idle, parent: fixture.overseer, workspace: fixture.workspace, state: .running)
        fixture.organizer.states[idle]?.runState = .running
        let undone = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(undone["result"], .string("not_undone"))
        XCTAssertEqual(undone["requires_control"], ids([idle]))
        XCTAssertNil(items(undone)[idle.uuidString], "reported once, under requires_control")
        XCTAssertEqual(fixture.organizer.states[idle]?.isArchived, false, "a running session is not stashed without control")

        // With control, a running member is archived.
        let full = Fixture()
        let busy = full.member("Busy", run: .running)
        try full.grant()
        _ = try await full.call(["op": .string("archive"), "session_id": .string(busy.uuidString)])
        XCTAssertEqual(full.organizer.states[busy]?.isArchived, true)
    }

    /// M2: a retire target that started running after authorization is neither stopped, unlinked,
    /// nor archived without `control`.
    func testRetireReverifiesControlForATargetThatStartedRunning() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        let peer = fixture.member("Peer")
        fixture.links.link(peer, lane)
        try fixture.grant([.observe, .organize, .restructure])
        let pending = try await fixture.call([
            "op": .string("retire"), "session_id": .string(lane.uuidString), "idempotency_key": .string("retire-m2")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        // Starts running after the card; the projector still reports idle, the handler re-reads it.
        fixture.organizer.states[lane]?.runState = .running
        await fixture.approveAndApply(cardID)
        let result = try XCTUnwrap(fixture.frontDoor.appliedResult(forConfirmation: cardID)?.objectValue)
        let item = try XCTUnwrap(result["items"]?.arrayValue?.single?.objectValue)
        XCTAssertEqual(item["reason"], .string("requires_control"))
        XCTAssertTrue(fixture.organizer.stopped.isEmpty)
        XCTAssertEqual(fixture.organizer.states[lane]?.isArchived, false)
        XCTAssertTrue(fixture.links.stoppedLinkIDs.isEmpty, "nothing is done to the target")
    }

    /// M4: no output names, counts, or reflects a session outside the scope.
    func testInventoryOutputsNeverRevealOutOfScopeSessions() async throws {
        let fixture = Fixture()
        let secretName = "SECRET-OUTSIDER"
        let outsider = fixture.outsider(secretName)
        let lane = fixture.member("Lane")
        let spawned = fixture.member("Spawned")
        fixture.inventory.creators[spawned] = outsider
        fixture.links.link(outsider, lane)
        fixture.links.link(lane, outsider)
        let ghost = UUID()
        fixture.links.persisted.append(AgentSessionOversightIntent(observerSessionID: ghost, targetSessionID: lane))
        try fixture.grant()

        var outputs: [[String: Value]] = []
        try await outputs.append(fixture.call(["op": .string("inventory")]))
        try await outputs.append(fixture.call(["op": .string("inventory"), "filter": .object(["has_links": .bool(true)])]))
        try await outputs.append(fixture.call(["op": .string("get"), "session_id": .string(lane.uuidString)]))
        try await outputs.append(fixture.call(["op": .string("get"), "session_id": .string(spawned.uuidString)]))
        try await outputs.append(fixture.call(["op": .string("tree")]))
        try await outputs.append(fixture.call(["op": .string("links")]))
        try await outputs.append(fixture.call(["op": .string("links"), "session_id": .string(lane.uuidString)]))
        for output in outputs {
            let text = String(describing: output)
            XCTAssertFalse(text.contains(outsider.uuidString), text)
            XCTAssertFalse(text.contains(secretName), text)
            XCTAssertFalse(text.contains(ghost.uuidString), "deleted sessions are reported as missing, without IDs")
        }
        let laneRow = try XCTUnwrap(outputs[2]["session"]?.objectValue)
        XCTAssertEqual(laneRow["link_count"], .int(1), "only the deleted-observer intent counts")
        XCTAssertEqual(
            laneRow["orphan_reasons"],
            .array([.string("link_intent_missing_session"), .string("observer_archived_or_deleted")])
        )
        let spawnedRow = try XCTUnwrap(outputs[3]["session"]?.objectValue)
        XCTAssertNil(spawnedRow["created_by_overseer_session_id"])
        XCTAssertEqual(spawnedRow["orphaned"], .bool(false), "an out-of-scope creator is hidden, not missing")
        do {
            _ = try await fixture.call(["op": .string("links"), "session_id": .string(outsider.uuidString)])
            XCTFail("focusing an outside session is refused uniformly")
        } catch {}
    }

    /// S2: explicit targets in an unloaded workspace get a per-item result; unknown ones stay uniform.
    func testExplicitUnloadedTargetsReportWorkspaceNotLoadedWithAProductionShapedProjector() async throws {
        let fixture = Fixture()
        let loaded = fixture.member("Loaded")
        let unloaded = UUID()
        // Production projectors only see loaded workspaces: the unloaded member is in history only.
        fixture.inventory.historyOnly = [DomainAgentSessionInventoryRecord(
            sessionID: unloaded, name: "Unloaded", workspaceID: UUID(), isLoaded: false,
            parentSessionID: fixture.overseer, lastActivityAt: fixture.now
        )]
        try fixture.grant()
        let reply = try await fixture.call(["op": .string("set_pin"), "targets": ids([loaded, unloaded]), "pinned": .bool(true)])
        XCTAssertEqual(reply["result"], .string("partial"))
        XCTAssertEqual(reply["changed_count"], .int(1))
        XCTAssertEqual(items(reply)[loaded.uuidString], "changed")
        XCTAssertEqual(items(reply)[unloaded.uuidString], "skipped")
        let only = try await fixture.call(["op": .string("set_pin"), "session_id": .string(unloaded.uuidString), "pinned": .bool(true)])
        XCTAssertEqual(only["result"], .string("not_applied"))
        XCTAssertEqual(items(only)[unloaded.uuidString], "skipped")
        do {
            _ = try await fixture.call(["op": .string("set_pin"), "session_id": .string(UUID().uuidString), "pinned": .bool(true)])
            XCTFail("an unknown session keeps the uniform denial")
        } catch {}
    }

    /// S3/S4: joining a group takes the group's own order value; a new group goes after the largest.
    func testSetGroupUsesExistingOrderValuesAndNewGroupsAppend() async throws {
        let fixture = Fixture()
        let a = fixture.member("A")
        let b = fixture.member("B")
        let c = fixture.member("C")
        let x = fixture.outsider("X")
        fixture.organizer.states[x]?.sidebarGroup = "Shared"
        fixture.organizer.states[x]?.sidebarGroupOrder = 7
        try fixture.grant()
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(a.uuidString), "group": .string("Shared")])
        XCTAssertEqual(fixture.organizer.states[a]?.sidebarGroupOrder, 7)
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(b.uuidString), "group": .string("New")])
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 8)
        _ = try await fixture.call(["op": .string("set_group"), "session_id": .string(c.uuidString), "group": .string("Newer")])
        XCTAssertEqual(fixture.organizer.states[c]?.sidebarGroupOrder, 9)
        XCTAssertFalse(fixture.organizer.written.contains(x))

        // Reordering two groups swaps only their values and writes only their carriers.
        _ = try await fixture.call([
            "op": .string("reorder_groups"), "workspace": .string(fixture.workspace.uuidString),
            "order": .array([.string("Newer"), .string("New")]),
            "expected_order": .array([.string("New"), .string("Newer")])
        ])
        XCTAssertEqual(fixture.organizer.states[c]?.sidebarGroupOrder, 8)
        XCTAssertEqual(fixture.organizer.states[b]?.sidebarGroupOrder, 9)
        XCTAssertEqual(fixture.organizer.states[x]?.sidebarGroupOrder, 7)
        XCTAssertFalse(fixture.organizer.written.contains(x))
    }

    /// S8: only calls that changed something are replayed; a no-op is re-evaluated on retry.
    func testIdempotencyLedgerRecordsOnlyChangingResults() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", pinned: true)
        try fixture.grant()
        let args: [String: Value] = [
            "op": .string("set_pin"), "session_id": .string(a.uuidString), "pinned": .bool(true),
            "idempotency_key": .string("pin-noop")
        ]
        let noop = try await fixture.call(args)
        XCTAssertEqual(noop["result"], .string("not_applied"))
        XCTAssertEqual(items(noop)[a.uuidString], "unchanged")
        fixture.organizer.states[a]?.isPinned = false
        let retry = try await fixture.call(args)
        XCTAssertNil(retry["idempotent_replay"])
        XCTAssertEqual(retry["result"], .string("applied"))
        XCTAssertEqual(items(retry)[a.uuidString], "changed")
        XCTAssertEqual(fixture.organizer.states[a]?.isPinned, true)
        let replay = try await fixture.call(args)
        XCTAssertEqual(replay["idempotent_replay"], .bool(true))
    }

    /// Named pins without distinct explicit ranks move to the end of the ranked block; no pin outside
    /// the call is ever written, and undo restores the original sort exactly.
    func testReorderPinsWithUnrankedPinsNeverWritesOtherPinsAndUndoRestoresTheSort() async throws {
        let fixture = Fixture()
        let a = fixture.member("A", pinned: true)
        let b = fixture.member("B", pinned: true, pinnedOrder: 0)
        let x = fixture.outsider("X")
        fixture.organizer.states[x]?.isPinned = true
        try fixture.grant()
        let original = try XCTUnwrap(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace))
        let reply = try await fixture.call([
            "op": .string("reorder_pins"), "order": ids([a, b]), "expected_order": ids([b, a])
        ])
        XCTAssertEqual(reply["moved_to_ordered_block"], .bool(true))
        XCTAssertNil(reply["ranks_materialized"])
        XCTAssertEqual(Array(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace)?.prefix(2) ?? []), [a, b])
        XCTAssertFalse(fixture.organizer.written.contains(x))
        XCTAssertNil(fixture.organizer.states[x]?.pinnedOrder)

        let token = try XCTUnwrap(reply["undo_token"]?.stringValue)
        _ = try await fixture.call(["op": .string("undo"), "undo_token": .string(token)])
        XCTAssertEqual(fixture.organizer.pinnedSessionOrder(workspaceID: fixture.workspace), original)
        XCTAssertNil(fixture.organizer.states[a]?.pinnedOrder)
        XCTAssertFalse(fixture.organizer.written.contains(x))
    }

    // MARK: - Commit-time run-state races

    private func reason(_ reply: [String: Value], _ id: UUID) -> String? {
        (reply["items"]?.arrayValue ?? []).compactMap(\.objectValue)
            .first { $0["session_id"] == .string(id.uuidString) }?["reason"]?.stringValue
    }

    /// A target that starts running while its stash is suspended is refused at commit time, in this
    /// or another window; with `control` the same race archives.
    func testArchiveRechecksMembershipAfterStashPreparation() async throws {
        let fixture = Fixture()
        let target = fixture.member("Moving target")
        try fixture.grant([.observe, .organize])
        fixture.organizer.onStashSuspension = { id in
            fixture.provenance.add(id, parent: UUID(), workspace: fixture.workspace)
        }
        let reply = try await fixture.call(["op": .string("archive"), "session_id": .string(target.uuidString)])
        XCTAssertEqual(reply["changed_count"], .int(0))
        XCTAssertEqual(fixture.organizer.states[target]?.isArchived, false)
    }

    func testArchiveChecksRunStateAtStashCommitTime() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        let other = fixture.member("Other")
        let elsewhere = fixture.member("Elsewhere")
        try fixture.grant([.observe, .organize, .restructure])
        let organizer = fixture.organizer
        organizer.onStashSuspension = { id in
            if id == lane { organizer.states[lane]?.runState = .running }
            if id == elsewhere { organizer.otherWindowRunStates[elsewhere] = .running }
        }
        let reply = try await fixture.call(["op": .string("archive"), "targets": ids([lane, other, elsewhere])])
        XCTAssertEqual(reason(reply, lane), "requires_control")
        XCTAssertEqual(reason(reply, elsewhere), "requires_control", "running in another window counts")
        XCTAssertEqual(items(reply)[other.uuidString], "changed")
        XCTAssertEqual(organizer.states[lane]?.isArchived, false)
        XCTAssertEqual(organizer.states[elsewhere]?.isArchived, false)
        XCTAssertEqual(organizer.states[other]?.isArchived, true)

        let full = Fixture()
        let busy = full.member("Busy")
        try full.grant()
        let fullOrganizer = full.organizer
        fullOrganizer.onStashSuspension = { _ in fullOrganizer.states[busy]?.runState = .running }
        _ = try await full.call(["op": .string("archive"), "session_id": .string(busy.uuidString)])
        XCTAssertEqual(fullOrganizer.states[busy]?.isArchived, true, "control covers a target that started running")
    }

    /// Retire re-checks at stash commit time too.
    func testRetireArchiveChecksRunStateAtStashCommitTime() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        try fixture.grant([.observe, .organize, .restructure])
        let pending = try await fixture.call([
            "op": .string("retire"), "session_id": .string(lane.uuidString), "idempotency_key": .string("retire-race-1")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let organizer = fixture.organizer
        organizer.onStashSuspension = { _ in organizer.states[lane]?.runState = .running }
        await fixture.approveAndApply(cardID)
        let result = try XCTUnwrap(fixture.frontDoor.appliedResult(forConfirmation: cardID)?.objectValue)
        XCTAssertEqual(reason(result, lane), "requires_control")
        XCTAssertEqual(organizer.states[lane]?.isArchived, false)
    }

    /// Retire re-checks run state after each unlink suspension: a target that starts running is
    /// neither unlinked further nor archived.
    func testRetireStopsUnlinkingATargetThatStartsRunning() async throws {
        let fixture = Fixture()
        let lane = fixture.member("Lane")
        let first = fixture.member("First")
        let second = fixture.member("Second")
        fixture.links.link(first, lane)
        fixture.links.link(second, lane)
        try fixture.grant([.observe, .organize, .restructure])
        let pending = try await fixture.call([
            "op": .string("retire"), "session_id": .string(lane.uuidString), "idempotency_key": .string("retire-race-2")
        ])
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let organizer = fixture.organizer
        fixture.links.afterStop = { _ in organizer.states[lane]?.runState = .running }
        await fixture.approveAndApply(cardID)
        let result = try XCTUnwrap(fixture.frontDoor.appliedResult(forConfirmation: cardID)?.objectValue)
        XCTAssertEqual(reason(result, lane), "requires_control")
        XCTAssertEqual(result["result"], .string("partial"))
        XCTAssertEqual(result["committed_changes"], .bool(true))
        XCTAssertEqual(fixture.links.stoppedLinkIDs.count, 1, "no link is stopped after the target started running")
        XCTAssertEqual(fixture.links.live.count, 1)
        XCTAssertEqual(organizer.states[lane]?.isArchived, false)
        XCTAssertTrue(organizer.stopped.isEmpty)
    }

    /// S1: an index written under another schema leaves the scan incomplete (orphan detection off).
    func testSchemaMismatchedHistoryIndexMakesTheScanIncomplete() {
        let directory = URL(fileURLWithPath: "/tmp/history-fixture")
        func scan(schema: Int?, readFailed: Bool = false) -> HistoryInventoryScan {
            HistoryInventoryScan(
                workspaces: [HistoryWorkspaceScanResult(
                    workspaceDir: directory, workspaceName: "W", workspaceID: UUID(), records: [],
                    indexReadFailed: readFailed, indexSchemaVersion: schema
                )],
                diagnostics: []
            )
        }
        XCTAssertTrue(LiveAgentSessionInventorySource.isComplete(scan(schema: nil)))
        XCTAssertFalse(LiveAgentSessionInventorySource.isComplete(scan(schema: 7)))
        XCTAssertFalse(LiveAgentSessionInventorySource.isComplete(scan(schema: nil, readFailed: true)))
    }
}
