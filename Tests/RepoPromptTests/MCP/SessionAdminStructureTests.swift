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
final class SessionAdminStructureTests: XCTestCase {
    struct Pair: Hashable {
        let observer: UUID
        let target: UUID
    }

    @MainActor
    final class Provenance: DelegationProvenanceSource {
        var sessions: [UUID: DelegationSessionProvenance] = [:]
        var censusConflicts: [UUID: Set<UUID>] = [:]
        /// Identity resolution overrides (for example `.replicated` agreeing carriers); every read path
        /// (point state, point snapshot, census) reports the same state.
        var resolutionStates: [UUID: DelegationSessionResolutionState] = [:]

        func resolutionState(for sessionID: UUID) -> DelegationSessionResolutionState {
            resolutionStates[sessionID] ?? (sessions[sessionID] == nil ? .absent : .indexOnly)
        }

        func pointSnapshot(for sessionIDs: Set<UUID>) -> DelegationProvenanceSnapshot {
            .init(
                records: sessions.filter { sessionIDs.contains($0.key) },
                states: Dictionary(uniqueKeysWithValues: sessionIDs.map { ($0, resolutionState(for: $0)) })
            )
        }

        func censusSnapshot() -> DelegationProvenanceSnapshot {
            .init(
                records: sessions,
                states: Dictionary(uniqueKeysWithValues: sessions.keys.map { ($0, resolutionState(for: $0)) }),
                placementConflicts: censusConflicts
            )
        }

        func add(
            _ id: UUID,
            parent: UUID?,
            org: UUID? = nil,
            workspace: UUID? = nil,
            scope: UUID? = nil,
            laneCreator: UUID? = nil,
            live: Bool = true,
            state: DomainDelegationScopeTargetState = .idle,
            worktrees: Set<String> = []
        ) {
            sessions[id] = DelegationSessionProvenance(
                sessionID: id, workspaceID: workspace, parentSessionID: parent, createdByOverseerSessionID: laneCreator,
                organizationalParentID: org, delegationScopeID: scope, isLive: live, worktreeCount: worktrees.count,
                boundWorktreeIDs: worktrees, runState: state
            )
        }

        func provenance(for sessionID: UUID) -> DelegationSessionProvenance? {
            sessions[sessionID]
        }

        func allKnownSessions() -> [DelegationSessionProvenance] {
            Array(sessions.values)
        }
    }

    @MainActor
    final class StructureHost: SessionAdminStructureHost {
        let provenance: Provenance
        var placements: [(session: UUID, parent: UUID, scope: UUID?)] = []
        var placementAttempts: [UUID] = []
        var placementFailures: Set<UUID> = []
        var placementPersistenceFailures: Set<UUID> = []
        var onPlacementAttempt: (@MainActor () -> Void)?
        var links: [Pair: Set<DomainAgentSessionLinkCapability>] = [:]
        var added: [Pair] = []
        var stopped: [Pair] = []
        var onActiveLink: (@MainActor () -> Void)?
        /// Runs where the shared Add suspends (insert, reservation, activation), before its commit fence.
        var onAddLink: (@MainActor () -> Void)?
        var modelCalls: [(UUID, String)] = []
        var effortCalls: [(UUID, String)] = []
        var lastAuthorization: (@MainActor () -> Bool)?
        var forkCalls: [UUID] = []
        var onForkPreparation: (@MainActor () -> Void)?
        var forkPersistenceFails = false
        var nextFork = UUID()
        /// Runs inside each placement's durable write, after the in-memory write (a slow disk rewrite).
        var onPersist: (@MainActor () async -> Void)?

        init(provenance: Provenance) {
            self.provenance = provenance
        }

        func commitOrganizationalPlacement(
            sessionID: UUID,
            parentID: UUID,
            delegationScopeID: UUID?
        ) throws -> DelegationPlacementCommit? {
            placementAttempts.append(sessionID)
            onPlacementAttempt?()
            if placementFailures.contains(sessionID) {
                throw NSError(domain: "PlacementFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Placement rejected before commit"])
            }
            placements.append((sessionID, parentID, delegationScopeID))
            let old = provenance.sessions[sessionID]
            provenance.sessions[sessionID] = DelegationSessionProvenance(
                sessionID: sessionID, workspaceID: old?.workspaceID, parentSessionID: old?.parentSessionID,
                createdByOverseerSessionID: nil, organizationalParentID: parentID,
                delegationScopeID: delegationScopeID ?? old?.delegationScopeID, isLive: old?.isLive ?? true,
                boundWorktreeIDs: old?.boundWorktreeIDs ?? [], runState: old?.runState ?? .idle
            )
            let onPersist = onPersist
            let persistenceFails = placementPersistenceFailures.contains(sessionID)
            return DelegationPlacementCommit(pendingWrite: Task { @MainActor in
                await onPersist?()
                if persistenceFails {
                    throw NSError(domain: "PlacementFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "Placement persistence failed"])
                }
            })
        }

        func activeLinkCapabilities(observer: UUID, target: UUID) async -> Set<DomainAgentSessionLinkCapability>? {
            onActiveLink?()
            return links[Pair(observer: observer, target: target)]
        }

        var mintedLinkCapabilities: Set<DomainAgentSessionLinkCapability> {
            DomainAgentSessionLinkCapability.managed
        }

        func addLink(
            observer: UUID,
            target: UUID,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async -> SessionAdminLinkOutcome {
            onAddLink?()
            // The bridge re-proves the carried authority at its commit points and fails closed.
            guard isStillAuthorized() else { return .revoked }
            added.append(Pair(observer: observer, target: target))
            links[Pair(observer: observer, target: target)] = DomainAgentSessionLinkCapability.managed
            return .linked
        }

        func stopLink(
            observer: UUID,
            target: UUID,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async -> SessionAdminLinkOutcome {
            let pair = Pair(observer: observer, target: target)
            guard links[pair] != nil else { return .notLinked }
            onActiveLink?()
            guard isStillAuthorized() else { return .failed("authority ended") }
            links.removeValue(forKey: pair)
            stopped.append(pair)
            return .stopped
        }

        func setModel(
            sessionID: UUID,
            modelID: String,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async -> SessionAdminLifecycleOutcome {
            modelCalls.append((sessionID, modelID))
            lastAuthorization = isStillAuthorized
            return isStillAuthorized() ? .applied(changed: true, fields: ["model_id": modelID]) : .blocked("revoked")
        }

        func setEffort(
            sessionID: UUID,
            effort: String,
            isStillAuthorized _: @escaping @MainActor () -> Bool
        ) async -> SessionAdminLifecycleOutcome {
            effortCalls.append((sessionID, effort))
            return effort == "bogus" ? .invalid("unsupported") : .applied(changed: true, fields: ["effort": effort])
        }

        func fork(
            sessionID: UUID,
            upToItemID _: UUID?,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async throws -> UUID {
            onForkPreparation?()
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            forkCalls.append(sessionID)
            provenance.add(nextFork, parent: nil)
            if forkPersistenceFails {
                throw SessionAdminPartialForkError(sessionID: nextFork, code: "persist_failed", detail: "Injected first-save failure")
            }
            return nextFork
        }
    }

    @MainActor
    final class Names {
        var map: [UUID: String] = [:]
    }

    @MainActor
    final class WorktreeHost: SessionAdminWorktreeHost {
        var idle: [UUID: Bool] = [:]
        var bound: [UUID: [AgentSessionWorktreeBindingSummary]] = [:]
        var created: [UUID] = []
        var bindCalls: [(UUID, String)] = []
        var unbindCalls: [UUID] = []
        /// Runs inside a bind/unbind just before the write-time authority check (a revocation or a
        /// membership change landing mid-transition).
        var beforeWrite: (@MainActor () -> Void)?
        var beforePreviewReturn: (@MainActor () async -> Void)?
        var beforeCreateCommit: (@MainActor () async -> Void)?
        var afterBindAdmission: (@MainActor (UUID, String) async throws -> Void)?
        var failPersistenceAfterBind = false
        /// Thrown after a bind is published (and its commit callback ran), like a failed required save.
        var bindErrorAfterCommit: (any Error)?
        /// Models the production transition: the unbind is published (and its callback runs), then
        /// this hook runs during the required save and the error, if any, is thrown.
        var afterUnbindPublication: (@MainActor () async -> Void)?
        var unbindErrorAfterPublication: (any Error)?
        var provenance: Provenance?
        var boundElsewhere: [String: Set<UUID>] = [:]
        var retainedBindingsBySession: [UUID: Set<String>] = [:]
        private var waiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

        func becomeIdle(_ sessionID: UUID) {
            idle[sessionID] = true
            for waiter in waiters.removeValue(forKey: sessionID) ?? [] {
                waiter.resume()
            }
        }

        func createWorktree(
            forSession sessionID: UUID,
            repoRoot _: String?,
            branch: String?,
            baseRef _: String?,
            isStillAuthorized: @escaping @MainActor () -> Bool
        ) async throws -> SessionAdminWorktreeInfo {
            await beforeCreateCommit?()
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            created.append(sessionID)
            return SessionAdminWorktreeInfo(
                worktreeID: "wt-\(created.count)", repositoryID: "repo", repoRootPath: "/repo",
                path: "/managed/wt-\(created.count)", branch: branch, isPrunable: false
            )
        }

        func bindWorktree(
            sessionID: UUID,
            worktree: String,
            repoRoot _: String?,
            isStillAuthorized: @escaping @MainActor () -> Bool,
            admitBindings: @escaping @MainActor (Set<String>) throws -> Void,
            bindingsCommitted: @escaping @MainActor (Set<String>) -> Void
        ) async throws -> SessionAdminWorktreeInfo {
            guard idle[sessionID] ?? true else { throw SessionAdminHostError.notIdle }
            beforeWrite?()
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            let worktreeID = worktree.hasPrefix("@id:") ? String(worktree.dropFirst(4)) : worktree
            try admitBindings([worktreeID])
            try await afterBindAdmission?(sessionID, worktreeID)
            bindCalls.append((sessionID, worktree))
            bound[sessionID] = [Self.summary(worktreeID)]
            updateProvenance(sessionID, worktrees: [worktreeID])
            bindingsCommitted([worktreeID])
            if failPersistenceAfterBind { throw SessionAdminHostError.invalid("test_persistence_failure") }
            if let bindErrorAfterCommit { throw bindErrorAfterCommit }
            return SessionAdminWorktreeInfo(
                worktreeID: worktreeID, repositoryID: "repo", repoRootPath: "/repo", path: "/managed/\(worktreeID)",
                branch: nil, isPrunable: false
            )
        }

        func unbindWorktrees(
            sessionID: UUID,
            worktreeID: String?,
            isStillAuthorized: @escaping @MainActor () -> Bool,
            bindingsRemoved: @escaping @MainActor (Set<String>) -> Void
        ) async throws -> [String] {
            guard idle[sessionID] ?? true else { throw SessionAdminHostError.notIdle }
            beforeWrite?()
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            let removed = (bound[sessionID] ?? []).filter { worktreeID == nil || $0.worktreeID == worktreeID }
            guard !removed.isEmpty else { return [] }
            unbindCalls.append(sessionID)
            bound[sessionID] = (bound[sessionID] ?? []).filter { !removed.contains($0) }
            updateProvenance(sessionID, worktrees: Set((bound[sessionID] ?? []).map(\.worktreeID)))
            bindingsRemoved(Set(removed.map(\.worktreeID)))
            await afterUnbindPublication?()
            if let unbindErrorAfterPublication { throw unbindErrorAfterPublication }
            return removed.map(\.worktreeID)
        }

        private func updateProvenance(_ sessionID: UUID, worktrees: Set<String>) {
            guard let old = provenance?.sessions[sessionID] else { return }
            provenance?.add(
                sessionID, parent: old.parentSessionID, org: old.organizationalParentID,
                workspace: old.workspaceID, scope: old.delegationScopeID,
                laneCreator: old.createdByOverseerSessionID, live: old.isLive, state: old.runState, worktrees: worktrees
            )
        }

        func boundWorktrees(sessionID: UUID) -> [AgentSessionWorktreeBindingSummary] {
            bound[sessionID] ?? []
        }

        func isIdleForWorktreeTransition(sessionID: UUID) -> Bool {
            idle[sessionID] ?? true
        }

        func waitForIdleBoundary(sessionID: UUID) async {
            guard !(idle[sessionID] ?? true) else { return }
            await withCheckedContinuation { waiters[sessionID, default: []].append($0) }
        }

        func allBoundWorktrees() -> [String: Set<UUID>] {
            var result = boundElsewhere
            for (sessionID, ids) in retainedBindingsBySession {
                for id in ids {
                    result[id, default: []].insert(sessionID)
                }
            }
            for (sessionID, summaries) in bound {
                for summary in summaries {
                    result[summary.worktreeID, default: []].insert(sessionID)
                }
            }
            return result
        }

        func retainedWorktreeIDsAfterReplacingBinding(sessionID: UUID) -> Set<String> {
            retainedBindingsBySession[sessionID] ?? []
        }

        func isWorktreePrunable(path _: String, repoRoot _: String?) async -> Bool {
            false
        }

        func previewMerge(sessionID _: UUID, repoRoot _: String?, mergeTarget _: String?, isStillAuthorized: @escaping @MainActor () -> Bool) async throws -> Value {
            await beforePreviewReturn?()
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            return .object(["operation_id": .string("op-1")])
        }

        func applyMerge(sessionID _: UUID, operationID: String, isStillAuthorized: @escaping @MainActor () -> Bool) async throws -> Value {
            guard isStillAuthorized() else { throw SessionAdminHostError.authorityEnded }
            return .object(["status": .string("completed"), "operation_id": .string(operationID)])
        }

        static func summary(_ worktreeID: String) -> AgentSessionWorktreeBindingSummary {
            AgentSessionWorktreeBindingSummary(
                id: UUID().uuidString, repositoryID: "repo", repoKey: "repo", logicalRootPath: "/repo",
                worktreeID: worktreeID, worktreeRootPath: "/managed/\(worktreeID)", boundAt: Date()
            )
        }
    }

    @MainActor
    final class Fixture {
        let provenance = Provenance()
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let structure: StructureHost
        let worktrees = WorktreeHost()
        let ownership = WorktreeOwnershipStore()
        let core: AgentSessionAdministrationCore
        let worktreeHandler: SessionAdminWorktreeHandler
        let projector: SpawnProvenanceDelegationMembershipProjector
        let names = Names()

        init(useProductionProjector: Bool = false) {
            structure = StructureHost(provenance: provenance)
            worktrees.provenance = provenance
            var projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
            let ownership = ownership
            if useProductionProjector {
                projector = .production(worktreeOwnership: ownership, source: provenance)
            } else {
                projector.ownedUnreleasedWorktreeIDs = { ownership.ownedUnreleasedWorktreeIDs(createdBy: $0) }
            }
            self.projector = projector
            core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
            var context = SessionAdminHandlerContext(scopes: runtime, projector: projector)
            let names = names
            context.displayName = { names.map[$0] }
            worktreeHandler = SessionAdminWorktreeHandler(context: context, host: worktrees, ownership: ownership)
            core.register(SessionAdminRestructureHandler(context: context, host: structure))
            core.register(SessionAdminLifecycleHandler(context: context, host: structure))
            core.register(worktreeHandler)
        }

        @discardableResult
        func grant(
            _ grantee: UUID,
            _ capabilities: Set<DomainDelegationScopeCapability> = DomainDelegationScopeCapability.manageTreePreset,
            kind: DomainDelegationScopeKind? = nil,
            guardrails: DomainDelegationScopeGuardrails = .init()
        ) throws -> DomainDelegationScopeRecord {
            let request = try runtime.requestScope(
                requesterSessionID: grantee, requesterTabID: nil, kind: kind ?? .tree(rootSessionID: grantee),
                capabilities: capabilities, guardrails: guardrails, reason: nil, idempotencyKey: nil
            ).get()
            return try runtime.approve(requestID: request.id).get()
        }

        func perform(
            _ operation: DomainAgentSessionTargetOperation,
            caller: UUID,
            targets: [UUID] = [],
            args: [String: Value] = [:],
            key: String? = nil,
            confirmation: UUID? = nil
        ) async throws -> AgentSessionAdministrationOutcome {
            try await core.perform(.init(
                operation: operation, caller: .agentSession(caller), callerTabID: UUID(),
                targetSessionIDs: targets, idempotencyKey: key, confirmationID: confirmation, arguments: args
            ))
        }

        func admit(_ creator: UUID?, target: DelegationSpawnTarget = .newSession) -> DelegationSpawnAdmission.Outcome {
            DelegationSpawnAdmission.admit(
                creatorSessionID: creator, target: target, scopes: runtime, administration: core, projector: projector
            )
        }

        func value(
            _ operation: DomainAgentSessionTargetOperation,
            caller: UUID,
            targets: [UUID] = [],
            args: [String: Value] = [:],
            key: String? = nil,
            confirmation: UUID? = nil
        ) async throws -> [String: Value] {
            let outcome = try await perform(operation, caller: caller, targets: targets, args: args, key: key, confirmation: confirmation)
            switch outcome {
            case let .completed(value):
                return try XCTUnwrap(value.objectValue)
            case let .denied(denial, sessionID):
                return try XCTUnwrap(SessionAdminMCPToolService.deniedValue(denial, sessionID: sessionID).objectValue)
            default:
                XCTFail("unexpected outcome \(outcome)")
                return [:]
            }
        }
    }

    /// Every refusal code in a reply: the top-level one and each item's.
    func codes(_ reply: [String: Value]) -> [String] {
        [reply["code"]?.stringValue].compactMap(\.self)
            + (reply["items"]?.arrayValue ?? []).compactMap { $0.objectValue?["code"]?.stringValue }
    }

    func items(_ reply: [String: Value]) -> [String: [String: Value]] {
        var result: [String: [String: Value]] = [:]
        for item in reply["items"]?.arrayValue ?? [] {
            guard let object = item.objectValue, let id = object["session_id"]?.stringValue else { continue }
            result[id] = object
        }
        return result
    }

    func assertUniformDenial(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("expected the uniform denial", file: file, line: line)
        } catch {
            XCTAssertFalse(String(describing: error).contains("not_implemented"), "\(error)", file: file, line: line)
        }
    }

    // MARK: - Worktrees on behalf

    @MainActor
    final class BindGate {
        private var hold: CheckedContinuation<Void, Never>?
        private var pausedWaiters: [CheckedContinuation<Void, Never>] = []
        private var paused = false

        func pause() async {
            paused = true
            for waiter in pausedWaiters {
                waiter.resume()
            }
            pausedWaiters.removeAll()
            await withCheckedContinuation { hold = $0 }
        }

        func waitUntilPaused() async {
            if paused { return }
            await withCheckedContinuation { pausedWaiters.append($0) }
        }

        func resume() {
            hold?.resume()
            hold = nil
        }
    }

    @MainActor
    final class CreationFence {
        var preparatoryQueueFinished = false
        var calls = 0
        func deny() throws {
            XCTAssertTrue(preparatoryQueueFinished)
            calls += 1
            throw SessionAdminHostError.authorityEnded
        }
    }

    func assertSessionQuotasWithUnavailableOwnership(blocked: Bool) async throws {
        try await withUnavailableOwnership(blocked: blocked) { fixture in
            for worktreeLimit: Int? in [nil, 1] {
                let caller = UUID(), member = UUID()
                fixture.provenance.add(caller, parent: nil)
                fixture.provenance.add(member, parent: caller, live: false)
                let scope = try fixture.grant(caller, guardrails: .init(maxLiveSessions: 2, maxWorktrees: worktreeLimit))
                guard case let .admitted(admission) = fixture.admit(caller) else {
                    return XCTFail("A session-only spawn must not need worktree ownership")
                }
                XCTAssertEqual(admission.stampScopeID, scope.id, "Core authorization must admit the session operation too")
                fixture.runtime.release(admission.reservation)
                guard case .authorized = fixture.core.authorize(.init(
                    operation: .adminFork, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: [member]
                )) else { return XCTFail("A fork consumes session capacity independently of ownership") }
                XCTAssertNil(fixture.projector.usageEvidence(of: scope.grant, spawnParentSessionID: caller))
                for snapshot in [false, true] {
                    let check: (any DelegationMembershipProjector) -> Void = { projector in
                        XCTAssertEqual(projector.usageEvidence(
                            of: scope.grant, spawnParentSessionID: caller, requiresWorktreeAccounting: false
                        )?.liveSessionCount, 1)
                        XCTAssertNil(projector.usageEvidence(of: scope.grant, spawnParentSessionID: caller))
                    }
                    if snapshot {
                        fixture.projector.withSynchronousCensus(check)
                    } else {
                        fixture.projector.withSynchronousTargets([caller, member], check)
                    }
                }
                fixture.provenance.censusConflicts = [UUID(): []]
                XCTAssertEqual(fixture.admit(caller), .denied(.usageProofMissing), "Session capacity still needs complete placement")
                fixture.provenance.censusConflicts = [:]
                fixture.provenance.add(member, parent: caller)
                XCTAssertEqual(fixture.admit(caller), .denied(.guardrailExceeded(guardrail: .maxLiveSessions, limit: 2, current: 2)))

                let root = UUID(), child = UUID()
                fixture.provenance.add(root, parent: nil)
                fixture.provenance.add(child, parent: root)
                try fixture.grant(root, guardrails: .init(maxDepth: 1, maxWorktrees: worktreeLimit))
                guard case let .admitted(shallow) = fixture.admit(root) else { return XCTFail("A spawn within maxDepth must be admitted") }
                fixture.runtime.release(shallow.reservation)
                XCTAssertEqual(fixture.admit(child), .denied(.guardrailExceeded(guardrail: .maxDepth, limit: 1, current: 2)))
            }
        }
    }

    func assertAdoptionWithUnavailableOwnership(blocked: Bool) async throws {
        try await withUnavailableOwnership(blocked: blocked) { fixture in
            for sessionLimit: Int? in [nil, 2] {
                let caller = UUID(), outsider = UUID()
                fixture.provenance.add(caller, parent: nil)
                fixture.provenance.add(outsider, parent: nil)
                let scope = try fixture.grant(caller, guardrails: .init(maxLiveSessions: sessionLimit))
                let key = "adopt-\(caller)"
                guard case let .pendingConfirmation(card, _) = try await fixture.perform(
                    .adminAdopt, caller: caller, targets: [outsider], key: key
                ) else { return XCTFail("Adoption without a worktree quota must reach its approval card") }
                XCTAssertFalse(fixture.structure.placements.contains { $0.session == outsider })
                XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: card.id))
                let reply = try await fixture.value(
                    .adminAdopt, caller: caller, targets: [outsider], key: key, confirmation: card.id
                )
                XCTAssertEqual(self.items(reply)[outsider.uuidString]?["result"], .string("moved"))
                XCTAssertEqual(fixture.provenance.sessions[outsider]?.organizationalParentID, caller)
                XCTAssertEqual(fixture.provenance.sessions[outsider]?.delegationScopeID, scope.id)
                if sessionLimit != nil {
                    let extra = UUID()
                    fixture.provenance.add(extra, parent: nil)
                    XCTAssertEqual(fixture.runtime.authorization.adoptionQuotaDenial(
                        scope: scope, moved: [extra], projector: fixture.projector
                    ), .guardrailExceeded(guardrail: .maxLiveSessions, limit: 2, current: 2))
                }
            }
            let limitedCaller = UUID(), limitedOutsider = UUID()
            fixture.provenance.add(limitedCaller, parent: nil)
            fixture.provenance.add(limitedOutsider, parent: nil)
            let limited = try fixture.grant(limitedCaller, guardrails: .init(maxWorktrees: 1))
            XCTAssertEqual(fixture.runtime.authorization.adoptionQuotaDenial(
                scope: limited, moved: [limitedOutsider], projector: fixture.projector
            ), .usageProofMissing, "Adoption still needs ownership when a worktree quota applies")
        }
    }

    func withUnavailableOwnership(blocked: Bool, _ body: (Fixture) async throws -> Void) async throws {
        let fixture = Fixture(useProductionProjector: true)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("session-ownership-readiness-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        if blocked {
            let database = directory.appendingPathComponent("blocked.sqlite")
            try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
            await fixture.ownership.bootstrap(fileURL: directory.appendingPathComponent("legacy.json"), backupsDirectoryURL: nil, databaseURL: database)
            guard case .blocked = fixture.ownership.loadState else { return XCTFail("The directory must block opening the ownership database") }
        } else {
            XCTAssertEqual(fixture.ownership.loadState, .unloaded)
        }
        try await body(fixture)
    }

    func assertWorktreeQuotaRefusesUnknownOwnership(blocked: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ownership-readiness-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ownership = WorktreeOwnershipStore()
        if blocked {
            let database = directory.appendingPathComponent("blocked.sqlite")
            try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
            await ownership.bootstrap(fileURL: directory.appendingPathComponent("legacy.json"), backupsDirectoryURL: nil, databaseURL: database)
            guard case .blocked = ownership.loadState else { return XCTFail("The directory must block opening the ownership database") }
        }
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let scope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        let projector = SpawnProvenanceDelegationMembershipProjector.production(worktreeOwnership: ownership, source: fixture.provenance)
        let core = AgentSessionAdministrationCore(scopes: fixture.runtime, projector: projector)
        core.register(SessionAdminWorktreeHandler(
            context: .init(scopes: fixture.runtime, projector: projector), host: fixture.worktrees, ownership: ownership
        ))
        let request = AgentSessionAdministrationRequest(
            operation: .adminWorktreeCreate, caller: .agentSession(caller), scopeID: scope.id,
            targetSessionIDs: [target], arguments: ["bind": .bool(false)]
        )
        let result = try await core.perform(request)
        guard case let .denied(denial, _) = result else {
            XCTAssertTrue(fixture.worktrees.created.isEmpty, "Unknown durable ownership must not be treated as zero usage")
            return XCTFail("A configured worktree quota needs ready ownership accounting")
        }
        XCTAssertEqual(denial, .usageProofMissing)
        XCTAssertTrue(fixture.worktrees.created.isEmpty)
        XCTAssertThrowsError(try fixture.runtime.authorization.admitWorktreeBinding(
            ["unaccounted"], target: target, scope: scope,
            census: .init(bound: [:], retainedTargetIDs: [], ownership: ownership), projector: projector
        )) { error in
            guard case SessionAdminHostError.usageEvidenceUnavailable = error else { return XCTFail("Unexpected binding refusal: \(error)") }
        }
        projector.withSynchronousCensus { snapshot in
            XCTAssertNil(snapshot.usageEvidence(of: scope.grant, spawnParentSessionID: nil))
        }
        projector.withSynchronousTargets([caller, target]) { snapshot in
            XCTAssertNil(snapshot.usageEvidence(of: scope.grant, spawnParentSessionID: nil))
        }
        let nested = try fixture.grant(target, guardrails: .init())
        guard case let .completed(inherited) = try await core.perform(.init(
            operation: .adminWorktreeCreate, caller: .agentSession(target), scopeID: nested.id,
            targetSessionIDs: [target], arguments: ["bind": .bool(false)]
        )) else { return XCTFail("The unlimited local scope must reach the ancestor accounting check") }
        XCTAssertEqual(inherited.objectValue?["subreason"], .string("usage_evidence_unavailable"))
        XCTAssertTrue(fixture.worktrees.created.isEmpty)
        XCTAssertThrowsError(try fixture.runtime.authorization.admitWorktreeBinding(
            ["unaccounted"], target: target, scope: nested,
            census: .init(bound: [:], retainedTargetIDs: [], ownership: ownership), projector: projector
        )) { error in
            guard case SessionAdminHostError.usageEvidenceUnavailable = error else { return XCTFail("Unexpected inherited binding refusal: \(error)") }
        }
        let joining = UUID()
        fixture.provenance.add(joining, parent: nil, worktrees: ["joining-worktree"])
        XCTAssertEqual(DelegationSpawnAdmission.admit(
            creatorSessionID: caller, target: .unplacedSession(joining), scopes: fixture.runtime,
            administration: core, projector: projector
        ), .denied(.usageProofMissing), "Joining an existing worktree must still require ownership accounting")
        if !blocked {
            // Explicit ephemeral bootstrap proves that this process has no durable ownership to load.
            await ownership.bootstrapProduction(mode: .suppressed)
            guard case let .completed(created) = try await core.perform(request) else { return XCTFail("Ready empty accounting should admit one creation") }
            XCTAssertEqual(created.objectValue?["result"], .string("created"))
            XCTAssertEqual(fixture.worktrees.created.count, 1)
            guard case let .denied(exhausted, _) = try await core.perform(request) else { return XCTFail("The owned worktree must exhaust the quota") }
            XCTAssertEqual(exhausted, .guardrailExceeded(guardrail: .maxWorktrees, limit: 1, current: 1))
            XCTAssertEqual(fixture.worktrees.created.count, 1, "Unbound ownership must still consume the quota after readiness")
        }
    }

    func assertAgentFacingAdoptRepliesHideOutsideTitles(targetOrder: Int) async throws {
        typealias Organizing = SessionAdminOrganizingOperationTests
        let overseer = UUID(), adoptee = UUID(), child = UUID(), grandchild = UUID(), other = UUID(), workspace = UUID()
        let provenance = Provenance()
        let inventoryProvenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        let organizer = Organizing.FakeOrganizer()
        let links = Organizing.FakeLinks()
        let tree: [(UUID, UUID?, DomainDelegationScopeTargetState, String)] = [
            (overseer, nil, .idle, "Overseer"), (adoptee, nil, .idle, "Research"),
            (child, adoptee, .running, "SecretWorker"), (grandchild, child, .idle, "SecretGrandchild"),
            (other, nil, .idle, "Other")
        ]
        let names = Names()
        for (id, parent, state, name) in tree {
            provenance.add(id, parent: parent, workspace: workspace, state: state)
            inventoryProvenance.add(id, parent: parent, workspace: workspace, state: state)
            organizer.add(id, workspace: workspace, name: name)
            names.map[id] = name
        }
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let core = AgentSessionAdministrationCore(scopes: runtime, projector: projector)
        // The overseer's tab, live-bound to it: cards are presented and approved only there.
        let callerTab = UUID()
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: core, scopes: runtime, projector: projector,
            inventory: Organizing.FakeInventory(organizer: organizer, provenance: inventoryProvenance, links: links, now: Date()),
            liveBoundSession: { $0 == callerTab ? overseer : nil }
        )
        var context = SessionAdminHandlerContext(scopes: runtime, projector: projector)
        context.displayName = { names.map[$0] }
        let host = StructureHost(provenance: provenance)
        frontDoor.register(SessionAdminRestructureHandler(context: context, host: host))
        let request = try runtime.requestScope(
            requesterSessionID: overseer, requesterTabID: nil, kind: .tree(rootSessionID: overseer),
            capabilities: DomainDelegationScopeCapability.manageTreePreset, guardrails: .init(), reason: nil, idempotencyKey: nil
        ).get()
        _ = try runtime.approve(requestID: request.id).get()

        let window = WindowState()
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: window.windowID, workspaceID: workspace, tabID: callerTab, sessionID: overseer,
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        let service = SessionAdminMCPToolService(
            captureRequestMetadata: { .init(connectionID: UUID(), clientName: "adopt-projection-test", windowID: window.windowID) },
            requireTargetWindow: { window },
            resolveObserverEndpoint: { _, _ in endpoint },
            scopes: { runtime },
            administration: { frontDoor }
        )
        var replies: [Value] = []
        func call(_ args: [String: Value]) async throws -> [String: Value] {
            let value = try await service.execute(args: args)
            replies.append(value)
            return try XCTUnwrap(value.objectValue)
        }

        let namedTargets = targetOrder == 0 ? [adoptee] : targetOrder == 1 ? [adoptee, child] : [child, adoptee]
        let targets = Value.array(namedTargets.map { .string($0.uuidString) })
        let preview = try await call(["op": .string("adopt"), "targets": targets, "preview": .bool(true)])
        XCTAssertEqual(preview["result"], .string("preview"))
        let pending = try await call(["op": .string("adopt"), "targets": targets, "idempotency_key": .string("adopt-1")])
        XCTAssertEqual(pending["result"], .string("pending_confirmation"))
        for reply in [preview, pending] {
            let rows = try XCTUnwrap(reply["items"]?.arrayValue?.compactMap(\.objectValue))
            XCTAssertEqual(rows.map { $0["session_id"] }, namedTargets.map { .string($0.uuidString) }, "only adoptees the caller named")
            XCTAssertEqual(rows.compactMap { $0["descendant_count"]?.intValue }.reduce(0, +), targetOrder == 0 ? 2 : 1)
            XCTAssertEqual(reply["total_session_count"], .int(3))
            XCTAssertEqual(reply["running_session_count"], .int(1))
        }
        let cardID = try XCTUnwrap(pending["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let card = try XCTUnwrap(runtime.confirmations.confirmation(id: cardID, granteeSessionID: overseer))
        if targetOrder == 0 {
            XCTAssertEqual(card.items.map(\.sessionID), [adoptee, child, grandchild], "the user's card keeps the ordered subtree")
            XCTAssertEqual(card.items.map(\.title), ["Research", "SecretWorker (running)", "SecretGrandchild"])
        } else {
            XCTAssertEqual(Set(card.items.map(\.sessionID)), [adoptee, child, grandchild])
            XCTAssertEqual(Set(card.items.map(\.title)), ["Research", "SecretWorker (running)", "SecretGrandchild"])
        }
        if targetOrder == 1 {
            XCTAssertEqual(card.items.first { $0.sessionID == child }?.effect, "Moves with Research (descendant)")
        }
        _ = try await call(["op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)])

        // A mismatching repeat of an approved card reports approved adoptees only.
        let second = try await call(["op": .string("adopt"), "targets": targets, "idempotency_key": .string("adopt-2")])
        let secondID = try XCTUnwrap(second["confirmation_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        XCTAssertNotNil(runtime.confirmations.approve(confirmationID: secondID))
        let mismatch = try await call([
            "op": .string("adopt"), "targets": .array([.string(adoptee.uuidString), .string(other.uuidString)]),
            "idempotency_key": .string("adopt-2"), "confirmation_id": .string(secondID.uuidString)
        ])
        XCTAssertEqual(mismatch["code"], .string("confirmation_mismatch"))
        XCTAssertEqual(mismatch["approved_session_ids"], .array(namedTargets.map { .string($0.uuidString) }))

        // Approve the complete subtree and assert successful effects, not merely a stored refusal.
        await frontDoor.approveAndApply(confirmationID: cardID, presentedTabID: callerTab, presentedSessionID: overseer)
        let applied = try await call(["op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)])
        let receipt = try XCTUnwrap(applied["applied_result"]?.objectValue)
        XCTAssertEqual(receipt["result"], .string(targetOrder == 1 ? "partial" : "applied"))
        XCTAssertEqual(receipt["changed_count"], .int(targetOrder == 2 ? 2 : 1))
        let outcomes = items(receipt)
        XCTAssertEqual(Set(outcomes.keys), Set(namedTargets.map(\.uuidString)))
        XCTAssertEqual(outcomes[adoptee.uuidString]?["result"], .string("moved"))
        if targetOrder == 1 {
            XCTAssertEqual(outcomes[child.uuidString]?["code"], .string("already_member"))
        } else if targetOrder == 2 {
            XCTAssertEqual(outcomes[child.uuidString]?["result"], .string("moved"))
        }
        XCTAssertEqual(host.placements.map(\.session), targetOrder == 2 ? [child, adoptee] : [adoptee])
        XCTAssertEqual(provenance.sessions[adoptee]?.effectiveOrganizationalParentID, overseer)
        XCTAssertEqual(provenance.sessions[child]?.effectiveOrganizationalParentID, targetOrder == 2 ? overseer : adoptee)
        XCTAssertEqual(provenance.sessions[grandchild]?.effectiveOrganizationalParentID, child)
        XCTAssertEqual(runtime.confirmations.confirmation(id: cardID, granteeSessionID: overseer)?.state, .consumed)
        let repeated = try await call(["op": .string("confirmation_status"), "confirmation_id": .string(cardID.uuidString)])
        XCTAssertEqual(repeated["applied_result"], applied["applied_result"])

        let rendered = replies.map { String(describing: $0) }.joined(separator: "\n")
        let hiddenIDs = [child, grandchild].filter { !namedTargets.contains($0) }.map(\.uuidString)
        for secret in hiddenIDs + ["Research", "SecretWorker", "SecretGrandchild"] {
            XCTAssertFalse(rendered.contains(secret), "agent-facing adopt replies must not reveal \(secret)")
        }
        XCTAssertTrue(rendered.contains(adoptee.uuidString))
    }

    func testBatchResultsReflectEffectsAndFailuresAcrossReceiptFamilies() throws {
        let id = UUID(), other = UUID()
        for op in ["link", "worktree_bind", "worktree_release", "set_model", "reparent"] {
            let failed = SessionAdminItemResult(sessionID: id, result: "not_applied", code: "bind_failed")
            let changed = SessionAdminItemResult(sessionID: other, result: "applied")
            let unchanged = SessionAdminItemResult(sessionID: id, result: "unchanged")
            XCTAssertEqual(SessionAdminReply.batch(op: op, items: [failed]).objectValue?["result"], .string("not_applied"))
            XCTAssertEqual(SessionAdminReply.batch(op: op, items: [changed, failed]).objectValue?["result"], .string("partial"))
            XCTAssertEqual(SessionAdminReply.batch(op: op, items: [unchanged]).objectValue?["result"], .string("not_applied"))
            XCTAssertEqual(SessionAdminReply.batch(op: op, items: [changed]).objectValue?["result"], .string("applied"))
            XCTAssertEqual(SessionAdminReply.batch(op: op, items: [failed], preview: true).objectValue?["result"], .string("preview"))
            let failure = try XCTUnwrap(failed.value.objectValue)
            for key in ["code", "subreason", "detail", "affected", "next_call", "retryable"] {
                XCTAssertNotNil(failure[key], key)
            }
        }
        let satisfiedExtra: [String: Value] = [AgentSessionAdminRendering.stateSatisfiedKey: .bool(true)]
        let unchanged = SessionAdminItemResult(sessionID: id, result: "unchanged")
        let satisfied = try XCTUnwrap(SessionAdminReply.batch(
            op: "set_model", items: [unchanged], extra: satisfiedExtra
        ).objectValue)
        XCTAssertEqual(satisfied["result"], .string("applied"))
        XCTAssertEqual(satisfied["state_satisfied"], .bool(true))
        XCTAssertEqual(satisfied["changed_count"], .int(0))
        XCTAssertNil(satisfied["code"])
        XCTAssertNil(satisfied["next_call"])
        XCTAssertFalse(AgentSessionAdministrationFrontDoor.changedSomething(.object(satisfied)))
        let incompleteBatches: [[SessionAdminItemResult]] = [
            [],
            [unchanged, .init(sessionID: other, result: "not_applied", code: "scope_revoked")],
            [unchanged, .init(sessionID: other, result: "not_applied", code: "bind_failed")],
            [unchanged, .init(sessionID: other, result: "unknown_outcome")]
        ]
        for batch in incompleteBatches {
            let reply = try XCTUnwrap(SessionAdminReply.batch(op: "set_model", items: batch, extra: satisfiedExtra).objectValue)
            XCTAssertEqual(reply["result"], .string("not_applied"))
            XCTAssertNil(reply["state_satisfied"])
        }
        let requiringControl = try XCTUnwrap(SessionAdminReply.batch(
            op: "set_model", items: [unchanged], requiresControl: [other], extra: satisfiedExtra
        ).objectValue)
        XCTAssertEqual(requiringControl["result"], .string("not_applied"))
        XCTAssertNil(requiringControl["state_satisfied"])
        var refreshed = satisfied
        refreshed["requires_control"] = .array([.string(other.uuidString)])
        refreshed = AgentSessionAdminRendering.refreshingOrganizingResult(refreshed)
        XCTAssertEqual(refreshed["result"], .string("not_applied"))
        XCTAssertNil(refreshed["state_satisfied"])
        for status in [AgentSessionAdminItemResult.Status.unchanged, .failed, .skipped] {
            XCTAssertEqual(AgentSessionAdminRendering.mutationValue(
                operation: .adminSetGroup, items: [.init(sessionID: id, status: status)], itemsRequiringControl: []
            ).objectValue?["result"], .string("not_applied"))
        }
        XCTAssertEqual(AgentSessionAdminRendering.mutationValue(
            operation: .adminArchive, items: [.init(sessionID: id, status: .failed)], itemsRequiringControl: [],
            extra: [AgentSessionAdminRendering.committedChangesKey: .bool(true)]
        ).objectValue?["result"], .string("partial"))
    }

    func testWorktreeFrontDoorUsesFullAccessSettingAndReplaysPartialCreation() async throws {
        // Override in memory; tests must never write the user's real setting.
        let previousFullAccess = OverseerGlobalAutoApprove.isEnabled
        defer { OverseerGlobalAutoApprove.isEnabled = previousFullAccess }
        for enabled in [false, true] {
            OverseerGlobalAutoApprove.isEnabled = { enabled }
            let fixture = Fixture()
            let caller = UUID(), target = UUID(), tab = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            if !enabled { try fixture.grant(caller) }
            typealias Organizing = SessionAdminOrganizingOperationTests
            let organizer = Organizing.FakeOrganizer(), links = Organizing.FakeLinks()
            let inventoryProvenance = SessionAdminScopeLifecycleTests.FakeProvenance()
            defer { withExtendedLifetime((organizer, links, inventoryProvenance)) {} }
            let door = AgentSessionAdministrationFrontDoor(
                core: fixture.core, scopes: fixture.runtime, projector: fixture.projector,
                inventory: Organizing.FakeInventory(organizer: organizer, provenance: inventoryProvenance, links: links, now: Date()),
                liveBoundSession: { $0 == tab ? caller : nil }
            )
            door.registerStructureHandlers(
                scopes: fixture.runtime, worktreeOwnership: fixture.ownership, projector: fixture.projector,
                structureHost: fixture.structure, worktreeHost: fixture.worktrees
            )
            fixture.worktrees.bound[target] = [WorktreeHost.summary("existing")]
            let release = AgentSessionAdministrationRequest(
                operation: .adminWorktreeRelease, caller: .agentSession(caller), callerTabID: tab,
                targetSessionIDs: [target], idempotencyKey: "release"
            )
            let outcome = try await door.perform(release)
            if enabled {
                guard case .completed = outcome else { return XCTFail("Full access must not raise a card") }
                XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty)
            } else {
                guard case let .pendingConfirmation(card, _) = outcome else { return XCTFail("OFF must retain the release card") }
                XCTAssertTrue(fixture.worktrees.unbindCalls.isEmpty)
                await door.approveAndApply(confirmationID: card.id, presentedTabID: tab, presentedSessionID: caller)
            }
            XCTAssertEqual(fixture.worktrees.unbindCalls, [target])
            fixture.provenance.censusConflicts = [UUID(): []]
            let bind = AgentSessionAdministrationRequest(
                operation: .adminWorktreeBind, caller: .agentSession(caller), callerTabID: tab,
                targetSessionIDs: [target], arguments: ["worktree": .string("no-limit")]
            )
            guard case let .completed(binding) = try await door.perform(bind) else { return XCTFail("No limit requires no capacity census") }
            XCTAssertEqual(binding.objectValue?["result"], .string("applied"))
            if enabled {
                guard case let .completed(inventory) = try await door.perform(.init(
                    operation: .adminWorktreeInventory, caller: .agentSession(caller), callerTabID: tab
                )) else { return XCTFail("Full access inventory requires no capacity census") }
                XCTAssertNotNil(inventory.objectValue?["worktrees"])
            }
            fixture.provenance.censusConflicts = [:]
            fixture.worktrees.idle[target] = false
            let create = AgentSessionAdministrationRequest(
                operation: .adminWorktreeCreate, caller: .agentSession(caller), callerTabID: tab,
                targetSessionIDs: [target], idempotencyKey: "create-partial"
            )
            guard case let .completed(value) = try await door.perform(create) else { return XCTFail("Create completes") }
            let result = try XCTUnwrap(value.objectValue)
            XCTAssertEqual(result["result"], .string("partial"))
            XCTAssertEqual(result["changed_count"], .int(1))
            XCTAssertEqual(result["bound"], .bool(false))
            XCTAssertNotNil(result["worktree"])
            for key in ["code", "subreason", "detail", "affected", "next_call", "retryable"] {
                XCTAssertNotNil(result[key], key)
            }
            guard case let .completed(replay) = try await door.perform(create) else { return XCTFail("Replay completes") }
            XCTAssertEqual(replay.objectValue?["idempotent_replay"], .bool(true))
            XCTAssertEqual(fixture.worktrees.created.count, 1)
            fixture.worktrees.idle[target] = true
            guard case let .completed(bound) = try await door.perform(.init(
                operation: .adminWorktreeCreate, caller: .agentSession(caller), callerTabID: tab,
                targetSessionIDs: [target], idempotencyKey: "create-bound"
            )) else { return XCTFail("Create binds by default") }
            XCTAssertEqual(bound.objectValue?["bound"], .bool(true))
            XCTAssertEqual(fixture.worktrees.bound[target]?.first?.worktreeID, "wt-2")
            guard case let .completed(unbound) = try await door.perform(.init(
                operation: .adminWorktreeCreate, caller: .agentSession(caller), callerTabID: tab,
                targetSessionIDs: [target], idempotencyKey: "create-unbound", arguments: ["bind": .bool(false)]
            )) else { return XCTFail("Explicit unbound remains supported") }
            XCTAssertEqual(unbound.objectValue?["bound"], .bool(false))
            XCTAssertNotNil(unbound.objectValue?["next_call"])
            if enabled {
                let scope = try XCTUnwrap(fixture.runtime.allLiveScopes().first { $0.grant.unrestricted })
                let status = try XCTUnwrap(SessionAdminMCPToolService.scopeValue(scope, now: Date()).objectValue)
                XCTAssertEqual(status["unrestricted"], .bool(true))
                XCTAssertNil(status["guardrails"]?.objectValue?["bulk_confirmation_threshold"])
            }
            // Restricted mode: a caller cannot hide the restricted scopes its target's bindings count toward.
            // Full access overrides those delegated quotas (`OverseerAuthorizationEngine`). Create restrictions
            // with the setting OFF, then exercise the actual ON/OFF front door.
            OverseerGlobalAutoApprove.isEnabled = { false }
            let ancestor = UUID()
            fixture.provenance.add(ancestor, parent: nil)
            fixture.provenance.add(caller, parent: ancestor)
            let limited = try fixture.grant(ancestor, guardrails: .init(maxWorktrees: 1))
            let proof = try XCTUnwrap(fixture.projector.membershipProof(for: caller, in: limited.grant))
            _ = try fixture.runtime.attenuate(
                parentScopeID: limited.id, presentedGeneration: limited.generation, caller: .agentSession(ancestor),
                newGranteeSessionID: caller, newGranteeMemberships: [proof], capabilities: [.observe, .worktree],
                guardrails: .init(maxWorktrees: 1)
            ).get()
            OverseerGlobalAutoApprove.isEnabled = { enabled }
            let originalID: UUID? = if enabled { nil }
            else { try XCTUnwrap(fixture.runtime.liveScopes(grantedTo: caller).first { $0.grant.parentScopeID == nil }).id }
            @MainActor func limitedBind(_ worktree: String) async throws -> [String: Value] {
                guard case let .completed(value) = try await door.perform(.init(
                    operation: .adminWorktreeBind, caller: .agentSession(caller), callerTabID: tab,
                    scopeID: originalID, targetSessionIDs: [target], arguments: ["worktree": .string(worktree)]
                )) else { XCTFail("A restricted-overlap outcome must be structured")
                    return [:]
                }
                return try XCTUnwrap(value.objectValue)
            }
            let limitedReply = try await limitedBind("over-limit")
            if enabled {
                XCTAssertEqual(limitedReply["result"], .string("applied"), "a legacy maxWorktrees never refuses full access")
            } else {
                XCTAssertEqual(limitedReply["result"], .string("not_applied"))
                XCTAssertEqual(items(limitedReply)[target.uuidString]?["code"], .string("scope_guardrail_exceeded"))
            }
            fixture.provenance.censusConflicts = [UUID(): []]
            let unproven = try await limitedBind("over-limit-unproven")
            if enabled {
                XCTAssertEqual(unproven["result"], .string("applied"), "full access needs no delegated capacity census")
                // The caller's own explicitly named restricted scope does not narrow full access either:
                // the core admits it, and the handler's delegated maxWorktrees no longer applies.
                let named = try XCTUnwrap(fixture.runtime.liveScopes(grantedTo: caller).first { !$0.grant.unrestricted })
                guard case let .completed(namedBind) = try await door.perform(.init(
                    operation: .adminWorktreeBind, caller: .agentSession(caller), callerTabID: tab,
                    scopeID: named.id, targetSessionIDs: [target], arguments: ["worktree": .string("over-limit-named")]
                )) else { return XCTFail("A named restricted scope bind must complete under full access") }
                XCTAssertEqual(namedBind.objectValue?["result"], .string("applied"))
            } else {
                XCTAssertEqual(unproven["result"], .string("not_applied"))
                let item = try XCTUnwrap(items(unproven)[target.uuidString])
                XCTAssertEqual(item["subreason"], .string("usage_evidence_unavailable"))
                XCTAssertEqual(item["retryable"], .bool(false))
                XCTAssertNotNil(item["next_call"])
            }
        }
    }

    // MARK: - Links (S8)

    func testLinkWithoutControlIsRefusedBeforeAnyLinkIsMinted() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        try fixture.grant(overseer, [.observe, .restructure])
        let reply = try await fixture.value(.adminLink, caller: overseer, targets: [member])
        XCTAssertEqual(reply["code"], .string("scope_capability_missing"))
        XCTAssertEqual(reply["capability"], .string("control"))
        XCTAssertTrue(fixture.structure.added.isEmpty)
    }

    func testAllSessionsScopeCanNeverCreateALink() async throws {
        let fixture = Fixture()
        let overseer = UUID(), other = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(other, parent: nil)
        try fixture.grant(overseer, DomainDelegationScopeCapability.organizeEverythingPreset, kind: .allSessions)
        let reply = try await fixture.value(.adminLink, caller: overseer, targets: [other])
        XCTAssertEqual(reply["code"], .string("scope_capability_missing"))
        XCTAssertTrue(fixture.structure.added.isEmpty)
    }

    func testLinkCreatesThroughTheBridgeAndNeverUpgradesAnExistingLink() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID(), outsider = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer)
        fixture.provenance.add(outsider, parent: nil)
        try fixture.grant(overseer)
        fixture.structure.links[Pair(observer: overseer, target: a)] = [.poll]

        let reply = try await fixture.value(.adminLink, caller: overseer, targets: [a, b])
        let rows = items(reply)
        XCTAssertEqual(rows[a.uuidString]?["result"], .string("already_linked"))
        XCTAssertEqual(rows[a.uuidString]?["capabilities"], .array([.string("poll")]))
        XCTAssertEqual(rows[b.uuidString]?["result"], .string("linked"))
        XCTAssertEqual(fixture.structure.added, [Pair(observer: overseer, target: b)])
        XCTAssertEqual(fixture.structure.links[Pair(observer: overseer, target: a)], [.poll], "never upgraded")

        // A scope only mints links its own grantee observes (S6); links between two other sessions,
        // members or not, are the user's to create.
        for observer in [outsider, a] {
            let refused = try await fixture.value(
                .adminLink, caller: overseer, targets: [b], args: ["observer_session_id": .string(observer.uuidString)]
            )
            XCTAssertEqual(refused["code"], .string("observer_must_be_caller"))
        }
        XCTAssertEqual(fixture.structure.added.count, 1)
        guard case .denied = try await fixture.perform(.adminLink, caller: overseer, targets: [outsider]) else {
            return XCTFail("a non-member target is refused by the core")
        }

        let unlink = try await fixture.value(.adminUnlink, caller: overseer, targets: [b])
        XCTAssertEqual(items(unlink)[b.uuidString]?["result"], .string("unlinked"))
    }

    func testLinkRechecksScopeAfterEverySuspension() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer)
        let scope = try fixture.grant(overseer)
        fixture.structure.onActiveLink = { fixture.runtime.revoke(scopeID: scope.id) }
        let reply = try await fixture.value(.adminLink, caller: overseer, targets: [a, b])
        let rows = items(reply)
        XCTAssertEqual(rows[a.uuidString]?["code"], .string("scope_revoked"))
        XCTAssertEqual(rows[b.uuidString]?["code"], .string("scope_revoked"))
        XCTAssertTrue(fixture.structure.added.isEmpty, "a revocation mid-op mints nothing")
    }

    /// Finding 12: the authority checked before the Add is carried into it. Membership churn or a
    /// revocation landing while the Add itself is suspended fails closed and ends the batch; a live
    /// scope still links.
    func testLinkCarriesScopeAuthorityIntoTheAddTransaction() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID(), c = UUID(), outside = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer)
        fixture.provenance.add(c, parent: overseer)
        fixture.provenance.add(outside, parent: nil)
        let scope = try fixture.grant(overseer)

        // Live-scope control: the carried predicate holds, so the link is created.
        let live = try await fixture.value(.adminLink, caller: overseer, targets: [a])
        XCTAssertEqual(items(live)[a.uuidString]?["result"], .string("linked"))

        // Membership churn inside the Add: the target leaves the scope's tree mid-transaction.
        fixture.structure.onAddLink = { fixture.provenance.add(b, parent: overseer, org: outside) }
        let churned = try await fixture.value(.adminLink, caller: overseer, targets: [b, c])
        XCTAssertEqual(items(churned)[b.uuidString]?["code"], .string("scope_revoked"))
        XCTAssertEqual(items(churned)[c.uuidString]?["code"], .string("scope_revoked"), "the batch stops")
        XCTAssertEqual(fixture.structure.added, [Pair(observer: overseer, target: a)], "nothing new minted")

        // Revocation inside the Add.
        fixture.structure.onAddLink = { fixture.runtime.revoke(scopeID: scope.id) }
        let revoked = try await fixture.value(.adminLink, caller: overseer, targets: [c])
        XCTAssertEqual(items(revoked)[c.uuidString]?["code"], .string("scope_revoked"))
        XCTAssertEqual(fixture.structure.added, [Pair(observer: overseer, target: a)])
    }

    // MARK: - Re-parent and adopt (S9)

    func testReparentMovesOnlyOrganizationalPlacementWithinTheScope() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID(), outsider = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer)
        fixture.provenance.add(outsider, parent: nil)
        let scope = try fixture.grant(overseer)

        let reply = try await fixture.value(
            .adminReparent, caller: overseer, targets: [a], args: ["parent_session_id": .string(b.uuidString)]
        )
        XCTAssertEqual(items(reply)[a.uuidString]?["result"], .string("moved"))
        XCTAssertEqual(fixture.structure.placements.single?.parent, b)
        XCTAssertNil(fixture.structure.placements.single?.scope, "reparent keeps the existing scope stamp")
        XCTAssertEqual(fixture.provenance.sessions[a]?.parentSessionID, overseer, "spawn provenance is immutable")
        let projector = SpawnProvenanceDelegationMembershipProjector(source: fixture.provenance)
        XCTAssertEqual(projector.membershipProof(for: a, in: scope.grant)?.basis, .treePath([a, b, overseer]))

        let cycle = try await fixture.value(
            .adminReparent, caller: overseer, targets: [b], args: ["parent_session_id": .string(a.uuidString)]
        )
        XCTAssertEqual(cycle["code"], .string("placement_cycle"))

        // Scopes never grow: an outside destination is the uniform denial.
        await assertUniformDenial {
            _ = try await fixture.perform(
                .adminReparent, caller: overseer, targets: [a], args: ["parent_session_id": .string(outsider.uuidString)]
            )
        }
        XCTAssertEqual(fixture.structure.placements.count, 1)
    }

    func testPlacementFailureKeepsEarlierReceiptsContinuesAndReleasesReservations() async throws {
        for operation in [DomainAgentSessionTargetOperation.adminReparent, .adminAdopt] {
            let fixture = Fixture()
            let overseer = UUID(), first = UUID(), failed = UUID(), last = UUID()
            let targets = [first, failed, last]
            fixture.provenance.add(overseer, parent: nil)
            for target in targets {
                fixture.provenance.add(target, parent: operation == .adminAdopt ? nil : overseer)
            }
            let scope = try fixture.grant(overseer, guardrails: .init(maxLiveSessions: 4, bulkConfirmationThreshold: 1))
            let args: [String: Value] = ["parent_session_id": .string(overseer.uuidString)]
            let key = "placement-failure-\(operation.rawValue)"
            typealias Organizing = SessionAdminOrganizingOperationTests
            let organizer = Organizing.FakeOrganizer(), links = Organizing.FakeLinks()
            let inventoryProvenance = SessionAdminScopeLifecycleTests.FakeProvenance()
            // FakeInventory deliberately holds unowned references; retain its inputs through apply.
            defer { withExtendedLifetime((organizer, inventoryProvenance, links)) {} }
            let callerTab = UUID()
            let frontDoor = AgentSessionAdministrationFrontDoor(
                core: fixture.core, scopes: fixture.runtime, projector: fixture.projector,
                inventory: Organizing.FakeInventory(
                    organizer: organizer, provenance: inventoryProvenance, links: links, now: Date()
                ),
                liveBoundSession: { $0 == callerTab ? overseer : nil }
            )
            frontDoor.register(SessionAdminRestructureHandler(
                context: SessionAdminHandlerContext(scopes: fixture.runtime, projector: fixture.projector),
                host: fixture.structure
            ))
            let request = AgentSessionAdministrationRequest(
                operation: operation, caller: .agentSession(overseer), callerTabID: callerTab,
                targetSessionIDs: targets, idempotencyKey: key, arguments: args
            )
            guard case let .pendingConfirmation(card, _) = try await frontDoor.perform(request)
            else { return XCTFail("The whole placement batch must be carded") }
            fixture.structure.placementFailures = [failed]
            var persisted = 0
            fixture.structure.onPersist = { persisted += 1 }
            let projector = fixture.projector, runtime = fixture.runtime
            var reservedAtCommit: [Int] = []
            fixture.structure.onPlacementAttempt = {
                let usage = projector.usage(of: scope.grant, spawnParentSessionID: nil)
                reservedAtCommit.append(runtime.usageIncludingReservations(usage).liveSessionCount - usage.liveSessionCount)
            }

            await frontDoor.approveAndApply(confirmationID: card.id, presentedTabID: callerTab, presentedSessionID: overseer)
            let applied = try XCTUnwrap(frontDoor.appliedResult(forConfirmation: card.id))
            let reply = try XCTUnwrap(applied.objectValue)
            let results = items(reply)
            XCTAssertEqual(results.count, 3)
            XCTAssertEqual(results[first.uuidString]?["result"], .string("moved"))
            XCTAssertEqual(results[failed.uuidString]?["result"], .string("not_applied"))
            XCTAssertEqual(results[failed.uuidString]?["code"], .string("placement_failed"))
            XCTAssertEqual(results[failed.uuidString]?["detail"], .string("Placement rejected before commit"))
            XCTAssertEqual(results[last.uuidString]?["result"], .string("moved"), "A failed item must not abort later placements")
            XCTAssertEqual(fixture.structure.placementAttempts, targets)
            XCTAssertEqual(
                reservedAtCommit,
                operation == .adminAdopt ? [1, 1, 1] : [0, 0, 0],
                "Each adoption, including the failing item, holds a live reservation at commit"
            )
            XCTAssertEqual(reply["changed_count"], .int(2), "The stored approval receipt retains both committed placements")
            XCTAssertEqual(fixture.structure.placements.map(\.session), [first, last])
            XCTAssertEqual(persisted, 2, "Both committed placements must finish their durable writes")
            XCTAssertNil(fixture.provenance.sessions[failed]?.organizationalParentID)
            XCTAssertEqual(fixture.provenance.sessions[first]?.organizationalParentID, overseer)
            XCTAssertEqual(fixture.provenance.sessions[last]?.organizationalParentID, overseer)
            XCTAssertEqual(fixture.runtime.confirmations.confirmation(id: card.id, granteeSessionID: overseer)?.state, .consumed)
            await frontDoor.approveAndApply(confirmationID: card.id, presentedTabID: callerTab, presentedSessionID: overseer)
            XCTAssertEqual(frontDoor.appliedResult(forConfirmation: card.id), applied)
            XCTAssertEqual(fixture.structure.placementAttempts, targets, "A consumed card must not apply any item twice")
            let usage = fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil)
            XCTAssertEqual(
                fixture.runtime.usageIncludingReservations(usage).liveSessionCount,
                usage.liveSessionCount,
                "A failed adoption must release its reservation instead of consuming the last slot"
            )
        }
    }

    func testReparentUnderAnotherOverseerWouldGrowItsScopeAndIsRefused() async throws {
        let fixture = Fixture()
        let overseer = UUID(), other = UUID(), a = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(other, parent: overseer)
        fixture.provenance.add(a, parent: overseer)
        try fixture.grant(overseer)
        let otherScope = try fixture.grant(other, [.observe])
        let reply = try await fixture.value(
            .adminReparent, caller: overseer, targets: [a], args: ["parent_session_id": .string(other.uuidString)]
        )
        XCTAssertEqual(reply["code"], .string("placement_affects_other_scopes"))
        XCTAssertEqual(reply["affected_scope_count"], .int(1))
        XCTAssertNil(reply["affected_scope_ids"], "other scopes' identities are never disclosed")
        _ = otherScope
        XCTAssertTrue(fixture.structure.placements.isEmpty)
    }

    func testAdoptIsCardedAndStampsTheScope() async throws {
        let fixture = Fixture()
        let overseer = UUID(), outsider = UUID(), second = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(outsider, parent: nil)
        fixture.provenance.add(second, parent: nil)
        let scope = try fixture.grant(overseer)
        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminAdopt, caller: overseer, targets: [outsider, second], key: "adopt-1"
        ) else {
            return XCTFail("adopt always raises a card")
        }
        XCTAssertEqual(card.reason, .adoption)
        XCTAssertEqual(card.items.map(\.sessionID), [outsider, second])
        XCTAssertTrue(fixture.structure.placements.isEmpty, "nothing moves before the user approves")
        XCTAssertNotNil(fixture.runtime.confirmations.approve(confirmationID: card.id))
        let reply = try await fixture.value(
            .adminAdopt, caller: overseer, targets: [outsider, second], key: "adopt-1", confirmation: card.id
        )
        XCTAssertEqual(items(reply)[outsider.uuidString]?["result"], .string("moved"))
        XCTAssertEqual(items(reply)[second.uuidString]?["result"], .string("moved"), "each item is re-decided on its own")
        XCTAssertEqual(fixture.structure.placements.map(\.session), [outsider, second])
        XCTAssertEqual(Set(fixture.structure.placements.map(\.parent)), [overseer])
        XCTAssertEqual(Set(fixture.structure.placements.compactMap(\.scope)), [scope.id])
    }

    func testAdoptIsRefusedBeforeAnyCardForNestedScopesAndForeignMembership() async throws {
        let fixture = Fixture()
        let overseer = UUID(), nested = UUID(), outsider = UUID(), otherRoot = UUID(), claimed = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(nested, parent: overseer)
        fixture.provenance.add(outsider, parent: nil)
        fixture.provenance.add(otherRoot, parent: nil)
        fixture.provenance.add(claimed, parent: otherRoot)
        try fixture.grant(overseer, DomainDelegationScopeCapability.fullPreset)
        let attenuated = try await fixture.value(.adminAttenuate, caller: overseer, targets: [nested])
        XCTAssertEqual(attenuated["result"], .string("attenuated"))

        let nestedAdopt = try await fixture.value(.adminAdopt, caller: nested, targets: [outsider], key: "n-adopt")
        XCTAssertEqual(nestedAdopt["code"], .string("adopt_requires_user_granted_scope"))

        let otherScope = try fixture.grant(otherRoot, [.observe])
        let foreign = try await fixture.value(.adminAdopt, caller: overseer, targets: [claimed], key: "o-adopt")
        XCTAssertEqual(foreign["code"], .string("placement_affects_other_scopes"))
        XCTAssertEqual(foreign["affected_scope_count"], .int(1))
        _ = otherScope
        XCTAssertTrue(fixture.runtime.confirmations.confirmations.isEmpty, "no card was raised")
    }

    // MARK: - Attenuation

    func testAttenuateIsANoLooserSubsetAndNeedsAMember() async throws {
        let fixture = Fixture()
        let overseer = UUID(), nested = UUID(), outsider = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(nested, parent: overseer)
        fixture.provenance.add(outsider, parent: nil)
        let parent = try fixture.grant(overseer, [.observe, .spawn, .restructure], guardrails: .init(maxLiveSessions: 5))

        let widened = try await fixture.value(
            .adminAttenuate, caller: overseer, targets: [nested], args: ["capabilities": .array([.string("control")])]
        )
        XCTAssertEqual(widened["code"], .string("attenuation_widens_capabilities"))

        let reply = try await fixture.value(
            .adminAttenuate, caller: overseer, targets: [nested], args: ["capabilities": .array([.string("observe")])]
        )
        let scope = try XCTUnwrap(reply["scope"]?.objectValue)
        XCTAssertEqual(scope["parent_scope_id"], .string(parent.id.uuidString))
        XCTAssertEqual(scope["root_session_id"], .string(nested.uuidString))
        let child = try XCTUnwrap(fixture.runtime.liveScopes(grantedTo: nested).single)
        XCTAssertEqual(child.grant.capabilities, [.observe])
        XCTAssertEqual(child.grant.guardrails.maxLiveSessions, 5, "omitted limits are inherited, never loosened")

        guard case .denied = try await fixture.perform(.adminAttenuate, caller: overseer, targets: [outsider]) else {
            return XCTFail("a non-member cannot receive a nested scope")
        }
    }

    // MARK: - Spawn under scope

    func testSpawnAdmissionIsANoOpWithoutASpawnScopeAndEnforcesGuardrails() throws {
        let fixture = Fixture()
        let unscoped = UUID(), observer = UUID(), overseer = UUID(), member = UUID()
        for id in [unscoped, observer, overseer] {
            fixture.provenance.add(id, parent: nil)
        }
        fixture.provenance.add(member, parent: overseer)
        let admit = { (creator: UUID?) in fixture.admit(creator) }
        XCTAssertEqual(admit(unscoped), .unscoped, "agent_run/agent_manage/create_lane are unchanged without a scope")
        XCTAssertEqual(admit(nil), .unscoped)
        try fixture.grant(observer, [.observe])
        guard case let .admitted(observed) = admit(observer) else { return XCTFail("a member is admitted") }
        XCTAssertNil(observed.stampScopeID, "a scope without spawn checks guardrails but stamps nothing")
        fixture.runtime.release(observed.reservation)

        let scope = try fixture.grant(overseer, [.spawn, .observe], guardrails: .init(maxLiveSessions: 2))
        XCTAssertEqual(admit(overseer), .denied(.guardrailExceeded(guardrail: .maxLiveSessions, limit: 2, current: 2)))
        fixture.provenance.add(member, parent: overseer, live: false)
        guard case let .admitted(admission) = admit(overseer) else { return XCTFail("room under the limit admits") }
        XCTAssertEqual(admission.stampScopeID, scope.id)
        XCTAssertEqual(admission.creatorSessionID, overseer)
        XCTAssertTrue(
            DelegationSpawnAdmission.error(for: .guardrailExceeded(guardrail: .maxDepth, limit: 1, current: 2))
                .localizedDescription.contains("scope_guardrail_exceeded")
        )
    }

    func testNestedSpawnCountsDepthAgainstEveryAncestorScope() async throws {
        let fixture = Fixture()
        let overseer = UUID(), nested = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(nested, parent: overseer)
        try fixture.grant(overseer, [.spawn, .observe], guardrails: .init(maxDepth: 1))
        let attenuated = try await fixture.value(.adminAttenuate, caller: overseer, targets: [nested])
        XCTAssertEqual(attenuated["result"], .string("attenuated"))
        XCTAssertEqual(fixture.admit(nested), .denied(.guardrailExceeded(guardrail: .maxDepth, limit: 1, current: 2)))
    }

    // MARK: - Lifecycle

    func testSetModelAndEffortUseTheScopeLeaseAsTheFinalFence() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        let scope = try fixture.grant(overseer)
        let model = try await fixture.value(
            .adminSetModel, caller: overseer, targets: [member], args: ["model_id": .string("claudeCode:opus")]
        )
        XCTAssertEqual(items(model)[member.uuidString]?["result"], .string("applied"))
        XCTAssertEqual(fixture.structure.modelCalls.single?.1, "claudeCode:opus")
        XCTAssertEqual(fixture.structure.lastAuthorization?(), true)
        let effort = try await fixture.value(.adminSetEffort, caller: overseer, targets: [member], args: ["effort": .string("bogus")])
        XCTAssertEqual(items(effort)[member.uuidString]?["code"], .string("invalid_value"))

        // Control over oneself is never delegated.
        guard case .denied = try await fixture.perform(
            .adminSetModel, caller: overseer, targets: [overseer], args: ["model_id": .string("x:y")]
        ) else {
            return XCTFail("self-target control is refused")
        }
        fixture.runtime.revoke(scopeID: scope.id)
        XCTAssertEqual(fixture.structure.lastAuthorization?(), false, "a revoked scope cannot commit a late model change")
    }

    func testForkDepthUsesCallerPlacementRatherThanTranscriptSource() async throws {
        let fixture = Fixture()
        let caller = UUID(), source = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(source, parent: caller)
        try fixture.grant(caller, guardrails: .init(maxDepth: 1))
        let reply = try await fixture.value(.adminFork, caller: caller, targets: [source], key: "depth-one")
        XCTAssertEqual(reply["result"], .string("forked"))
        XCTAssertEqual(fixture.structure.forkCalls, [source])
        XCTAssertEqual(fixture.provenance.sessions[fixture.structure.nextFork]?.effectiveOrganizationalParentID, caller)

        let tooDeep = Fixture()
        let ancestor = UUID()
        tooDeep.provenance.add(ancestor, parent: nil)
        tooDeep.provenance.add(caller, parent: ancestor)
        tooDeep.provenance.add(source, parent: caller)
        let parent = try tooDeep.grant(ancestor, guardrails: .init(maxDepth: 1))
        let proof = try XCTUnwrap(tooDeep.projector.membershipProof(for: caller, in: parent.grant))
        _ = try tooDeep.runtime.attenuate(
            parentScopeID: parent.id, presentedGeneration: parent.generation, caller: .agentSession(ancestor),
            newGranteeSessionID: caller, newGranteeMemberships: [proof], capabilities: [.spawn], guardrails: parent.grant.guardrails
        ).get()
        let refused = try await tooDeep.value(.adminFork, caller: caller, targets: [source], key: "depth-two")
        XCTAssertEqual(refused["guardrail"], .string("max_depth"))
        XCTAssertTrue(tooDeep.structure.forkCalls.isEmpty)
    }

    func testForkIsIdempotentJoinsTheScopeAndHonorsGuardrails() async throws {
        let fixture = Fixture()
        let overseer = UUID(), a = UUID(), b = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(a, parent: overseer)
        fixture.provenance.add(b, parent: overseer, live: false)
        let scope = try fixture.grant(overseer, guardrails: .init(maxLiveSessions: 4))
        let forkID = fixture.structure.nextFork

        let first = try await fixture.value(.adminFork, caller: overseer, targets: [a], key: "fork-1")
        XCTAssertEqual(first["forked_session_id"], .string(forkID.uuidString))
        XCTAssertEqual(first["joined_scope"], .bool(true))
        XCTAssertEqual(fixture.structure.placements.single?.parent, overseer)
        XCTAssertEqual(fixture.structure.placements.single?.scope, scope.id)

        let replay = try await fixture.value(.adminFork, caller: overseer, targets: [a], key: "fork-1")
        XCTAssertEqual(replay["result"], .string("replayed"))
        XCTAssertEqual(fixture.structure.forkCalls, [a])
        let conflict = try await fixture.value(.adminFork, caller: overseer, targets: [b], key: "fork-1")
        XCTAssertEqual(conflict["result"], .string("idempotency_conflict"))
        do {
            _ = try await fixture.perform(.adminFork, caller: overseer, targets: [b])
            XCTFail("fork requires an idempotency key")
        } catch {}

        // The overseer, a, the fork, and now b are live: a fifth would exceed the limit of four.
        fixture.provenance.add(b, parent: overseer, live: true)
        let limited = try await fixture.value(.adminFork, caller: overseer, targets: [a], key: "fork-2")
        XCTAssertEqual(limited["code"], .string("scope_guardrail_exceeded"))
        XCTAssertEqual(limited["guardrail"], .string("max_live_sessions"))
    }

    func testForkPartialPersistenceReceiptsReplayWithoutCreatingAnotherSession() async throws {
        for failure in ["first_save", "placement", "placement_save"] {
            let fixture = Fixture()
            let overseer = UUID(), source = UUID()
            fixture.provenance.add(overseer, parent: nil)
            fixture.provenance.add(source, parent: overseer)
            try fixture.grant(overseer)
            let forked = fixture.structure.nextFork
            if failure == "first_save" { fixture.structure.forkPersistenceFails = true }
            if failure == "placement" { fixture.structure.placementFailures.insert(forked) }
            if failure == "placement_save" { fixture.structure.placementPersistenceFailures.insert(forked) }
            let first = try await fixture.value(.adminFork, caller: overseer, targets: [source], key: "partial-fork")
            XCTAssertEqual(first["result"], .string("partial"))
            XCTAssertEqual(first["forked_session_id"], .string(forked.uuidString))
            XCTAssertEqual(first["changed_count"], .int(1))
            XCTAssertEqual(first["joined_scope"], .bool(failure == "placement_save"))
            XCTAssertEqual(first["code"], .string(failure == "placement" ? "placement_failed" : "persist_failed"))
            let replay = try await fixture.value(.adminFork, caller: overseer, targets: [source], key: "partial-fork")
            XCTAssertEqual(replay["result"], .string("replayed"))
            XCTAssertEqual(replay["forked_session_id"], first["forked_session_id"])
            XCTAssertEqual(replay["code"], first["code"])
            XCTAssertEqual(replay["joined_scope"], first["joined_scope"])
            XCTAssertEqual(replay["changed_count"], .int(0))
            XCTAssertEqual(fixture.structure.forkCalls, [source])
            XCTAssertNotNil(fixture.provenance.sessions[forked])
        }
    }

    func testForkRechecksScopeAndMembershipAfterPreparation() async throws {
        for revokeScope in [true, false] {
            let fixture = Fixture()
            let overseer = UUID(), source = UUID()
            fixture.provenance.add(overseer, parent: nil)
            fixture.provenance.add(source, parent: overseer)
            let scope = try fixture.grant(overseer)
            fixture.structure.onForkPreparation = {
                if revokeScope {
                    fixture.runtime.revoke(scopeID: scope.id)
                } else {
                    fixture.provenance.add(source, parent: UUID())
                }
            }
            let result = try await fixture.value(.adminFork, caller: overseer, targets: [source], key: "fork-raced")
            XCTAssertEqual(items(result)[source.uuidString]?["code"], .string("scope_revoked"))
            XCTAssertTrue(fixture.structure.forkCalls.isEmpty)
            XCTAssertTrue(fixture.structure.placements.isEmpty)
            XCTAssertNil(fixture.provenance.sessions[fixture.structure.nextFork])
        }
    }

    func testWorktreeBindEnforcesLimitAndDeduplicatesSharedAndReplacedIdentities() async throws {
        let fixture = Fixture()
        let caller = UUID(), a = UUID(), b = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(a, parent: caller, worktrees: ["old"])
        fixture.provenance.add(b, parent: caller)
        fixture.worktrees.bound[a] = [WorktreeHost.summary("old")]
        try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        let replacement = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [a], args: ["worktree": .string("new")])
        XCTAssertEqual(items(replacement)[a.uuidString]?["result"], .string("bound"), "Replacing the only binding has no count growth")
        let shared = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [b], args: ["worktree": .string("new")])
        XCTAssertEqual(items(shared)[b.uuidString]?["result"], .string("bound"), "Shared worktree identities count once")
        let denied = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [a], args: ["worktree": .string("third")])
        XCTAssertEqual(items(denied)[a.uuidString]?["code"], .string("scope_guardrail_exceeded"))
        XCTAssertEqual(fixture.worktrees.bound[a]?.map(\.worktreeID), ["new"], "The other member keeps new counted")

        let zero = Fixture()
        let overseer = UUID(), target = UUID()
        zero.provenance.add(overseer, parent: nil)
        zero.provenance.add(target, parent: overseer)
        try zero.grant(overseer, guardrails: .init(maxWorktrees: 0))
        let blocked = try await zero.value(.adminWorktreeBind, caller: overseer, targets: [target], args: ["worktree": .string("external")])
        XCTAssertEqual(items(blocked)[target.uuidString]?["guardrail"], .string("max_worktrees"))
        XCTAssertTrue(zero.worktrees.bindCalls.isEmpty)
    }

    func testWorktreeReplacementCountsTheSameSessionsBindingRetainedInAnotherWindow() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller, worktrees: ["old"])
        fixture.worktrees.bound[target] = [WorktreeHost.summary("old")]
        fixture.worktrees.retainedBindingsBySession[target] = ["old"]
        try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))

        let denied = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [target], args: ["worktree": .string("new")])
        XCTAssertEqual(items(denied)[target.uuidString]?["code"], .string("scope_guardrail_exceeded"))
        XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty)
        XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["old"])
    }

    func testConcurrentBindsReserveDistinctIdentitiesAndShareTheSameIdentity() async throws {
        for sameIdentity in [false, true] {
            let fixture = Fixture()
            let caller = UUID(), a = UUID(), b = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(a, parent: caller)
            fixture.provenance.add(b, parent: caller)
            let scope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
            let gate = BindGate()
            fixture.worktrees.afterBindAdmission = { target, _ in if target == a { await gate.pause() } }
            let first = Task { try await fixture.value(.adminWorktreeBind, caller: caller, targets: [a], args: ["worktree": .string("one")]) }
            await gate.waitUntilPaused()
            let second = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [b], args: ["worktree": .string(sameIdentity ? "one" : "two")])
            XCTAssertEqual(items(second)[b.uuidString]?["result"], .string(sameIdentity ? "bound" : "not_applied"))
            let creation = try await fixture.value(.adminWorktreeCreate, caller: caller, targets: [b])
            XCTAssertEqual(creation["code"], .string("scope_guardrail_exceeded"), "Creation sees a pending bind without double-charging an already-published shared identity")
            gate.resume()
            _ = try await first.value
            let usage = fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil)
            XCTAssertEqual(usage.worktreeCount, 1)
            XCTAssertEqual(fixture.runtime.usageIncludingReservations(usage).worktreeCount, 1, "All binding reservations settle")
        }
    }

    func testCreateAndBindAtTheLimitTransfersReservationToOwnedIdentity() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let scope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        let reply = try await fixture.value(.adminWorktreeCreate, caller: caller, targets: [target], args: ["bind": .bool(true)])
        XCTAssertEqual(reply["binding"]?.objectValue?["result"], .string("bound"))
        XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["wt-1"])
        let usage = fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil)
        XCTAssertEqual(usage.worktreeCount, 1)
        XCTAssertEqual(fixture.runtime.usageIncludingReservations(usage).worktreeCount, 1)
    }

    func testDeferredBindChecksFreshUsageAndFailedPersistenceKeepsCommittedOwnership() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let scope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        fixture.worktrees.idle[target] = false
        _ = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [target], args: ["worktree": .string("later"), "apply": .string("next_boundary")])
        _ = try await fixture.value(.adminWorktreeCreate, caller: caller, targets: [target])
        fixture.worktrees.becomeIdle(target)
        await fixture.worktreeHandler.settleDeferredBinds()
        guard case .failed? = fixture.worktreeHandler.deferredOutcomes[target] else { return XCTFail("Fresh owned usage must refuse the deferred binding") }
        XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty)

        fixture.ownership.markReleased([WorktreeHost.summary("wt-1")], bySessionID: caller, at: Date())
        fixture.worktrees.failPersistenceAfterBind = true
        let reply = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [target], args: ["worktree": .string("wt-1")])
        XCTAssertEqual(items(reply)[target.uuidString]?["code"], .string("bind_failed"))
        XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["wt-1"])
        XCTAssertNil(fixture.ownership.record(worktreeID: "wt-1")?.releasedAt, "Ownership reactivates with publication, even if its later disk flush fails")
        let usage = fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil)
        XCTAssertEqual(fixture.runtime.usageIncludingReservations(usage).worktreeCount, 1)
    }

    func testBindingRejectsOwnershipPublishedBetweenCreatorLookupAndUsageProof() throws {
        let fixture = Fixture()
        let original = UUID(), caller = UUID(), target = UUID()
        fixture.provenance.add(original, parent: nil)
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let creatorScope = try fixture.grant(original, guardrails: .init(maxWorktrees: 0))
        let targetScope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        let ownership = fixture.ownership
        var projector = fixture.projector
        // Publish the previously unknown release at the exact point where the target's
        // worktree usage is read, after the lookup of reactivated creators.
        projector.ownedUnreleasedWorktreeIDs = { members in
            if ownership.record(worktreeID: "released") == nil {
                ownership.record(WorktreeOwnershipRecord(
                    worktreeID: "released", path: "/managed/released", createdBySessionID: original,
                    delegationScopeID: creatorScope.id, createdAt: Date(), releasedAt: Date()
                ))
            }
            return ownership.ownedUnreleasedWorktreeIDs(createdBy: members)
        }
        func admit() throws -> [DelegationScopeReservation] {
            try fixture.runtime.authorization.admitWorktreeBinding(
                ["released"], target: target, scope: targetScope,
                census: .init(bound: [:], retainedTargetIDs: [], ownership: ownership), projector: projector
            )
        }
        XCTAssertThrowsError(try admit()) { error in
            guard case SessionAdminHostError.usageEvidenceUnavailable = error else { return XCTFail("Unexpected refusal: \(error)") }
        }
        XCTAssertNotNil(ownership.record(worktreeID: "released")?.releasedAt)
        let usage = fixture.projector.usage(of: targetScope.grant, spawnParentSessionID: nil)
        XCTAssertEqual(fixture.runtime.usageIncludingReservations(usage).worktreeCount, 0)
        XCTAssertThrowsError(try admit()) { error in
            guard case SessionAdminHostError.guardrailExceeded(limit: 0, current: 0) = error else {
                return XCTFail("Fresh accounting must enforce the original creator's quota: \(error)")
            }
        }
    }

    func testBindingCannotExcludeALimitedCreatorBeforeOwnershipIsReady() async throws {
        let fixture = Fixture(useProductionProjector: true)
        let original = UUID(), caller = UUID(), target = UUID()
        fixture.provenance.add(original, parent: nil)
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let scope = try fixture.grant(caller)
        func admit(_ id: String = "unknown") throws -> [DelegationScopeReservation] {
            try fixture.runtime.authorization.admitWorktreeBinding(
                [id], target: target, scope: scope,
                census: .init(bound: [:], retainedTargetIDs: [], ownership: fixture.ownership), projector: fixture.projector
            )
        }
        XCTAssertTrue(try admit().isEmpty, "No quota anywhere requires no ownership proof")
        try fixture.grant(original, guardrails: .init(maxWorktrees: 0))
        XCTAssertThrowsError(try admit()) { error in
            guard case SessionAdminHostError.usageEvidenceUnavailable = error else { return XCTFail("Unexpected refusal: \(error)") }
        }
        fixture.ownership.record(WorktreeOwnershipRecord(
            worktreeID: "new", path: "/new", createdBySessionID: caller, delegationScopeID: scope.id, createdAt: Date()
        ))
        XCTAssertTrue(try admit("new").isEmpty, "A creation with a known creator is independent of the other tree")
        await fixture.ownership.bootstrapProduction(mode: .suppressed)
        XCTAssertTrue(try admit().isEmpty, "Ready ownership excludes a released creator in the other tree")
    }

    func testBindReactivationCannotExceedTheOriginalCreatorsScopeLimit() async throws {
        let fixture = Fixture()
        let original = UUID(), caller = UUID(), target = UUID()
        fixture.provenance.add(original, parent: nil)
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        let originalScope = try fixture.grant(original, guardrails: .init(maxWorktrees: 0))
        try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
        fixture.ownership.recordCreation(
            .init(worktreeID: "released", repositoryID: "repo", repoRootPath: "/repo", path: "/managed/released", branch: nil, isPrunable: false),
            createdBySessionID: original, delegationScopeID: originalScope.id, at: Date()
        )
        fixture.ownership.markReleased([WorktreeHost.summary("released")], bySessionID: original, at: Date())
        let reply = try await fixture.value(.adminWorktreeBind, caller: caller, targets: [target], args: ["worktree": .string("released")])
        XCTAssertEqual(items(reply)[target.uuidString]?["code"], .string("scope_guardrail_exceeded"))
        XCTAssertNotNil(fixture.ownership.record(worktreeID: "released")?.releasedAt)
        XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty)
    }

    func testWorktreeCreationRechecksLeaseAndTargetMembershipAtTheFinalFence() async throws {
        for revoke in [true, false] {
            let fixture = Fixture()
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            let scope = try fixture.grant(caller, guardrails: .init(maxWorktrees: 1))
            fixture.worktrees.beforeCreateCommit = {
                await Task.yield()
                if revoke { fixture.runtime.revoke(scopeID: scope.id) }
                else { fixture.provenance.add(target, parent: nil) }
            }
            let reply = try await fixture.value(.adminWorktreeCreate, caller: caller, targets: [target])
            XCTAssertEqual(items(reply)[target.uuidString]?["code"], .string("scope_revoked"))
            XCTAssertTrue(fixture.worktrees.created.isEmpty)
            XCTAssertTrue(fixture.ownership.records.isEmpty)
            let usage = fixture.projector.usage(of: scope.grant, spawnParentSessionID: nil)
            XCTAssertEqual(fixture.runtime.usageIncludingReservations(usage).worktreeCount, 0)
        }
    }

    func testProductionGitCreationFenceRunsAfterPreparationAndDeniesBeforeGitAdd() async throws {
        let repository = try ReviewGitRepositoryFixture(name: "SessionAdminCreationFence")
        defer { repository.cleanup() }
        let source = try repository.makeRepository(named: "source", files: ["README.md": "fixture\n"])
        let destination = repository.sandbox.appendingPathComponent("denied")
        let service = GitService()
        let fence = CreationFence()
        await service.setWorktreeMutationLockAcquiredHandlerForTesting { _ in
            await MainActor.run { fence.preparatoryQueueFinished = true }
        }
        do {
            _ = try await service.createWorktreeWithResult(
                request: .init(path: destination, branch: "denied-branch", cloneTrackedCheckout: false),
                at: source, beforeCommit: { try await fence.deny() }
            )
            XCTFail("Authority lost during preparation must refuse the actual Git creation")
        } catch {
            XCTAssertEqual(error as? SessionAdminHostError, .authorityEnded)
        }
        XCTAssertEqual(fence.calls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let refs = try repository.runGit(["for-each-ref", "--format=%(refname)", "refs/heads/denied-branch"], at: source)
        XCTAssertEqual(refs.trimmingCharacters(in: .whitespacesAndNewlines), "")
        let worktrees = try repository.runGit(["worktree", "list", "--porcelain"], at: source)
        XCTAssertFalse(worktrees.contains(destination.path))
    }

    func testWorktreeQuotaRefusesBeforeOwnershipBootstrap() async throws {
        try await assertWorktreeQuotaRefusesUnknownOwnership(blocked: false)
    }

    func testWorktreeQuotaRefusesBlockedOwnershipLoad() async throws {
        try await assertWorktreeQuotaRefusesUnknownOwnership(blocked: true)
    }

    func testSessionQuotasRemainAvailableBeforeOwnershipBootstrap() async throws {
        try await assertSessionQuotasWithUnavailableOwnership(blocked: false)
    }

    func testSessionQuotasRemainAvailableWithBlockedOwnership() async throws {
        try await assertSessionQuotasWithUnavailableOwnership(blocked: true)
    }

    func testAdoptionWithoutWorktreeLimitBeforeOwnershipBootstrap() async throws {
        try await assertAdoptionWithUnavailableOwnership(blocked: false)
    }

    func testAdoptionWithoutWorktreeLimitWithBlockedOwnership() async throws {
        try await assertAdoptionWithUnavailableOwnership(blocked: true)
    }

    func testWorktreeCreateRecordsOwnershipAndCountsTowardMaxWorktrees() async throws {
        let fixture = Fixture()
        let overseer = UUID(), member = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(member, parent: overseer)
        let scope = try fixture.grant(overseer, guardrails: .init(maxWorktrees: 1))
        let created = try await fixture.value(
            .adminWorktreeCreate, caller: overseer, targets: [member], args: ["branch": .string("feature")]
        )
        XCTAssertEqual(created["result"], .string("created"))
        let record = try XCTUnwrap(fixture.ownership.record(worktreeID: "wt-1"))
        XCTAssertEqual(record.createdBySessionID, overseer)
        XCTAssertEqual(record.delegationScopeID, scope.id)
        XCTAssertNil(record.releasedAt)

        let second = try await fixture.value(.adminWorktreeCreate, caller: overseer, targets: [member])
        XCTAssertEqual(second["code"], .string("scope_guardrail_exceeded"))
        XCTAssertEqual(second["guardrail"], .string("max_worktrees"))
        XCTAssertEqual(fixture.worktrees.created.count, 1, "an unbound owned worktree still counts")
    }

    func testDeferredBindAppliesAtTheNextIdleBoundaryAndRespectsRevocation() async throws {
        let fixture = Fixture()
        let overseer = UUID(), busy = UUID(), revokedTarget = UUID()
        fixture.provenance.add(overseer, parent: nil)
        fixture.provenance.add(busy, parent: overseer)
        fixture.provenance.add(revokedTarget, parent: overseer)
        let scope = try fixture.grant(overseer)
        fixture.worktrees.idle[busy] = false

        let immediate = try await fixture.value(.adminWorktreeBind, caller: overseer, targets: [busy], args: ["worktree": .string("w1")])
        XCTAssertEqual(items(immediate)[busy.uuidString]?["code"], .string("target_busy"))

        let queued = try await fixture.value(
            .adminWorktreeBind, caller: overseer, targets: [busy],
            args: ["worktree": .string("w1"), "apply": .string("next_boundary")]
        )
        XCTAssertEqual(items(queued)[busy.uuidString]?["result"], .string("queued"))
        XCTAssertTrue(fixture.worktrees.bindCalls.isEmpty)
        XCTAssertNotNil(fixture.worktreeHandler.pendingBinds[busy])
        fixture.worktrees.becomeIdle(busy)
        await fixture.worktreeHandler.settleDeferredBinds()
        XCTAssertEqual(fixture.worktrees.bindCalls.map(\.0), [busy])
        XCTAssertEqual(fixture.worktreeHandler.deferredOutcomes[busy], .applied(worktreeID: "w1"))

        fixture.worktrees.idle[revokedTarget] = false
        _ = try await fixture.value(
            .adminWorktreeBind, caller: overseer, targets: [revokedTarget],
            args: ["worktree": .string("w2"), "apply": .string("next_boundary")]
        )
        fixture.runtime.revoke(scopeID: scope.id)
        fixture.worktrees.becomeIdle(revokedTarget)
        await fixture.worktreeHandler.settleDeferredBinds()
        XCTAssertEqual(fixture.worktreeHandler.deferredOutcomes[revokedTarget], .revoked)
        XCTAssertEqual(fixture.worktrees.bindCalls.count, 1, "a revoked scope never applies a queued bind")
    }

    func testWorktreeReleaseRefusesBindingsChangedSinceCardOrInsideTransition() async throws {
        for duringTransition in [false, true] {
            let fixture = Fixture()
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            try fixture.grant(caller)
            fixture.worktrees.bound[target] = [WorktreeHost.summary("approved")]
            guard case let .pendingConfirmation(card, _) = try await fixture.perform(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-stale"
            ) else { return XCTFail("missing card") }
            XCTAssertEqual(card.items.first?.worktreeIDs, ["approved"])
            _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
            if duringTransition {
                fixture.worktrees.beforeWrite = { fixture.worktrees.bound[target] = [WorktreeHost.summary("replacement")] }
            } else {
                fixture.worktrees.bound[target] = [WorktreeHost.summary("replacement")]
            }
            let reply = try await fixture.value(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-stale", confirmation: card.id
            )
            XCTAssertTrue(codes(reply).contains("worktree_binding_changed"))
            XCTAssertTrue(fixture.worktrees.unbindCalls.isEmpty)
            XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["replacement"])
            XCTAssertNil(fixture.ownership.record(worktreeID: "replacement")?.releasedAt)
            XCTAssertNil(fixture.ownership.record(worktreeID: "approved")?.releasedAt)
            XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .approved)
        }
    }

    func testWorktreeReleaseKeepsOriginalApprovalForLaterBatchItems() async throws {
        let fixture = Fixture()
        let caller = UUID(), first = UUID(), second = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(first, parent: caller)
        fixture.provenance.add(second, parent: caller)
        try fixture.grant(caller)
        fixture.worktrees.bound[first] = [WorktreeHost.summary("first")]
        fixture.worktrees.bound[second] = [WorktreeHost.summary("second-approved")]
        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminWorktreeRelease, caller: caller, targets: [first, second], key: "release-batch"
        ) else { return XCTFail("missing card") }
        _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
        fixture.worktrees.beforeWrite = { fixture.worktrees.bound[second] = [WorktreeHost.summary("second-replacement")] }
        let reply = try await fixture.value(
            .adminWorktreeRelease, caller: caller, targets: [first, second], key: "release-batch", confirmation: card.id
        )
        XCTAssertEqual(fixture.worktrees.unbindCalls, [first])
        XCTAssertEqual(items(reply)[second.uuidString]?["code"], .string("worktree_binding_changed"))
        XCTAssertNotNil(fixture.ownership.record(worktreeID: "first")?.releasedAt)
        XCTAssertNil(fixture.ownership.record(worktreeID: "second-replacement")?.releasedAt)
        XCTAssertEqual(fixture.worktrees.bound[second]?.map(\.worktreeID), ["second-replacement"])
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .consumed, "The committed first item makes this approval single-use")
    }

    func testWorktreeReleaseCardShowsAndReleasesOnlyExplicitSelection() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        try fixture.grant(caller)
        fixture.worktrees.bound[target] = [WorktreeHost.summary("selected"), WorktreeHost.summary("not-selected")]
        let args: [String: Value] = ["worktree_id": .string("selected")]
        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminWorktreeRelease, caller: caller, targets: [target], args: args, key: "release-selected"
        ) else { return XCTFail("missing card") }
        XCTAssertEqual(card.items.first?.worktreeIDs, ["selected"])
        XCTAssertFalse(card.items.first?.effect.contains("not-selected") ?? true)
        _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
        fixture.worktrees.bound[target] = [WorktreeHost.summary("selected"), WorktreeHost.summary("new-unselected")]
        let reply = try await fixture.value(
            .adminWorktreeRelease, caller: caller, targets: [target], args: args, key: "release-selected", confirmation: card.id
        )
        XCTAssertEqual(items(reply)[target.uuidString]?["result"], .string("released"))
        XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["new-unselected"])
        XCTAssertNotNil(fixture.ownership.record(worktreeID: "selected")?.releasedAt)
        XCTAssertNil(fixture.ownership.record(worktreeID: "new-unselected")?.releasedAt)
    }

    func testWhollyRefusedWorktreeReleaseKeepsApprovalForIdleRetry() async throws {
        let fixture = Fixture()
        let caller = UUID(), target = UUID()
        fixture.provenance.add(caller, parent: nil)
        fixture.provenance.add(target, parent: caller)
        try fixture.grant(caller)
        fixture.worktrees.bound[target] = [WorktreeHost.summary("approved")]
        fixture.worktrees.idle[target] = false
        guard case let .pendingConfirmation(card, _) = try await fixture.perform(
            .adminWorktreeRelease, caller: caller, targets: [target], key: "release-busy"
        ) else { return XCTFail("missing card") }
        _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
        let refused = try await fixture.value(
            .adminWorktreeRelease, caller: caller, targets: [target], key: "release-busy", confirmation: card.id
        )
        XCTAssertEqual(refused["result"], .string("not_applied"))
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .approved)
        XCTAssertTrue(fixture.worktrees.unbindCalls.isEmpty)
        fixture.worktrees.idle[target] = true
        let retry = try await fixture.value(
            .adminWorktreeRelease, caller: caller, targets: [target], key: "release-busy", confirmation: card.id
        )
        XCTAssertEqual(retry["result"], .string("applied"))
        XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .consumed)
        XCTAssertEqual(fixture.worktrees.unbindCalls, [target])
    }

    func testCommittedReleaseWithFailedCompletionConsumesApprovalAndMarksStale() async throws {
        // A save failure, a post-save check, a run that started during the save, a late authority
        // check and cancellation all arrive after publication: none may read as a pre-commit refusal.
        let lateErrors: [any Error] = [
            SessionAdminHostError.invalid("test_persistence_failure"), SessionAdminHostError.notIdle,
            SessionAdminHostError.authorityEnded, CancellationError()
        ]
        for lateError in lateErrors {
            let fixture = Fixture()
            let caller = UUID(), target = UUID()
            fixture.provenance.add(caller, parent: nil)
            fixture.provenance.add(target, parent: caller)
            try fixture.grant(caller)
            fixture.worktrees.bound[target] = [WorktreeHost.summary("w1")]
            guard case let .pendingConfirmation(card, _) = try await fixture.perform(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-save-fails"
            ) else { return XCTFail("missing card") }
            _ = fixture.runtime.confirmations.approve(confirmationID: card.id)
            fixture.worktrees.unbindErrorAfterPublication = lateError
            let reply = try await fixture.value(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-save-fails", confirmation: card.id
            )
            let label = "\(lateError)"
            XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), [], label)
            XCTAssertEqual(reply["result"], .string("partial"), label)
            XCTAssertEqual(reply[AgentSessionAdminRendering.committedChangesKey], .bool(true), label)
            let item = items(reply)[target.uuidString]
            XCTAssertEqual(item?["code"], .string("unbind_failed"), label)
            XCTAssertEqual(item?["subreason"], .string("completion_failed"), label)
            XCTAssertEqual(item?["worktree_ids"], .array([.string("w1")]), label)
            XCTAssertEqual(item?[AgentSessionAdminRendering.committedChangesKey], .bool(true), label)
            XCTAssertEqual(item?["retryable"], .bool(false), label)
            XCTAssertTrue(item?["detail"]?.stringValue?.contains("committed") ?? false, label)
            XCTAssertNotNil(fixture.ownership.record(worktreeID: "w1")?.releasedAt, "The committed release keeps its stale mark: \(label)")
            XCTAssertEqual(fixture.runtime.confirmations.confirmations[card.id]?.state, .consumed, label)

            // Rebinding the same worktree must not revive the already-used approval.
            fixture.worktrees.unbindErrorAfterPublication = nil
            fixture.worktrees.bound[target] = [WorktreeHost.summary("w1")]
            let replay = try await fixture.value(
                .adminWorktreeRelease, caller: caller, targets: [target], key: "release-save-fails", confirmation: card.id
            )
            XCTAssertEqual(replay["result"], .string("denied"), label)
            XCTAssertEqual(fixture.worktrees.unbindCalls, [target], "A consumed approval cannot release W1 again: \(label)")
            XCTAssertEqual(fixture.worktrees.bound[target]?.map(\.worktreeID), ["w1"], label)
        }
    }
}
