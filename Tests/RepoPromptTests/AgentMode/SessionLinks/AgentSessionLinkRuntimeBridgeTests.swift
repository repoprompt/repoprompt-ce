import AppKit
import Combine
import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptMCPToolOutput
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptPersistence
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

/// Fails exactly the first continuity commit with the store's documented retryable admission error.
private final class OneShotContinuityWriterBusy: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    var didFire: Bool {
        lock.withLock { fired }
    }

    func beforeCommit() throws {
        let shouldThrow = lock.withLock {
            defer { fired = true }
            return !fired
        }
        if shouldThrow { throw OverseerContinuityError.writerBusy }
    }
}

/// Cross-window lifecycle bridge: synchronous first-link seeding, activation-time observation
/// ownership, serialized publication, and eager plus lazy revocation.
///
/// The bridge talks to the real `DomainAgentSessionLinkAuthority` through a fake endpoint host, so
/// two-window add/revoke/status flows are deterministic without constructing windows.
@MainActor
final class AgentSessionLinkRuntimeBridgeTests: XCTestCase {
    private var laneIntentStores: [URL: AgentSessionOversightIntentStore] = [:]

    override func setUp() {
        super.setUp()
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
    }

    func testComputerUseOrdinaryStopBlocksLinkAuthorityUntilRetirementCompletes() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture()
        let viewModel = AgentModeViewModel(
            testWindowID: 1, testWorkspacePath: FileManager.default.temporaryDirectory.path,
            shouldManageCodexTooling: false,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Stop must not install a controller") }
        )
        let workspace = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel, tabID: fixture.target.tabID, name: "Stop ownership barrier"
        )
        let session = viewModel.session(for: fixture.target.tabID)
        session.selectedAgent = .codexExec
        session.hasLoadedPersistedState = true
        session.runState = .running
        session.beginRunAttempt(source: "armed-stop-test")
        let controller = WedgeFakeCodexController(
            runID: AgentModeProcessRunIdentity.startFreshProcessRun(for: session), responses: []
        )
        let gate = TestReleaseFence(name: "ordinary Stop companion retirement before Link")
        controller.shutdownGate = gate
        session.codexController = controller
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
        session.codexConversationID = "armed-thread"
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        let coordinator = viewModel.test_codexCoordinator
        await coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "armed-turn"), session: session, sourceController: controller)
        addTeardownBlock { @MainActor in
            gate.release()
            await coordinator.shutdownCodexSession(session)
            withExtendedLifetime(workspace) {}
        }
        await viewModel.cancelAgentRun(tabID: session.tabID)
        let entered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered)
        XCTAssertNil(session.codexController)
        XCTAssertNil(session.codexControllerFeatureState)
        XCTAssertNotNil(session.pendingCodexComputerUseActivation, "Per-chat arming survives ordinary Stop")
        var retirementBegan = false
        var retirementCompleted = false
        fixture.host.beforeActivation = { endpoint in
            guard endpoint == fixture.target.domainEndpoint else { return }
            retirementBegan = true
            await coordinator.awaitCodexComputerUseRetirement(for: session.tabID)
            retirementCompleted = true
        }
        let acquisition = Task { await addLink(fixture) }
        addTeardownBlock { @MainActor in
            gate.release()
            _ = await acquisition.value
        }
        try await AsyncTestWait.waitUntil("Link acquisition joins retirement", timeout: 4) { retirementBegan }
        XCTAssertFalse(retirementCompleted)
        let linkedWhileRetiring = await fixture.authority.hasActiveLink(endpoint: fixture.target.domainEndpoint)
        XCTAssertFalse(linkedWhileRetiring, "Authority must not publish before the armed controller stops")
        gate.release()
        guard case .added = await acquisition.value else { return XCTFail("Link acquisition must complete after retirement") }
        XCTAssertTrue(retirementCompleted)
        XCTAssertTrue(session.isCodexComputerUseArmed)
        let linkedAfterRetirement = await fixture.authority.hasActiveLink(endpoint: fixture.target.domainEndpoint)
        XCTAssertTrue(linkedAfterRetirement)
        XCTAssertEqual(controller.shutdownCount, 1)
        XCTAssertEqual(controller.interruptedTurnIDs, ["armed-turn"])
    }

    func testLinkedChatCanArmAndLinkUnlinkPreserveConsent() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture()
        let vm = AgentModeViewModel(
            testWindowID: 1, testWorkspacePath: FileManager.default.temporaryDirectory.path,
            shouldManageCodexTooling: false,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Arming must not launch") },
            testCodexComputerUseCompanionReady: { true }, testCodexComputerUseReservedEntryExists: { false }
        )
        let workspace = AgentSessionLinkEndpointTestSupport.installWorkspace(on: vm, tabID: fixture.target.tabID, name: "Consent test")
        let session = vm.session(for: fixture.target.tabID)
        session.selectedAgent = .codexExec
        session.runState = .idle
        _ = try installRestoredFixtureBinding(session, in: vm)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: session.tabID)
        fixture.host.beforeActivation = { activating in
            if activating == fixture.target.domainEndpoint { await vm.linkExecutionRuntime.prepareForLinkActivation(endpoint) }
        }
        guard case .added = await addLink(fixture) else { return XCTFail("Link must activate") }
        let armed = await vm.armComputerUseForLocalUser(session: session)
        XCTAssertNil(armed)
        let activation = try XCTUnwrap(session.pendingCodexComputerUseActivation?.id)
        let admitted = await vm.test_codexCoordinator.test_computerUseForNextTurn(session: session)
        XCTAssertTrue(admitted)
        for _ in 0 ..< 2 {
            let currentReference = await linkReference(fixture)
            let reference = try XCTUnwrap(currentReference)
            await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
            XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activation)
            guard case .added = await addLink(fixture) else { return XCTFail("Relink must activate") }
            XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activation)
        }
        await vm.test_codexCoordinator.shutdownCodexSession(session)
        withExtendedLifetime(workspace) {}
    }

    func testBindingInvalidationRetiresInputStateEvenWithoutOversightLinks() async {
        let fixture = makeFixture()
        let endpoint = fixture.observer.domainEndpoint
        let release = fixture.bridge.acceptLocalInput(for: endpoint)
        fixture.host.candidates.removeAll { $0.domainEndpoint == endpoint }
        await fixture.bridge.invalidateBinding(windowID: endpoint.windowID, tabID: endpoint.tabID)
        await release.value // A pending forward must not recreate state after retirement.
        XCTAssertEqual(fixture.bridge.captureWaitInput(for: endpoint).generation, 0)
    }

    func testAttentionCountReadDoesNotAcknowledgeAndLastUnlinkClearsIt() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("link admission failed") }
        let result = await fixture.bridge.requestAttention(
            targetEndpoint: fixture.target.domainEndpoint, observerSessionID: fixture.observer.sessionID
        )
        XCTAssertEqual(result, .accepted(hasWaitingOn: false))
        let before = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.observer.domainEndpoint), 1)
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.observer.domainEndpoint), 1)
        XCTAssertEqual(passiveSnapshot(fixture), before, "reading must not acknowledge, refresh or re-publish")
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.target.domainEndpoint), 0)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let stopped = await fixture.bridge.stopMonitorLink(
            observerSessionID: fixture.observer.sessionID, targetSessionID: fixture.target.sessionID,
            linkID: reference.linkID, generation: reference.generation
        )
        XCTAssertEqual(stopped, .stopped)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.observer.domainEndpoint), 0)
    }

    /// The popover uses this editor and the bridge's payload-free readiness publisher.
    private func makeSessionIDEditor(_ fixture: Fixture) -> AgentMonitorSessionIDEditor {
        let editor = AgentMonitorSessionIDEditor(
            readinessChanges: NotificationCenter.default.publisher(for: .agentSessionLinkCandidatesDidChange)
                .map { _ in () }.eraseToAnyPublisher()
        )
        editor.refresh { raw in
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: raw,
                existingOutboundTargetIDs: []
            )
        }
        return editor
    }

    private func refreshSessionIDEditorForReadiness(_ fixture: Fixture, editor: AgentMonitorSessionIDEditor) async {
        let refreshed = expectation(description: "Readiness refreshes the editor")
        let subscription = editor.$validationMessage.dropFirst().sink { _ in refreshed.fulfill() }
        fixture.bridge.noteCandidateReadinessChanged()
        await fulfillment(of: [refreshed], timeout: 2)
        withExtendedLifetime(subscription) {}
    }

    func testSessionIDEditorRecoversUnchangedInputWhenTargetBecomesReady() async {
        let fixture = makeFixture()
        fixture.host.candidates = [fixture.observer]
        let editor = makeSessionIDEditor(fixture)
        let raw = fixture.target.sessionID.uuidString
        editor.updateIdentifier(raw)
        XCTAssertNil(editor.preview)
        XCTAssertEqual(editor.validationMessage, AgentSessionLinkResolveFailure.notFound.uiMessage)

        fixture.host.candidates.append(makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID, hasLoadedPersistedState: false
        ))
        await refreshSessionIDEditorForReadiness(fixture, editor: editor)
        XCTAssertNil(editor.preview)
        XCTAssertEqual(editor.validationMessage, AgentSessionLinkResolveFailure.loading.uiMessage)

        fixture.host.candidates = [fixture.observer, fixture.target]
        await refreshSessionIDEditorForReadiness(fixture, editor: editor)
        XCTAssertEqual(editor.identifierText, raw)
        XCTAssertEqual(editor.preview?.sessionID, fixture.target.sessionID)
        XCTAssertEqual(editor.preview?.displayName, fixture.target.resolvedDisplayName)
        XCTAssertNil(editor.validationMessage)
        let inventory = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(inventory.items.isEmpty, "Preview recovery must not grant oversight")
        fixture.host.candidates = [fixture.observer]
        await refreshSessionIDEditorForReadiness(fixture, editor: editor)
        XCTAssertNil(editor.preview, "Readiness loss must invalidate a stale successful preview")
    }

    // MARK: - Fake host

    final class FakeEndpointHost: AgentSessionLinkEndpointHost {
        weak var promptViewModel: AgentModeViewModel?
        var beforeActivation: ((DomainAgentSessionLinkEndpointIdentity) async -> Void)?
        func agentSessionLinkWillActivate(_ endpoint: DomainAgentSessionLinkEndpointIdentity) async {
            await beforeActivation?(endpoint)
        }

        var candidates: [AgentSessionLinkEndpointCandidate] = [] {
            didSet {
                candidatesByEndpoint = Dictionary(candidates.map { ($0.domainEndpoint, $0) }, uniquingKeysWith: { first, _ in first })
                candidatesBySession = Dictionary(grouping: candidates, by: \.sessionID)
            }
        }

        private var candidatesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate] = [:]
        private var candidatesBySession: [UUID: [AgentSessionLinkEndpointCandidate]] = [:]
        /// Optional live source for existence/eligibility contract witnesses; ordinary fixtures
        /// retain their indexed value lookups and operation-count semantics.
        var resolveCurrentCandidate: ((AgentSessionLinkEndpointCandidate) -> AgentSessionLinkEndpointCandidate?)?

        private func currentCandidate(_ candidate: AgentSessionLinkEndpointCandidate) -> AgentSessionLinkEndpointCandidate? {
            if let resolveCurrentCandidate { return resolveCurrentCandidate(candidate) }
            return candidate
        }

        var boundedCandidateVisits = 0
        var modelAvailabilityByWindow: [Int: AgentModelCatalog.AvailabilityContext] = [:]
        var beforeModelFence: (() async -> Void)?
        var afterModelFence: (() async -> Void)?
        var modelMutationCount = 0

        func agentSessionLinkModelAvailability(windowID: Int) -> AgentModelCatalog.AvailabilityContext {
            modelAvailabilityByWindow[windowID] ?? .current
        }

        func agentSessionLinkModelCandidate(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionLinkEndpointCandidate? {
            candidates.first { $0.domainEndpoint == endpoint }
        }

        func agentSessionLinkPerformSetModel(
            to _: AgentSessionLinkEndpointCandidate, modelID: String,
            liveness: @escaping AgentSessionLinkSendLivenessProbe,
            reauthorize: @MainActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkModelOutcome {
            await beforeModelFence?()
            let commit = await reauthorize()
            guard commit == .committed else { return .blocked(commit.refusal) }
            await afterModelFence?()
            guard liveness().permitsDelivery else { return .blocked(.endpointInvalidated) }
            modelMutationCount += 1
            return .accepted(.init(modelID: modelID, modelRaw: "test", reasoningEffortRaw: nil, changed: true))
        }

        var laneCandidate: AgentSessionLinkEndpointCandidate?
        var laneCreationOutcome: AgentSessionLaneHostCreationOutcome?
        var laneCreationCount = 0
        var lastLaneSelection: AgentSessionLanePolicy.RoleSelection?
        var beforeLaneCreationReturn: (() async -> Void)?
        var laneCreationHandler: (
            (Int, UUID, UUID, String?, AgentSessionLanePolicy.RoleSelection)
            async throws -> AgentSessionLaneHostCreationOutcome
        )?
        var laneProvenance: [DomainAgentSessionLinkEndpointIdentity: UUID] = [:]
        var creatorLabelLookupCount = 0
        var creatorNameConsumers: [AgentModeViewModel] = []
        var creatorNameSnapshot: [UUID: String] = [:]
        /// Fires inside every creator-name publication, while the settle is still on the stack.
        /// Tests emulate the live re-entrant edge: a publish materializing bound sessions whose
        /// readiness signals used to nest another whole candidate settle.
        var onPublishCreatorNames: (() -> Void)?

        func agentSessionLinkPublishCreatorNames(_ names: [UUID: String]) {
            creatorNameSnapshot = names
            for consumer in creatorNameConsumers {
                consumer.agentSessionLinkPublishCreatorNames(names)
            }
            onPublishCreatorNames?()
        }

        func agentSessionLinkLaneCreatorLabel(
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> String? {
            creatorLabelLookupCount += 1
            return "Fallback creator"
        }

        var hiddenBindingsBySessionID: [UUID: Int] = [:]
        var activeChildSessionIDsByParent: [UUID: Set<UUID>] = [:]
        var persistedActiveChildSessionIDsByParent: [UUID: Set<UUID>] = [:]
        var retirePreflightAllowed = true
        var retireCommitAllowed = true
        var beforeRetireCommit: (() async -> Void)?

        func agentSessionLinkCreateLane(
            destinationWindowID: Int,
            workspaceID: UUID,
            creatorSessionID: UUID,
            sessionName: String?,
            selection: AgentSessionLanePolicy.RoleSelection,
            workflow _: AgentWorkflowDefinition?
        ) async throws -> AgentSessionLaneHostCreationOutcome {
            laneCreationCount += 1
            lastLaneSelection = selection
            await beforeLaneCreationReturn?()
            if let laneCreationHandler {
                return try await laneCreationHandler(
                    destinationWindowID, workspaceID, creatorSessionID, sessionName, selection
                )
            }
            guard let laneCandidate, let laneCreationOutcome else {
                throw AgentSessionLaneHostUnavailable.unavailable
            }
            candidates.append(laneCandidate)
            laneProvenance[laneCandidate.domainEndpoint] = creatorSessionID
            return laneCreationOutcome
        }

        func agentSessionLinkRetireLane(
            endpoint: DomainAgentSessionLinkEndpointIdentity,
            commit: Bool,
            isStillRetirable: @escaping @MainActor () -> Bool
        ) async -> Bool {
            guard isStillRetirable() else { return false }
            if !commit {
                return retirePreflightAllowed
            }
            await beforeRetireCommit?()
            guard retireCommitAllowed, isStillRetirable() else { return false }
            candidates.removeAll { $0.domainEndpoint == endpoint }
            return true
        }

        var retireReadinessAllowed = true

        func agentSessionLinkRetirementReadiness(
            endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            retireReadinessAllowed && candidates.contains { $0.domainEndpoint == endpoint }
        }

        func agentSessionLinkLaneProvenance(
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> UUID? {
            guard candidates.contains(where: { $0.domainEndpoint == endpoint }) else { return nil }
            return laneProvenance[endpoint]
        }

        func agentSessionLinkWasCreatedBy(sessionID: UUID, creatorSessionID: UUID) -> Bool {
            laneProvenance.contains { $0.key.sessionID == sessionID && $0.value == creatorSessionID }
        }

        func agentSessionLinkRetirementBindingIsUnique(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
            candidates.count(where: { $0.sessionID == endpoint.sessionID })
                + hiddenBindingsBySessionID[endpoint.sessionID, default: 0] == 1
        }

        func agentSessionLinkClaimLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity) -> UUID? {
            UUID()
        }

        func agentSessionLinkReleaseLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity, claimID: UUID) {}

        func agentSessionLinkHasBlockingLiveLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
            activeChildSessionIDsByParent[endpoint.sessionID]?.isEmpty == false
        }

        func agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) async -> Bool {
            persistedActiveChildSessionIDsByParent[endpoint.sessionID]?.isEmpty == false
        }

        var snapshotOverrides: [UUID: DomainAgentSessionObservationSnapshot] = [:]
        var runFacts: [UUID: AgentRunQuietFacts] = [:]
        func agentSessionLinkRunFacts(for candidate: AgentSessionLinkEndpointCandidate, capturedStatus _: DomainAgentSessionLinkStatus) -> AgentRunQuietFacts? {
            runFacts[candidate.sessionID]
        }

        var installCountsBySession: [UUID: Int] = [:]
        var liveObservations: [UUID: () -> Void] = [:]
        var waitingOnByEndpoint: [DomainAgentSessionLinkEndpointIdentity: DomainAgentSessionWaitingOn] = [:]
        /// Per-observer saved Auto-wake selections, so a test can prove which session's set a write
        /// actually read and replaced.
        var autoWakeTargetsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Set<UUID>] = [:]
        var publishedProps: [UUID: AgentMonitorPillProps] = [:]
        var publishedPromptInventories: [UUID: AgentSessionLinkPromptInventory] = [:]
        var localInputIndexes: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkRetainedLocalInputIndex] = [:]
        var localInputSnapshotReads = 0
        var localInputRecordVisits = 0
        // Real-target transport regressions forward the production view-model lookup rather than
        // constructing an independent index that never encounters transcript retention.
        var localInputSnapshotOverride: ((DomainAgentSessionLinkEndpointIdentity, Bool) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot?)?
        func agentSessionLinkLocalInputSnapshot(for endpoint: DomainAgentSessionLinkEndpointIdentity, includeRecords: Bool) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
            localInputSnapshotReads += 1
            if let localInputSnapshotOverride { return localInputSnapshotOverride(endpoint, includeRecords) }
            guard candidatesByEndpoint[endpoint] != nil, let snapshot = localInputIndexes[endpoint]?.snapshot else { return nil }
            if includeRecords { localInputRecordVisits += snapshot.records.count
                return snapshot
            }
            return .init(
                epoch: snapshot.epoch,
                revision: snapshot.revision,
                producedThrough: snapshot.producedThrough,
                droppedThrough: snapshot.droppedThrough,
                records: []
            )
        }

        var transcriptPages: [UUID: AgentSessionLinkTranscriptPage] = [:]
        /// Recorded reader identity for the most recent read, so a test can prove the observer's own
        /// session ID reaches the sanitizer rather than being dropped at the host boundary.
        var lastTranscriptReaderSessionID: UUID?
        var transcriptMaterializations = 0
        /// Runs *inside* the transcript materialization, standing in for the real host's off-actor
        /// canonical projection. It is the suspension point a user's Stop can land in, so a test can
        /// revoke exactly where the read's post-await release gate has to arbitrate.
        var duringTranscriptPage: (() async -> Void)?
        /// Outcome the fake send transaction returns, plus the requests it observed.
        var sendOutcome: AgentSessionLinkSendTransactionOutcome = .blocked(.targetNotIdle)
        var sendRequests: [(candidate: AgentSessionLinkEndpointCandidate, request: AgentSessionLinkSendRequest)] = []
        var sendCommitOutcomes: [AgentSessionLinkSendCommitOutcome] = []
        /// Every liveness answer the transaction was handed, in order.
        var sendLivenessReadings: [AgentSessionLinkSendLiveness] = []
        /// Overrides the target window's teardown state without removing its candidate.
        var targetWindowIsClosing = false
        var providesStartStopFence = true
        private let fenceSession = AgentTabSession(tabID: UUID())
        var routeToolSupport: MCPRouteToolSupport = .unrestricted
        var workflowSessionPolicy = AgentWorkflowAvailability.SessionPolicy()

        func agentSessionLinkAdmitsWorkflow(_ workflow: AgentWorkflowDefinition, for _: AgentSessionLinkEndpointCandidate) -> Bool {
            AgentWorkflowAvailability.current(workflow, routeToolSupport: routeToolSupport, sessionPolicy: workflowSessionPolicy) == .available
        }

        func agentSessionLinkStartStopFence(for _: AgentSessionLinkEndpointCandidate) -> AgentRunStartStopFence? {
            providesStartStopFence ? AgentRunStartStopFence(session: fenceSession) : nil
        }

        /// When true the fake invokes the commit fence exactly as the real host does.
        var invokesSendCommit = true
        var readsLivenessAfterCommit = false
        /// Runs after the reservation exists but before the commit fence, so a test can land a
        /// revocation exactly in the window the fence is designed to arbitrate.
        var beforeSendCommit: (() async -> Void)?
        /// Runs immediately after the commit fence returned, which is the only window in which a
        /// queued entry is past its cancellation cutoff but has not settled yet.
        var afterSendCommit: (() async -> Void)?
        /// Per-session call counts, so a test can prove which projection path the UI actually uses.
        var observationSnapshotCalls: [UUID: Int] = [:]
        var statusProjectionCalls: [UUID: Int] = [:]
        var failObservationInstall = false
        /// Invoked on every candidate read so a test can simulate drift between reads.
        var onCandidatesRead: ((Int) -> Void)?
        private(set) var candidateReadCount = 0
        var exactCandidateReadCount = 0
        var uuidCandidateReadCount = 0
        var onUUIDCandidatesRead: ((Set<UUID>) -> Void)?

        func agentSessionLinkCandidate(
            for endpoint: DomainAgentSessionLinkEndpointIdentity, includeLocation _: Bool
        ) -> AgentSessionLinkEndpointCandidate? {
            exactCandidateReadCount += 1
            let candidate = candidatesByEndpoint[endpoint].flatMap(currentCandidate)
            boundedCandidateVisits += candidate == nil ? 0 : 1
            return candidate?.domainEndpoint == endpoint ? candidate : nil
        }

        func agentSessionLinkCandidates(
            forSessionIDs sessionIDs: Set<UUID>, includeLocation _: Bool
        ) -> [UUID: [AgentSessionLinkEndpointCandidate]] {
            uuidCandidateReadCount += 1
            onUUIDCandidatesRead?(sessionIDs)
            return Dictionary(uniqueKeysWithValues: sessionIDs.map { id in
                let matches = (candidatesBySession[id] ?? []).compactMap(currentCandidate).filter { $0.sessionID == id }
                boundedCandidateVisits += matches.count
                return (id, matches)
            })
        }

        func agentSessionLinkCandidates(includeLocation _: Bool) -> [AgentSessionLinkEndpointCandidate] {
            candidateReadCount += 1
            onCandidatesRead?(candidateReadCount)
            return candidates.compactMap(currentCandidate)
        }

        func agentSessionLinkObservationSnapshot(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> DomainAgentSessionObservationSnapshot {
            observationSnapshotCalls[candidate.sessionID, default: 0] += 1
            return snapshotOverrides[candidate.sessionID] ?? DomainAgentSessionObservationSnapshot(
                sessionID: candidate.sessionID,
                displayName: candidate.displayName,
                providerDisplayName: candidate.providerDisplayName,
                status: .idle,
                board: .empty,
                idleForSend: true,
                pendingInteractionKind: nil,
                latestVisibleAssistantPreview: "seeded",
                visibleRowCount: 2,
                lastActivityAt: Date(timeIntervalSince1970: 100)
            )
        }

        func agentSessionLinkSetWaitingOn(
            _ waitingOn: DomainAgentSessionWaitingOn?,
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            guard candidates.contains(where: { $0.domainEndpoint == endpoint }) else { return false }
            waitingOnByEndpoint[endpoint] = waitingOn
            return true
        }

        func agentSessionLinkAutoWakeSelection(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> AgentSessionLinkAutoWakeSelection {
            AgentSessionLinkAutoWakeSelection(
                enabled: false,
                targetSessionIDs: autoWakeTargetsByEndpoint[candidate.domainEndpoint] ?? []
            )
        }

        func agentSessionLinkSetWakePolicy(
            _ change: AgentSessionLinkExecutionRuntime.WakePolicyChange,
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            guard case let .selectedTargets(targetSessionIDs) = change,
                  candidates.contains(where: { $0.domainEndpoint == endpoint }) else { return false }
            autoWakeTargetsByEndpoint[endpoint] = targetSessionIDs
            return true
        }

        func agentSessionLinkStatusProjection(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> AgentSessionLinkStatusProjection? {
            statusProjectionCalls[candidate.sessionID, default: 0] += 1
            let snapshot = snapshotOverrides[candidate.sessionID]
            return AgentSessionLinkStatusProjection(
                status: snapshot?.status ?? .idle,
                pendingInteractionKind: snapshot?.pendingInteractionKind,
                lastActivityAt: snapshot?.lastActivityAt ?? Date(timeIntervalSince1970: 100)
            )
        }

        /// Runs inside the observation install, which `addMonitorLink` performs after `activateLink`
        /// has made the grant live and before the projection refresh republishes — a point strictly
        /// inside the window a concurrently dispatching provider turn composes its supplement in.
        var duringObservationInstall: ((FakeEndpointHost) -> Void)?

        var duringSubagentCensus: (() async -> Void)?

        func agentSessionLinkRefreshSubagentCensus(for _: [AgentSessionLinkEndpointCandidate]) async {
            await duringSubagentCensus?()
        }

        func agentSessionLinkInstallObservation(
            for candidate: AgentSessionLinkEndpointCandidate,
            onChange: @escaping @MainActor () -> Void
        ) -> AgentSessionLinkObservationToken? {
            duringObservationInstall?(self)
            guard !failObservationInstall else { return nil }
            let sessionID = candidate.sessionID
            installCountsBySession[sessionID, default: 0] += 1
            liveObservations[sessionID] = onChange
            return AgentSessionLinkObservationToken { [weak self] in
                self?.liveObservations.removeValue(forKey: sessionID)
            }
        }

        /// Keyed by exact endpoint, so a test can prove a publication reached the granted
        /// incarnation rather than merely some session carrying the same UUID.
        var publishedPropsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps] = [:]
        var publishedInventoriesByEndpoint:
            [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventory] = [:]

        func agentSessionLinkPublishProjection(
            _ props: AgentMonitorPillProps,
            to endpoint: DomainAgentSessionLinkEndpointIdentity
        ) {
            publishedPropsByEndpoint[endpoint] = props
            publishedProps[endpoint.sessionID] = props
        }

        func agentSessionLinkPublishPromptInventory(
            _ inventory: AgentSessionLinkPromptInventory,
            to endpoint: DomainAgentSessionLinkEndpointIdentity
        ) {
            guard promptInventoryHoldsByEndpoint[endpoint] == nil else { return }
            publishedInventoriesByEndpoint[endpoint] = inventory
            publishedPromptInventories[endpoint.sessionID] = inventory
            promptViewModel?.linkExecutionRuntime.agentSessionLinkPublishPromptInventory(inventory, to: endpoint)
        }

        /// Passive queues recorded per exact endpoint, with a publication counter: a test has to be
        /// able to prove not only *what* was published but that a presentation-only repaint published
        /// nothing at all.
        var publishedPassiveNoticesByEndpoint:
            [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPassiveStatusNotices.Snapshot] = [:]
        private(set) var passiveNoticePublicationCount = 0

        func agentSessionLinkPublishPassiveStatusNotices(
            _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
            to endpoint: DomainAgentSessionLinkEndpointIdentity
        ) {
            passiveNoticePublicationCount += 1
            publishedPassiveNoticesByEndpoint[endpoint] = snapshot
            promptViewModel?.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
        }

        /// Mirrors the real store's fence, because the bridge's contract is that a publication
        /// landing inside a withheld window is refused rather than merely overwritten later.
        var promptInventoryHoldsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: UInt64] = [:]
        var retractedInventoriesByEndpoint:
            [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventory] = [:]
        private var nextPromptInventoryHoldToken: UInt64 = 0

        func agentSessionLinkWithholdPromptInventory(
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> UInt64? {
            nextPromptInventoryHoldToken += 1
            promptInventoryHoldsByEndpoint[endpoint] = nextPromptInventoryHoldToken
            if let inventory = publishedInventoriesByEndpoint[endpoint] {
                retractedInventoriesByEndpoint[endpoint] = inventory
                publishedInventoriesByEndpoint.removeValue(forKey: endpoint)
                publishedPromptInventories.removeValue(forKey: endpoint.sessionID)
            }
            return nextPromptInventoryHoldToken
        }

        func agentSessionLinkReleasePromptInventoryHold(
            _ token: UInt64?,
            for endpoint: DomainAgentSessionLinkEndpointIdentity,
            publishing inventory: AgentSessionLinkPromptInventory?
        ) {
            guard let token else { return }
            let ownsFence = promptInventoryHoldsByEndpoint[endpoint] == token
            if ownsFence {
                promptInventoryHoldsByEndpoint.removeValue(forKey: endpoint)
            }
            guard let value = inventory
                ?? (ownsFence ? retractedInventoriesByEndpoint[endpoint] : nil)
            else {
                return
            }
            publishedInventoriesByEndpoint[endpoint] = value
            publishedPromptInventories[endpoint.sessionID] = value
        }

        func agentSessionLinkTranscriptPage(
            for candidate: AgentSessionLinkEndpointCandidate,
            anchor: AgentSessionLinkTranscriptAnchor?,
            direction: AgentSessionLinkReadDirectionInput,
            maxItems: Int,
            maxOutputBytes: Int,
            readerSessionID: UUID?
        ) async -> Result<AgentSessionLinkTranscriptPage, AgentSessionLinkReadUnavailableReason> {
            transcriptMaterializations += 1
            lastTranscriptReaderSessionID = readerSessionID
            await duringTranscriptPage?()
            return transcriptPages[candidate.sessionID].map { .success($0) } ?? .failure(.targetLoading)
        }

        func agentSessionLinkSendLiveness(
            observer: DomainAgentSessionLinkEndpointIdentity,
            target: DomainAgentSessionLinkEndpointIdentity
        ) -> AgentSessionLinkSendLiveness {
            let live = candidates.map(\.domainEndpoint)
            return AgentSessionLinkSendLiveness(
                observerEndpointIsLive: live.contains(observer),
                targetEndpointIsLive: live.contains(target),
                targetWindowIsClosing: targetWindowIsClosing
            )
        }

        func agentSessionLinkPerformSend(
            to candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkSendRequest,
            liveness: @escaping AgentSessionLinkSendLivenessProbe,
            commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkSendTransactionOutcome {
            sendRequests.append((candidate, request))
            sendLivenessReadings.append(liveness())
            await beforeSendCommit?()
            if invokesSendCommit {
                let commit = await commitAuthorization()
                sendCommitOutcomes.append(commit)
                await afterSendCommit?()
                guard commit == .committed else {
                    return .blocked(commit == .shuttingDown ? .shuttingDown : .linkRevoked)
                }
                if readsLivenessAfterCommit {
                    let postCommitLiveness = liveness()
                    sendLivenessReadings.append(postCommitLiveness)
                    if !postCommitLiveness.permitsDelivery {
                        return .blocked(.invalidated(postCommitLiveness, postCommit: true))
                    }
                }
            }
            return sendOutcome
        }

        var compactRequests: [(AgentSessionLinkEndpointCandidate, AgentSessionLinkCompactRequest)] = []
        var compactOutcome: AgentSessionLinkSendTransactionOutcome = .blocked(.targetNotIdle)

        func agentSessionLinkPerformCompact(
            to candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkCompactRequest,
            liveness _: @escaping AgentSessionLinkSendLivenessProbe,
            commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkSendTransactionOutcome {
            compactRequests.append((candidate, request))
            if invokesSendCommit {
                let commit = await commitAuthorization()
                sendCommitOutcomes.append(commit)
                guard commit == .committed else {
                    return .blocked(commit == .shuttingDown ? .shuttingDown : .linkRevoked)
                }
            }
            return compactOutcome
        }

        var stopRequests: [(AgentSessionLinkEndpointCandidate, AgentSessionLinkStopRequest)] = []
        var routeStopToInteractionRuntime = false
        var stopResult: DomainAgentSessionLinkStopReceipt.Result = .notRunning
        var stopTeardownCompleted: Bool?
        var currentStopRunID: UUID?
        var stoppedRunIDs: [UUID] = []
        var stopLivenessReadings: [AgentSessionLinkSendLiveness] = []

        func agentSessionLinkPerformStop(
            to candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkStopRequest,
            liveness: @escaping AgentSessionLinkSendLivenessProbe,
            queueHasCommittedDrain: @escaping @MainActor () -> Bool,
            withdrawInbound: @escaping @MainActor () -> Bool,
            commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkStopTransactionOutcome {
            stopRequests.append((candidate, request))
            let admissionLiveness = liveness()
            stopLivenessReadings.append(admissionLiveness)
            guard admissionLiveness.permitsDelivery else { return .blocked(.endpointInvalidated) }
            if routeStopToInteractionRuntime, let interactionRuntime {
                return await interactionRuntime.agentSessionLinkPerformStop(
                    to: candidate, request: request, liveness: liveness,
                    queueHasCommittedDrain: queueHasCommittedDrain,
                    withdrawInbound: withdrawInbound, commitAuthorization: commitAuthorization
                )
            }
            await beforeSendCommit?()
            let commit = await commitAuthorization()
            sendCommitOutcomes.append(commit)
            await afterSendCommit?()
            guard commit == .committed else { return .blocked(commit.refusal) }
            let postCommitLiveness = liveness()
            stopLivenessReadings.append(postCommitLiveness)
            guard postCommitLiveness.permitsDelivery else { return .blocked(.endpointInvalidated) }
            guard !queueHasCommittedDrain(), withdrawInbound() else { return .blocked(.targetBusy) }
            if let currentStopRunID {
                stoppedRunIDs.append(currentStopRunID)
            }
            return .settled(DomainAgentSessionLinkStopReceipt(
                requestID: request.requestID,
                targetSessionID: candidate.sessionID,
                result: stopResult,
                stopRequested: stopResult == .stopped,
                teardownCompleted: stopTeardownCompleted,
                auditStatus: .notRequired,
                settledAt: Date(timeIntervalSince1970: 2000)
            ))
        }

        /// Every snooze call the bridge actually admitted, so a test can prove a denial never reached
        /// the owning session at all rather than being refused once it got there.
        var snoozeProjectionCalls: [(
            endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            reference: DomainAgentSessionLinkReference
        )] = []
        var snoozeMutationCalls: [(
            endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            reference: DomainAgentSessionLinkReference,
            command: AgentSessionLinkAutoWakeSnoozeCommand,
            origin: AgentSessionLinkAutoWakeSnoozeOrigin
        )] = []
        var snoozeProjectionResult:
            Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure> =
            .success(nil)
        var snoozeMutationResult:
            Result<
                AgentSessionLinkAutoWakeSnoozeMutationOutcome,
                AgentSessionLinkAutoWakeSnoozeFailure
            > = .success(AgentSessionLinkAutoWakeSnoozeMutationOutcome(
                change: .snoozed,
                projection: nil,
                currentDispatchAlreadyStarted: false
            ))

        func agentSessionLinkAutoWakeSnoozeProjection(
            for endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            expectedReference: DomainAgentSessionLinkReference
        ) -> Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure> {
            snoozeProjectionCalls.append((endpoint, targetSessionID, expectedReference))
            return snoozeProjectionResult
        }

        func agentSessionLinkMutateAutoWakeSnooze(
            for endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            expectedReference: DomainAgentSessionLinkReference,
            command: AgentSessionLinkAutoWakeSnoozeCommand,
            origin: AgentSessionLinkAutoWakeSnoozeOrigin
        ) -> Result<
            AgentSessionLinkAutoWakeSnoozeMutationOutcome,
            AgentSessionLinkAutoWakeSnoozeFailure
        > {
            snoozeMutationCalls.append((endpoint, targetSessionID, expectedReference, command, origin))
            return snoozeMutationResult
        }

        func fireObservation(for sessionID: UUID) {
            liveObservations[sessionID]?()
        }

        // MARK: Management

        /// Real target view model the interaction calls route to, standing in for the window host.
        var interactionRuntime: AgentSessionLinkExecutionRuntime?
        /// Runs just before the bridge's final authority fence, so a test can revoke exactly there.
        var beforeInteractionAuthorize: (@MainActor @Sendable () async -> Void)?

        func agentSessionLinkPendingInteraction(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> AgentSessionLinkPendingInteractionInspection {
            interactionRuntime?.agentSessionLinkPendingInteraction(for: candidate) ?? .none
        }

        func agentSessionLinkRespondToPendingInteraction(
            for candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkInteractionResponseRequest,
            authorize: @escaping @MainActor @Sendable () async -> Bool
        ) async -> AgentSessionLinkInteractionResponseOutcome {
            guard let interactionRuntime else { return .unavailable }
            let beforeAuthorize = beforeInteractionAuthorize
            return await interactionRuntime.agentSessionLinkRespondToPendingInteraction(
                for: candidate,
                request: request,
                authorize: {
                    await beforeAuthorize?()
                    return await authorize()
                }
            )
        }
    }

    // MARK: - Tool advertisement recorder

    private final class ApprovalRecordingCodexController: CodexSessionControllerPassiveStubDefaults {
        let recorder = LifecycleRecorder()

        var events: AsyncStream<CodexNativeSessionController.Event> {
            AsyncStream { $0.finish() }
        }

        func shutdown() async {}

        func respondToServerRequest(receipt: CodexServerRequestReceipt, result: [String: Any]) async -> CodexServerResponseDelivery {
            recorder.record("\(receipt.requestID.displayValue):\(result["decision"] as? String ?? "unknown")")
            return .written
        }
    }

    /// Records every session the bridge asks to re-advertise `agent_session_link` for.
    ///
    /// An actor because the bridge's invalidator is `@Sendable` and is awaited off the test's
    /// MainActor context. Order is preserved so a test can assert *which* endpoint was invalidated
    /// and in what sequence, not merely how many invalidations happened.
    private actor ToolAdvertisementRecorder {
        private(set) var invalidatedSessionIDs: [UUID] = []

        func record(_ sessionID: UUID) {
            invalidatedSessionIDs.append(sessionID)
        }

        func count() -> Int {
            invalidatedSessionIDs.count
        }

        func count(of sessionID: UUID) -> Int {
            invalidatedSessionIDs.count(where: { $0 == sessionID })
        }

        func drain() -> [UUID] {
            defer { invalidatedSessionIDs = [] }
            return invalidatedSessionIDs
        }
    }

    // MARK: - Fixtures

    private func makeAuthority() -> DomainAgentSessionLinkAuthority {
        DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(),
                lifecycleGeneration: 1,
                processID: 1,
                mode: .app,
                createdAt: Date(timeIntervalSince1970: 0)
            ),
            now: { Date(timeIntervalSince1970: 1000) }
        )
    }

    private func makeCandidate(
        windowID: Int,
        sessionID: UUID = UUID(),
        workspaceID: UUID = UUID(),
        tabID: UUID = UUID(),
        persistentBindingGeneration: UUID? = UUID(),
        bindingTransitionGeneration: UInt64 = 1,
        hasLoadedPersistedState: Bool = true,
        bindingTransitionInProgress: Bool = false,
        isTopLevel: Bool = true,
        isClosing: Bool = false,
        isMCPControlled: Bool = false,
        isMCPOriginated: Bool = false,
        roleAllowsOutboundMonitoring: Bool = true,
        displayName: String = "Session",
        providerDisplayName: String? = "Codex CLI",
        locationLabel: String? = "worktree/main",
        isDeletionInProgress: Bool = false
    ) -> AgentSessionLinkEndpointCandidate {
        // This fake models an already restored endpoint unless the caller asks for loading or
        // unbound state. The proof must identify the same incarnation as the candidate.
        let readiness: AgentSessionRestorationReadiness
        if let persistentBindingGeneration {
            let token = AgentSessionRestorationBindingToken(
                bindingIdentity: AgentPersistentSessionBindingIdentity(
                    tabID: tabID, sessionID: sessionID, generation: persistentBindingGeneration
                ),
                bindingTransitionGeneration: bindingTransitionGeneration
            )
            readiness = hasLoadedPersistedState
                ? .authoritative(token, .persistedPayloadApplied)
                : .pending(token)
        } else {
            readiness = .unbound
        }
        return AgentSessionLinkEndpointCandidate(
            windowID: windowID,
            workspaceID: workspaceID,
            tabID: tabID,
            sessionID: sessionID,
            persistentBindingGeneration: persistentBindingGeneration,
            bindingTransitionGeneration: bindingTransitionGeneration,
            isTopLevel: isTopLevel,
            hasLoadedPersistedState: hasLoadedPersistedState,
            bindingTransitionInProgress: bindingTransitionInProgress,
            isClosing: isClosing,
            isMCPControlled: isMCPControlled,
            isMCPOriginated: isMCPOriginated,
            roleAllowsOutboundMonitoring: roleAllowsOutboundMonitoring,
            displayName: displayName,
            providerDisplayName: providerDisplayName,
            locationLabel: locationLabel,
            restorationReadiness: readiness,
            isDeletionInProgress: isDeletionInProgress
        )
    }

    /// These interaction fixtures supply the restored in-memory payload themselves. Install that
    /// payload's durable identity and current-generation proof before exercising link authority;
    /// allocating a fresh creation alone deliberately leaves ordinary operations unavailable.
    private func installRestoredFixtureBinding(
        _ session: AgentModeViewModel.TabSession,
        in viewModel: AgentModeViewModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> UUID {
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ), file: file, line: line)
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative, file: file, line: line)
        return sessionID
    }

    private struct Fixture {
        let authority: DomainAgentSessionLinkAuthority
        let host: FakeEndpointHost
        let bridge: AgentSessionLinkRuntimeBridge
        let observer: AgentSessionLinkEndpointCandidate
        let target: AgentSessionLinkEndpointCandidate
        let advertisement: ToolAdvertisementRecorder
    }

    /// LOCAL DIAGNOSTIC ONLY: warm Step2 bridge-with-indexed-fake-host refreshes.
    private func makeFixture(observerWindowID: Int = 1, targetWindowID: Int = 2) -> Fixture {
        let authority = makeAuthority()
        let host = FakeEndpointHost()
        // Re-entrancy probes install closures that capture the fixture back through its host.
        // Clearing them at teardown breaks the host → hook → fixture retain cycle for every test,
        // including ones that leave the hooks installed on a failure or early return path.
        addTeardownBlock { [host] in
            host.onPublishCreatorNames = nil
            host.onCandidatesRead = nil
        }
        let observer = makeCandidate(windowID: observerWindowID, displayName: "Planning")
        let target = makeCandidate(windowID: targetWindowID, displayName: "Build API")
        host.candidates = [observer, target]
        let advertisement = ToolAdvertisementRecorder()
        let bridge = AgentSessionLinkRuntimeBridge(
            authority: authority,
            host: host,
            toolAdvertisementInvalidator: { sessionID in
                await advertisement.record(sessionID)
            },
            now: { Date(timeIntervalSince1970: 1000) }
        )
        return Fixture(
            authority: authority,
            host: host,
            bridge: bridge,
            observer: observer,
            target: target,
            advertisement: advertisement
        )
    }

    private func oversightRoute(model: AppOversightConfirmation) -> AppDeepLinkRouter {
        AppDeepLinkRouter(windowStatesManager: .shared) { operations in
            await model.present(operations, showPanel: false)
        }
    }

    private func oversightModel(_ fixture: Fixture) -> AppOversightConfirmation {
        AppOversightConfirmation(resolve: { ids, _ in
            Dictionary(grouping: fixture.host.candidates.filter { ids.contains($0.sessionID) }, by: \.sessionID)
        }, authority: fixture.authority, bridge: fixture.bridge)
    }

    private func oversightURL(_ fixture: Fixture, action: String, append: String = "") throws -> URL {
        try XCTUnwrap(URL(string: "repoprompt-ce://agent/oversight?op=\(action):\(fixture.observer.sessionID):\(fixture.target.sessionID)\(append)"))
    }

    func testOversightDeepLinkRoutingDoesNotChangeAuthorityUntilConfirm() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        try await router.route(url: oversightURL(fixture, action: "link"))
        XCTAssertEqual(model.rows.map(\.operation.action), [.link])
        XCTAssertNil(model.rows.first?.status)
        let reviewID = model.requestID
        try await router.route(url: oversightURL(fixture, action: "link", append: "&unknown=1"))
        XCTAssertEqual(model.requestID, reviewID)
        XCTAssertEqual(model.rows.map(\.operation.action), [.link])
        let beforeAdd = await linkReference(fixture)
        XCTAssertNil(beforeAdd)
        await model.confirm(model.requestID)
        let added = await linkReference(fixture)
        XCTAssertNotNil(added)
        XCTAssertEqual(model.rows.first?.status, "Linked.")

        try await router.route(url: oversightURL(fixture, action: "unlink"))
        XCTAssertEqual(model.rows.first?.reference, added)
        let beforeStop = await linkReference(fixture)
        XCTAssertEqual(beforeStop, added)
        await model.confirm(model.requestID)
        let stopped = await linkReference(fixture)
        XCTAssertNil(stopped)
        XCTAssertEqual(model.rows.first?.status, "Unlinked.")
    }

    func testOversightDeepLinkConfirmRefusesReboundOrClosedEndpoints() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        for replacement in [[fixture.observer], [fixture.observer, makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID
        )]] {
            fixture.host.candidates = [fixture.observer, fixture.target]
            try await router.route(url: oversightURL(fixture, action: "link"))
            fixture.host.candidates = replacement
            await model.confirm(model.requestID)
            let current = await linkReference(fixture)
            XCTAssertNil(current)
            XCTAssertEqual(model.rows.first?.status, "A session changed or closed. Open the request again.")
        }
    }

    func testOversightDeepLinkWarnsOfExistingAndProposedReverseLinks() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        let reverse = "&op=link:\(fixture.target.sessionID):\(fixture.observer.sessionID)"
        try await router.route(url: oversightURL(fixture, action: "link", append: reverse))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [true, true])
        let replacedRequest = model.requestID
        let result = await fixture.bridge.addMonitorLink(observerEndpoint: fixture.target.domainEndpoint, targetEndpoint: fixture.observer.domainEndpoint)
        XCTAssertNil(result.failureMessage)
        try await router.route(url: oversightURL(fixture, action: "link"))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [true])
        await model.confirm(replacedRequest)
        let forward = await linkReference(fixture)
        XCTAssertNil(forward)
    }

    func testOversightDeepLinkMutualBatchUsesAdvisoryWarnings() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        let reverse = "&op=link:\(fixture.target.sessionID):\(fixture.observer.sessionID)"
        try await router.route(url: oversightURL(fixture, action: "unlink", append: reverse))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [false, false])
        try await router.route(url: oversightURL(fixture, action: "link", append: reverse))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [true, true])
        await model.confirm(model.requestID)
        XCTAssertEqual(model.rows.map(\.status), ["Linked.", "Linked."])
    }

    func testOversightDeepLinkRequiresFreshReviewWhenReverseLinkAppears() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        try await router.route(url: oversightURL(fixture, action: "link"))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [false])
        let reverse = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.target.domainEndpoint, targetEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertNil(reverse.failureMessage)
        await model.confirm(model.requestID)
        let before = await linkReference(fixture)
        XCTAssertNil(before)
        XCTAssertEqual(model.rows.first?.status, "A reverse link appeared. Open the request again to review it.")
        try await router.route(url: oversightURL(fixture, action: "unlink"))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [true])
        XCTAssertEqual(model.rows.first?.status, "Not linked.")
        try await router.route(url: oversightURL(fixture, action: "link"))
        await model.confirm(model.requestID)
        let after = await linkReference(fixture)
        XCTAssertNotNil(after)
    }

    func testOversightDeepLinkDefersLatestPreviewUntilConfirmedBatchSettles() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        let link = try oversightURL(fixture, action: "link")
        let unlink = try oversightURL(fixture, action: "unlink")
        _ = await addLink(fixture)
        await router.route(url: unlink)
        let approved = model.requestID
        fixture.bridge.test_afterStopAdmission = {
            await router.route(url: unlink)
            await router.route(url: link)
            XCTAssertEqual(model.requestID, approved)
            XCTAssertTrue(model.applying)
        }
        await model.confirm(approved)
        fixture.bridge.test_afterStopAdmission = nil
        XCTAssertNotEqual(model.requestID, approved)
        XCTAssertFalse(model.applying)
        XCTAssertEqual(model.rows.map(\.operation.action), [.link])
        XCTAssertNil(model.rows.first?.status)
        let current = await linkReference(fixture)
        XCTAssertNil(current)
    }

    func testOversightDeepLinkUnloadedRowsStayDisabledAfterRestoration() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        fixture.host.candidates = []
        try await router.route(url: oversightURL(fixture, action: "link"))
        XCTAssertNotNil(model.rows.first?.status)
        fixture.host.candidates = [fixture.observer, fixture.target]
        await model.confirm(model.requestID)
        let current = await linkReference(fixture)
        XCTAssertNil(current)
    }

    func testOversightDeepLinkUnlinkRefusesSuccessorGrant() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        _ = await addLink(fixture)
        try await router.route(url: oversightURL(fixture, action: "unlink"))
        let before = try XCTUnwrap(model.rows.first?.reference)
        let retired = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: before
        )
        XCTAssertEqual(retired, .stopped)
        _ = await addLink(fixture)
        let successor = await linkReference(fixture)
        XCTAssertNotNil(successor)
        XCTAssertNotEqual(successor, before)
        await model.confirm(model.requestID)
        let current = await linkReference(fixture)
        XCTAssertEqual(current, successor)
        XCTAssertEqual(model.rows.first?.status, "The link changed. Open the request again.")
    }

    private func addLink(_ fixture: Fixture) async -> AgentMonitorAddOutcome {
        await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
    }

    private struct PresentationDrainBudgetExceeded: Error {}

    /// Drains the presentation pipelines with a polling-iteration budget: a non-converging
    /// producer fails the test and stops further settled-state assertions instead of hanging.
    private func settleMonitorRefreshWithinBudget(
        _ bridge: AgentSessionLinkRuntimeBridge,
        maxYields: Int = 200_000,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        guard await bridge.test_settleMonitorProjectionRefresh(maxYields: maxYields) else {
            XCTFail(
                "Candidate presentation pipelines did not settle within \(maxYields) polling iterations",
                file: file,
                line: line
            )
            throw PresentationDrainBudgetExceeded()
        }
    }

    /// Reads the live link reference from the authority rather than assuming generation numbering.
    private func linkReference(
        _ fixture: Fixture,
        observer: UUID? = nil,
        target: UUID? = nil
    ) async -> DomainAgentSessionLinkReference? {
        let inventory = await fixture.authority.links(forObserver: observer ?? fixture.observer.sessionID)
        guard let item = inventory.items.first(where: {
            $0.targetSessionID == (target ?? fixture.target.sessionID)
        }) else { return nil }
        return DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)
    }

    func testOverseenProviderPermissionRemainsManualUntilExplicitResponse() async throws {
        let tabID = UUID()
        let controller = ApprovalRecordingCodexController()
        let viewModel = AgentModeViewModel(
            testWindowID: 92,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel,
            tabID: tabID,
            name: "Overseer response target"
        )
        defer { withExtendedLifetime(workspaceManager) {} }
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.codexController = controller
        let sessionID = try installRestoredFixtureBinding(session, in: viewModel)
        let target = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: "Target",
            isWindowClosing: false
        ))
        let observer = makeCandidate(windowID: 91, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.linkExecutionRuntime
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }
        let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
        let inventory = await authority.links(forObserver: observer.sessionID)
        guard let item = inventory.items.first(where: { $0.targetSessionID == target.sessionID }) else {
            return XCTFail("Expected the active link reference")
        }
        let reference = DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)
        let targetEndpoint = target.domainEndpoint
        let permission = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(102))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "fresh"
        )
        session.enqueuePendingApproval(permission)
        // Let queued main-thread observation work settle. A linked session must leave a new
        // provider permission pending until an explicit one-time response.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(session.pendingApproval, permission)
        XCTAssertTrue(controller.recorder.events.isEmpty)

        let authorized = try await authorizedTarget(
            bridge,
            operation: .monitorRespond,
            observer: observer,
            target: target
        )
        let response = try await bridge.respondToInteraction(
            target: authorized,
            request: interactionRequest(permission.id, ["response": .string("accept")])
        )
        XCTAssertEqual(response, .responded(.submitted(kind: .approval, decision: "accept")))
        try await AsyncTestWait.waitUntil("explicit one-time provider response") {
            await MainActor.run { controller.recorder.events.count == 1 }
        }
        XCTAssertEqual(controller.recorder.events, ["102:accept"])
        XCTAssertNil(session.pendingApproval)

        let stopped = await bridge.stopMonitorLink(
            observerEndpoint: observer.domainEndpoint,
            targetEndpoint: targetEndpoint,
            expectedReference: reference
        )
        XCTAssertEqual(stopped, .stopped)
    }

    // MARK: - Management delegation

    private func authorizedTarget(
        _ bridge: AgentSessionLinkRuntimeBridge,
        operation: DomainAgentSessionTargetOperation,
        observer: AgentSessionLinkEndpointCandidate,
        target: AgentSessionLinkEndpointCandidate
    ) async throws -> AgentSessionLinkRuntimeBridge.AuthorizedTarget {
        switch await bridge.authorizeTarget(
            operation: operation,
            observerEndpoint: observer.domainEndpoint,
            targetSessionID: target.sessionID
        ) {
        case let .success(authorized):
            return authorized
        case let .failure(failure):
            throw MCPError.internalError("expected an authorized target, got \(failure)")
        }
    }

    private func interactionRequest(
        _ interactionID: UUID,
        _ args: [String: Value]
    ) throws -> AgentSessionLinkInteractionResponseRequest {
        try AgentSessionLinkInteractionResponseRequest(
            interactionID: interactionID,
            payload: AgentRunMCPToolService.parseResponsePayload(args: args)
        )
    }

    private func authorizationFailure(
        _ result: Result<AgentSessionLinkRuntimeBridge.AuthorizedTarget, AgentSessionLinkRuntimeBridge.AuthorizationFailure>
    ) -> AgentSessionLinkRuntimeBridge.AuthorizationFailure? {
        guard case let .failure(failure) = result else { return nil }
        return failure
    }

    func testManagedPromptProjectionRedactsDetailLabelsButPreservesChoiceLabels() {
        let interaction = AgentRunMCPSnapshot.Interaction(
            id: UUID(), kind: .question, responseType: .decision,
            title: "api_key=private-title", prompt: "Choose", context: nil,
            allowsMultiple: nil,
            options: [.init(label: "continue", description: "token=private-description")],
            fields: [],
            details: [.init(label: "api_key=private-label", value: "secret=private-value", isCode: false)]
        )
        let projected = AgentSessionInteractionRuntime.overseerProjection(of: interaction)
        XCTAssertEqual(projected.options.map(\.label), ["continue"])
        XCTAssertFalse(projected.title?.contains("private-title") ?? false)
        XCTAssertFalse(projected.options.first?.description?.contains("private-description") ?? false)
        XCTAssertFalse(projected.details.first?.label.contains("private-label") ?? false)
        XCTAssertFalse(projected.details.first?.value.contains("private-value") ?? false)
    }

    func testTerminalWaitSurvivorFreezeAfterAuthorityHopReleasesNoState() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("Expected an active link") }
        let target = try await authorizedTarget(
            fixture.bridge,
            operation: .monitorWait,
            observer: fixture.observer,
            target: fixture.target
        )
        let baseline = await fixture.bridge.terminalWaitSurvivingStates(leases: [target.lease])
        XCTAssertEqual(baseline.map(\.sessionID), [fixture.target.sessionID])

        fixture.bridge.test_afterTerminalWaitSurvivorAuthorityValidation = { [weak bridge = fixture.bridge] in
            bridge?.freezeForTermination()
        }
        let afterFreeze = await fixture.bridge.terminalWaitSurvivingStates(leases: [target.lease])
        XCTAssertTrue(fixture.bridge.isFrozenForShutdown)
        XCTAssertTrue(afterFreeze.isEmpty, "Termination after authority validation must fence survivor release")
    }

    func testManagedPromptProjectionBoundsAuthorizationWhitespaceAndRawOversize() throws {
        let whitespace = "Authorization:" + String(repeating: " ", count: 32 * 1024)
        let interaction = AgentRunMCPSnapshot.Interaction(
            id: UUID(), kind: .question, responseType: .text,
            title: nil, prompt: whitespace, context: nil, allowsMultiple: nil,
            options: [], fields: [], details: []
        )
        let start = ProcessInfo.processInfo.systemUptime
        let projected = AgentSessionInteractionRuntime.overseerProjection(of: interaction)
        XCTAssertEqual(projected.prompt, whitespace)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3)
        XCTAssertFalse(AgentSessionLinkPendingInteractionInspection.rawPromptExceedsWorkLimit(interaction))

        let oversized = AgentRunMCPSnapshot.Interaction(
            id: interaction.id, kind: interaction.kind, responseType: interaction.responseType,
            title: nil, prompt: String(repeating: "api_key=private-value ", count: 16 * 1024),
            context: nil, allowsMultiple: nil, options: [], fields: [], details: []
        )
        XCTAssertTrue(AgentSessionLinkPendingInteractionInspection.rawPromptExceedsWorkLimit(oversized))
        let stub = try XCTUnwrap(AgentSessionLinkPendingInteractionInspection.tooLarge(oversized).projectedObject())
        XCTAssertEqual(stub["manual_only_reason"], .string("too_large"))
        XCTAssertEqual(stub["interaction_id"], .string(interaction.id.uuidString))
        XCTAssertNil(stub["prompt"])
    }

    func testBindingTitlePublisherDropsPresenterBeforeSchedulingAndMatchesLatestActiveTab() async {
        // Negative control: the old notification-bearing chain retains the object even
        // when its eventual consumer is an unrelated window and ignores the event.
        let oldCenter = NotificationCenter()
        let oldDelivered = expectation(description: "Old notification chain delivered")
        let oldSubscription = oldCenter.publisher(for: .agentSessionBindingDidChange)
            .receive(on: RunLoop.main)
            .sink { _ in oldDelivered.fulfill() }
        weak var oldPresenter: AgentModeViewModel?
        let oldHost = { () -> AgentSessionRuntimeHost in
            let vm = AgentModeViewModel(
                testWindowID: 94,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                }
            )
            oldPresenter = vm
            oldCenter.post(name: .agentSessionBindingDidChange, object: vm)
            return vm.runtimeHost
        }()
        XCTAssertNotNil(oldPresenter, "The old scheduler queues the presenter-bearing Notification")
        await fulfillment(of: [oldDelivered], timeout: 2)
        oldSubscription.cancel()

        let center = NotificationCenter()
        let staleTabID = UUID()
        let latestTabID = UUID()
        var activeTabID = staleTabID
        var handledTabs: [UUID] = []
        var unrelatedHandled = 0
        var deliveredCount = 0
        let delivered = expectation(description: "Value targets delivered to both windows")
        delivered.expectedFulfillmentCount = 6
        let subscription = WindowState.sessionBindingTitleTargets(center: center).sink { target in
            deliveredCount += 1
            if target.matches(windowID: 94, activeTabID: activeTabID) { handledTabs.append(target.tabID) }
            delivered.fulfill()
        }
        let unrelated = WindowState.sessionBindingTitleTargets(center: center).sink { target in
            if target.matches(windowID: 93, activeTabID: latestTabID) { unrelatedHandled += 1 }
            delivered.fulfill()
        }
        defer { subscription.cancel()
            unrelated.cancel()
        }
        weak var presenter: AgentModeViewModel?
        let host = { () -> AgentSessionRuntimeHost in
            let vm = AgentModeViewModel(
                testWindowID: 94,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                }
            )
            presenter = vm
            for (windowID, tabID) in [(94, staleTabID), (94, latestTabID), (95, latestTabID)] {
                center.post(name: .agentSessionBindingDidChange, object: vm, userInfo: ["windowID": windowID, "tabID": tabID])
            }
            center.post(name: .agentSessionBindingDidChange, object: vm, userInfo: ["windowID": 94])
            return vm.runtimeHost
        }()
        defer { withExtendedLifetime((oldHost, host)) {} }
        XCTAssertEqual(deliveredCount, 0, "No main-runloop delivery occurred before the lifetime assertion")
        XCTAssertNil(presenter, "Even an unrelated window's queued title work must not retain a presenter")
        activeTabID = latestTabID
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(deliveredCount, 3, "Malformed targets are dropped before scheduling")
        XCTAssertEqual(handledTabs, [latestTabID], "Match the latest active tab at delivery, not at publication")
        XCTAssertEqual(unrelatedHandled, 0)
    }

    func testManagedRespondAnswersOnlyTheExactCurrentInteractionWithOneTimeDecisions() async throws {
        let tabID = UUID()
        let controller = ApprovalRecordingCodexController()
        weak var presenter: AgentModeViewModel?
        let (runtimeHost, workspaceManager, session, target) = try { () -> (AgentSessionRuntimeHost, WorkspaceManagerViewModel, AgentTabSession, AgentSessionLinkEndpointCandidate) in
            let viewModel = AgentModeViewModel(
                testWindowID: 94,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
            let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
                on: viewModel,
                tabID: tabID,
                name: "Managed target"
            )
            defer { withExtendedLifetime(workspaceManager) {} }
            let session = viewModel.session(for: tabID)
            session.selectedAgent = .codexExec
            session.codexController = controller
            let sessionID = try installRestoredFixtureBinding(session, in: viewModel)
            let target = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
                tabID: tabID,
                sessionID: sessionID,
                tabName: "Target",
                isWindowClosing: false
            ))
            presenter = viewModel
            return (viewModel.runtimeHost, workspaceManager, session, target)
        }()
        defer { withExtendedLifetime((runtimeHost, workspaceManager)) {} }
        XCTAssertNil(presenter, "Managed input must not retain or call a presenter")
        let observer = makeCandidate(windowID: 93, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = runtimeHost.scope.linkExecution
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }
        let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
        let inventory = await authority.links(forObserver: observer.sessionID)
        guard let item = inventory.items.first(where: { $0.targetSessionID == target.sessionID }) else {
            return XCTFail("Expected the active link reference")
        }
        let reference = DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)

        // A new managed link may address a prompt that was already waiting.
        let approval = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(201))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "pending-before-enable"
        )
        session.enqueuePendingApproval(approval)
        let readTarget = try await authorizedTarget(
            bridge,
            operation: .monitorPoll,
            observer: observer,
            target: target
        )
        let projected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        guard let inspection = projected?[target.sessionID],
              let interaction = inspection.interaction
        else { return XCTFail("Expected the pending approval to be visible once enabled") }
        XCTAssertEqual(interaction.id, approval.id)
        XCTAssertEqual(interaction.kind, .approval)
        XCTAssertNil(inspection.manualOnlyReason)
        // Only one-time decisions are offered to an observer.
        XCTAssertEqual(interaction.options.map(\.label), ["accept", "decline", "cancel"])

        let sendTarget = try await authorizedTarget(bridge, operation: .monitorRespond, observer: observer, target: target)
        let stale = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(UUID(), ["response": .string("accept")])
        )
        XCTAssertEqual(stale, .responded(.interactionMismatch(currentInteractionID: approval.id)))
        let sessionWide = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("accept_for_session")])
        )
        XCTAssertEqual(sessionWide, .responded(.manualOnly(.persistentDecision)))
        let nonsense = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("maybe")])
        )
        guard case .responded(.invalid) = nonsense else { return XCTFail("Expected invalid, got \(nonsense)") }
        XCTAssertTrue(controller.recorder.events.isEmpty, "no refused answer may reach the provider")
        XCTAssertEqual(session.pendingApproval, approval)

        let accepted = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("accept")])
        )
        XCTAssertEqual(accepted, .responded(.submitted(kind: .approval, decision: "accept")))
        // The Codex coordinator hands the response to the provider asynchronously.
        try await AsyncTestWait.waitUntil("one request-scoped provider response") {
            await MainActor.run { !controller.recorder.events.isEmpty }
        }
        XCTAssertEqual(controller.recorder.events, ["201:accept"], "one request-scoped accept, never session-wide")
        XCTAssertNil(session.pendingApproval)
        let replay = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("accept")])
        )
        XCTAssertEqual(replay, .responded(.noPendingInteraction), "a resolved prompt applies nothing twice")

        // Revocation at the final fence leaves this later prompt for the target's user.
        let later = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(202))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "revoked-mid-call"
        )
        session.enqueuePendingApproval(later)
        let queued = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(203))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "queued-behind-head"
        )
        session.enqueuePendingApproval(queued)
        let queuedResponse = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(queued.id, ["response": .string("accept")])
        )
        XCTAssertEqual(
            queuedResponse,
            .responded(.submitted(kind: .approval, decision: "accept")),
            "an exact queued approval remains answerable while the FIFO head stays visible"
        )
        try await AsyncTestWait.waitUntil("queued provider response") {
            await MainActor.run { controller.recorder.events.count == 2 }
        }
        XCTAssertEqual(controller.recorder.events, ["201:accept", "203:accept"])
        XCTAssertEqual(session.pendingApproval, later, "the non-head response must not consume the visible head")
        XCTAssertEqual(session.pendingApprovals, [later])
        let replacementTarget = makeCandidate(
            windowID: target.windowID,
            sessionID: target.sessionID,
            workspaceID: target.workspaceID,
            tabID: target.tabID,
            persistentBindingGeneration: target.persistentBindingGeneration,
            bindingTransitionGeneration: target.bindingTransitionGeneration + 1
        )
        host.candidates = [observer, replacementTarget]
        let turnedOver = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(later.id, ["response": .string("accept")])
        )
        XCTAssertEqual(turnedOver, .responded(.unavailable), "the final fence rejects endpoint turnover")
        XCTAssertEqual(controller.recorder.events, ["201:accept", "203:accept"])
        XCTAssertEqual(session.pendingApproval, later)
        host.candidates = [observer, target]
        // Revocation landing at the final fence applies nothing and leaves the prompt manual.
        host.beforeInteractionAuthorize = {
            _ = await bridge.stopMonitorLink(
                observerEndpoint: observer.domainEndpoint,
                targetEndpoint: target.domainEndpoint,
                expectedReference: reference
            )
        }
        let revoked = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(later.id, ["response": .string("accept")])
        )
        XCTAssertEqual(revoked, .responded(.unavailable))
        XCTAssertEqual(controller.recorder.events, ["201:accept", "203:accept"])
        XCTAssertEqual(session.pendingApproval, later)
        let afterStop = await bridge.authorizeTarget(
            operation: .monitorRespond,
            observerEndpoint: observer.domainEndpoint,
            targetSessionID: target.sessionID
        )
        XCTAssertEqual(authorizationFailure(afterStop), .denied)
    }

    /// An ACP request with no genuine one-time allow option withholds only `accept` from an observer.
    /// Decline (one-time reject or `cancelled`) and cancel stay request-scoped, so they stay answerable.
    func testACPApprovalWithoutOneTimeAllowWithholdsOnlyAcceptFromObserver() async throws {
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: 98,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel,
            tabID: tabID,
            name: "ACP target"
        )
        defer { withExtendedLifetime(workspaceManager) {} }
        let session = viewModel.session(for: tabID)
        let sessionID = try installRestoredFixtureBinding(session, in: viewModel)
        let target = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: "Target",
            isWindowClosing: false
        ))
        let observer = makeCandidate(windowID: 97, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.linkExecutionRuntime
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }

        func acpApproval(_ id: String, oneTimeAllowAvailable: Bool) -> AgentApprovalRequest {
            AgentApprovalRequest(
                requestID: .acp(id),
                method: "session/request_permission",
                kind: .commandExecution,
                threadID: "acp-session",
                turnID: "acp-session",
                itemID: "tool-\(id)",
                overseerOneTimeAllowAvailable: oneTimeAllowAvailable,
                plainApproveAvailable: oneTimeAllowAvailable
            )
        }

        let restricted = acpApproval("no-once", oneTimeAllowAvailable: false)
        session.enqueuePendingApproval(restricted)
        let readTarget = try await authorizedTarget(bridge, operation: .monitorPoll, observer: observer, target: target)
        let projected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        let inspection = try XCTUnwrap(projected?[target.sessionID])
        XCTAssertNil(inspection.manualOnlyReason, "decline and cancel keep the prompt answerable")
        XCTAssertEqual(inspection.interaction?.options.map(\.label), ["decline", "cancel"])
        let object = try XCTUnwrap(inspection.projectedObject())
        XCTAssertEqual(object["respondable"], .bool(true))
        XCTAssertEqual(object["manual_only_reason"], .null)

        let sendTarget = try await authorizedTarget(bridge, operation: .monitorRespond, observer: observer, target: target)
        let accept = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(restricted.id, ["response": .string("accept")])
        )
        guard case .responded(.invalid) = accept else { return XCTFail("Expected invalid, got \(accept)") }
        XCTAssertEqual(session.pendingApproval, restricted, "a refused accept applies nothing")
        // Decline and cancel pass the observer policy and reach the ACP controller hop. This fixture
        // has no live ACP process, so that hop reports `unavailable` rather than a manual-only refusal.
        for decision in ["decline", "cancel"] {
            let outcome = try await bridge.respondToInteraction(
                target: sendTarget,
                request: interactionRequest(restricted.id, ["response": .string(decision)])
            )
            XCTAssertEqual(outcome, .responded(.unavailable), "\(decision) must not be refused as manual-only")
        }

        let open = acpApproval("once", oneTimeAllowAvailable: true)
        session.clearPendingApprovals()
        session.enqueuePendingApproval(open)
        let reprojected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        XCTAssertEqual(reprojected?[target.sessionID]?.interaction?.options.map(\.label), ["accept", "decline", "cancel"])
        XCTAssertNil(reprojected?[target.sessionID]?.manualOnlyReason)
    }

    func testQuestionRevealRequiresLiveInboundManage() async throws {
        let fixture = makeFixture()
        func revealCount(for candidate: AgentSessionLinkEndpointCandidate) async throws -> Int {
            var count = 0
            try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
                interaction: makePresentationTestQuestion(),
                shouldRevealLocally: { true },
                hasIncomingManager: { await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: candidate.domainEndpoint) },
                reveal: { count += 1 }
            )
            return count
        }
        let unlinked = try await revealCount(for: fixture.target)
        XCTAssertEqual(unlinked, 1)
        guard case .added = await addLink(fixture), let reference = await linkReference(fixture) else {
            return XCTFail("Expected a live manage link")
        }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let censusReads = fixture.host.candidateReadCount
        let managed = try await revealCount(for: fixture.target)
        XCTAssertEqual(managed, 0)
        XCTAssertEqual(fixture.host.candidateReadCount, censusReads, "Question presentation must not sweep candidates")
        let outboundOnly = try await revealCount(for: fixture.observer)
        XCTAssertEqual(outboundOnly, 1)
        let reboundTarget = makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID
        )
        fixture.host.candidates = [fixture.observer, reboundTarget]
        let rebound = try await revealCount(for: reboundTarget)
        XCTAssertEqual(rebound, 1)
        let disqualifiedObserver = makeCandidate(
            windowID: fixture.observer.windowID, sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID, tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration, isMCPControlled: true
        )
        fixture.host.candidates = [disqualifiedObserver, fixture.target]
        let disqualified = try await revealCount(for: fixture.target)
        XCTAssertEqual(disqualified, 1)
        fixture.host.candidates = [fixture.target]
        let missingObserver = try await revealCount(for: fixture.target)
        XCTAssertEqual(missingObserver, 1)
        fixture.host.candidates = [fixture.observer, fixture.target]
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let revoked = try await revealCount(for: fixture.target)
        XCTAssertEqual(revoked, 1)
    }

    func testQuestionRevealAllowsObserveOnlyAndPreservesExistingSuppression() async throws {
        let fixture = makeFixture()
        guard case let .reserved(reservation, _) = await fixture.authority.reserveLink(
            observer: fixture.observer.domainEndpoint, target: fixture.target.domainEndpoint, capabilities: [.poll]
        ), case .activated = await fixture.authority.activateLink(
            reservation: reservation, initialSnapshot: .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil,
                status: .idle, board: .empty, idleForSend: true,
                pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            ), sourcePublicationSequence: 1
        ) else { return XCTFail("Watch-only activation failed") }
        var revealCount = 0
        try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
            interaction: makePresentationTestQuestion(),
            shouldRevealLocally: { true },
            hasIncomingManager: { await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint) },
            reveal: { revealCount += 1 }
        )
        XCTAssertEqual(revealCount, 1)
        try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
            interaction: makePresentationTestQuestion(),
            shouldRevealLocally: { false },
            hasIncomingManager: {
                XCTFail("Existing local suppression must short-circuit")
                return false
            },
            reveal: { XCTFail("Existing local suppression must not reveal") }
        )
    }

    func testQuestionPresentationReadsFullAccessWithdrawalWithoutReconciling() async throws {
        let fixture = makeFixture()
        let scopes = fixture.bridge.delegationScopes
        var fullAccess = true
        scopes.isGlobalAutoApproveEnabled = { fullAccess }
        let source = try XCTUnwrap(scopes.authorization.fullAccessLinkSource(observerSessionID: fixture.observer.sessionID))
        let installed = await fixture.authority.installScopeConsent(scopes.linkConsent)
        XCTAssertTrue(installed)
        guard case let .reserved(reservation, _) = await fixture.authority.reserveLink(
            observer: fixture.observer.domainEndpoint, target: fixture.target.domainEndpoint,
            capabilities: DomainAgentSessionLinkCapability.managed, sourceScopeID: source.id
        ), case .activated = await fixture.authority.activateLink(
            reservation: reservation, initialSnapshot: .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil,
                status: .idle, board: .empty, idleForSend: true,
                pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            ), sourcePublicationSequence: 1
        ) else { return XCTFail("Scoped activation failed") }
        let managed = await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint)
        XCTAssertTrue(managed)
        fullAccess = false
        let disabled = await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint)
        XCTAssertFalse(disabled)
        XCTAssertNotNil(scopes.liveScopeReadOnly(id: source.id), "Presentation must not reconcile the grant")
        fullAccess = true
        let child = makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID,
            persistentBindingGeneration: fixture.target.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration, isTopLevel: false
        )
        fixture.host.candidates = [fixture.observer, child]
        let childManaged = await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: child.domainEndpoint)
        XCTAssertTrue(childManaged)
    }

    func testQuestionRevealRechecksLocalStateAfterManagerLookup() async throws {
        var sameTarget = true
        try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
            interaction: makePresentationTestQuestion(),
            shouldRevealLocally: { sameTarget },
            hasIncomingManager: {
                sameTarget = false
                return false
            },
            reveal: { XCTFail("A replacement target must not receive a stale reveal") }
        )
    }

    func testQuestionRevealKeepsOversizedManagedQuestionsAvailableLocally() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("Expected a live manage link") }

        // A single question is represented in the prompt and in its answer field.
        for (prompt, expectedReveals) in [
            ("Continue?", 0),
            (String(repeating: "Could you confirm the scope? ", count: 1400), 1),
            (String(repeating: "Could you confirm the scope? ", count: 5000), 1)
        ] {
            var revealCount = 0
            try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
                interaction: makePresentationTestQuestion(prompt),
                shouldRevealLocally: { true },
                hasIncomingManager: { await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint) },
                reveal: { revealCount += 1 }
            )
            XCTAssertEqual(revealCount, expectedReveals, "Unexpected local reveal count for a question of size \(prompt.utf8.count)")
        }
    }

    private func makePresentationTestQuestion(_ prompt: String = "Continue?") throws -> AgentAskUserInteraction {
        try MCPAskUserToolProvider.parseAskUserInteraction(
            args: ["question": .string(prompt)], defaultTimeout: 30
        ).interaction
    }

    func testManagedRespondAnswersAMultipleChoiceQuestionAndKeepsSecretsAndHookTrustManual() async throws {
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: 96,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel,
            tabID: tabID,
            name: "Question target"
        )
        defer { withExtendedLifetime(workspaceManager) {} }
        let session = viewModel.session(for: tabID)
        let sessionID = try installRestoredFixtureBinding(session, in: viewModel)
        let target = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: "Target",
            isWindowClosing: false
        ))
        let observer = makeCandidate(windowID: 95, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.linkExecutionRuntime
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }
        let interaction = AgentAskUserInteraction(
            title: "Pick a scope",
            questions: [AgentAskUserQuestion(
                id: "scope",
                question: "Which files should be included?",
                options: [AgentAskUserOption(label: "Changed only"), AgentAskUserOption(label: "All relevant")],
                allowsMultiple: false,
                allowsCustom: false
            )]
        )
        let questionTarget = try viewModel.resolveAgentSessionLifecycleMutationTarget(
            tabID: tabID, expectedSessionID: sessionID, intent: .askUser
        )
        var preparedPresentation = false
        var revealCount = 0
        let answered = Task { @MainActor in
            try await viewModel.askUserInteraction(
                target: questionTarget, interaction: interaction,
                preparePresentation: { command in
                    XCTAssertTrue(command.isCurrent)
                    preparedPresentation = true
                    try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
                        interaction: interaction,
                        shouldRevealLocally: { command.isCurrent },
                        hasIncomingManager: { await bridge.hasIncomingManagerForQuestion(targetEndpoint: target.domainEndpoint) },
                        reveal: { revealCount += 1 }
                    )
                }
            )
        }
        try await AsyncTestWait.waitUntil("the question to be pending") {
            await MainActor.run { session.askUserContinuation != nil }
        }
        XCTAssertTrue(preparedPresentation)
        XCTAssertEqual(revealCount, 0, "Managed questions must not activate the target")

        let readTarget = try await authorizedTarget(
            bridge,
            operation: .monitorPoll,
            observer: observer,
            target: target
        )
        let projected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        guard let inspection = projected?[target.sessionID],
              let visible = inspection.interaction
        else { return XCTFail("Expected the pending question to be visible") }
        XCTAssertEqual(visible.kind, .question)
        XCTAssertEqual(visible.fields.first?.options.map(\.label), ["Changed only", "All relevant"])
        XCTAssertNil(inspection.manualOnlyReason)

        let sendTarget = try await authorizedTarget(bridge, operation: .monitorRespond, observer: observer, target: target)
        let result = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(interaction.id, ["answers": .object(["scope": .string("All relevant")])])
        )
        XCTAssertEqual(result, .responded(.submitted(kind: .question, decision: "answered")))
        let answer = try await answered.value
        XCTAssertEqual(answer.answersByQuestionID["scope"]?.answers, ["All relevant"])
        XCTAssertNil(session.pendingAskUser)

        // Policy that keeps prompts with the target's own user, independent of provider.
        let secret = AgentRunMCPSnapshot.Interaction(
            id: UUID(),
            kind: .userInput,
            responseType: .structured,
            title: nil,
            prompt: "Token?",
            context: nil,
            allowsMultiple: nil,
            options: [],
            fields: [.init(id: "token", prompt: "Token?", isSecret: true, allowsOther: false, options: [])],
            details: []
        )
        XCTAssertEqual(viewModel.interactionRuntime.overseerManualOnlyReason(for: secret, session: session), .secretInput)
        let hook = AgentRunMCPSnapshot.Interaction(
            id: UUID(),
            kind: .hookApproval,
            responseType: .decision,
            title: nil,
            prompt: nil,
            context: nil,
            allowsMultiple: nil,
            options: [],
            fields: [],
            details: []
        )
        XCTAssertEqual(viewModel.interactionRuntime.overseerManualOnlyReason(for: hook, session: session), .hookApproval)
    }

    private func pollState(
        _ fixture: Fixture,
        observer: AgentSessionLinkEndpointCandidate? = nil,
        target: UUID? = nil
    ) async -> DomainAgentSessionLinkTargetState? {
        let lease = await fixture.authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: (observer ?? fixture.observer).domainEndpoint,
            targetSessionID: target ?? fixture.target.sessionID
        )
        guard case let .success(lease) = lease else { return nil }
        return await fixture.authority.targetState(for: lease)
    }

    /// The observer's first outbound row as the dashboard would render it.
    private func outboundRow(
        _ fixture: Fixture,
        observer: UUID? = nil
    ) -> AgentMonitorPillProps.Outbound? {
        fixture.host.publishedProps[observer ?? fixture.observer.sessionID]?.outbound.first
    }

    /// Delivers one target observation and drains both refresh paths, so assertions read settled
    /// rows rather than whichever repaint happened to be requested.
    private func publishTargetActivity(
        _ fixture: Fixture,
        status: DomainAgentSessionLinkStatus,
        activity: TimeInterval
    ) async {
        await publishActivity(fixture, for: fixture.target, status: status, activity: activity)
    }

    /// The same delivery for any overseen target, so a multi-target queue can be driven one target at
    /// a time.
    private func publishActivity(
        _ fixture: Fixture,
        for target: AgentSessionLinkEndpointCandidate,
        status: DomainAgentSessionLinkStatus,
        activity: TimeInterval
    ) async {
        fixture.host.snapshotOverrides[target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: target.sessionID,
            displayName: target.displayName,
            providerDisplayName: "Codex CLI",
            status: status,
            board: .empty,
            idleForSend: status == .idle,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: activity)
        )
        fixture.host.fireObservation(for: target.sessionID)
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
    }

    // MARK: - Add and synchronous seed

    func testWaitingOnIsSelfScopedAppStampedBoundedReplaceableAndClearable() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)

        let didSet = await fixture.bridge.setWaitingOn(
            summary: "  blocked\n" + String(repeating: "é", count: 300),
            for: fixture.target.domainEndpoint
        )
        XCTAssertTrue(didSet)
        let first = try XCTUnwrap(fixture.host.waitingOnByEndpoint[fixture.target.domainEndpoint])
        XCTAssertEqual(first.declaredAt, Date(timeIntervalSince1970: 1000))
        XCTAssertLessThanOrEqual(first.summary.utf8.count, 280)
        XCTAssertFalse(first.summary.contains("\n"))

        let didReplace = await fixture.bridge.setWaitingOn(
            summary: "review approval",
            for: fixture.target.domainEndpoint
        )
        XCTAssertTrue(didReplace)
        XCTAssertEqual(
            fixture.host.waitingOnByEndpoint[fixture.target.domainEndpoint]?.summary,
            "review approval"
        )

        let didClear = await fixture.bridge.setWaitingOn(
            summary: nil,
            for: fixture.target.domainEndpoint
        )
        XCTAssertTrue(didClear)
        XCTAssertNil(fixture.host.waitingOnByEndpoint[fixture.target.domainEndpoint])

        let unrelated = makeCandidate(windowID: 3)
        fixture.host.candidates.append(unrelated)
        let unrelatedResult = await fixture.bridge.setWaitingOn(
            summary: "no link",
            for: unrelated.domainEndpoint
        )
        XCTAssertFalse(unrelatedResult)
    }

    func testAddSeedsTheFirstLinkBeforeItBecomesAuthorizable() async throws {
        let fixture = makeFixture()
        let outcome = await addLink(fixture)
        guard case .added = outcome else { return XCTFail("expected added, got \(outcome)") }

        // The very first authorized poll must already see a seeded snapshot; there is no window in
        // which an active link exists with no target state.
        let rawState = await pollState(fixture)
        let state = try XCTUnwrap(rawState)
        XCTAssertEqual(state.snapshot.sessionID, fixture.target.sessionID)
        XCTAssertEqual(state.snapshot.latestVisibleAssistantPreview, "seeded")
        XCTAssertEqual(state.snapshot.displayName, "Build API")
        XCTAssertFalse(state.waitCursor.isEmpty)
    }

    func testEndpointDriftAfterFinalAwaitRefusesBeforeSeeding() async {
        let fixture = makeFixture()
        fixture.bridge.test_beforeSynchronousSeed = {
            fixture.host.candidates = [fixture.observer]
        }
        let outcome = await addLink(fixture)
        XCTAssertEqual(outcome, .failed(.rebinding))
        XCTAssertEqual(fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0], 0)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
    }

    func testSeedFailureRollsBackTheReservationAndLeavesNoActiveLink() async {
        let fixture = makeFixture()
        // Rebind after reservation, preserving the UUID but replacing the exact incarnation.
        fixture.bridge.test_beforeSynchronousSeed = {
            fixture.host.candidates = [fixture.observer, self.makeCandidate(
                windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
                workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID,
                displayName: "Replacement"
            )]
        }
        let outcome = await addLink(fixture)
        XCTAssertEqual(outcome, .failed(.rebinding))
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
        let observed1 = await pollState(fixture)
        XCTAssertNil(observed1)
    }

    func testMalformedSelfAndChildTargetsAreRejectedWithSpecificReasons() async {
        let fixture = makeFixture()

        let malformed = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: "not-a-uuid"
        )
        XCTAssertEqual(malformed, .failed(.malformedIdentifier))

        let selfMonitor = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.observer.sessionID.uuidString
        )
        XCTAssertEqual(selfMonitor, .failed(.selfMonitor))

        let child = makeCandidate(windowID: 3, isTopLevel: false)
        fixture.host.candidates = [fixture.observer, child]
        let childOutcome = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: child.sessionID.uuidString
        )
        XCTAssertEqual(childOutcome, .failed(.childSession))

        let observed2 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed2, 0)
    }

    func testAmbiguousTargetIsNeverSilentlyResolved() async {
        let fixture = makeFixture()
        let duplicate = makeCandidate(windowID: 3, sessionID: fixture.target.sessionID)
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]
        let observed3 = await addLink(fixture)
        XCTAssertEqual(observed3, .failed(.ambiguous))
        let observed4 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed4, 0)
    }

    func testDuplicatePairReturnsTheExistingLinkWithoutASecondGeneration() async {
        let fixture = makeFixture()
        guard case let .added(firstLinkID, _) = await addLink(fixture) else {
            return XCTFail("first add failed")
        }
        let second = await addLink(fixture)
        XCTAssertEqual(second, .alreadyLinked(linkID: firstLinkID, targetSessionID: fixture.target.sessionID))
        let observed5 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed5, 1)
    }

    func testExactAddSelectsPresentedIncarnationsAmidDuplicateUUIDsAndIsIdempotent() async throws {
        let fixture = makeFixture()
        let duplicateObserver = makeCandidate(
            windowID: 3,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning duplicate"
        )
        let duplicateTarget = makeCandidate(
            windowID: 4,
            sessionID: fixture.target.sessionID,
            displayName: "Build API duplicate"
        )
        fixture.host.candidates = [
            duplicateObserver,
            duplicateTarget,
            fixture.observer,
            fixture.target
        ]

        let first = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        )
        guard case let .added(linkID, _) = first else {
            return XCTFail("exact add failed: \(first)")
        }
        let exactInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let item = try XCTUnwrap(exactInputs.outbound.items.first)
        XCTAssertEqual(item.linkID, linkID)
        XCTAssertEqual(
            exactInputs.outboundTargetEndpoints[linkID],
            fixture.target.domainEndpoint
        )
        let duplicateObserverInputs = await fixture.authority.projectionInputs(
            forEndpoint: duplicateObserver.domainEndpoint
        )
        let duplicateTargetInputs = await fixture.authority.projectionInputs(
            forEndpoint: duplicateTarget.domainEndpoint
        )
        XCTAssertTrue(duplicateObserverInputs.outbound.items.isEmpty)
        XCTAssertTrue(duplicateTargetInputs.inbound.items.isEmpty)

        let repeated = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertEqual(
            repeated,
            .alreadyLinked(
                linkID: linkID,
                targetSessionID: fixture.target.sessionID
            )
        )
        let afterRepeated = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(afterRepeated.outbound.items.first?.generation, item.generation)
        let activeCount = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 1)
    }

    func testExactAddRevalidatesObserverEligibilityBeforeMutatingAuthority() async {
        let fixture = makeFixture()
        let deniedObserver = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            roleAllowsOutboundMonitoring: false,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        XCTAssertEqual(deniedObserver.domainEndpoint, fixture.observer.domainEndpoint)
        fixture.host.candidates = [deniedObserver, fixture.target]

        let outcome = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        )

        XCTAssertEqual(
            outcome,
            .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason)
        )
        let activeCount = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 0)
    }

    func testExactAddRevokesWhenObserverEligibilityDriftsDuringTailAwait() async {
        let authority = makeAuthority()
        let host = FakeEndpointHost()
        let observer = makeCandidate(windowID: 1, displayName: "Planning")
        let target = makeCandidate(windowID: 2, displayName: "Build API")
        let deniedObserver = makeCandidate(
            windowID: observer.windowID,
            sessionID: observer.sessionID,
            workspaceID: observer.workspaceID,
            tabID: observer.tabID,
            persistentBindingGeneration: observer.persistentBindingGeneration,
            bindingTransitionGeneration: observer.bindingTransitionGeneration,
            roleAllowsOutboundMonitoring: false,
            displayName: observer.displayName ?? "Planning"
        )
        host.candidates = [observer, target]
        let bridge = AgentSessionLinkRuntimeBridge(
            authority: authority,
            host: host,
            toolAdvertisementInvalidator: { sessionID in
                guard sessionID == target.sessionID else { return }
                await MainActor.run {
                    host.candidates = [deniedObserver, target]
                }
            }
        )

        let outcome = await bridge.addMonitorLink(
            observerEndpoint: observer.domainEndpoint,
            targetEndpoint: target.domainEndpoint
        )

        XCTAssertEqual(outcome, .failed(.rebinding))
        let activeCount = await authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 0, "tail drift must revoke the grant before Add reports failure")
    }

    func testForkInheritanceMintsFreshDirectLinksWithoutTransitiveTargetsAndIsIdempotent() async throws {
        let fixture = makeFixture()
        let child = makeCandidate(windowID: 3, displayName: "Handoff child")
        let transitiveTarget = makeCandidate(windowID: 4, displayName: "Transitive target")
        fixture.host.candidates = [fixture.observer, fixture.target, child, transitiveTarget]

        guard case let .added(parentLinkID, _) = await addLink(fixture) else {
            return XCTFail("parent add failed")
        }
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.target.sessionID,
            rawTargetSessionID: transitiveTarget.sessionID.uuidString
        ) else {
            return XCTFail("transitive setup add failed")
        }

        let first = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )

        XCTAssertEqual(
            first,
            AgentSessionLinkForkInheritanceSummary(
                consideredCount: 1,
                addedCount: 1,
                alreadyLinkedCount: 0,
                skippedCount: 0
            )
        )
        let childInputs = await fixture.authority.projectionInputs(forEndpoint: child.domainEndpoint)
        XCTAssertEqual(childInputs.outbound.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertTrue(childInputs.inbound.items.isEmpty)
        let childLinkID = try XCTUnwrap(childInputs.outbound.items.first?.linkID)
        XCTAssertNotEqual(childLinkID, parentLinkID, "Inheritance must mint a fresh grant reference.")
        XCTAssertFalse(
            childInputs.outbound.items.contains { $0.targetSessionID == transitiveTarget.sessionID },
            "Only the parent's direct outbound inventory is inherited."
        )
        XCTAssertFalse(
            childInputs.outbound.items.contains { $0.targetSessionID == fixture.observer.sessionID },
            "Handoff does not synthesize a child-to-parent link."
        )

        let repeated = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )
        XCTAssertEqual(
            repeated,
            AgentSessionLinkForkInheritanceSummary(
                consideredCount: 1,
                addedCount: 0,
                alreadyLinkedCount: 1,
                skippedCount: 0
            )
        )
        let repeatedInventory = await fixture.authority.links(forObserver: child.sessionID)
        XCTAssertEqual(repeatedInventory.items.count, 1)
        XCTAssertEqual(repeatedInventory.items.first?.linkID, childLinkID)
    }

    func testForkInheritanceUsesTheCapturedExactParentWhenItsSessionUUIDIsDuplicated() async {
        let fixture = makeFixture()
        let child = makeCandidate(windowID: 3, displayName: "Handoff child")
        fixture.host.candidates = [fixture.observer, fixture.target, child]
        guard case .added = await addLink(fixture) else { return XCTFail("parent add failed") }
        let duplicateParent = makeCandidate(
            windowID: 4,
            sessionID: fixture.observer.sessionID,
            displayName: "Duplicate parent incarnation"
        )
        fixture.host.candidates.append(duplicateParent)

        let summary = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )

        XCTAssertEqual(
            summary,
            AgentSessionLinkForkInheritanceSummary(
                consideredCount: 1,
                addedCount: 1,
                alreadyLinkedCount: 0,
                skippedCount: 0
            )
        )
        let childInputs = await fixture.authority.projectionInputs(forEndpoint: child.domainEndpoint)
        XCTAssertEqual(childInputs.outbound.items.map(\.targetSessionID), [fixture.target.sessionID])
        let duplicateInputs = await fixture.authority.projectionInputs(
            forEndpoint: duplicateParent.domainEndpoint
        )
        XCTAssertTrue(duplicateInputs.outbound.items.isEmpty)
    }

    func testForkInheritanceSkipsAnAmbiguousFrozenTargetAndContinuesBestEffort() async {
        let fixture = makeFixture()
        let child = makeCandidate(windowID: 3, displayName: "Handoff child")
        let secondTarget = makeCandidate(windowID: 4, displayName: "Second target")
        fixture.host.candidates = [fixture.observer, fixture.target, child, secondTarget]
        guard case .added = await addLink(fixture) else { return XCTFail("first parent add failed") }
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: secondTarget.sessionID.uuidString
        ) else {
            return XCTFail("second parent add failed")
        }

        let duplicate = makeCandidate(
            windowID: 5,
            sessionID: fixture.target.sessionID,
            displayName: "Ambiguous replacement"
        )
        fixture.host.candidates.append(duplicate)

        let summary = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )

        XCTAssertEqual(summary.consideredCount, 2)
        XCTAssertEqual(summary.addedCount, 1)
        XCTAssertEqual(summary.alreadyLinkedCount, 0)
        XCTAssertEqual(summary.skippedCount, 1)
        let childInventory = await fixture.authority.links(forObserver: child.sessionID)
        XCTAssertEqual(childInventory.items.map(\.targetSessionID), [secondTarget.sessionID])
    }

    // MARK: - Observation ownership

    func testSecondObserverJoinsWithoutReinstallingTargetObservation() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]

        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        XCTAssertEqual(fixture.host.installCountsBySession[fixture.target.sessionID], 1)

        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed: \(second)") }

        // Activation-time `installsTargetObservation` is the authority: the joining observer must not
        // install a second observation or a second publication chain.
        XCTAssertEqual(fixture.host.installCountsBySession[fixture.target.sessionID], 1)
        let observed6 = await fixture.authority.snapshot().observedTargetCount
        XCTAssertEqual(observed6, 1)
    }

    /// Regression: a joining observer must not overwrite the installing chain's dedupe state.
    ///
    /// `activateLink` deliberately ignores the seed of an activation that joins an existing target
    /// record. Recording that ignored seed as "already published" made the installing chain's next
    /// rebuild compare equal and be dropped, so `change_sequence` never advanced and every `poll` and
    /// `wait` stayed on the pre-join snapshot until an unrelated mutation.
    func testJoiningObserverDoesNotSuppressTheTargetsNextPublication() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)
        XCTAssertEqual(seeded.snapshot.status, .idle)

        // The target moves on *before* the second observer joins, so the seed the joining activation
        // computes is strictly newer than what the authority stored.
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "working",
            visibleRowCount: 5,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed: \(second)") }

        // The installing chain now rebuilds the same live state it had while the join happened.
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawUpdated = await pollState(fixture)
        let updated = try XCTUnwrap(rawUpdated)
        XCTAssertEqual(
            updated.snapshot.status,
            .running,
            "The joining observer's ignored seed must not mask the installing chain's publication"
        )
        XCTAssertGreaterThan(
            updated.changeSequence,
            seeded.changeSequence,
            "A stranded dedupe value freezes change_sequence and strands every parked wait"
        )
        let rawJoined = await pollState(fixture, observer: secondObserver)
        let joined = try XCTUnwrap(rawJoined)
        XCTAssertEqual(joined.snapshot.status, .running)
    }

    /// Regression: monitor authority is endpoint-bound, so a duplicate live incarnation of the
    /// granted observer session UUID inherits nothing.
    func testDuplicateObserverIncarnationInheritsNoGrantAdvertisementOrPublication() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Another window holds the same session UUID: a different tab, a different persistent
        // binding, and no grant of its own.
        let duplicate = makeCandidate(
            windowID: fixture.observer.windowID + 10,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning (duplicate)"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]

        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: duplicate.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(authorized.failure, .denied)
        let duplicateInventory = await fixture.bridge
            .inventory(forObserverEndpoint: duplicate.domainEndpoint)
        XCTAssertEqual(duplicateInventory.failure, .denied)
        let duplicateAdvertised = await fixture.bridge
            .hasActiveOutboundLink(observerEndpoint: duplicate.domainEndpoint)
        XCTAssertFalse(duplicateAdvertised)

        // The granted incarnation is unaffected: the duplicate's denial must not revoke anything.
        let granted = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(granted.success)

        // Publication is addressed to exact incarnations, so the duplicate is never handed the
        // granted incarnation's rows or its agent-facing prompt inventory.
        await fixture.bridge.test_settleProjections()
        XCTAssertEqual(
            fixture.host.publishedPropsByEndpoint[fixture.observer.domainEndpoint]?
                .outbound.map(\.targetSessionID),
            [fixture.target.sessionID],
            "The granted incarnation still renders its own outbound row"
        )
        // The sparse pass does not publish authoritative empty inventories to untouched rows.
        // Exercise the real UI default, rather than treating a missing publication as an empty one.
        let displayed = AgentModeViewModel.monitorPillProps(
            sessionID: duplicate.sessionID,
            published: fixture.host.publishedPropsByEndpoint[duplicate.domainEndpoint],
            eligibility: duplicate.eligibilityInput,
            roleAllowsOutboundMonitoring: duplicate.roleAllowsOutboundMonitoring
        )
        XCTAssertEqual(displayed.outbound.count, 0, "A duplicate must render no inherited outbound rows")
        XCTAssertEqual(displayed.inbound.count, 0, "The UI default must not invent another incarnation's inbound rows")
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: duplicate.domainEndpoint)?.linkedObserverCount, 0)
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[duplicate.domainEndpoint], "Reading UI defaults must not authoritatively project an unlinked row")
        XCTAssertNil(fixture.host.publishedInventoriesByEndpoint[duplicate.domainEndpoint], "UI defaults must never publish an agent inventory")
    }

    func testObservationIsTornDownOnlyAfterTheLastInboundLink() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]

        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        guard let first = await linkReference(fixture),
              let other = await linkReference(fixture, observer: secondObserver.sessionID)
        else { return XCTFail("missing link references") }

        await fixture.bridge.revokeLink(linkID: first.linkID, generation: first.generation)
        XCTAssertNotNil(
            fixture.host.liveObservations[fixture.target.sessionID],
            "observation torn down while another inbound link remained"
        )

        await fixture.bridge.revokeLink(linkID: other.linkID, generation: other.generation)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
        let observed7 = await fixture.authority.snapshot().observedTargetCount
        XCTAssertEqual(observed7, 0)
    }

    // MARK: - Serialized publication

    func testObservationPublishesMonotonicallyAndAdvancesChangeSequence() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "working",
            visibleRowCount: 5,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawUpdated = await pollState(fixture)
        let updated = try XCTUnwrap(rawUpdated)
        XCTAssertEqual(updated.snapshot.status, .running)
        XCTAssertFalse(updated.snapshot.idleForSend)
        XCTAssertGreaterThan(updated.changeSequence, seeded.changeSequence)
    }

    func testARepublishAfterReinstallIsNeverRejectedAsStale() async throws {
        // The source publication sequence is never reset per target record, so a chain that is torn
        // down and reinstalled continues above the previous high-water mark.
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        guard let first = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: first.linkID, generation: first.generation)
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }

        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .awaitingUser,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: .approval,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 9,
            lastActivityAt: Date(timeIntervalSince1970: 300)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawUpdated = await pollState(fixture)
        let updated = try XCTUnwrap(rawUpdated)
        XCTAssertEqual(updated.snapshot.status, .awaitingUser)
        XCTAssertEqual(updated.snapshot.pendingInteractionKind, .approval)
        XCTAssertGreaterThan(updated.changeSequence, seeded.changeSequence)
    }

    /// Regression: a second live incarnation of the *target's* session UUID must not revoke the
    /// granted link.
    ///
    /// Publication used to resolve its target with an exactly-one-UUID-match lookup, so opening a
    /// duplicate incarnation anywhere in the process made that lookup ambiguous, and the bridge read
    /// the ambiguity as `.targetIdentityDrift` and revoked a link that had not drifted at all.
    func testDuplicateTargetIncarnationDoesNotRevokeTheGrantedLink() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Another window opens the same session UUID. The granted incarnation is untouched.
        let duplicate = makeCandidate(
            windowID: fixture.target.windowID + 10,
            sessionID: fixture.target.sessionID,
            displayName: "Build API (duplicate)"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "still here",
            visibleRowCount: 4,
            lastActivityAt: Date(timeIntervalSince1970: 400)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let activeLinks = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeLinks, 1, "a duplicate incarnation is not drift")
        let rawState = await pollState(fixture)
        let state = try XCTUnwrap(rawState)
        XCTAssertEqual(
            state.snapshot.status,
            .running,
            "the granted incarnation must keep publishing through the duplicate's lifetime"
        )
    }

    /// Regression: projection peers are resolved by exact incarnation, not by first-wins session UUID.
    ///
    /// With a `[sessionID: candidate]` map an arbitrary incarnation won, so an outbound row could
    /// show a duplicate's provider/location/status and an inbound row a duplicate's name.
    func testProjectionRowsDescribeTheGrantedIncarnationNotADuplicate() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Duplicates of *both* endpoints, each with deliberately different renderable facts.
        var duplicateTarget = makeCandidate(
            windowID: fixture.target.windowID + 10,
            sessionID: fixture.target.sessionID,
            displayName: "Build API (duplicate)"
        )
        duplicateTarget = AgentSessionLinkEndpointCandidate(
            windowID: duplicateTarget.windowID,
            workspaceID: duplicateTarget.workspaceID,
            tabID: duplicateTarget.tabID,
            sessionID: duplicateTarget.sessionID,
            persistentBindingGeneration: duplicateTarget.persistentBindingGeneration,
            bindingTransitionGeneration: duplicateTarget.bindingTransitionGeneration,
            isTopLevel: true,
            hasLoadedPersistedState: true,
            bindingTransitionInProgress: false,
            isClosing: false,
            isMCPControlled: false,
            isMCPOriginated: false,
            roleAllowsOutboundMonitoring: true,
            displayName: "Build API (duplicate)",
            providerDisplayName: "Claude Code",
            locationLabel: "worktree/duplicate",
            restorationReadiness: duplicateTarget.restorationReadiness
        )
        let duplicateObserver = makeCandidate(
            windowID: fixture.observer.windowID + 10,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning (duplicate)"
        )
        // Ordered so a first-wins UUID map would pick the duplicates.
        fixture.host.candidates = [duplicateObserver, duplicateTarget, fixture.observer, fixture.target]
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[fixture.observer.domainEndpoint]
        )
        let outbound = try XCTUnwrap(observerProps.outbound.first)
        XCTAssertEqual(
            outbound.providerDisplayName,
            "Codex CLI",
            "the row must describe the granted target incarnation"
        )
        XCTAssertEqual(outbound.locationLabel, "worktree/main")
        XCTAssertEqual(outbound.lastActivityAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(
            outbound.targetRoute,
            AgentSessionDeepLinkRoute(
                windowID: fixture.target.windowID,
                workspaceID: fixture.target.workspaceID,
                tabID: fixture.target.tabID,
                sessionID: fixture.target.sessionID
            )
        )

        let targetProps = try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[fixture.target.domainEndpoint]
        )
        XCTAssertEqual(
            targetProps.inbound.first?.displayName,
            "Planning",
            "the inbound row must name the granted observer incarnation"
        )
    }

    func testTargetMenuProjectsMultipleLinkedObserversAndExactPeerEndpoints() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        let availableObserver = makeCandidate(windowID: 4, displayName: "Review")
        fixture.host.candidates = [
            fixture.observer,
            fixture.target,
            secondObserver,
            availableObserver
        ]
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerSessionID: secondObserver.sessionID,
                  rawTargetSessionID: fixture.target.sessionID.uuidString
              ), case .added = await fixture.bridge.addMonitorLink(
                  observerEndpoint: availableObserver.domainEndpoint,
                  targetEndpoint: fixture.observer.domainEndpoint
              )
        else {
            return XCTFail("setup links failed")
        }
        await fixture.bridge.test_settleProjections()

        let targetProps = try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[fixture.target.domainEndpoint]
        )
        let menu = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
        XCTAssertEqual(menu.targetEndpoint, fixture.target.domainEndpoint)
        XCTAssertEqual(
            Set(menu.linkedObservers.map(\.observerEndpoint)),
            [fixture.observer.domainEndpoint, secondObserver.domainEndpoint]
        )
        XCTAssertEqual(menu.availableObservers.map(\.observerEndpoint), [availableObserver.domainEndpoint])
        XCTAssertTrue(menu.linkedObservers.allSatisfy { option in
            guard case .linked(_, peerCurrentlyEligible: true) = option.relationship else {
                return false
            }
            return true
        })
        XCTAssertEqual(Set(targetProps.inbound.map(\.observerEndpoint)), [
            fixture.observer.domainEndpoint,
            secondObserver.domainEndpoint
        ])
        XCTAssertEqual(
            fixture.host.publishedPropsByEndpoint[fixture.observer.domainEndpoint]?
                .outbound.first?.targetEndpoint,
            fixture.target.domainEndpoint
        )
    }

    func testRepeatedCreatorRowReadsDoNotDiscoverCandidates() async throws {
        let viewModel = AgentModeViewModel(
            testWindowID: 92,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let tabID = UUID()
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: viewModel, tabID: tabID, name: "Row read fixture")
        defer { withExtendedLifetime(manager) {} }
        let session = viewModel.session(for: tabID)
        let sessionID = try XCTUnwrap(viewModel.test_ensureSessionBoundToTab(session))
        let creator = makeCandidate(windowID: 93, displayName: "Remote creator")
        session.createdByOverseerSessionID = creator.sessionID
        let host = FakeEndpointHost()
        host.candidates = [creator]
        host.creatorNameConsumers = [viewModel]
        AgentSessionLinkRuntimeBridge.shared.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        AgentSessionLinkRuntimeBridge.shared.noteCandidateReadinessChanged()
        await AgentSessionLinkRuntimeBridge.shared.test_settleMonitorProjectionRefresh()
        let readsBefore = host.candidateReadCount
        for _ in 0 ..< 100 {
            XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.label, "Remote creator")
            XCTAssertEqual(viewModel.agentSidebarLaneCreator(
                tabID: tabID,
                expectedSessionID: sessionID,
                names: viewModel.sidebarCreatorDisplayNames,
                archived: true
            )?.sessionID, creator.sessionID)
        }
        XCTAssertEqual(
            host.candidateReadCount,
            readsBefore,
            "Settled row reads must not enumerate app-wide candidates"
        )
    }

    func testCreatorNameSourceRenameCloseAndReappearanceArePresentationOnly() async {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        await fixture.bridge.test_settleProjections() // Install the initial coherent catalog, as attach does.
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let reads = fixture.host.candidateReadCount
        fixture.bridge.noteCreatorNameSourceChanged(windowID: fixture.observer.windowID, sources: [
            fixture.observer.tabID: .init(
                workspaceID: fixture.observer.workspaceID,
                sessionID: fixture.observer.sessionID,
                name: "  Renamed creator  "
            )
        ])
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Renamed creator")
        XCTAssertEqual(fixture.host.candidateReadCount, reads, "A name delta must not reconstruct candidates")
        // Close immediately, before a deferred rebuild can see the renamed source.
        fixture.host.candidates = [fixture.target]
        fixture.bridge.noteTopologyMayHaveChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Renamed creator")
        XCTAssertEqual(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)?.createdByLabel,
            "Renamed creator"
        )
        XCTAssertTrue(fixture.host.publishedPromptInventories.isEmpty)
        let replacement = makeCandidate(
            windowID: 3,
            sessionID: fixture.observer.sessionID,
            displayName: "Live replacement"
        )
        fixture.host.candidates = [replacement, fixture.target]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.host.creatorNameSnapshot[replacement.sessionID], "Live replacement")
    }

    // MARK: - Candidate presentation coalescing

    /// A readiness burst must collapse into one queued settle: restore-time binding signals used
    /// to each run a full synchronous candidate scan + name publication on the caller's stack.
    func testCandidateReadinessBurstSettlesOnceAndPublishesLatestNames() async throws {
        let fixture = makeFixture()
        for _ in 0 ..< 64 {
            fixture.bridge.noteCandidateReadinessChanged()
        }
        let late = makeCandidate(windowID: 3, displayName: "Late arrival")
        fixture.host.candidates = [fixture.observer, fixture.target, late]
        fixture.bridge.noteCandidateReadinessChanged()
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(
            fixture.host.candidateReadCount, 1,
            "65 signals in one turn must cost one candidate settle, not 65"
        )
        XCTAssertEqual(
            fixture.host.creatorNameSnapshot[late.sessionID], "Late arrival",
            "The coalesced settle rereads live candidates, so the latest names are published"
        )
    }

    /// A signal landing while a publication is still on the stack must re-arm exactly one more
    /// settle — and that settle must never run nested inside the publication.
    func testCandidateReadinessSignalDuringPublicationReArmsOnce() async throws {
        let fixture = makeFixture()
        var fired = false
        var nestedReads = 0
        var insidePublish = false
        fixture.host.onCandidatesRead = { _ in
            if insidePublish { nestedReads += 1 }
        }
        fixture.host.onPublishCreatorNames = {
            // The live edge: a publish reaches pills/session materialization, which signals
            // readiness again. One extra settle must be scheduled for a later turn, not nested.
            guard !fired else { return }
            fired = true
            insidePublish = true
            fixture.bridge.noteCandidateReadinessChanged()
            insidePublish = false
        }
        fixture.bridge.noteCandidateReadinessChanged()
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(
            fixture.host.candidateReadCount, 2,
            "A mid-settle signal must re-arm exactly one more settle"
        )
        XCTAssertEqual(nestedReads, 0, "No settle may run inside another settle's publication")
    }

    /// Restore-scale regression: ~300 sessions over 32 windows, where each publication
    /// materializes a few bound sessions that signal readiness again. Pre-coalesce, every signal
    /// nested a full settle on the main thread; now each publication burst re-arms one settle.
    func testCandidateReadinessStormAtRestoreScaleSettlesOncePerBurstWithoutNesting() async throws {
        let fixture = makeFixture()
        var candidates = [fixture.observer, fixture.target]
        for index in 0 ..< 300 {
            candidates.append(makeCandidate(
                windowID: 3 + index % 32,
                displayName: "Chat \(index)"
            ))
        }
        fixture.host.candidates = candidates

        let materializations = 64
        let perPublish = 4
        var materializationsRemaining = materializations
        var nestedReads = 0
        var insidePublish = false
        fixture.host.onCandidatesRead = { _ in
            if insidePublish { nestedReads += 1 }
        }
        fixture.host.onPublishCreatorNames = {
            // Each live publication can materialize a few bound sessions (status-pill reads
            // reaching session materialization); each one signals readiness again.
            let fired = min(perPublish, materializationsRemaining)
            materializationsRemaining -= fired
            for _ in 0 ..< fired {
                insidePublish = true
                fixture.bridge.noteCandidateReadinessChanged()
                insidePublish = false
            }
        }

        for _ in 0 ..< 96 {
            fixture.bridge.noteCandidateReadinessChanged()
        }
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(nestedReads, 0, "Settles must not nest inside publications")
        XCTAssertEqual(
            materializationsRemaining, 0,
            "The storm must exercise all publication-triggered signals"
        )
        // One settle absorbs the initial burst; each publication-triggered burst re-arms exactly
        // one more, so the count is pinned to the fixture's own constants.
        let bursts = (materializations + perPublish - 1) / perPublish
        XCTAssertEqual(
            fixture.host.candidateReadCount, 1 + bursts,
            "Coalescing must collapse each burst into exactly one settle"
        )
    }

    /// Link operations must not depend on the queued presentation pass: a signal followed by an
    /// add without a drain establishes the same link as before coalescing — including when the
    /// deferred publication itself mutates candidates and signals again.
    func testLinkOperationImmediatelyAfterReadinessSignalIsUnaffectedByQueuedSettle() async throws {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        let midFlight = makeCandidate(windowID: 4, displayName: "Published mid-flight")
        var publicationMutated = false
        fixture.host.onPublishCreatorNames = {
            // The live edge: a publish can materialize sessions and signal again while a link
            // operation is concurrently in flight against the authority.
            guard !publicationMutated else { return }
            publicationMutated = true
            fixture.host.candidates.append(midFlight)
            fixture.bridge.noteCandidateReadinessChanged()
        }
        fixture.bridge.noteCandidateReadinessChanged()
        // No drain: the operation must not wait for the queued settle to run first.
        guard case .added = await addLink(fixture) else {
            return XCTFail("addMonitorLink behind a queued settle must still succeed")
        }
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Planning")
        XCTAssertEqual(
            fixture.host.creatorNameSnapshot[midFlight.sessionID], "Published mid-flight",
            "The deferred publication's own signal must still land exactly once"
        )
        XCTAssertNotNil(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
    }

    /// A producer that re-arms readiness on every publication keeps `pending` true at every poll —
    /// the drain must report `false` after its budget instead of waiting indefinitely — then
    /// converge once the producer is removed.
    func testBoundedDrainReportsNonConvergenceAndRecoversAfterProducerStops() async throws {
        let fixture = makeFixture()
        fixture.host.onPublishCreatorNames = { fixture.bridge.noteCandidateReadinessChanged() }
        fixture.bridge.noteCandidateReadinessChanged()
        let settled = await fixture.bridge.test_settleMonitorProjectionRefresh(maxYields: 64)
        XCTAssertFalse(
            settled,
            "A producer that re-signals on every publish must exhaust the drain budget"
        )
        fixture.host.onPublishCreatorNames = nil
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Planning")
    }

    func testCreatorSoleLinkedObserverNameDeltaRepaintsMenuWithoutAuthorityOrPassiveChanges() async throws {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        guard case .added = await addLink(fixture) else { return XCTFail("setup link failed") }
        await fixture.bridge.test_settleProjections()
        let before = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
        XCTAssertTrue(before.creatorIsOverseer)
        XCTAssertEqual(before.linkedObservers.map(\.displayName), ["Planning"])
        let authorityBefore = await fixture.authority.snapshot()
        let inventoriesBefore = fixture.host.publishedInventoriesByEndpoint
        let passiveBefore = fixture.host.passiveNoticePublicationCount
        let renamed = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            displayName: "Renamed sole overseer"
        )
        fixture.host.candidates = [renamed, fixture.target]
        let readsBefore = fixture.host.candidateReadCount
        fixture.bridge.noteCreatorNameSourceChanged(windowID: renamed.windowID, sources: [
            renamed.tabID: .init(workspaceID: renamed.workspaceID, sessionID: renamed.sessionID, name: "Renamed sole overseer")
        ])
        XCTAssertEqual(fixture.host.candidateReadCount, readsBefore, "The source delta must not discover candidates inline")
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let after = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[fixture.target.domainEndpoint])
        let menu = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
        XCTAssertTrue(menu.creatorIsOverseer)
        XCTAssertEqual(menu.linkedObservers.map(\.displayName), ["Renamed sole overseer"])
        XCTAssertEqual(menu.inboundObserverNames, ["Renamed sole overseer"])
        XCTAssertEqual(after.inbound.map(\.displayName), ["Renamed sole overseer"])
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventoriesBefore)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, passiveBefore)
        let authorityAfter = await fixture.authority.snapshot()
        XCTAssertEqual(authorityAfter, authorityBefore)
    }

    func testCreatorFiftyRowsAcrossThreeWindowConsumersHaveBoundedSettledReads() async throws {
        let consumers = (1 ... 3).map { id in
            AgentModeViewModel(
                testWindowID: 90 + id,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
        }
        let host = FakeEndpointHost()
        let creators = (0 ..< 3).map { makeCandidate(windowID: 91 + $0, displayName: "Creator \($0)") }
        host.candidates = creators
        host.creatorNameConsumers = consumers
        var rows: [(AgentModeViewModel, UUID, UUID, String)] = []
        for index in 0 ..< 50 {
            let consumer = consumers[index % 3]
            let tabID = UUID()
            let sessionID = UUID()
            let session = consumer.session(for: tabID)
            _ = consumer.test_installPersistentSessionBinding(
                sessionID: sessionID,
                on: session,
                updateWorkspaceMetadata: false
            )
            session.createdByOverseerSessionID = creators[index % 3].sessionID
            rows.append((consumer, tabID, sessionID, "Creator \(index % 3)"))
        }
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        bridge.noteCandidateReadinessChanged()
        await bridge.test_settleMonitorProjectionRefresh()
        let readsBefore = host.candidateReadCount
        // Predeclared generous Debug budget: 30 trials of 50 active + 50 archive memory reads,
        // each trial under one second. These are in-process consumers without workspace managers
        // or registered windows: this measures the bounded label getter, not owner updates or UI.
        // Both active/archive getters now avoid the lifecycle/menu workspace walk entirely.
        var durations: [Double] = []
        for _ in 0 ..< 30 {
            let start = Date.timeIntervalSinceReferenceDate
            for (consumer, tabID, sessionID, name) in rows {
                XCTAssertEqual(consumer.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.label, name)
                XCTAssertEqual(consumer.agentSidebarLaneCreator(
                    tabID: tabID,
                    expectedSessionID: sessionID,
                    names: consumer.sidebarCreatorDisplayNames,
                    archived: true
                )?.label, name)
            }
            durations.append(Date.timeIntervalSinceReferenceDate - start)
        }
        XCTAssertEqual(host.candidateReadCount, readsBefore)
        XCTAssertLessThan(try XCTUnwrap(durations.max()), 1.0)
        let sorted = durations.sorted()
        print("CREATOR_ROW_MEMORY_STRESS trials=30 rows=50 consumers=3 median_ms=\(sorted[15] * 1000) p95_ms=\(sorted[28] * 1000) additional_candidate_reads=\(host.candidateReadCount - readsBefore)")
    }

    func testCreatorKnownTabProvenancePreservesFreshAndHydratedNilAndIndexOwnership() throws {
        let viewModel = AgentModeViewModel(
            testWindowID: 92, testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in }, mcpServerEnabler: { true }
        )
        let tabID = UUID()
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: viewModel, tabID: tabID, name: "Provenance")
        defer { withExtendedLifetime(manager) {} }
        let workspace = try XCTUnwrap(manager.activeWorkspace)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        let sessionID = UUID()
        let indexedCreator = UUID()
        let freshCreator = UUID()
        let entry = AgentSessionIndexEntry(
            id: sessionID, tabID: tabID, name: "Archived lane", savedAt: Date(timeIntervalSince1970: 0),
            itemCount: 0, autoEditEnabled: false, createdByOverseerSessionID: indexedCreator,
            hasUnknownConversationContent: false, isMCPOriginated: false,
            worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        viewModel.test_installSessionIndexSnapshot([sessionID: entry], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let first = viewModel.session(for: tabID)
        _ = viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: first, updateWorkspaceMetadata: false)
        first.createdByOverseerSessionID = freshCreator
        first.hasLoadedPersistedState = false
        XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.sessionID, freshCreator)
        let secondTabID = UUID()
        let second = viewModel.session(for: secondTabID)
        XCTAssertEqual(viewModel.runtimeSessionStore.bindingRejection(sessionID, on: second), .conflictingWriter)
        XCTAssertNil(viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: second, updateWorkspaceMetadata: false))
        second.createdByOverseerSessionID = indexedCreator
        // A refused second writer cannot impersonate the first row's provenance.
        XCTAssertNil(second.persistentSessionBindingIdentity)
        XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.sessionID, freshCreator)
        XCTAssertNil(viewModel.agentSidebarLaneCreator(tabID: secondTabID, expectedSessionID: sessionID))
        first.hasLoadedPersistedState = true
        first.createdByOverseerSessionID = nil
        XCTAssertNil(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID))
        viewModel.test_removeSession(tabID: tabID)
        XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID, archived: true)?.sessionID, indexedCreator)
        viewModel.test_setActiveWorkspaceIDForSessionIndex(UUID())
        XCTAssertNil(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID, archived: true))
    }

    func testCreatorWorkspaceReplacementSignalsArchiveAndFencesLatePublication() async throws {
        let viewModel = AgentModeViewModel(
            testWindowID: -1, testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in }, mcpServerEnabler: { true }
        )
        let tabID = UUID()
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: viewModel, tabID: tabID, name: "Name owner")
        defer { withExtendedLifetime(manager) {} }
        let session = viewModel.session(for: tabID)
        let sessionID = try XCTUnwrap(viewModel.test_ensureSessionBoundToTab(session))
        session.createdByOverseerSessionID = sessionID
        let endpoint = try XCTUnwrap(viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID))
        let creator = makeCandidate(
            windowID: endpoint.windowID,
            sessionID: sessionID,
            workspaceID: endpoint.workspaceID,
            tabID: tabID,
            persistentBindingGeneration: endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
            displayName: "Original"
        )
        let host = FakeEndpointHost()
        host.candidates = [creator]
        host.creatorNameConsumers = [viewModel]
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        bridge.noteCandidateReadinessChanged()
        await bridge.test_settleProjections()
        await bridge.test_settleMonitorProjectionRefresh()
        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: .agentSessionLinkOverseerProjectionDidChange,
            object: viewModel,
            queue: nil
        ) { _ in notifications += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        let reads = host.candidateReadCount
        let propsBefore = viewModel.monitorPillPropsByEndpoint
        // Exercise whole-array reload/sync replacement, not an explicit rename notification.
        var replacement = manager.workspaces
        replacement[0].composeTabs[0].name = "Reloaded creator"
        manager.workspaces = replacement
        XCTAssertEqual(host.candidateReadCount, reads)
        XCTAssertEqual(viewModel.monitorPillPropsByEndpoint, propsBefore)
        XCTAssertEqual(notifications, 1, "Archived/unlinked rows need a settled signal even with equal exact props")
        XCTAssertEqual(viewModel.agentSidebarLaneCreator(
            tabID: tabID,
            expectedSessionID: sessionID,
            names: viewModel.sidebarCreatorDisplayNames,
            archived: true
        )?.label, "Reloaded creator")
        let stale = AgentMonitorPillProps(
            sessionID: sessionID,
            endpoint: endpoint,
            outbound: [],
            inbound: [],
            recentNotices: [],
            canAddReason: nil
        )
        XCTAssertNotNil(host.agentSessionLinkCandidate(for: endpoint, includeLocation: false), "The name fixture must prove the actual VM endpoint")
        viewModel.agentSessionLinkPublishProjection(stale, to: endpoint)
        XCTAssertEqual(viewModel.agentSidebarOversightMenuProps(tabID: tabID, expectedSessionID: sessionID)?.createdByLabel, "Reloaded creator")
        session.hasLoadedPersistedState = true
        session.createdByOverseerSessionID = nil
        viewModel.agentSessionLinkPublishProjection(stale, to: endpoint)
        XCTAssertNil(viewModel.agentSidebarOversightMenuProps(tabID: tabID, expectedSessionID: sessionID)?.creatorSessionID)
        // Same UUID, new incarnation cannot inherit the old exact menu.
        _ = viewModel.test_installPersistentSessionBinding(sessionID: nil, on: session, updateWorkspaceMetadata: false)
        _ = viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: session, updateWorkspaceMetadata: false)
        XCTAssertNil(viewModel.agentSidebarOversightMenuProps(tabID: tabID, expectedSessionID: sessionID))
    }

    func testCreatorProjectionUsesSuppliedLiveNamesWithoutFallbackDiscovery() async throws {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        await fixture.bridge.test_settleProjections() // Install the initial coherent catalog, as attach does.
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let menu = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertEqual(menu.createdByLabel, "Planning")
        XCTAssertEqual(
            fixture.host.creatorLabelLookupCount,
            0,
            "Supplied live creator names must not trigger fallback discovery"
        )
    }

    func testTargetMenuOffersOnlyExistingOverseersButRetainsUnavailableLinkedObserver() async throws {
        let fixture = makeFixture()
        let existingOverseer = makeCandidate(windowID: 3, displayName: "Existing overseer")
        let ordinaryLane = makeCandidate(windowID: 4, displayName: "Ordinary lane")
        fixture.host.candidates = [
            fixture.observer,
            fixture.target,
            existingOverseer,
            ordinaryLane
        ]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ), case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: existingOverseer.domainEndpoint,
            targetEndpoint: fixture.observer.domainEndpoint
        ) else {
            return XCTFail("setup links failed")
        }
        await fixture.bridge.test_settleProjections()
        XCTAssertTrue(try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[existingOverseer.domainEndpoint]
        ).isOverseer)
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[ordinaryLane.domainEndpoint], "Unlinked UI defaults are not authoritative projections")

        // Keep the authority relationship but remove its live candidate. This is the unlink path that
        // must survive an observer closing or otherwise becoming unavailable.
        fixture.host.candidates = [fixture.target, existingOverseer, ordinaryLane]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()

        let menu = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertEqual(menu.linkedObservers.map(\.observerEndpoint), [fixture.observer.domainEndpoint])
        guard case .linked(_, peerCurrentlyEligible: false) = menu.linkedObservers.first?.relationship else {
            return XCTFail("the unavailable linked observer must remain visible for unlink")
        }
        XCTAssertEqual(
            menu.availableObservers.map(\.displayName),
            ["Existing overseer"],
            "ordinary live Agent lanes must not appear as Add choices"
        )
    }

    func testSidebarAddFailsClosedWhenPresentedOverseerLosesItsFinalLinkBeforeActivation() async throws {
        let fixture = makeFixture()
        let newTarget = makeCandidate(windowID: 3, displayName: "New target")
        fixture.host.candidates = [fixture.observer, fixture.target, newTarget]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }
        await fixture.bridge.test_settleProjections()
        let presentedMenu = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: newTarget.domainEndpoint)
        )
        XCTAssertEqual(
            presentedMenu.availableObservers.map(\.observerEndpoint),
            [fixture.observer.domainEndpoint]
        )
        let currentReference = await linkReference(fixture)
        let existingReference = try XCTUnwrap(currentReference)
        let pair = AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: newTarget.sessionID
        )
        var revokedDuringAdd = false
        fixture.bridge.test_afterReservationBeforeActivation = { pendingPair in
            guard pendingPair == pair, !revokedDuringAdd else { return }
            revokedDuringAdd = true
            let disposition = await fixture.authority.revoke(
                linkID: existingReference.linkID,
                generation: existingReference.generation,
                reason: .userRequested
            )
            guard case .revoked = disposition else {
                return XCTFail("expected the former overseer's final link to revoke")
            }
        }

        let outcome = await fixture.bridge.addSidebarMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: newTarget.domainEndpoint
        )

        XCTAssertTrue(revokedDuringAdd)
        XCTAssertEqual(
            outcome,
            .rejected(message: AgentSessionLinkRuntimeBridge.existingOverseerRequiredMessage)
        )
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
        let remainsOverseer = await fixture.authority.hasActiveOutboundLink(
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertFalse(remainsOverseer)
    }

    /// The inbound `Session ID…` sheet resolves a session that is not an overseer yet and the
    /// general establishment path accepts it — the same Add the observer-side "Oversee" menu
    /// uses — so the new overseer's tools are advertised with the first link.
    func testLinkOverseerBySessionIDAcceptsNonOverseerEligibleSession() async throws {
        let fixture = makeFixture()

        let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
            rawSessionID: fixture.observer.sessionID.uuidString,
            excludingTargetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(resolution, .success(.candidate(fixture.observer)))

        // Bridge-level half of the sheet flow: the general exact-endpoint Add the sheet submit
        // calls (VM `addAgentOversightLink`). Sheet→callback routing is covered separately.
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("general Add of a zero-link overseer should succeed")
        }
        await fixture.bridge.test_settleProjections()
        let outbound = await fixture.authority.hasActiveOutboundLink(
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertTrue(outbound)
        try await AsyncTestWait.waitUntil("new overseer advertised") {
            await fixture.advertisement.count(of: fixture.observer.sessionID) >= 1
        }
    }

    func testLinkOverseerBySessionIDResolvesExistingOverseer() async {
        let fixture = makeFixture()
        let secondTarget = makeCandidate(windowID: 3, displayName: "Second target")
        fixture.host.candidates = [fixture.observer, fixture.target, secondTarget]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }

        let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
            rawSessionID: fixture.observer.sessionID.uuidString,
            excludingTargetSessionID: secondTarget.sessionID
        )
        XCTAssertEqual(resolution, .success(.candidate(fixture.observer)))
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: secondTarget.domainEndpoint
        ) else {
            return XCTFail("existing overseer should accept another target")
        }
    }

    func testLinkOverseerBySessionIDRefusesIneligibleSession() async {
        let fixture = makeFixture()
        let mcpControlled = makeCandidate(
            windowID: 3, isMCPControlled: true, displayName: "Controlled"
        )
        let mcpOriginated = makeCandidate(
            windowID: 4, isMCPOriginated: true, displayName: "MCP originated"
        )
        let roleDenied = makeCandidate(
            windowID: 5, roleAllowsOutboundMonitoring: false, displayName: "Role denied"
        )
        let child = makeCandidate(
            windowID: 6, isTopLevel: false, displayName: "Child"
        )
        fixture.host.candidates = [
            fixture.observer, fixture.target, mcpControlled, mcpOriginated, roleDenied, child
        ]

        for session in [mcpControlled, mcpOriginated, roleDenied, child] {
            let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
                rawSessionID: session.sessionID.uuidString,
                excludingTargetSessionID: fixture.target.sessionID
            )
            XCTAssertEqual(
                resolution,
                .failure(AgentOversightResolutionMessage(
                    message: AgentSessionLinkEndpointEligibility.roleDeniedReason
                )),
                "\(session.displayName) must stay refused"
            )
            let outcome = await fixture.bridge.addMonitorLink(
                observerEndpoint: session.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint
            )
            switch outcome {
            case .added, .alreadyLinked:
                return XCTFail("\(session.displayName) must stay refused at Add time")
            case .failed, .rejected:
                break
            }
        }
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
    }

    func testLinkOverseerBySessionIDAlreadyLinkedResolvesDone() async {
        let fixture = makeFixture()
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }

        let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
            rawSessionID: fixture.observer.sessionID.uuidString,
            excludingTargetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(resolution, .success(.alreadyLinked))
    }

    func testExactStopUnlinksOnlyTheSelectedObserverFromAMultiObserverTarget() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, secondObserver, fixture.target]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ), case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: secondObserver.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup links failed")
        }
        let firstInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let firstItem = try XCTUnwrap(firstInputs.outbound.items.first)
        let firstReference = DomainAgentSessionLinkReference(
            linkID: firstItem.linkID,
            generation: firstItem.generation
        )

        let outcome = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: firstReference
        )

        XCTAssertEqual(outcome, .stopped)
        let stoppedInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let survivingInputs = await fixture.authority.projectionInputs(
            forEndpoint: secondObserver.domainEndpoint
        )
        let targetInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertTrue(stoppedInputs.outbound.items.isEmpty)
        XCTAssertEqual(survivingInputs.outbound.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertEqual(targetInputs.inbound.items.map(\.observerSessionID), [secondObserver.sessionID])
        XCTAssertEqual(fixture.host.installCountsBySession[fixture.target.sessionID], 1)
    }

    func testExactStopRejectsMismatchedGrantEndpointsWithoutMutation() async throws {
        let fixture = makeFixture()
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup add failed")
        }
        let inputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let item = try XCTUnwrap(inputs.outbound.items.first)
        let reference = DomainAgentSessionLinkReference(
            linkID: item.linkID,
            generation: item.generation
        )
        let wrongObserver = makeCandidate(
            windowID: 9,
            sessionID: fixture.observer.sessionID,
            displayName: "Wrong observer incarnation"
        )
        let wrongTarget = makeCandidate(
            windowID: 10,
            sessionID: fixture.target.sessionID,
            displayName: "Wrong target incarnation"
        )
        let authorityBefore = await fixture.authority.snapshot()

        let observerMismatch = await fixture.bridge.stopMonitorLink(
            observerEndpoint: wrongObserver.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: reference
        )
        let targetMismatch = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: wrongTarget.domainEndpoint,
            expectedReference: reference
        )

        let staleMessage = "That oversight relationship is no longer active."
        XCTAssertEqual(observerMismatch, .failed(message: staleMessage))
        XCTAssertEqual(targetMismatch, .failed(message: staleMessage))
        let authorityAfter = await fixture.authority.snapshot()
        let activeGrant = await fixture.authority.activeGrant(for: reference)
        XCTAssertEqual(authorityAfter, authorityBefore)
        XCTAssertEqual(activeGrant?.observer, fixture.observer.domainEndpoint)
        XCTAssertEqual(activeGrant?.target, fixture.target.domainEndpoint)
    }

    func testDeadObserverCanBeUnlinkedFromTheTargetsAuthorityRecordedGrant() async throws {
        let fixture = makeFixture()
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup add failed")
        }
        let inputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let item = try XCTUnwrap(inputs.outbound.items.first)
        let reference = DomainAgentSessionLinkReference(
            linkID: item.linkID,
            generation: item.generation
        )
        // Do not run a stale-endpoint sweep. The menu captured this exact authority relationship
        // while the observer was live; Stop must not require that candidate to remain available.
        fixture.host.candidates = [fixture.target]

        let outcome = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: reference
        )

        XCTAssertEqual(outcome, .stopped)
        let activeGrant = await fixture.authority.activeGrant(for: reference)
        let targetInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertNil(activeGrant)
        XCTAssertTrue(targetInputs.inbound.items.isEmpty)
    }

    func testCandidateReadinessRepaintsMenusWithoutPromptInventoryPassiveSamplesOrAuthorityChanges() async throws {
        let fixture = makeFixture()
        let otherTarget = makeCandidate(
            windowID: 3,
            roleAllowsOutboundMonitoring: false,
            displayName: "Other target"
        )
        fixture.host.candidates.append(otherTarget)
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: otherTarget.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }
        await fixture.bridge.test_settleProjections()
        let before = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertEqual(before.availableObservers.map(\.observerEndpoint), [fixture.observer.domainEndpoint])
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: fixture.target.domainEndpoint)?.availableObserverCount, 1)
        let inventoryBefore = fixture.host.publishedInventoriesByEndpoint
        let passivePublicationsBefore = fixture.host.passiveNoticePublicationCount
        let authorityBefore = await fixture.authority.snapshot()

        let loadingObserver = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            hasLoadedPersistedState: false,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        fixture.host.candidates = [loadingObserver, fixture.target, otherTarget]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()

        let repainted = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertTrue(repainted.availableObservers.isEmpty)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: fixture.target.domainEndpoint)?.availableObserverCount, 0, "Candidate readiness invalidates the census without an authority revision")
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventoryBefore)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, passivePublicationsBefore)
        let authorityAfter = await fixture.authority.snapshot()
        XCTAssertEqual(authorityAfter, authorityBefore)

        fixture.host.candidates = [fixture.observer, fixture.target, otherTarget]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: fixture.target.domainEndpoint)?.availableObserverCount, 1, "Readiness recovery also invalidates the census at the same authority revision")
        let recoveredAuthority = await fixture.authority.snapshot()
        XCTAssertEqual(recoveredAuthority, authorityBefore)
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventoryBefore)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, passivePublicationsBefore)
    }

    func testClosingWindowInvalidatesWarmCensusAfterClosingFlagChanges() async {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        let window = WindowState()
        addTeardownBlock { @MainActor in
            window.beginClose()
            await window.tearDown()
        }
        let fixture = makeFixture(observerWindowID: window.windowID, targetWindowID: window.windowID + 100)
        fixture.bridge.attach(host: fixture.host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case .added = await addLink(fixture) else { return XCTFail("setup link failed") }
        await fixture.bridge.test_settleProjections()
        let otherTarget = makeCandidate(windowID: window.windowID + 200)
        fixture.host.candidates.append(otherTarget)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 1)

        let productionSignal = AgentSessionLinkCandidateReadinessSignal.onChange
        var closingValuesAtEmission: [Bool] = []
        AgentSessionLinkCandidateReadinessSignal.onChange = {
            closingValuesAtEmission.append(window.isClosing)
            productionSignal?() // Exercise attach's real synchronous routing, not a test invalidator.
        }
        // Model exact lookup becoming absent without notifying the bridge ourselves.
        fixture.host.candidates.removeAll { $0.domainEndpoint == fixture.observer.domainEndpoint }
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 1, "Negative control: a warm census is stale until the owner emits")
        window.beginClose()
        XCTAssertEqual(closingValuesAtEmission.first, true, "A pre-flip emission would re-cache the closing observer")
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 0)
        let emissionCount = closingValuesAtEmission.count
        window.beginClose()
        XCTAssertEqual(closingValuesAtEmission.count, emissionCount, "Repeated close does not re-emit")
    }

    func testRemovingLinkedObserverSessionInvalidatesWarmCensusBeforeBindingEndedHop() async throws {
        let host = FakeEndpointHost()
        let observer = makeCandidate(windowID: 92)
        let target = makeCandidate(windowID: 93)
        let otherTarget = makeCandidate(windowID: 94)
        let vm = AgentModeViewModel(
            testWindowID: observer.windowID,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let session = vm.session(for: observer.tabID)
        _ = vm.test_installPersistentSessionBinding(sessionID: observer.sessionID, on: session, updateWorkspaceMetadata: false)
        host.candidates = [observer, target, otherTarget]
        host.resolveCurrentCandidate = { candidate in
            candidate.domainEndpoint == observer.domainEndpoint && vm.sessions[observer.tabID] == nil ? nil : candidate
        }
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case let .added(linkID, _) = await bridge.addMonitorLink(
            observerEndpoint: observer.domainEndpoint, targetEndpoint: target.domainEndpoint
        ) else { return XCTFail("setup link failed") }
        addTeardownBlock { @MainActor in
            let remaining = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observer.sessionID)
            if let owned = remaining.items.first(where: { $0.linkID == linkID }) {
                await bridge.revokeLink(linkID: owned.linkID, generation: owned.generation)
            }
            await bridge.test_settleProjections()
        }
        await bridge.test_settleProjections()
        let inventory = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observer.sessionID)
        let item = try XCTUnwrap(inventory.items.first { $0.linkID == linkID })
        XCTAssertEqual(bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 1)

        vm.test_removeSession(tabID: observer.tabID) // real sessions.removeValue and didSet
        XCTAssertNil(host.agentSessionLinkCandidate(for: observer.domainEndpoint, includeLocation: false))
        // No await, manual invalidation, or catalog refresh may heal this witness.
        XCTAssertEqual(bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 0)
        XCTAssertEqual(bridge.sidebarOversightSummary(for: target.domainEndpoint)?.linkedObserverCount, 1, "The stored membership has not yet been asynchronously retired")
        await bridge.revokeLink(linkID: item.linkID, generation: item.generation)
        await bridge.test_settleProjections()
    }

    func testEachObserverEligibilityAndIncarnationInputInvalidatesWarmCensus() async throws {
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        // Closing-window existence and sessions.removeValue are exercised by the boundary tests
        // above; authority membership revisions retain the existing 250-row revocation witness.
        for input in ["durable-binding", "hydration", "parentage", "mcp-control", "mcp-origin", "binding-transition", "deletion", "role-policy", "binding-incarnation", "session-identity"] {
            let fixture = makeFixture()
            let observer = fixture.observer
            let session = AgentModeViewModel.TabSession(tabID: observer.tabID)
            session.beginPersistentBindingTransition()
            try session.installPersistentSessionBinding(.init(tabID: observer.tabID, sessionID: observer.sessionID, generation: XCTUnwrap(observer.persistentBindingGeneration), workspaceID: observer.workspaceID))
            let scope = AgentSessionRuntimeStore().makeScope()
            scope.replaceSessions([session.tabID: session])
            let controlIdentity = try controlWriterIdentity(for: session, scope: scope)
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let registration = await AgentRunSessionStore.register(sessionID: observer.sessionID)
            addTeardownBlock { await AgentRunSessionStore.cleanup(registration: registration) }
            func context(_ kind: AgentModelCatalog.TaskLabelKind) -> AgentModeViewModel.AgentMCPControlContext {
                .init(
                    sessionID: observer.sessionID, activationID: UUID(), writerIdentity: controlIdentity, registration: registration,
                    currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
                    originatingConnectionID: nil,
                    interactionTransport: .mcp(sessionID: observer.sessionID, originatingConnectionID: nil),
                    suppressUserNotifications: true, forceAutoEditEnabled: false,
                    autoEditEnabledBeforeOverride: session.autoEditEnabled, taskLabelKind: kind, autoEditOverride: nil
                )
            }
            if input == "role-policy" { session.mcpControlContext = context(.pair) }
            fixture.host.resolveCurrentCandidate = { [self] candidate in
                guard candidate.domainEndpoint == observer.domainEndpoint else { return candidate }
                var current = makeCandidate(
                    windowID: observer.windowID, sessionID: session.activeAgentSessionID ?? observer.sessionID,
                    workspaceID: observer.workspaceID, tabID: observer.tabID,
                    persistentBindingGeneration: session.persistentSessionBindingIdentity?.generation,
                    bindingTransitionGeneration: session.bindingTransitionGeneration,
                    hasLoadedPersistedState: session.hasLoadedPersistedState,
                    bindingTransitionInProgress: session.bindingTransitionInProgress,
                    isTopLevel: session.parentSessionID == nil,
                    isMCPControlled: input != "role-policy" && session.mcpControlContext != nil,
                    isMCPOriginated: session.isMCPOriginated,
                    roleAllowsOutboundMonitoring: AgentSessionLinkToolPolicy.allowsOutboundMonitoring(taskLabelKind: session.mcpControlContext?.taskLabelKind),
                    isDeletionInProgress: AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: observer.sessionID)
                )
                current.restorationReadiness = session.qualifiedRestorationReadiness
                return current
            }
            // For role-policy alone, mask the independently tested MCP-control predicate so a
            // task-label-only change has to invalidate the census even when control presence is equal.
            fixture.bridge.attach(host: fixture.host)
            guard case .added = await addLink(fixture) else { return XCTFail("setup failed for \(input)") }
            await fixture.bridge.test_settleProjections()
            let target = makeCandidate(windowID: 3)
            fixture.host.candidates.append(target)
            XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 1, input)
            var deletion: AgentSessionDeletionRegistry.AttemptToken?
            switch input {
            case "durable-binding": session.installPersistentSessionBinding(nil)
            case "hydration": session.hasLoadedPersistedState = false
            case "parentage": session.parentSessionID = UUID()
            case "mcp-control": session.mcpControlContext = context(.pair)
            case "mcp-origin": session.isMCPOriginated = true
            case "binding-transition": session.beginPersistentBindingTransition()
            case "deletion": deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: observer.sessionID)
            case "role-policy": session.mcpControlContext = context(.explore)
            case "binding-incarnation": session.installPersistentSessionBinding(.init(tabID: observer.tabID, sessionID: observer.sessionID))
            default: session.installPersistentSessionBinding(.init(tabID: observer.tabID, sessionID: UUID()))
            }
            XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 0, "\(input) must invalidate synchronously, without a test-issued readiness call or async revocation")
            if let deletion {
                AgentSessionDeletionRegistry.shared.didFailDurableDeletion(deletion)
                XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 1, "Deletion rollback must invalidate too")
            }
            await fixture.bridge.test_settleMonitorProjectionRefresh()
        }
    }

    // MARK: - Activity high-water

    func testActivityHighWaterObservedByOneSeenActionIsRetainedForEveryExactTargetObserver() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let secondOutcome = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = secondOutcome,
              let firstReference = await linkReference(fixture),
              let secondReference = await linkReference(fixture, observer: secondObserver.sessionID)
        else { return XCTFail("missing active links") }

        XCTAssertNotEqual(firstReference, secondReference)

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        let markedSeen = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: firstReference
        )
        XCTAssertEqual(markedSeen, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first?.hasUnreadActivity,
            false
        )

        // A later regressed sample cannot hide the high-water from the other observer.
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .idle,
            board: .empty,
            idleForSend: true,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 50)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleMonitorProjectionRefresh()

        XCTAssertEqual(
            fixture.host.publishedProps[secondObserver.sessionID]?.outbound.first?.lastActivityAt,
            Date(timeIntervalSince1970: 200)
        )
        XCTAssertEqual(
            fixture.host.publishedProps[secondObserver.sessionID]?.outbound.first?.hasUnreadActivity,
            true,
            "the other exact observer must still compare its own baseline with the target high-water"
        )
    }

    // MARK: - Unread since seen

    func testSeenUsesPollAuthorization() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("missing active link") }
        await publishTargetActivity(fixture, status: .running, activity: 200)

        var observedOperations: [DomainAgentSessionTargetOperation] = []
        fixture.bridge.test_observeSeenAuthorizationOperation = { operation in
            observedOperations.append(operation)
        }

        let markedSeen = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        fixture.bridge.test_observeSeenAuthorizationOperation = nil

        XCTAssertEqual(markedSeen, .marked)
        XCTAssertEqual(observedOperations, [.monitorPoll])
    }

    func testSeenCommitsPostValidationActivityAndDeniesAReboundTarget() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("missing active link") }

        let settledDuringValidation = Date(timeIntervalSince1970: 200)
        fixture.bridge.test_duringFinalSeenLeaseValidation = {
            fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
                sessionID: fixture.target.sessionID,
                displayName: "Build API",
                providerDisplayName: "Codex CLI",
                status: .running,
                board: .empty,
                idleForSend: false,
                pendingInteractionKind: nil,
                latestVisibleAssistantPreview: nil,
                visibleRowCount: 1,
                lastActivityAt: settledDuringValidation
            )
            await Task.yield()
        }

        let markedSeen = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        fixture.bridge.test_duringFinalSeenLeaseValidation = nil
        XCTAssertEqual(markedSeen, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.lastActivityAt, settledDuringValidation)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)

        let reboundTarget = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration + 1,
            displayName: "Build API (rebound)"
        )
        fixture.bridge.test_duringFinalSeenLeaseValidation = {
            fixture.host.candidates = [fixture.observer, reboundTarget]
            await Task.yield()
        }
        let deniedAfterRebind = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        fixture.bridge.test_duringFinalSeenLeaseValidation = nil
        guard case .failed = deniedAfterRebind else {
            return XCTFail("a target rebound during final validation must deny Seen")
        }
    }

    func testUnreadBaselinesReadThenTracksStrictlyNewerActivityUntilAcknowledged() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("missing active link") }

        // The first authoritative row baselines against current activity: work the target did before
        // the user was granted oversight is not something they missed.
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
        XCTAssertEqual(outboundRow(fixture)?.lastActivityAt, Date(timeIntervalSince1970: 100))

        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)

        // Repainting an unread row is not review. Only an explicit acknowledgement clears it, which
        // is why opening or scrolling the dashboard changes nothing here.
        await fixture.bridge.test_settleProjections()
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)

        let marked = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(marked, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)

        let repeated = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(repeated, .alreadySeen)

        // A regressed sample cannot re-flag activity the user already acknowledged.
        await publishTargetActivity(fixture, status: .idle, activity: 150)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
        await publishTargetActivity(fixture, status: .running, activity: 300)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)
    }

    func testMarkSeenIsScopedToTheExactObserverAndReference() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let secondOutcome = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = secondOutcome,
              let firstReference = await linkReference(fixture),
              let secondReference = await linkReference(fixture, observer: secondObserver.sessionID)
        else { return XCTFail("missing active links") }

        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)
        XCTAssertEqual(outboundRow(fixture, observer: secondObserver.sessionID)?.hasUnreadActivity, true)

        let marked = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: firstReference
        )
        XCTAssertEqual(marked, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
        XCTAssertEqual(
            outboundRow(fixture, observer: secondObserver.sessionID)?.hasUnreadActivity,
            true,
            "acknowledgement is observer-local: one overseer cannot clear another's signal"
        )

        // Another observer's live reference is not a proof of this observer's grant.
        guard case .failed = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: secondReference
        ) else {
            return XCTFail("a foreign reference unexpectedly acknowledged this observer's row")
        }
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture, observer: secondObserver.sessionID)?.hasUnreadActivity, true)
    }

    // MARK: - Passive status notices

    private func passiveSnapshot(
        _ fixture: Fixture,
        observer: AgentSessionLinkEndpointCandidate? = nil
    ) -> AgentSessionLinkPassiveStatusNotices.Snapshot? {
        fixture.host.publishedPassiveNoticesByEndpoint[(observer ?? fixture.observer).domainEndpoint]
    }

    private func passiveTransitions(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot?
    ) -> [String] {
        snapshot?.entries.map { "\($0.fromStatus.rawValue)->\($0.toStatus.rawValue)" } ?? []
    }

    /// Collection is an always-on property of a live, eligible direct link, so there is nothing to
    /// switch on: settling the authoritative pass is the whole setup.
    private func settlePassive(_ fixture: Fixture) async {
        await fixture.bridge.test_settleMonitorProjectionRefresh()
    }

    func testFirstDirectLinkBaselinesSilentlyAndOnlyTheAuthoritativePassSamplesTransitions() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await settlePassive(fixture)

        // The observer never asked for this and the dashboard switch is a different setting entirely,
        // so it stays off while collection runs.
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )
        let baseline = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertTrue(baseline.isEnabled)
        XCTAssertTrue(baseline.isDeliverable)
        XCTAssertTrue(baseline.entries.isEmpty, "the first link is not a claim that past work is news")

        // Ordinary Idle -> Running churn is never narrated.
        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), [])

        await publishTargetActivity(fixture, status: .idle, activity: 300)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->idle"])
        let entry = try XCTUnwrap(passiveSnapshot(fixture)?.entries.first)
        XCTAssertEqual(entry.targetSessionID, fixture.target.sessionID)
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertEqual(
            entry.displayName,
            inventory.items.first?.displayName,
            "a queued notice is agent-facing, so it carries the grant's name and not a live substitute"
        )

        // The presentation-only repaint reads exactly the live status the rows do, so it is the path
        // that must not narrate: change status, repaint, and prove nothing was sampled or published.
        let publications = fixture.host.passiveNoticePublicationCount
        let settledRevision = try XCTUnwrap(passiveSnapshot(fixture)?.queueRevision)
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .awaitingUser,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: .approval,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 400)
        )
        fixture.bridge.requestMonitorLocationRefresh(
            forExactTargetEndpoints: [fixture.target.domainEndpoint]
        )
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.status, .awaitingUser, "the repaint did render the change")
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        XCTAssertEqual(passiveSnapshot(fixture)?.queueRevision, settledRevision)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->idle"])

        // The next authoritative pass observes the same change from the *unadvanced* baseline, which
        // is what proves the repaint left the reducer's state alone rather than merely staying quiet.
        // First-to-final coalescing then reports the whole still-pending interval, so the surviving
        // entry opens at `running` — where the interval began — rather than at the intermediate idle.
        await publishTargetActivity(fixture, status: .awaitingUser, activity: 400)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->waiting"])
    }

    /// An observer with no direct outbound link publishes no queue at all, so an unrelated endpoint
    /// cannot be handed one by the always-on pass.
    func testAnObserverWithNoDirectLinkGetsNoQueue() async {
        let fixture = makeFixture()
        await settlePassive(fixture)
        XCTAssertTrue(fixture.host.publishedPassiveNoticesByEndpoint.isEmpty)
    }

    func testPassiveQueueFollowsMembershipAndClearsWhenTheLastLinkGoesAway() async {
        let fixture = makeFixture()
        let secondTarget = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondTarget]
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerSessionID: fixture.observer.sessionID,
                  rawTargetSessionID: secondTarget.sessionID.uuidString
              ),
              let secondReference = await linkReference(fixture, target: secondTarget.sessionID),
              let firstReference = await linkReference(fixture)
        else { return XCTFail("missing active links") }

        await settlePassive(fixture)
        for target in [fixture.target, secondTarget] {
            await publishActivity(fixture, for: target, status: .running, activity: 200)
            await publishActivity(fixture, for: target, status: .idle, activity: 300)
        }
        XCTAssertEqual(passiveSnapshot(fixture)?.entries.count, 2)
        XCTAssertEqual(
            passiveSnapshot(fixture)?.linkSetRevision,
            fixture.host.publishedPromptInventories[fixture.observer.sessionID]?.linkSetRevision,
            "a queue that cannot be matched to the current inventory can never be delivered"
        )

        let stoppedSecond = await fixture.bridge.stopMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: secondTarget.sessionID,
            linkID: secondReference.linkID,
            generation: secondReference.generation
        )
        XCTAssertEqual(stoppedSecond, .stopped)
        XCTAssertEqual(
            passiveSnapshot(fixture)?.entries.map(\.targetSessionID),
            [fixture.target.sessionID],
            "a revoked target's pending notice is pruned rather than left deliverable"
        )
        XCTAssertEqual(
            passiveSnapshot(fixture)?.linkSetRevision,
            fixture.host.publishedPromptInventories[fixture.observer.sessionID]?.linkSetRevision
        )

        // Losing the last link publishes one terminal empty snapshot and drops the reducer, so no
        // backlog can survive hidden and start narrating again when a later link is added.
        let stoppedFirst = await fixture.bridge.stopMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: fixture.target.sessionID,
            linkID: firstReference.linkID,
            generation: firstReference.generation
        )
        XCTAssertEqual(stoppedFirst, .stopped)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(passiveSnapshot(fixture)?.isEnabled, false)
        XCTAssertEqual(passiveSnapshot(fixture)?.entries.isEmpty, true)
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )

        // Re-adding a link restarts collection automatically, on a *fresh* queue epoch: the new
        // relationship baselines silently and then narrates its own changes rather than resuming the
        // retired queue's history.
        let retiredEpoch = passiveSnapshot(fixture)?.queueEpoch
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(passiveSnapshot(fixture)?.isEnabled, true)
        XCTAssertNotEqual(passiveSnapshot(fixture)?.queueEpoch, retiredEpoch)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), [])
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.autoWakeOnUpdatesEnabled,
            false,
            "the persisted setting is untouched by link churn"
        )
        await publishTargetActivity(fixture, status: .running, activity: 400)
        await publishTargetActivity(fixture, status: .idle, activity: 500)
        XCTAssertEqual(
            passiveTransitions(passiveSnapshot(fixture)),
            ["running->idle"],
            "the fresh relationship collects from its own baseline"
        )
    }

    func testSparseRefreshRetiresMissingPassiveOwnerWithoutTouchingLiveSibling() async throws {
        let fixture = makeFixture()
        let sibling = makeCandidate(windowID: 3, displayName: "Live observer")
        fixture.host.candidates.append(sibling)
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerEndpoint: sibling.domainEndpoint,
                  targetEndpoint: fixture.target.domainEndpoint
              )
        else { return XCTFail("missing active links") }
        await settlePassive(fixture)
        await publishTargetActivity(fixture, status: .running, activity: 200)
        await publishTargetActivity(fixture, status: .idle, activity: 300)
        let retired = try XCTUnwrap(passiveSnapshot(fixture))
        let receipt = AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: retired)

        // Close an exact observer while another observer keeps the same target live. Its missing
        // candidate prevents ordinary last-link projection reconciliation from clearing the queue.
        fixture.host.candidates = [fixture.target, sibling]
        await fixture.bridge.invalidate(endpoint: fixture.observer.domainEndpoint, reason: .observerEndpointInvalidated)
        await fixture.authority.clearRecentRevocationNotices(forEndpoint: fixture.observer.domainEndpoint)
        let liveQueue = try XCTUnwrap(passiveSnapshot(fixture, observer: sibling))
        let fullReads = fixture.host.candidateReadCount
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.target.sessionID])
        XCTAssertEqual(fixture.host.candidateReadCount, fullReads, "Sparse cleanup must not enumerate global candidates")
        XCTAssertEqual(passiveSnapshot(fixture, observer: sibling), liveQueue, "Unrelated live ownership and its queued edge remain intact")

        let publications = fixture.host.passiveNoticePublicationCount
        fixture.bridge.applyPassiveMonitorNoticeReceipt(receipt, observerEndpoint: fixture.observer.domainEndpoint)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications, "A delayed receipt must find no retired reducer to republish")
        XCTAssertEqual(passiveSnapshot(fixture), retired, "Nothing may publish to the closed incarnation")
    }

    func testPassiveReceiptAppliesOncePerQueueRevisionAndRepublishesImmediately() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await settlePassive(fixture)
        await publishTargetActivity(fixture, status: .running, activity: 200)
        await publishTargetActivity(fixture, status: .idle, activity: 300)

        let claimed = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(claimed.entries.count, 1)
        let receipt = AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: claimed)
        let publications = fixture.host.passiveNoticePublicationCount

        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.observer.domainEndpoint
        )
        let reduced = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertTrue(reduced.entries.isEmpty)
        XCTAssertGreaterThan(reduced.queueRevision, claimed.queueRevision)
        XCTAssertEqual(
            fixture.host.passiveNoticePublicationCount,
            publications + 1,
            "the reduced queue must be republished before a second natural dispatch can reclaim it"
        )

        // Duplicate delivery of the same batch, and a receipt addressed to an endpoint that holds no
        // queue, both change nothing.
        let afterAcceptancePublications = fixture.host.passiveNoticePublicationCount
        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(passiveSnapshot(fixture), reduced)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, afterAcceptancePublications, "Duplicate acceptance is not a new publication")
        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertNil(fixture.host.publishedPassiveNoticesByEndpoint[fixture.target.domainEndpoint])

        // A status that changed after the batch was claimed stays owed: the stale receipt cannot
        // acknowledge an edge it never carried.
        await publishTargetActivity(fixture, status: .awaitingUser, activity: 400)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["idle->waiting"])
        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["idle->waiting"])
    }

    func testPassiveQueueIsScopedToTheExactObserverIncarnation() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerSessionID: secondObserver.sessionID,
                  rawTargetSessionID: fixture.target.sessionID.uuidString
              )
        else { return XCTFail("missing active links") }

        await settlePassive(fixture)
        await publishTargetActivity(fixture, status: .running, activity: 200)
        await publishTargetActivity(fixture, status: .idle, activity: 300)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->idle"])
        XCTAssertEqual(
            passiveTransitions(passiveSnapshot(fixture, observer: secondObserver)),
            ["running->idle"],
            "each overseer collects on its own behalf, from its own baseline"
        )
        XCTAssertEqual(
            fixture.host.publishedProps[secondObserver.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )

        // The tab rebinds: the retired incarnation's queue is dropped, and the replacement baselines
        // fresh rather than resuming a backlog it was never granted.
        let retiredQueue = passiveSnapshot(fixture)
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: UUID(),
            displayName: "Planning"
        )
        fixture.host.candidates = [rebound, fixture.target, secondObserver]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: rebound.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ) else { return XCTFail("re-add from the replacement incarnation failed") }

        // The replacement incarnation collects on its own behalf, from its own baseline and its own
        // queue epoch. What must never happen is inheriting the retired incarnation's backlog.
        let reboundQueue = fixture.host.publishedPassiveNoticesByEndpoint[rebound.domainEndpoint]
        XCTAssertEqual(reboundQueue?.entries.isEmpty, true)
        XCTAssertNotEqual(reboundQueue?.queueEpoch, retiredQueue?.queueEpoch)
        XCTAssertEqual(
            fixture.host.publishedProps[rebound.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )

        // Nothing publishes to the *retired* endpoint again: its queue was dropped rather than left
        // paused, so a completion the replacement never subscribed to cannot reach it.
        await publishTargetActivity(fixture, status: .running, activity: 400)
        await publishTargetActivity(fixture, status: .idle, activity: 500)
        XCTAssertEqual(
            passiveSnapshot(fixture),
            retiredQueue,
            "the retired incarnation's last snapshot is the last thing it ever received"
        )
    }

    // MARK: - Auto-wake snooze routing

    /// The bridge owns routing, not policy: it re-proves the exact observer incarnation and the exact
    /// outbound link generation, then hands the decision to the live owning session.
    func testAutoWakeSnoozeMutationRoutesOnlyForTheExactCurrentObserverLinkAndTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let liveReference = await linkReference(fixture)
        let reference = try XCTUnwrap(liveReference)

        let accepted = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference,
            command: .set(durationSeconds: 1200),
            origin: .agent
        )
        guard case .success = accepted else {
            return XCTFail("an exact current pairing must reach the owning observer session")
        }
        XCTAssertEqual(fixture.host.snoozeMutationCalls.count, 1)
        let routed = try XCTUnwrap(fixture.host.snoozeMutationCalls.first)
        XCTAssertEqual(routed.endpoint, fixture.observer.domainEndpoint)
        XCTAssertEqual(routed.targetSessionID, fixture.target.sessionID)
        XCTAssertEqual(routed.reference, reference)
        XCTAssertEqual(routed.command, .set(durationSeconds: 1200))
        XCTAssertEqual(routed.origin, .agent)

        // A superseded generation is a different lane, and the target must be the one the reference
        // actually names.
        for stale in [
            DomainAgentSessionLinkReference(
                linkID: reference.linkID,
                generation: reference.generation &+ 1
            ),
            DomainAgentSessionLinkReference(linkID: UUID(), generation: reference.generation)
        ] {
            let refused = await fixture.bridge.mutateAutoWakeSnooze(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID,
                expectedReference: stale,
                command: .clear,
                origin: .user
            )
            XCTAssertEqual(snoozeFailure(refused), .staleReference)
        }
        let wrongTarget = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.observer.sessionID,
            expectedReference: reference,
            command: .clear,
            origin: .user
        )
        XCTAssertEqual(snoozeFailure(wrongTarget), .staleReference)

        // An in-place rebind keeps the session UUID while advancing the endpoint's generations.
        let superseded = DomainAgentSessionLinkEndpointIdentity(
            windowID: fixture.observer.windowID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            sessionID: fixture.observer.sessionID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration &+ 1
        )
        let rebound = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: superseded,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference,
            command: .clear,
            origin: .user
        )
        XCTAssertEqual(snoozeFailure(rebound), .observerUnavailable)

        XCTAssertEqual(
            fixture.host.snoozeMutationCalls.count,
            1,
            "every refusal is decided at the bridge; none of them reached a session"
        )
    }

    /// The read is routed under the identical fence and stays observational.
    func testAutoWakeSnoozeProjectionIsRoutedAndRefusedAfterRevocationOrFreeze() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let liveReference = await linkReference(fixture)
        let reference = try XCTUnwrap(liveReference)
        let expected = AgentSessionLinkAutoWakeSnoozeProjection(
            expiresAt: Date(timeIntervalSince1970: 2000),
            remainingSeconds: 540,
            origin: .user
        )
        fixture.host.snoozeProjectionResult = .success(expected)

        let read = await fixture.bridge.autoWakeSnoozeProjection(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        guard case let .success(projection) = read else {
            return XCTFail("an exact current pairing must reach the owning observer session")
        }
        XCTAssertEqual(projection, expected)
        XCTAssertEqual(fixture.host.snoozeProjectionCalls.count, 1)

        // A revoked link has no current generation to speak for, in either direction.
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let afterRevocation = await fixture.bridge.autoWakeSnoozeProjection(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(snoozeFailure(afterRevocation), .staleReference)
        let mutationAfterRevocation = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference,
            command: .clear,
            origin: .user
        )
        XCTAssertEqual(snoozeFailure(mutationAfterRevocation), .staleReference)

        fixture.bridge.freezeForTermination()
        let afterFreeze = await fixture.bridge.autoWakeSnoozeProjection(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(snoozeFailure(afterFreeze), .shuttingDown)
        XCTAssertEqual(fixture.host.snoozeProjectionCalls.count, 1)
    }

    private func snoozeFailure(
        _ result: Result<some Any, AgentSessionLinkAutoWakeSnoozeFailure>
    ) -> AgentSessionLinkAutoWakeSnoozeFailure? {
        guard case let .failure(failure) = result else { return nil }
        return failure
    }

    // MARK: - Unlink and fresh-link recovery

    /// Undo restores the Auto-wake selection from the *observer's* saved set, whichever row it was
    /// offered on.
    ///
    /// An inbound Unlink is presented on the overseen session's row, and that session's projection
    /// carries its own selections rather than its observer's. Basing recovery on the invoking props
    /// would write the wrong session's set back onto the observer, so both directions resolve the
    /// observer by session ID instead.
    func testRestoringAnUndoneSelectionUnionsOntoTheObserversOwnSavedSet() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let unrelatedTarget = UUID()
        fixture.host.autoWakeTargetsByEndpoint[fixture.observer.domainEndpoint] = [unrelatedTarget]
        // Decoy: the overseen session's own selection must never become the union's base.
        let decoy = UUID()
        fixture.host.autoWakeTargetsByEndpoint[fixture.target.domainEndpoint] = [decoy]

        XCTAssertFalse(
            fixture.bridge.autoWakeTargetSelection(observerSessionID: fixture.observer.sessionID)
                .contains(fixture.target.sessionID),
            "a permanent unlink leaves the observer without this target selected"
        )

        let outcome = await fixture.bridge.restoreAutoWakeTargetSelection(
            targetSessionID: fixture.target.sessionID,
            observerSessionID: fixture.observer.sessionID
        )
        guard case .changed = outcome else {
            return XCTFail("expected the restore to change the observer's saved selection")
        }
        XCTAssertEqual(
            fixture.host.autoWakeTargetsByEndpoint[fixture.observer.domainEndpoint],
            [unrelatedTarget, fixture.target.sessionID],
            "the restore is additive against the observer's current set"
        )
        XCTAssertEqual(
            fixture.host.autoWakeTargetsByEndpoint[fixture.target.domainEndpoint],
            [decoy],
            "the overseen session's own selection is neither read as the base nor written"
        )
    }

    /// The dashboard's Undo is not a restoration API: it runs the ordinary Add with the captured
    /// session pair, so the recovered relationship is a new link that inherits nothing.
    func testUnlinkThenUndoStyleReAddCreatesAFreshLinkCarryingNoSeenState() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let oldReference = await linkReference(fixture)
        else { return XCTFail("missing active link") }

        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)

        func stop() async -> AgentMonitorStopOutcome {
            await fixture.bridge.stopMonitorLink(
                observerSessionID: fixture.observer.sessionID,
                targetSessionID: fixture.target.sessionID,
                linkID: oldReference.linkID,
                generation: oldReference.generation
            )
        }

        // Revocation is immediate and complete before any recovery is offered.
        let stopped = await stop()
        XCTAssertEqual(stopped, .stopped)
        XCTAssertEqual(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.isEmpty, true)
        let clearedReference = await linkReference(fixture)
        XCTAssertNil(clearedReference)

        // `.alreadyStopped` does not prove *this* action performed the removal, which is exactly why
        // the dashboard offers no recovery for it.
        let repeatedStop = await stop()
        XCTAssertEqual(repeatedStop, .alreadyStopped)

        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ), let newReference = await linkReference(fixture) else {
            return XCTFail("undo-style re-add failed")
        }
        XCTAssertNotEqual(newReference, oldReference)

        let recovered = outboundRow(fixture)
        XCTAssertEqual(
            recovered?.hasUnreadActivity,
            false,
            "a fresh link baselines current activity instead of inheriting the retired one's state"
        )
        XCTAssertEqual(recovered?.lastActivityAt, Date(timeIntervalSince1970: 200))

        // Seen addressed to the retired reference cannot reach the replacement.
        guard case .failed = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: oldReference
        ) else {
            return XCTFail("a retired reference unexpectedly acknowledged the replacement link")
        }
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
    }

    /// Regression: closing a *duplicate* incarnation's tab must not revoke the granted one's link.
    ///
    /// The `sessions` teardown hook used to escalate one removed tab to a UUID-wide
    /// `invalidateSession`, so an unrelated window closing a tab that merely reused the same session
    /// UUID revoked a grant the user had authorized elsewhere.
    func testClosingADuplicateIncarnationsTabLeavesTheGrantedLinkIntact() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Another window opens the same observer session UUID as its own incarnation, holding no
        // grant of its own.
        let duplicate = makeCandidate(
            windowID: fixture.observer.windowID + 10,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning (duplicate)"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]
        await fixture.bridge.test_settleProjections()

        // The duplicate's tab closes. Its endpoint is gone; the granted one is untouched.
        fixture.host.candidates = [fixture.observer, fixture.target]
        await fixture.bridge.invalidateBinding(
            windowID: duplicate.windowID,
            tabID: duplicate.tabID,
            reason: .tabClosed
        )

        let activeLinks = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeLinks, 1, "an ungranted duplicate's teardown must revoke nothing")
        let granted = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(granted.success, "the authorized incarnation still holds its grant")
    }

    /// The tab-close hook is `(window, tab)`-scoped: it revokes only that incarnation's grants.
    func testTabCloseRevokesOnlyThatWindowAndTabsIncarnation() async {
        let fixture = makeFixture()
        let otherObserver = makeCandidate(windowID: 7, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, otherObserver]

        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: otherObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ) else { return XCTFail("second add failed") }

        // Only the first observer's tab goes away.
        fixture.host.candidates = [fixture.target, otherObserver]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID,
            reason: .tabClosed
        )

        let survivors = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(
            survivors.items.map(\.observerSessionID),
            [otherObserver.sessionID],
            "an unrelated window's grant on the same target must survive"
        )
        let notices = await fixture.authority.recentRevocationNotices(
            forEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(notices.first?.reason, .tabClosed)
    }

    func testTargetIdentityDriftRevokesInsteadOfPublishing() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Same session ID, new binding generation: a different incarnation that must never inherit
        // the existing grant.
        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration
        )
        fixture.host.candidates = [fixture.observer, rebound]
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let observed8 = await pollState(fixture)
        XCTAssertNil(observed8)
        let observed9 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed9, 0)
    }

    // MARK: - Revocation and projections

    func testAddPublishesProjectionsAtBothEndpoints() async throws {
        let fixture = makeFixture()
        guard case let .added(linkID, _) = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        XCTAssertEqual(observerProps.outbound.map(\.linkID), [linkID])
        XCTAssertEqual(observerProps.outbound.first?.displayName, "Build API")
        XCTAssertEqual(observerProps.outbound.first?.status, .idle)
        XCTAssertTrue(observerProps.inbound.isEmpty)
        XCTAssertTrue(observerProps.isOverseer)
        XCTAssertNil(observerProps.canAddReason)

        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertEqual(targetProps.inbound.map(\.linkID), [linkID])
        XCTAssertEqual(targetProps.inbound.first?.displayName, "Planning")
        XCTAssertTrue(targetProps.outbound.isEmpty)
        XCTAssertTrue(targetProps.hasInbound)
    }

    func testSidebarObserverCensusIsLinearAcross250RowsAndReusedByUnchangedRenders() async throws {
        let fixture = makeFixture()
        let observers = (0 ..< 250).map { makeCandidate(windowID: 1, displayName: "Observer \($0)") }
        let targets = (0 ..< 250).map { makeCandidate(windowID: 2, displayName: "Target \($0)") }
        fixture.host.candidates = observers + targets
        for (observer, target) in zip(observers, targets) {
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: observer.domainEndpoint, targetEndpoint: target.domainEndpoint
            ) else { return XCTFail("scale link failed") }
        }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let discoveryReads = fixture.host.candidateReadCount
        let exactReads = fixture.host.exactCandidateReadCount
        let visits = fixture.host.boundedCandidateVisits
        for (observer, target) in zip(observers, targets) {
            let summary = try XCTUnwrap(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint))
            XCTAssertEqual(summary.availableObserverCount, 249)
            XCTAssertEqual(summary.linkedObserverCount, 1)
            XCTAssertEqual(summary.inboundObserverNames, [observer.resolvedDisplayName])
        }
        XCTAssertEqual(fixture.host.candidateReadCount, discoveryReads, "Closed rows never discover the population")
        XCTAssertEqual(fixture.host.exactCandidateReadCount - exactReads, 1000, "250 shared observer reads plus three exact reads per row, not 62,500 observer reads")
        XCTAssertEqual(fixture.host.boundedCandidateVisits - visits, 1250)
        let reusedExactReads = fixture.host.exactCandidateReadCount
        let reusedVisits = fixture.host.boundedCandidateVisits
        for _ in 0 ..< 3 {
            for target in targets {
                XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 249)
            }
        }
        XCTAssertEqual(fixture.host.exactCandidateReadCount - reusedExactReads, 2250, "Unchanged renders do not rebuild the observer census")
        XCTAssertEqual(fixture.host.boundedCandidateVisits - reusedVisits, 3000)
        XCTAssertEqual(fixture.host.candidateReadCount, discoveryReads)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: observers[0].domainEndpoint)?.availableObserverCount, 249, "Semantic self is excluded even for an outbound-only row")

        let inputs = await fixture.authority.projectionInputs(forEndpoint: observers[0].domainEndpoint)
        let item = try XCTUnwrap(inputs.outbound.items.first)
        await fixture.bridge.revokeLink(linkID: item.linkID, generation: item.generation)
        await fixture.bridge.test_settleProjections()
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: targets[0].domainEndpoint)?.availableObserverCount, 249)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: targets[0].domainEndpoint)?.linkedObserverCount, 0)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: targets[1].domainEndpoint)?.availableObserverCount, 248, "A new membership revision cannot reuse the old census")
    }

    func testStatusWorkIsBoundedAndFresh() async {
        for windowCount in [3] {
            let fixture = makeFixture()
            let identity: (Int) -> UUID = { index in
                UUID(uuidString: String(format: "00000000-0000-0000-0000-%012X", index + 1))!
            }
            let candidates = (0 ..< 60).map { index in
                makeCandidate(
                    windowID: index % windowCount + 1, sessionID: identity(index),
                    workspaceID: identity(2000 + index % windowCount), tabID: identity(3000 + index),
                    persistentBindingGeneration: identity(5000 + index), displayName: "Task \(index % 7)"
                )
            }
            // Install links before the unrelated population so activation setup is not the work
            // under test. The subsequent settled topology pass sees all 60 real fake addresses.
            fixture.host.candidates = Array(candidates.prefix(50))
            for observerIndex in 0 ..< 10 {
                for lane in 0 ..< 4 {
                    let target = candidates[10 + observerIndex * 4 + lane]
                    fixture.host.laneProvenance[target.domainEndpoint] = candidates[observerIndex].sessionID
                    guard case .added = await fixture.bridge.addMonitorLink(
                        observerSessionID: candidates[observerIndex].sessionID,
                        rawTargetSessionID: target.sessionID.uuidString
                    ) else { return XCTFail("scale link failed") }
                }
            }
            fixture.host.candidates = candidates
            await fixture.bridge.test_settleProjections()
            XCTAssertEqual(fixture.host.publishedPropsByEndpoint.count, 50, "Only linked endpoints, not the 60 candidate population, are projected")
            let fullReads = fixture.host.candidateReadCount
            await fixture.bridge.test_settleProjections()
            XCTAssertEqual(fixture.host.candidateReadCount - fullReads, 2)
            let menus = Dictionary(uniqueKeysWithValues: candidates.prefix(10).map { candidate in
                (candidate.domainEndpoint, fixture.bridge.sidebarOversightSummary(for: candidate.domainEndpoint))
            })
            let reads = fixture.host.candidateReadCount
            let visits = fixture.host.boundedCandidateVisits
            for target in candidates[10 ..< 50] {
                fixture.host.snapshotOverrides[target.sessionID] = DomainAgentSessionObservationSnapshot(
                    sessionID: target.sessionID, displayName: target.displayName, providerDisplayName: "Codex CLI",
                    status: .awaitingUser, board: .empty, idleForSend: false, pendingInteractionKind: nil,
                    latestVisibleAssistantPreview: nil, visibleRowCount: 5, lastActivityAt: Date(timeIntervalSince1970: 200)
                )
                fixture.host.fireObservation(for: target.sessionID)
            }
            await fixture.bridge.test_settleTargetPublications()
            let sequence = fixture.bridge.test_sourcePublicationSequence(for: candidates[10].sessionID)
            fixture.host.fireObservation(for: candidates[10].sessionID)
            await fixture.bridge.test_settleTargetPublications()
            XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: candidates[10].sessionID), sequence, "Equal snapshots must not allocate sequences")
            await fixture.bridge.test_refreshStatus(sessionIDs: Set(candidates.prefix(10).map(\.sessionID)))
            XCTAssertEqual(fixture.host.candidateReadCount, reads, "No discovery at \(windowCount) windows / 40 links")
            XCTAssertLessThanOrEqual(fixture.host.boundedCandidateVisits - visits, 300, "Count underlying candidates, not just query calls")
            for observer in candidates.prefix(10) {
                let props = fixture.host.publishedPropsByEndpoint[observer.domainEndpoint]
                XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: observer.domainEndpoint), menus[observer.domainEndpoint] ?? nil)
                let inventory = fixture.host.publishedInventoriesByEndpoint[observer.domainEndpoint]
                XCTAssertEqual(inventory?.items.map(\.createdByYou), Array(repeating: true, count: 4))
                XCTAssertEqual(Set(inventory?.items.map(\.displayName) ?? []), Set(props?.outbound.map(\.displayName) ?? []))
                XCTAssertEqual(props?.outbound.map(\.status), Array(repeating: .awaitingUser, count: 4))
                XCTAssertEqual(passiveTransitions(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint]), Array(repeating: "idle->waiting", count: 4))
            }
            // Ambiguity introduced after authority awaits must remove the provenance claim.
            fixture.host.onUUIDCandidatesRead = { ids in
                if ids.contains(candidates[10].sessionID) {
                    fixture.host.candidates.append(candidates[10])
                }
            }
            await fixture.bridge.test_refreshStatus(sessionIDs: [candidates[0].sessionID])
            fixture.host.onUUIDCandidatesRead = nil
            XCTAssertEqual(fixture.host.candidateReadCount, reads)
            XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[candidates[0].domainEndpoint]?.items.first?.createdByYou, false)
        }
    }

    func testRetiredCallbackCannotSampleOrRemoveSuccessorIncludingSameEndpoint() async throws {
        for sameEndpoint in [true, false] {
            let fixture = makeFixture()
            guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
            let oldCallback = try XCTUnwrap(fixture.host.liveObservations[fixture.target.sessionID])
            let authorized = try await authorizedTarget(fixture.bridge, operation: .monitorPoll, observer: fixture.observer, target: fixture.target)
            let gate = TestReleaseFence(name: "retained originating chain")
            defer { gate.release() }
            fixture.host.duringSubagentCensus = { await gate.enterAndWait() }
            // The census retains the OLD chain across this gate. The callback must reject object
            // identity, not merely rely on weak deallocation or equality of endpoint generations.
            let census = Task { @MainActor in await fixture.bridge.refreshLaneBoardCensus(for: [authorized]) }
            guard await gate.waitUntilEntered() else { return }
            let successor = sameEndpoint ? fixture.target : makeCandidate(
                windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
                workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID,
                bindingTransitionGeneration: fixture.target.bindingTransitionGeneration + 1
            )
            fixture.host.candidates = [fixture.observer, successor]
            fixture.bridge.test_reinstallObservation(for: successor)
            // A missing current candidate would make an unguarded old callback remove the successor.
            fixture.host.candidates = [fixture.observer]
            let fullReads = fixture.host.candidateReadCount
            let exactReads = fixture.host.exactCandidateReadCount
            let uuidReads = fixture.host.uuidCandidateReadCount
            let samples = fixture.host.observationSnapshotCalls
            let sequence = fixture.bridge.test_sourcePublicationSequence(for: successor.sessionID)
            oldCallback()
            XCTAssertEqual(fixture.host.candidateReadCount, fullReads)
            XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads)
            XCTAssertEqual(fixture.host.uuidCandidateReadCount, uuidReads)
            XCTAssertEqual(fixture.host.observationSnapshotCalls, samples)
            XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: successor.sessionID), sequence)
            XCTAssertNotNil(fixture.host.liveObservations[successor.sessionID])
            gate.release()
            await census.value
            fixture.host.duringSubagentCensus = nil
            XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads, "An old census must not query or touch its successor either")
            fixture.host.candidates.append(successor)
            let successorSnapshots = fixture.host.observationSnapshotCalls[successor.sessionID, default: 0]
            fixture.host.fireObservation(for: successor.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            // A valid unchanged-pair publication now fans out even with nil facts. Count the actual
            // producer frame, not downstream candidate reads; stale callback/census checks above stay exact.
            XCTAssertEqual(fixture.host.observationSnapshotCalls[successor.sessionID, default: 0], successorSnapshots + 1, "The successor must retain its own observation")
            XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: successor.sessionID), (sequence ?? 0) + 1)
        }
    }

    func testCensusReadCompletesWhileTheProjectionIsSuspended() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("Could not establish a link") }
        await fixture.bridge.test_settleTargetPublications()
        let target = try await authorizedTarget(fixture.bridge, operation: .monitorWait, observer: fixture.observer, target: fixture.target)
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 9, ordinaryThrough: 8)
        let gate = TestReleaseFence(name: "downstream presentation")
        fixture.bridge.test_afterPresentationSnapshot = { await gate.enterAndWait() }
        defer {
            fixture.bridge.test_afterPresentationSnapshot = nil
            gate.release()
        }
        let completed = expectation(description: "target publication releases the wait preflight")
        let census = Task {
            await fixture.bridge.refreshLaneBoardCensus(for: [target])
            completed.fulfill()
        }
        guard await gate.waitUntilEntered() else { return }
        await fulfillment(of: [completed], timeout: 3)
        gate.release()
        await census.value
    }

    func testCensusKnownAbsenceDoesNotRediscoverOrSample() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let target = try await authorizedTarget(fixture.bridge, operation: .monitorPoll, observer: fixture.observer, target: fixture.target)
        fixture.host.candidates = [fixture.observer]
        let fullReads = fixture.host.candidateReadCount
        let exactReads = fixture.host.exactCandidateReadCount
        let samples = fixture.host.observationSnapshotCalls
        let sequence = fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID)
        await fixture.bridge.refreshLaneBoardCensus(for: [target])
        XCTAssertEqual(fixture.host.candidateReadCount, fullReads)
        XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads + 1, "Known absence must not retry the exact lookup either")
        XCTAssertEqual(fixture.host.observationSnapshotCalls, samples)
        XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
        await fixture.bridge.test_settleProjections()
        let count = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(count, 0, "Actual current-chain absence still revokes the drifted grant")
    }

    func testLazyMenusMatchPureChoicesAndClosedRowsObserveAvailabilityWithoutProjection() async throws {
        let fixture = makeFixture()
        let third = makeCandidate(windowID: 3, displayName: "Planning")
        fixture.host.candidates.append(third)
        XCTAssertNil(fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint), "No default before the first coherent catalog")
        await fixture.bridge.test_settleProjections()
        var observedCounts: [Int] = []
        let cancellable = NotificationCenter.default.publisher(for: .agentSessionLinkCandidatesDidChange)
            .sink { _ in
                observedCounts.append(fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint)?.availableObserverCount ?? -1)
            }
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        XCTAssertEqual(observedCounts.last, 1)
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[third.domainEndpoint])
        XCTAssertNil(fixture.host.publishedInventoriesByEndpoint[third.domainEndpoint])
        let reads = fixture.host.candidateReadCount
        var menuResolutions = 0
        let row = AgentSessionRow(
            title: "Third", isActive: false, isPinned: false, isMCPControlled: false, runState: .idle,
            threadDepth: 0, onSelectionGesture: { _ in .ignored }, onSelect: {}, onTogglePin: {},
            onDelete: {}, onRename: { _ in },
            resolveSidebarOversightSummary: { fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint) },
            resolveSidebarOversightMenu: { menuResolutions += 1
                return fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint)
            },
            sessionIDCopyAction: .init(sessionID: third.sessionID, clipboardWriter: { _ in })
        )
        _ = row.body
        XCTAssertEqual(menuResolutions, 0, "Rendering may not materialize choices")
        XCTAssertEqual(fixture.host.candidateReadCount, reads, "Summary must not discover all chats")
        for candidate in fixture.host.candidates {
            let inputs = await fixture.authority.projectionInputs(forEndpoint: candidate.domainEndpoint)
            let expected = AgentSidebarOversightMenuProjection.make(target: candidate, inputs: inputs, candidates: fixture.host.candidates)
            let opened = fixture.bridge.sidebarOversightMenu(for: candidate.domainEndpoint)
            XCTAssertEqual(opened, expected)
            XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: candidate.domainEndpoint)?.availableObserverCount, opened?.availableObservers.count)
            let actualNative = try NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(XCTUnwrap(opened), busyKeys: [], actions: .init()))
            let expectedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(expected, busyKeys: [], actions: .init()))
            func nativeSignature(_ menu: NSMenu) -> [String] {
                menu.items.flatMap { item in
                    ["\(item.title)|\(item.isEnabled)|\(item.state.rawValue)|\(item.accessibilityLabel() ?? "")|\(item.accessibilityValue() ?? "")|\(item.accessibilityHelp() ?? "")"]
                        + (item.submenu.map(nativeSignature) ?? [])
                }
            }
            XCTAssertEqual(nativeSignature(actualNative), nativeSignature(expectedNative), "Mark/hover/context use this same native builder")
        }
        // Continuity diagnostics must not turn fresh, explicitly approved menu choices into a veto.
        let openedObserver = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.observer.domainEndpoint))
        let blocked = AgentSessionOversightPersistencePresentation(availability: .blocked("Persistence blocked"))
        let displayed = AgentModeViewModel.monitorPillProps(
            sessionID: fixture.observer.sessionID, published: nil,
            eligibility: fixture.observer.eligibilityInput,
            roleAllowsOutboundMonitoring: fixture.observer.roleAllowsOutboundMonitoring, persistence: blocked
        )
        let overlaid = openedObserver.withObserverIneligibleReason(displayed.canAddReason)
        XCTAssertEqual(overlaid.availableTargets, openedObserver.availableTargets)
        let blockedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(overlaid, busyKeys: [], actions: .init()))
        let blockedChoices = try XCTUnwrap(blockedNative.items.first { $0.title == AgentOversightUICopy.overseeNewTitle })
        let submenu = try XCTUnwrap(blockedChoices.submenu)
        XCTAssertNil(blocked.addBlockerMessage)
        let unblockedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(openedObserver, busyKeys: [], actions: .init()))
        let unblockedChoices = try XCTUnwrap(unblockedNative.items.first { $0.title == AgentOversightUICopy.overseeNewTitle }?.submenu)
        XCTAssertEqual(submenu.items.map(\.title), unblockedChoices.items.map(\.title))
        XCTAssertEqual(submenu.items.map(\.isEnabled), unblockedChoices.items.map(\.isEnabled))
        XCTAssertEqual(blockedChoices.accessibilityValue() as? String, AgentOversightUICopy.overseeMenuAccessibilityValue(overseeingCount: overlaid.linkedTargets.count, availableCount: overlaid.availableTargets.count))
        let tracked = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
        let trackedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(tracked, busyKeys: [], actions: .init()))
        let trackedTitles = trackedNative.items.map(\.title)
        let renamed = makeCandidate(
            windowID: fixture.observer.windowID, sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID, tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            displayName: "Renamed", locationLabel: "another/worktree"
        )
        fixture.host.candidates = [renamed, fixture.target, third]
        let fresh = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
        XCTAssertEqual(fresh.availableObservers.first?.displayName, "Renamed")
        XCTAssertNotEqual(fresh, tracked, "The next opening is fresh, while a tracked root stays immutable")
        XCTAssertEqual(trackedNative.items.map(\.title), trackedTitles)
        let loading = makeCandidate(
            windowID: renamed.windowID, sessionID: renamed.sessionID,
            workspaceID: renamed.workspaceID, tabID: renamed.tabID,
            persistentBindingGeneration: renamed.persistentBindingGeneration,
            bindingTransitionGeneration: renamed.bindingTransitionGeneration,
            hasLoadedPersistedState: false, displayName: renamed.resolvedDisplayName,
            locationLabel: renamed.locationLabel
        )
        fixture.host.candidates = [loading, fixture.target, third]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        XCTAssertEqual(observedCounts.last, 0, "An active but ineligible observer invalidates closed rows")
        fixture.host.candidates = [renamed, fixture.target, third]
        let currentReference = await linkReference(fixture)
        let reference = try XCTUnwrap(currentReference)
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        XCTAssertEqual(observedCounts.last, 0, "Final outbound removal invalidates closed rows")
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[third.domainEndpoint])
        withExtendedLifetime(cancellable) {}
        // A catalog belongs to its attached host, including across an in-flight authority hop.
        let replacementHost = FakeEndpointHost()
        replacementHost.candidates = [renamed, fixture.target, third]
        fixture.bridge.test_afterPresentationSnapshot = {
            fixture.bridge.test_afterPresentationSnapshot = nil
            fixture.bridge.attach(host: replacementHost)
            XCTAssertNil(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
            XCTAssertNil(fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint))
        }
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        await fixture.bridge.test_settleProjections() // The old-host transaction is rejected.
        await fixture.bridge.test_settleProjections() // Join the replacement host's serialized pass.
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertNotNil(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
        XCTAssertNil(replacementHost.publishedInventoriesByEndpoint[third.domainEndpoint])
    }

    func testRefreshAbandonsPublicationsWhenFrozenAfterStatusCollection() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        let gate = TestReleaseFence(name: "status collection completed")
        defer { gate.release() }
        fixture.bridge.test_afterMonitorProjection = { await gate.enterAndWait() }
        let refresh = Task { @MainActor in
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        }
        guard await gate.waitUntilEntered() else { return }
        fixture.bridge.freezeForTermination()
        let props = fixture.host.publishedPropsByEndpoint
        let inventories = fixture.host.publishedInventoriesByEndpoint
        let passive = fixture.host.publishedPassiveNoticesByEndpoint
        gate.release()
        await refresh.value
        XCTAssertEqual(fixture.host.publishedPropsByEndpoint, props)
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventories)
        XCTAssertEqual(fixture.host.publishedPassiveNoticesByEndpoint, passive)
        XCTAssertNil(fixture.bridge.sidebarOversightSummary(for: fixture.observer.domainEndpoint))
    }

    func testSparseCatalogClearsEvictedNoticesAndSerializedEqualRevisionDismissal() async throws {
        let fixture = makeFixture()
        let observers = (0 ..< 34).map { makeCandidate(windowID: 1, displayName: "Observer \($0)") }
        let targets = (0 ..< 34).map { makeCandidate(windowID: 2, displayName: "Target \($0)") }
        let survivingTarget = makeCandidate(windowID: 3, displayName: "Surviving target")
        let survivingObserver = makeCandidate(windowID: 4, displayName: "Surviving observer")
        fixture.host.candidates = observers + targets + [survivingTarget, survivingObserver]
        guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: observers[0].domainEndpoint, targetEndpoint: survivingTarget.domainEndpoint),
              case .added = await fixture.bridge.addMonitorLink(observerEndpoint: survivingObserver.domainEndpoint, targetEndpoint: targets[0].domainEndpoint)
        else { return XCTFail("surviving links setup failed") }
        for index in observers.indices {
            guard case let .added(linkID, _) = await fixture.bridge.addMonitorLink(observerEndpoint: observers[index].domainEndpoint, targetEndpoint: targets[index].domainEndpoint) else { return XCTFail("setup add failed") }
            let inventory = await fixture.authority.links(forObserverEndpoint: observers[index].domainEndpoint)
            let item = try XCTUnwrap(inventory.items.first { $0.linkID == linkID })
            await fixture.bridge.revokeLink(linkID: linkID, generation: item.generation)
        }
        let outboundOwner = observers[0].domainEndpoint
        let inboundOwner = targets[0].domainEndpoint
        let outboundInputs = await fixture.authority.projectionInputs(forEndpoint: outboundOwner)
        let inboundInputs = await fixture.authority.projectionInputs(forEndpoint: inboundOwner)
        XCTAssertEqual(outboundInputs.notices, [])
        XCTAssertEqual(inboundInputs.notices, [])
        let outboundProps = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[outboundOwner])
        let inboundProps = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[inboundOwner])
        XCTAssertEqual(outboundProps.recentNotices, [], "Eviction clears notices even while outbound membership retains the owner")
        XCTAssertEqual(inboundProps.recentNotices, [], "Inbound-only retained owners need the same clear")
        XCTAssertEqual(outboundProps.outbound.map(\.targetEndpoint), [survivingTarget.domainEndpoint])
        XCTAssertEqual(outboundProps.inbound, [])
        XCTAssertEqual(inboundProps.outbound, [])
        XCTAssertEqual(inboundProps.inbound.map(\.observerEndpoint), [survivingObserver.domainEndpoint])
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[outboundOwner], AgentSessionLinkPromptInventory(outboundInputs.outbound), "Surviving authoritative inventory and revision remain intact")
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[inboundOwner], AgentSessionLinkPromptInventory(inboundInputs.outbound))
        XCTAssertEqual(fixture.host.publishedPropsByEndpoint[observers[1].domainEndpoint]?.recentNotices, [], "An unlinked evicted bucket still receives its final empty props")
        let endpoint = try XCTUnwrap(targets.last?.domainEndpoint)
        let revision = await fixture.authority.snapshot().authorityRevision
        fixture.bridge.test_afterPresentationSnapshot = {
            fixture.bridge.test_afterPresentationSnapshot = nil
            await fixture.authority.clearRecentRevocationNotices(forEndpoint: endpoint)
            fixture.bridge.test_enqueueProjectionRefresh(sessionIDs: [endpoint.sessionID])
        }
        await fixture.bridge.test_refreshStatus(sessionIDs: [endpoint.sessionID])
        let finalRevision = await fixture.authority.snapshot().authorityRevision
        XCTAssertEqual(finalRevision, revision, "Dismissal has no authority revision bump")
        XCTAssertEqual(fixture.host.publishedPropsByEndpoint[endpoint]?.recentNotices, [])
        let input = await fixture.authority.projectionInputs(forEndpoint: endpoint)
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[endpoint]?.linkSetRevision, input.outbound.linkSetRevision, "Final clear uses authority inventories, never UI defaults")
    }

    func testFullProjectionRefreshReadsCandidatesIndependentlyOfOpenChatCount() async {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.host.candidates += (0 ..< 200).map { makeCandidate(windowID: 3 + $0 % 3, displayName: "Chat \($0)") }
        let readsBefore = fixture.host.candidateReadCount
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        XCTAssertLessThan(
            fixture.host.candidateReadCount - readsBefore,
            50,
            "A full refresh must not re-read every candidate once per candidate"
        )
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[fixture.observer.domainEndpoint]?.items.first?.createdByYou, true)

        let duplicate = makeCandidate(windowID: 6, sessionID: fixture.target.sessionID, displayName: "Duplicate target")
        fixture.host.onUUIDCandidatesRead = { ids in
            // The fresh census runs after this observer's final authority hop.
            if ids.contains(fixture.target.sessionID) {
                fixture.host.candidates.append(duplicate)
            }
        }
        await fixture.bridge.test_settleProjections()
        fixture.host.onUUIDCandidatesRead = nil
        XCTAssertEqual(
            fixture.host.publishedInventoriesByEndpoint[fixture.observer.domainEndpoint]?.items.first?.createdByYou,
            false,
            "Pass-local presentation indexes must not supply pre-hop UUID uniqueness to prompt provenance"
        )
    }

    func testRevokeClearsBothProjectionsAndLeavesEndpointRelativeNotices() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertTrue(observerProps.outbound.isEmpty)
        XCTAssertTrue(targetProps.inbound.isEmpty)
        XCTAssertEqual(observerProps.recentNotices.first?.message, "Oversight of Build API ended: the relationship was unlinked.")
        XCTAssertEqual(
            targetProps.recentNotices.first?.message,
            "Planning no longer oversees this session: the relationship was unlinked."
        )
        let observed10 = await pollState(fixture)
        XCTAssertNil(observed10)
    }

    func testRevokedGenerationNeverResurrects() async {
        let fixture = makeFixture()
        guard case let .added(linkID, _) = await addLink(fixture) else { return XCTFail("add failed") }
        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)

        // A second revoke of the same generation is a no-op, and re-adding mints a new link.
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        guard case let .added(newLinkID, _) = await addLink(fixture) else { return XCTFail("re-add failed") }
        XCTAssertNotEqual(newLinkID, linkID)
        let observed11 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed11, 1)
    }

    // MARK: - Lifecycle invalidation

    func testWindowCloseRevokesLinksAndTearsDownObservation() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        fixture.host.candidates = [fixture.observer]
        await fixture.bridge.invalidateWindow(fixture.target.windowID, reason: .windowClosed)

        let observed12 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed12, 0)
        let observed13 = await fixture.authority.snapshot().observedTargetCount
        XCTAssertEqual(observed13, 0)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
    }

    func testWorkspaceSwitchRevokesOnlyThatWindowsLinks() async {
        let fixture = makeFixture()
        let thirdObserver = makeCandidate(
            windowID: 3,
            workspaceID: fixture.target.workspaceID,
            displayName: "Docs"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, thirdObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: thirdObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        // Window 1 switches away; window 3 stays on the same workspace and keeps its link.
        await fixture.bridge.invalidateWorkspace(
            fixture.observer.workspaceID,
            windowID: fixture.observer.windowID,
            reason: .workspaceSwitched
        )

        let observed14 = await pollState(fixture)
        XCTAssertNil(observed14)
        let observed15 = await pollState(fixture, observer: thirdObserver)
        XCTAssertNotNil(observed15)
    }

    func testSessionDeletionRevokesEveryIncarnation() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        fixture.host.candidates = [fixture.observer]
        await fixture.bridge.invalidateSession(fixture.target.sessionID, reason: .sessionDeleted)
        let observed16 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed16, 0)
    }

    func testLazySweepRevokesEndpointsThatDisappearedWithoutAnEagerHook() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // No lifecycle hook fires: the observer's window simply stops reporting the endpoint.
        fixture.host.candidates = [fixture.target]
        await fixture.bridge.revalidateLiveEndpoints()

        let observed17 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed17, 0)
        let observed18 = await pollState(fixture)
        XCTAssertNil(observed18)
    }

    // MARK: - Incarnation-scoped teardown (audit issue 3)

    func testSweepingAStaleIncarnationNeverTearsDownTheNewerChainForTheSameSessionUUID() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let staleTargetEndpoint = fixture.target.domainEndpoint

        // The target rebinds in place: same session UUID, new incarnation E2. The observer re-adds,
        // so E2 owns a live chain while E1 is still remembered.
        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration &+ 1,
            displayName: "Build API"
        )
        fixture.host.candidates = [fixture.observer, rebound]
        await fixture.bridge.invalidate(endpoint: staleTargetEndpoint, reason: .targetIdentityDrift)
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }
        XCTAssertNotNil(fixture.host.liveObservations[fixture.target.sessionID])

        // A later sweep must not act on E1 at all: it was pruned on revocation, and teardown is
        // incarnation-scoped even if it had not been.
        await fixture.bridge.revalidateLiveEndpoints()

        XCTAssertNotNil(
            fixture.host.liveObservations[fixture.target.sessionID],
            "stale incarnation tore down the live chain for the same session UUID"
        )
        let state = await pollState(fixture)
        XCTAssertNotNil(state, "live link revoked by a stale incarnation sweep")
    }

    // MARK: - Snapshot dedupe (audit issue 4)

    func testIdenticalRepublicationsDoNotAdvanceChangeSequence() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)

        // Simulates the replay burst every new `@Published` subscription emits: many wakes, no state
        // change. None of them may advance `change_sequence` or wake a parked waiter.
        for _ in 0 ..< 5 {
            fixture.host.fireObservation(for: fixture.target.sessionID)
        }
        await fixture.bridge.test_settleProjections()

        let rawAfter = await pollState(fixture)
        let after = try XCTUnwrap(rawAfter)
        XCTAssertEqual(after.changeSequence, seeded.changeSequence)

        // A real change still gets through.
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "working",
            visibleRowCount: 5,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawChanged = await pollState(fixture)
        let changed = try XCTUnwrap(rawChanged)
        XCTAssertEqual(changed.snapshot.status, .running)
        XCTAssertGreaterThan(changed.changeSequence, seeded.changeSequence)
    }

    // MARK: - Observer-side binding changes (audit issue 2)

    func testLinklessPillEndpointCanCreateFirstExactLink() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture)
        let props = AgentModeViewModel.monitorPillProps(
            sessionID: fixture.observer.sessionID,
            published: nil,
            currentEndpoint: fixture.observer.domainEndpoint,
            eligibility: fixture.observer.eligibilityInput,
            roleAllowsOutboundMonitoring: fixture.observer.roleAllowsOutboundMonitoring
        )
        XCTAssertTrue(props.canAdd)
        XCTAssertFalse(props.isOverseer)
        let outcome = try await fixture.bridge.addMonitorLink(
            observerEndpoint: XCTUnwrap(props.endpoint),
            targetEndpoint: fixture.target.domainEndpoint
        )
        guard case .added = outcome else { return XCTFail("First exact Add failed: \(outcome)") }
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 1)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID, targetSessionID: fixture.target.sessionID
        )))
    }

    func testAddIsSavedAfterRetryableWriterBusyDefersTheFirstCommit() async throws {
        let fixture = makeFixture()
        let gate = OneShotContinuityWriterBusy()
        let directory = try installLaneIntentStore(fixture, beforeCommit: { try gate.beforeCommit() })
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(gate.didFire, "The first commit must have met bounded store admission contention")
        XCTAssertTrue(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID, targetSessionID: fixture.target.sessionID
        )), "A retryable writerBusy defers the save to the store's own retry; it does not lose the intent")
    }

    func testLinklessPillEndpointCapturedBeforeConsentRejectsSameSessionRebind() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture)
        let captured = AgentModeViewModel.monitorPillProps(
            sessionID: fixture.observer.sessionID,
            published: nil,
            currentEndpoint: fixture.observer.domainEndpoint,
            eligibility: fixture.observer.eligibilityInput,
            roleAllowsOutboundMonitoring: fixture.observer.roleAllowsOutboundMonitoring
        )
        // Model a consent dialog remaining open while the same UUID gets a new incarnation.
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: UUID()
        )
        fixture.host.candidates = [rebound, fixture.target]
        let outcome = try await fixture.bridge.addMonitorLink(
            observerEndpoint: XCTUnwrap(captured.endpoint),
            targetEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertEqual(outcome, .rejected(message: AgentSessionLinkResolveFailure.rebinding.uiMessage))
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(saved.isEmpty, "Stale consent must not leave a durable intent")
    }

    func testObserverRebindRevokesItsOutboundLink() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // The observer tab stays alive but rebinds to a different session: `sessions.didSet` sees no
        // removal, so only the binding seam can catch this.
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            displayName: "Planning"
        )
        fixture.host.candidates = [rebound, fixture.target]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )

        let state = await pollState(fixture)
        XCTAssertNil(state)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.observedTargetCount, 0)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
    }

    func testObserverBindingGenerationChangeAloneRevokes() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Same session UUID, new persistent binding generation: a different incarnation that must not
        // inherit the grant.
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: UUID(),
            displayName: "Planning"
        )
        fixture.host.candidates = [rebound, fixture.target]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )

        let state = await pollState(fixture)
        XCTAssertNil(state)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
    }

    func testBindingChangeInOneWindowLeavesAnotherWindowsLinkToTheSameTargetIntact() async {
        let fixture = makeFixture()
        let otherObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, otherObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: otherObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        let reboundObserver = makeCandidate(
            windowID: fixture.observer.windowID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            displayName: "Planning"
        )
        fixture.host.candidates = [reboundObserver, fixture.target, otherObserver]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )

        let revoked = await pollState(fixture)
        XCTAssertNil(revoked)
        let survivor = await pollState(fixture, observer: otherObserver)
        XCTAssertNotNil(survivor, "an unrelated window's link was revoked by a binding change")
        // The target's observation must survive because an inbound link remains.
        XCTAssertNotNil(fixture.host.liveObservations[fixture.target.sessionID])
    }

    func testBindingInvalidationChecksOnlyMatchingKnownEndpoints() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let catalogReads = fixture.host.candidateReadCount
        let exactReads = fixture.host.exactCandidateReadCount

        await fixture.bridge.invalidateBinding(windowID: 99, tabID: UUID())
        XCTAssertEqual(fixture.host.candidateReadCount, catalogReads)
        XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads)

        await fixture.bridge.invalidateBinding(windowID: fixture.observer.windowID, tabID: fixture.observer.tabID)
        XCTAssertEqual(fixture.host.candidateReadCount, catalogReads)
        XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads + 1)
        let state = await pollState(fixture)
        XCTAssertNotNil(state)
    }

    // MARK: - Observer rejection messages (audit issue 6)

    func testObserverLifecycleReasonsStaySpecificWhileRoleDenialStaysGeneric() async {
        let loading = makeFixture()
        loading.host.candidates = [
            makeCandidate(
                windowID: loading.observer.windowID,
                sessionID: loading.observer.sessionID,
                workspaceID: loading.observer.workspaceID,
                tabID: loading.observer.tabID,
                persistentBindingGeneration: loading.observer.persistentBindingGeneration ?? UUID(),
                bindingTransitionGeneration: loading.observer.bindingTransitionGeneration,
                hasLoadedPersistedState: false
            ),
            loading.target
        ]
        let loadingOutcome = await addLink(loading)
        XCTAssertEqual(loadingOutcome, .rejected(message: AgentSessionLinkResolveFailure.loading.uiMessage))

        let rebinding = makeFixture()
        rebinding.host.candidates = [
            makeCandidate(
                windowID: rebinding.observer.windowID,
                sessionID: rebinding.observer.sessionID,
                workspaceID: rebinding.observer.workspaceID,
                tabID: rebinding.observer.tabID,
                persistentBindingGeneration: rebinding.observer.persistentBindingGeneration ?? UUID(),
                bindingTransitionGeneration: rebinding.observer.bindingTransitionGeneration,
                bindingTransitionInProgress: true
            ),
            rebinding.target
        ]
        let rebindingOutcome = await addLink(rebinding)
        XCTAssertEqual(rebindingOutcome, .rejected(message: AgentSessionLinkResolveFailure.rebinding.uiMessage))

        // A child observer must not learn *why* it was refused beyond the generic role sentence.
        let child = makeFixture()
        child.host.candidates = [
            makeCandidate(
                windowID: child.observer.windowID,
                sessionID: child.observer.sessionID,
                workspaceID: child.observer.workspaceID,
                tabID: child.observer.tabID,
                persistentBindingGeneration: child.observer.persistentBindingGeneration ?? UUID(),
                bindingTransitionGeneration: child.observer.bindingTransitionGeneration,
                isTopLevel: false
            ),
            child.target
        ]
        let childOutcome = await addLink(child)
        XCTAssertEqual(childOutcome, .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason))

        // An observer with no live binding at all is indistinguishable from a role denial.
        let absent = makeFixture()
        absent.host.candidates = [absent.target]
        let absentOutcome = await addLink(absent)
        XCTAssertEqual(absentOutcome, .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason))
    }

    // MARK: - Preview

    func testResolvePreviewDoesNotGrantAnything() async {
        let fixture = makeFixture()
        let preview = fixture.bridge.resolvePreview(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString,
            existingOutboundTargetIDs: []
        )
        guard case let .success(resolved) = preview else { return XCTFail("preview failed") }
        XCTAssertEqual(resolved.displayName, "Build API")
        XCTAssertEqual(resolved.status, .idle)
        XCTAssertEqual(resolved.fullID, fixture.target.sessionID.uuidString)

        // Knowing and resolving a UUID is never authority.
        let observed19 = await pollState(fixture)
        XCTAssertNil(observed19)
        let observed20 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed20, 0)
    }

    func testPreviewReportsSelfAndDuplicateBeforeResolution() {
        let fixture = makeFixture()
        XCTAssertEqual(
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: fixture.observer.sessionID.uuidString,
                existingOutboundTargetIDs: []
            ).failure,
            .selfMonitor
        )
        XCTAssertEqual(
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: fixture.target.sessionID.uuidString,
                existingOutboundTargetIDs: [fixture.target.sessionID]
            ).failure,
            .alreadyMonitoring
        )
    }

    func testPreviewReportsUnavailableStatusForAnUnresolvableTarget() {
        let fixture = makeFixture()
        XCTAssertEqual(
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: UUID().uuidString,
                existingOutboundTargetIDs: []
            ).failure,
            .notFound
        )
    }

    // MARK: - Status projection cost

    func testMonitorRowStatusUsesTheNarrowProjectionAndNeverTheFullSnapshot() async {
        let fixture = makeFixture()
        // Three outbound rows: the old path built one full snapshot per row per refresh.
        let extraTargets = (0 ..< 2).map { makeCandidate(windowID: 10 + $0, displayName: "Target \($0)") }
        fixture.host.candidates.append(contentsOf: extraTargets)
        _ = await addLink(fixture)
        for target in extraTargets {
            _ = await fixture.bridge.addMonitorLink(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: target.sessionID.uuidString
            )
        }
        await fixture.bridge.test_settleProjections()

        let observer = fixture.observer.sessionID
        XCTAssertEqual(fixture.host.publishedProps[observer]?.outbound.count, 3)

        let snapshotsBefore = fixture.host.observationSnapshotCalls
        let statusBefore = fixture.host.statusProjectionCalls[fixture.target.sessionID] ?? 0

        await fixture.bridge.revalidateLiveEndpoints()

        // Row *rendering* still reads only the narrow projection. The authoritative pass does build
        // one observation snapshot per outbound target, because the lane sample carries the redacted
        // preview and send readiness the row knows nothing about — but it must never build more than
        // one per target per pass, and the presentation-only repaint below builds none.
        let snapshotDelta = fixture.host.observationSnapshotCalls.reduce(into: 0) { total, entry in
            total += entry.value - (snapshotsBefore[entry.key] ?? 0)
        }
        XCTAssertLessThanOrEqual(
            snapshotDelta,
            3,
            "one observation snapshot per outbound target per authoritative pass, and no more"
        )
        XCTAssertGreaterThan(
            fixture.host.statusProjectionCalls[fixture.target.sessionID] ?? 0,
            statusBefore,
            "Oversee rows must read status through the narrow projection"
        )
    }

    func testTargetPublicationStillUsesTheFullRedactedSnapshot() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let before = fixture.host.observationSnapshotCalls[fixture.target.sessionID] ?? 0

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "streaming",
            visibleRowCount: 4,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        // The agent-facing path is unchanged: `poll` still receives the redacted preview.
        XCTAssertGreaterThan(fixture.host.observationSnapshotCalls[fixture.target.sessionID] ?? 0, before)
        let state = await pollState(fixture)
        XCTAssertEqual(state?.snapshot.latestVisibleAssistantPreview, "streaming")
        XCTAssertEqual(state?.snapshot.status, .running)
    }

    // MARK: - Operation-time observer capability

    /// Same endpoint incarnation, different capability: the identity check alone cannot see this.
    private func replaceObserver(
        _ fixture: Fixture,
        isMCPControlled: Bool = false,
        isMCPOriginated: Bool = false,
        roleAllowsOutboundMonitoring: Bool = true,
        bindingTransitionInProgress: Bool = false
    ) {
        let mutated = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration ?? UUID(),
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            bindingTransitionInProgress: bindingTransitionInProgress,
            isMCPControlled: isMCPControlled,
            isMCPOriginated: isMCPOriginated,
            roleAllowsOutboundMonitoring: roleAllowsOutboundMonitoring,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        XCTAssertEqual(
            mutated.domainEndpoint,
            fixture.observer.domainEndpoint,
            "The capability change must not move the endpoint incarnation, or the test proves nothing"
        )
        fixture.host.candidates = fixture.host.candidates.map {
            $0.sessionID == fixture.observer.sessionID ? mutated : $0
        }
    }

    func testObserverCapturedByExternalMCPControlLosesItsGrantAtOperationTime() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        var authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(authorized.success)

        replaceObserver(fixture, isMCPControlled: true)

        authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(authorized.failure, .denied)
        // Atomically revoked, not merely denied: a later retry must not find the grant intact.
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty)
    }

    func testRoleDeniedObserverLosesItsGrantAtOperationTime() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        replaceObserver(fixture, roleAllowsOutboundMonitoring: false)

        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorRead,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(authorized.failure, .denied)
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty)
    }

    func testDisqualifiedObserverIncarnationDoesNotRevokeLiveSiblingGrants() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else {
            return XCTFail("first exact observer link was not created")
        }
        let siblingObserver = makeCandidate(
            windowID: 3,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning sibling"
        )
        let siblingTarget = makeCandidate(windowID: 4, displayName: "Sibling target")
        fixture.host.candidates.append(contentsOf: [siblingObserver, siblingTarget])
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: siblingObserver.domainEndpoint,
            targetEndpoint: siblingTarget.domainEndpoint
        ) else {
            return XCTFail("sibling exact observer link was not created")
        }

        let disqualified = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            roleAllowsOutboundMonitoring: false,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        fixture.host.candidates = fixture.host.candidates.map {
            $0.domainEndpoint == fixture.observer.domainEndpoint ? disqualified : $0
        }

        let denied = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(denied.failure, .denied)
        let disqualifiedInventory = await fixture.authority.links(
            forObserverEndpoint: fixture.observer.domainEndpoint
        )
        let siblingInventory = await fixture.authority.links(
            forObserverEndpoint: siblingObserver.domainEndpoint
        )
        XCTAssertTrue(disqualifiedInventory.isEmpty)
        XCTAssertEqual(
            siblingInventory.items.map(\.targetSessionID),
            [siblingTarget.sessionID],
            "one disqualified incarnation must not revoke another exact incarnation's grants"
        )
    }

    func testTargetlessListIsAlsoReCheckedAgainstObserverCapability() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let granted = await fixture.bridge.inventory(forObserverEndpoint: fixture.observer.domainEndpoint)
        XCTAssertNotNil(granted.success)

        replaceObserver(fixture, isMCPOriginated: true)

        // `list` presents no per-target proof, so it needs its own re-check or it stays callable.
        let denied = await fixture.bridge.inventory(forObserverEndpoint: fixture.observer.domainEndpoint)
        XCTAssertEqual(denied.failure, .denied)
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty)
    }

    func testMomentaryObserverStateDeniesButKeepsTheGrant() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        replaceObserver(fixture, bindingTransitionInProgress: true)

        let denied = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(denied.failure, .denied)
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertFalse(outbound.isEmpty, "A rebinding observer must not lose a healthy link")

        // Settling restores access without re-adding.
        replaceObserver(fixture)
        let restored = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(restored.success)
    }

    func testLosingOutboundCapabilityKeepsTheSessionMonitorableByOthers() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)

        // A third session monitors our observer. Being observed requires no outbound eligibility.
        let watcher = makeCandidate(windowID: 3, displayName: "Watcher")
        fixture.host.candidates.append(watcher)
        let inboundAdd = await fixture.bridge.addMonitorLink(
            observerSessionID: watcher.sessionID,
            rawTargetSessionID: fixture.observer.sessionID.uuidString
        )
        guard case .added = inboundAdd else {
            return XCTFail("Expected the watcher link to be created, got \(inboundAdd)")
        }

        replaceObserver(fixture, isMCPControlled: true)
        _ = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )

        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty, "Outbound oversight must end")
        let inbound = await fixture.authority.links(forTarget: fixture.observer.sessionID)
        XCTAssertEqual(
            inbound.items.map(\.observerSessionID),
            [watcher.sessionID],
            "Losing the ability to oversee must not stop the session from being overseen"
        )
    }

    // MARK: - Atomic idle-only send

    private func authorizedSendTarget(
        _ fixture: Fixture
    ) async -> AgentSessionLinkRuntimeBridge.AuthorizedTarget? {
        await fixture.bridge.authorizeTarget(
            operation: .monitorSend,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ).success
    }

    private func delivered(
        state: DomainAgentSessionLinkDeliveryState = .runStarted,
        runState: String = "running"
    ) -> AgentSessionLinkSendTransactionOutcome {
        .delivered(AgentSessionLinkSendDelivery(
            targetItemID: UUID(),
            acceptedAt: Date(timeIntervalSince1970: 2000),
            deliveryState: state,
            resultingRunState: runState
        ))
    }

    /// The observer's live candidate supplies identity and the badge name — and nothing else.
    ///
    /// The user's exact direct grant is the delegation, so a send carries no proof about what started
    /// the caller's own turn. What must still hold is that every delivery is structurally attributed
    /// to the exact granted incarnation, which is what stops an observer from speaking anonymously.
    func testSendPassesObserverIdentityAndNameToTheTargetTransactionWithNoCallerTurnProof() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        let outcome = await fixture.bridge.send(
            target: target,
            message: "ship it",
            idempotencyKey: "key-1"
        )

        guard case .receipt = outcome else {
            return XCTFail("A grant-authorized send into an idle target must deliver: \(outcome)")
        }
        let request = try XCTUnwrap(fixture.host.sendRequests.first?.request)
        XCTAssertEqual(request.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(request.observerDisplayName, "Planning")
        XCTAssertEqual(request.message, "ship it")
        XCTAssertEqual(request.attribution.sourceSessionID, fixture.observer.sessionID)
        XCTAssertEqual(request.attribution.linkID, target.lease.linkID)
    }

    func testInFlightSendUsesItsValidatedHostAcrossAttachmentRefresh() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)
        fixture.host.readsLivenessAfterCommit = true
        let replacement = FakeEndpointHost()
        replacement.targetWindowIsClosing = true
        fixture.host.afterSendCommit = { [bridge = fixture.bridge] in
            bridge.attach(host: replacement)
        }

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        let outcome = await fixture.bridge.send(
            target: target,
            message: "continue",
            idempotencyKey: "host-refresh"
        )

        guard case .receipt = outcome else {
            return XCTFail("An unchanged exact endpoint must survive host attachment refresh: \(outcome)")
        }
        XCTAssertEqual(fixture.host.sendLivenessReadings.count, 2)
        XCTAssertTrue(fixture.host.sendLivenessReadings.allSatisfy(\.permitsDelivery))
    }

    func testActivityWriteFailureDoesNotAffectAcceptedSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("link-activity.sqlite")
        let recorder = AgentSessionLinkActivityRecorder(databaseURL: url, interval: .seconds(1))
        let fixture = makeFixture()
        fixture.bridge.installActivityRecorder(recorder)
        _ = await addLink(fixture)
        let itemID = UUID()
        fixture.host.sendOutcome = .delivered(.init(
            targetItemID: itemID,
            acceptedAt: Date(timeIntervalSince1970: 2000),
            deliveryState: .runStarted,
            resultingRunState: "running"
        ))
        let resolved = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolved)
        guard case let .receipt(delivery) = await fixture.bridge.send(
            target: target, message: "ship it", idempotencyKey: "recorder-first", workflowReference: nil
        ) else { return XCTFail("Expected the target's delivery receipt") }
        XCTAssertEqual(delivery.targetItemID, itemID.uuidString)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let scheduled = await recorder.scheduled
            if FileManager.default.fileExists(atPath: url.path), !scheduled { break }
            guard ContinuousClock.now < deadline else { return XCTFail("Accepted send did not flush activity") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let db = try SessionCatalogDatabase(url: url)
        let bindings: [SessionCatalogDatabase.Binding] = [.text(target.lease.linkID.uuidString)]
        let timestampQuery = "SELECT cast(last_instruction_at AS INTEGER) FROM link_activity WHERE link_id = ?"
        XCTAssertEqual(try db.integer(timestampQuery, bindings), 2000)
        try db.execute("BEGIN IMMEDIATE")
        defer { try? db.execute("ROLLBACK") }
        fixture.host.sendOutcome = .delivered(.init(
            targetItemID: UUID(),
            acceptedAt: Date(timeIntervalSince1970: 3000),
            deliveryState: .runStarted,
            resultingRunState: "running"
        ))
        guard case let .receipt(second) = await fixture.bridge.send(
            target: target, message: "continue", idempotencyKey: "recorder-locked", workflowReference: nil
        ) else { return XCTFail("The target must deliver even when activity cannot be written") }
        XCTAssertEqual(second.acceptedAt.timeIntervalSince1970, 3000)
        let flushDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await !recorder.hasBufferedActivity(for: target.lease.activityLink) {
            guard ContinuousClock.now < flushDeadline else { return XCTFail("Accepted send did not enqueue activity") }
            try await Task.sleep(for: .milliseconds(10))
        }
        while await recorder.scheduled {
            guard ContinuousClock.now < flushDeadline else { return XCTFail("Recorder failed to settle") }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try db.integer(timestampQuery, bindings), 2000)
        XCTAssertEqual(fixture.host.sendRequests.count, 2)
    }

    func testDeliveredSendRetainsAStableReceiptAndReplaysItForADuplicateRetry() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let itemID = UUID()
        fixture.host.sendOutcome = .delivered(AgentSessionLinkSendDelivery(
            targetItemID: itemID,
            acceptedAt: Date(timeIntervalSince1970: 2000),
            deliveryState: .runStarted,
            resultingRunState: "running"
        ))

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(first) = await fixture.bridge.send(
            target: target,
            message: "ship it",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected a delivery receipt") }
        XCTAssertEqual(first.targetItemID, itemID.uuidString)
        XCTAssertEqual(first.deliveryState, .runStarted)
        XCTAssertFalse(first.duplicate)

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        guard case let .receipt(replay) = await fixture.bridge.send(
            target: retryTarget,
            message: "ship it",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the stored receipt to replay") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.targetItemID, first.targetItemID)
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A duplicate retry must never reach the target transaction again"
        )
    }

    func testSetModelValidatesOriginalLeaseInsideHostHopWithoutCandidateSweep() async throws {
        for revokeBeforeFence in [true, false] {
            let fixture = makeFixture()
            _ = await addLink(fixture)
            let resolved = await fixture.bridge.authorizeTarget(
                operation: .monitorSetModel, observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            let target = try XCTUnwrap(resolved.success)
            let referenceValue = await linkReference(fixture)
            let reference = try XCTUnwrap(referenceValue)
            let revoke: () async -> Void = {
                _ = await fixture.authority.revoke(linkID: reference.linkID, generation: reference.generation, reason: .userRequested)
            }
            if revokeBeforeFence {
                fixture.host.beforeModelFence = revoke
            } else {
                fixture.host.afterModelFence = revoke
            }
            let reads = fixture.host.candidateReadCount
            let result = await fixture.bridge.setModel(target: target, modelID: "claudeCode:test")
            if revokeBeforeFence {
                guard case .blocked(.linkRevoked) = result else { return XCTFail("Original lease must fail at final host hop") }
            } else {
                guard case .accepted = result else { return XCTFail("Already-authorized synchronous commit must settle") }
            }
            XCTAssertEqual(fixture.host.modelMutationCount, revokeBeforeFence ? 0 : 1)
            XCTAssertEqual(fixture.host.candidateReadCount, reads, "set_model must use exact memory lookups, not sweep endpoints")
        }
    }

    func testSetModelPostFenceEndpointReplacementCannotMutate() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolved = await fixture.bridge.authorizeTarget(
            operation: .monitorSetModel, observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(resolved.success)
        fixture.host.afterModelFence = { fixture.host.candidates.removeAll { $0.sessionID == fixture.target.sessionID } }
        guard case .blocked(.endpointInvalidated) = await fixture.bridge.setModel(target: target, modelID: "claudeCode:test") else {
            return XCTFail("Endpoint lost during the final hop must fail closed")
        }
        XCTAssertEqual(fixture.host.modelMutationCount, 0)
    }

    // MARK: - Compaction

    private func authorizedCompactTarget(
        _ fixture: Fixture
    ) async -> AgentSessionLinkRuntimeBridge.AuthorizedTarget? {
        await fixture.bridge.authorizeTarget(
            operation: .monitorCompact,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ).success
    }

    func testCompactionIsAuthorizedByTheSendGrantAndCarriesExactObserverAttribution() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.compactOutcome = delivered()

        let resolved = await authorizedCompactTarget(fixture)
        let target = try XCTUnwrap(resolved, "the send_when_idle grant authorizes compact")
        XCTAssertEqual(target.lease.capability, .sendWhenIdle)
        guard case .receipt = await fixture.bridge.compact(target: target, idempotencyKey: "compact-1") else {
            return XCTFail("Expected an accepted compaction receipt")
        }
        let request = try XCTUnwrap(fixture.host.compactRequests.first?.1)
        XCTAssertEqual(request.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(request.observerDisplayName, "Planning")
        XCTAssertEqual(request.attribution.linkID, target.lease.linkID)
        XCTAssertTrue(fixture.host.sendRequests.isEmpty, "A compaction is never routed as a message")
    }

    func testCompactionRetriesReplayTheReceiptAndSendKeysNeverDoubleAsCompactKeys() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.compactOutcome = delivered()
        fixture.host.sendOutcome = delivered()

        let first = await authorizedCompactTarget(fixture)
        guard case let .receipt(receipt) = try await fixture.bridge.compact(
            target: XCTUnwrap(first),
            idempotencyKey: "compact-1"
        ) else { return XCTFail("Expected a receipt") }
        let retry = await authorizedCompactTarget(fixture)
        guard case let .receipt(replay) = try await fixture.bridge.compact(
            target: XCTUnwrap(retry),
            idempotencyKey: "compact-1"
        ) else { return XCTFail("Expected the stored receipt to replay") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.targetItemID, receipt.targetItemID)
        XCTAssertEqual(fixture.host.compactRequests.count, 1, "A duplicate retry never reaches the target again")

        let sendTarget = await authorizedSendTarget(fixture)
        _ = try await fixture.bridge.send(target: XCTUnwrap(sendTarget), message: "hello", idempotencyKey: "shared-key")
        let compactTarget = await authorizedCompactTarget(fixture)
        let conflict = try await fixture.bridge.compact(target: XCTUnwrap(compactTarget), idempotencyKey: "shared-key")
        XCTAssertEqual(conflict, .rejected(.idempotencyConflict))
        XCTAssertEqual(fixture.host.compactRequests.count, 1)
    }

    func testSameKeyWithDifferentTextConflictsAndDeliversNothing() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        _ = await fixture.bridge.send(target: target, message: "first", idempotencyKey: "key-1")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        let conflict = await fixture.bridge.send(
            target: retryTarget,
            message: "second",
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(conflict, .rejected(.idempotencyConflict))
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A conflicting key must deliver neither the new nor the old payload"
        )
    }

    func testIntentionallyRepeatedMessageIsDeliverableUnderANewKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        for key in ["key-1", "key-2"] {
            let resolvedTarget = await authorizedSendTarget(fixture)
            let target = try XCTUnwrap(resolvedTarget)
            guard case .receipt = await fixture.bridge.send(
                target: target,
                message: "status?",
                idempotencyKey: key
            ) else { return XCTFail("Expected \(key) to deliver") }
        }
        XCTAssertEqual(fixture.host.sendRequests.count, 2)
    }

    /// Revocation that wins the commit fence must leave the target untouched. The fake host runs the
    /// real fence, so this exercises the same ordering production uses.
    func testManualRevocationBeforeTheCommitFenceCancelsWithoutMutatingTheTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        fixture.host.sendOutcome = delivered()
        fixture.host.invokesSendCommit = true
        // Revoke inside the reservation-to-commit window: the fence, not the pre-reservation lease
        // check, has to be what refuses.
        fixture.host.beforeSendCommit = { [authority = fixture.authority] in
            _ = await authority.revoke(
                linkID: reference.linkID,
                generation: reference.generation,
                reason: .userRequested
            )
        }

        let outcome = await fixture.bridge.send(
            target: target,
            message: "too late",
            idempotencyKey: "key-1"
        )

        XCTAssertEqual(outcome, .blocked(.linkRevoked))
        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.linkRevoked])
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.inFlightSendCount, 0)
        XCTAssertEqual(
            snapshot.retainedSendOutcomeCount,
            0,
            "A send cancelled at the fence must retain no receipt to replay."
        )
    }

    /// Winning the fence lets an already-authorized send settle even though Stop follows, and the
    /// stored receipt survives only as long as its generation can still be referenced.
    func testCommitBeforeManualRevocationSettlesExactlyOnce() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        fixture.host.sendOutcome = delivered()

        guard case .receipt = await fixture.bridge.send(
            target: target,
            message: "in time",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the committed send to settle") }

        _ = await fixture.authority.revoke(
            linkID: reference.linkID,
            generation: reference.generation,
            reason: .userRequested
        )
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.inFlightSendCount, 0)
        XCTAssertEqual(
            snapshot.retainedSendOutcomeCount,
            0,
            "Revocation releases the ledger slots owned by that generation"
        )
    }

    /// A refusal must not burn the key: the observer fixes the target's state and retries.
    func testBlockedSendReleasesTheReservationSoTheSameKeyCanRetry() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = .blocked(.targetNotIdle)

        let resolvedBusyTarget = await authorizedSendTarget(fixture)
        let busyTarget = try XCTUnwrap(resolvedBusyTarget)
        let busyOutcome = await fixture.bridge.send(
            target: busyTarget,
            message: "now?",
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(busyOutcome, .blocked(.targetNotIdle))
        let inFlight = await fixture.authority.snapshot().inFlightSendCount
        XCTAssertEqual(inFlight, 0, "A refused send must not hold a ledger slot")

        fixture.host.sendOutcome = delivered()
        let resolvedIdleTarget = await authorizedSendTarget(fixture)
        let idleTarget = try XCTUnwrap(resolvedIdleTarget)
        guard case .receipt = await fixture.bridge.send(
            target: idleTarget,
            message: "now?",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the retry to deliver") }
    }

    /// A run start that fails after durable persistence keeps the row and reports the state, so the
    /// observer polls instead of re-delivering.
    func testRunStartFailureAfterDurableAcceptanceStillProducesAStableReceipt() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered(state: .runStartFailed, runState: "failed")

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(receipt) = await fixture.bridge.send(
            target: target,
            message: "go",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected a receipt") }
        XCTAssertEqual(receipt.deliveryState, .runStartFailed)
        XCTAssertEqual(receipt.resultingRunState, "failed")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        let replayOutcome = await fixture.bridge.send(
            target: retryTarget,
            message: "go",
            idempotencyKey: "key-1"
        )
        guard case let .receipt(replay) = replayOutcome else {
            return XCTFail("Expected the stored run_start_failed receipt to replay")
        }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.deliveryState, .runStartFailed)
        XCTAssertEqual(fixture.host.sendRequests.count, 1)
    }

    // MARK: - Stop

    func testInFlightStopUsesItsValidatedHostAcrossAttachmentRefresh() async throws {
        enum Scenario: CaseIterable {
            case stable, swapped, detachedAfterCommit, missingAtEntry, closing, rebound
        }
        for scenario in Scenario.allCases {
            let fixture = makeFixture()
            defer { fixture.host.afterSendCommit = nil }
            _ = await addLink(fixture)
            fixture.host.stopResult = .stopped
            let runID = UUID()
            fixture.host.currentStopRunID = runID
            let authorized = await fixture.bridge.authorizeTarget(
                operation: .monitorStop,
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            let target = try XCTUnwrap(authorized.success)
            let replacement = FakeEndpointHost()
            replacement.targetWindowIsClosing = true
            switch scenario {
            case .stable:
                break
            case .swapped:
                fixture.host.afterSendCommit = { [bridge = fixture.bridge] in
                    bridge.attach(host: replacement)
                }
            case .detachedAfterCommit:
                fixture.host.afterSendCommit = { [bridge = fixture.bridge] in
                    // The bridge's weak attachment becomes nil when this temporary host dies.
                    bridge.attach(host: FakeEndpointHost())
                }
            case .missingAtEntry:
                fixture.bridge.attach(host: FakeEndpointHost())
            case .closing:
                fixture.host.afterSendCommit = { fixture.host.targetWindowIsClosing = true }
            case .rebound:
                fixture.host.afterSendCommit = {
                    fixture.host.candidates.removeAll { $0.domainEndpoint == fixture.target.domainEndpoint }
                }
            }

            let outcome = await fixture.bridge.stop(target: target, idempotencyKey: "host-refresh")
            switch scenario {
            case .stable, .swapped, .detachedAfterCommit:
                guard case let .receipt(receipt) = outcome else {
                    XCTFail("\(scenario): unchanged exact endpoints must survive attachment refresh: \(outcome)")
                    continue
                }
                XCTAssertEqual(receipt.result, .stopped, "\(scenario)")
                XCTAssertEqual(fixture.host.stoppedRunIDs, [runID], "\(scenario)")
                XCTAssertEqual(fixture.host.stopLivenessReadings.count, 2, "\(scenario)")
                XCTAssertTrue(fixture.host.stopLivenessReadings.allSatisfy(\.permitsDelivery), "\(scenario)")
            case .missingAtEntry:
                XCTAssertEqual(outcome, .rejected(.denied))
                XCTAssertTrue(fixture.host.stopRequests.isEmpty)
                XCTAssertTrue(fixture.host.stoppedRunIDs.isEmpty)
            case .closing, .rebound:
                XCTAssertEqual(outcome, .blocked(.endpointInvalidated), "\(scenario)")
                XCTAssertEqual(fixture.host.stopLivenessReadings.count, 2, "\(scenario)")
                XCTAssertTrue(fixture.host.stoppedRunIDs.isEmpty, "\(scenario)")
            }
            XCTAssertTrue(replacement.stopRequests.isEmpty, "Never retarget Stop to the new attachment")
        }
    }

    func testStopUsesOneTargetInvocationPerKeyAndReplaysStoredReceipt() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        let first = await fixture.bridge.stop(target: target, idempotencyKey: "stop-once")
        guard case let .receipt(receipt) = first else { return XCTFail("expected Stop receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
        let replay = await fixture.bridge.stop(target: target, idempotencyKey: "stop-once")
        guard case let .receipt(duplicate) = replay else { return XCTFail("expected duplicate receipt") }
        XCTAssertTrue(duplicate.duplicate)
        XCTAssertEqual(duplicate.requestID, receipt.requestID)
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
        XCTAssertEqual(fixture.host.stopRequests.first?.1.observerDisplayName, "Planning")
    }

    func testTimedOutStopReceiptCannotRetargetASuccessorRunOnDuplicateKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.stopResult = .stopped
        fixture.host.stopTeardownCompleted = false
        let firstRunID = UUID()
        fixture.host.currentStopRunID = firstRunID
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        guard case let .receipt(first) = await fixture.bridge.stop(
            target: target, idempotencyKey: "teardown-timeout"
        ) else { return XCTFail("expected timeout receipt") }
        XCTAssertEqual(first.result, .stopped)
        XCTAssertEqual(first.teardownCompleted, false)

        // The same endpoint now owns another run; replay must not invoke the host again.
        let successorRunID = UUID()
        fixture.host.currentStopRunID = successorRunID
        fixture.host.stopTeardownCompleted = true
        guard case let .receipt(replay) = await fixture.bridge.stop(
            target: target, idempotencyKey: "teardown-timeout"
        ) else { return XCTFail("expected retained receipt") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.requestID, first.requestID)
        XCTAssertEqual(replay.teardownCompleted, false)
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
        XCTAssertEqual(fixture.host.stoppedRunIDs, [firstRunID])
        XCTAssertNotEqual(fixture.host.stoppedRunIDs.last, successorRunID)
    }

    func testStopRevokedBeforeAuthorityFenceNeverMutatesTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        let currentReference = await linkReference(fixture)
        let reference = try XCTUnwrap(currentReference)
        fixture.host.beforeSendCommit = {
            _ = await fixture.bridge.stopMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint,
                expectedReference: reference
            )
        }
        let result = await fixture.bridge.stop(target: target, idempotencyKey: "revoked-stop")
        XCTAssertEqual(result, .blocked(.linkRevoked))
        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.linkRevoked])
    }

    func testStopRevokedAfterAuthorityFenceStillSettlesAdmittedRequest() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        let currentReference = await linkReference(fixture)
        let reference = try XCTUnwrap(currentReference)
        fixture.host.afterSendCommit = {
            _ = await fixture.authority.revoke(
                linkID: reference.linkID,
                generation: reference.generation,
                reason: .userRequested
            )
        }
        let result = await fixture.bridge.stop(target: target, idempotencyKey: "revoke-after-fence")
        guard case let .receipt(receipt) = result else { return XCTFail("committed Stop should finish") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.committed])
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
    }

    func testIdleStopImmediatelyWithdrawsQueuedInboundSend() async throws {
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: 92,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel, tabID: tabID, name: "Idle Stop target"
        )
        defer { withExtendedLifetime(workspaceManager) {} }
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        let sessionID = try installRestoredFixtureBinding(session, in: viewModel)
        let target = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID, sessionID: sessionID, tabName: "Target", isWindowClosing: false
        ))
        let observer = makeCandidate(windowID: 91, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.linkExecutionRuntime
        host.routeStopToInteractionRuntime = true
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        let fixture = Fixture(
            authority: AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority,
            host: host, bridge: bridge, observer: observer, target: target,
            advertisement: ToolAdvertisementRecorder()
        )
        guard case .added = await addLink(fixture) else { return XCTFail("Expected exact link") }
        stageBusyTarget(fixture)
        let queued = await queueSend(fixture)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
        let pendingBeforeStop = await pendingSend(fixture)
        XCTAssertNotNil(pendingBeforeStop?.pending)

        let authorized = await bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: observer.domainEndpoint,
            targetSessionID: target.sessionID
        )
        let stopTarget = try XCTUnwrap(authorized.success)
        guard case let .receipt(receipt) = await bridge.stop(
            target: stopTarget, idempotencyKey: "idle-stop-withdraw"
        ) else { return XCTFail("Expected idle Stop receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending, "Idle Stop must withdraw the queued send before returning")
        XCTAssertEqual(projection?.lastResult?.outcome, .failed(.targetStopped))
        XCTAssertEqual(host.sendRequests.count, 1, "Stop must not dispatch queued text")
    }

    // MARK: - Per-message workflow

    /// The ledger has to answer before a workflow is looked up, which is what lets a retry stay
    /// idempotent across a workflow the user renamed or deleted in between.
    ///
    /// Proved through the conflict branch on purpose: the second call names a workflow that cannot
    /// resolve, so `idempotency_conflict` rather than a workflow error is only possible if the digest
    /// was compared first.
    func testWorkflowSelectorBelongsToTheDeliveryIdentityAndIsComparedBeforeResolution() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case .receipt = await fixture.bridge.send(
            target: target,
            message: "ship it",
            idempotencyKey: "key-1",
            workflowReference: nil
        ) else { return XCTFail("Expected the plain send to deliver") }

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        let conflict = await fixture.bridge.send(
            target: retryTarget,
            message: "ship it",
            idempotencyKey: "key-1",
            workflowReference: .name("A workflow that does not exist \(UUID().uuidString)")
        )

        XCTAssertEqual(
            conflict,
            .rejected(.idempotencyConflict),
            "Same key and text under a different workflow is a different payload, not a retry"
        )
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A conflicting key must deliver neither payload"
        )
    }

    /// A workflow that stops existing after delivery must not turn a legitimate retry into an error:
    /// the stored receipt is replayed without any lookup at all.
    func testDuplicateRetryReplaysWithoutResolvingAWorkflowThatIsGone() async throws {
        let store = AgentWorkflowStore.shared
        let wasHidden = store.isBuiltInHidden(.deepPlan)
        store.setBuiltInVisibility(.deepPlan, isVisible: true)
        defer { store.setBuiltInVisibility(.deepPlan, isVisible: !wasHidden) }

        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()
        let reference = AgentWorkflowReference.name(AgentWorkflow.deepPlan.displayName)
        XCTAssertNotNil(reference.resolved(), "precondition: the workflow resolves before delivery")

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(first) = await fixture.bridge.send(
            target: target,
            message: "plan it",
            idempotencyKey: "key-1",
            workflowReference: reference
        ) else { return XCTFail("Expected the workflow send to deliver") }
        XCTAssertFalse(first.duplicate)
        XCTAssertEqual(
            fixture.host.sendRequests.first?.request.workflow,
            AgentWorkflow.deepPlan.definition,
            "The resolved one-shot workflow must reach the target transaction"
        )

        // The workflow disappears between the delivery and the retry.
        store.setBuiltInVisibility(.deepPlan, isVisible: false)
        XCTAssertNil(reference.resolved(), "precondition: the workflow no longer resolves")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        guard case let .receipt(replay) = await fixture.bridge.send(
            target: retryTarget,
            message: "plan it",
            idempotencyKey: "key-1",
            workflowReference: reference
        ) else { return XCTFail("Expected the stored receipt to replay") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.targetItemID, first.targetItemID)
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A duplicate retry must never reach the target transaction again"
        )
    }

    /// A workflow nothing answers to is a caller mistake: nothing is delivered, nothing is staged,
    /// and the key stays free for a corrected retry.
    func testUnresolvableWorkflowRefusesWithoutTouchingTheTargetOrBurningTheKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        let outcome = await fixture.bridge.send(
            target: target,
            message: "plan it",
            idempotencyKey: "key-1",
            workflowReference: .id("missing-workflow")
        )

        XCTAssertEqual(outcome, .workflowUnavailable(reference: "missing-workflow"))
        XCTAssertTrue(fixture.host.sendRequests.isEmpty, "Nothing may reach the target transaction")
        let inFlight = await fixture.authority.snapshot().inFlightSendCount
        XCTAssertEqual(inFlight, 0, "The abandoned reservation must not hold a ledger slot")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        guard case .receipt = await fixture.bridge.send(
            target: retryTarget,
            message: "plan it",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the corrected retry to deliver under the same key") }
    }

    // MARK: - One pending send per link generation

    /// The queue slot as this observer's own `poll` would report it.
    private func pendingSend(
        _ fixture: Fixture
    ) async -> AgentSessionLinkPendingSendProjection? {
        guard let target = await authorizedSendTarget(fixture) else { return nil }
        return fixture.bridge.pendingSendProjection(for: target.lease)
    }

    /// Lets the bridge's detached drain tasks run.
    ///
    /// Drains are deliberately event-driven and detached — a readiness publication *schedules* one
    /// rather than awaiting it, which is what keeps the design free of timers — so a test has to give
    /// those tasks a turn. Condition-based and bounded rather than a sleep, so it returns the instant
    /// the state settles and cannot pass by waiting long enough.
    private func settleDrains(until condition: @MainActor () async -> Bool) async {
        for _ in 0 ..< 500 {
            if await condition() {
                return
            }
            await Task.yield()
        }
    }

    /// Mutable capture for a hook that runs inside the send transaction.
    private final class QueueOutcomeBox {
        var value: AgentSessionLinkRuntimeBridge.QueueOutcome?
    }

    private func queueSend(
        _ fixture: Fixture,
        message: String = "ship it",
        key: String = "key-1",
        workflowReference: AgentWorkflowReference? = nil,
        replacePending: Bool = false
    ) async -> AgentSessionLinkRuntimeBridge.QueueOutcome? {
        guard let target = await authorizedSendTarget(fixture) else { return nil }
        return await fixture.bridge.queueSend(
            target: target,
            message: message,
            idempotencyKey: key,
            workflowReference: workflowReference,
            replacePending: replacePending
        )
    }

    /// Models a target that refuses before the authorization fence.
    ///
    /// This is the ordinary busy case, and the fence placement is the point: the real transaction
    /// evaluates readiness at admission and returns long before it commits anything, so the entry is
    /// still cancellable and parks for the next readiness event.
    private func stageBusyTarget(_ fixture: Fixture) {
        fixture.host.invokesSendCommit = false
        fixture.host.sendOutcome = .blocked(.targetNotIdle)
    }

    /// Models a target that accepts, including the commit fence the cancellation cutoff hangs off.
    private func stageReadyTarget(_ fixture: Fixture) {
        fixture.host.invokesSendCommit = true
        fixture.host.sendOutcome = delivered()
    }

    /// `when_sendable` is not a second delivery mechanism: a target that is already ready takes the
    /// message through the ordinary send path, in the same call, with the ordinary receipt.
    func testQueuedSendDeliversImmediatelyWhenTheTargetAlreadyAcceptsIt() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)

        let outcome = await queueSend(fixture)

        guard case let .send(.receipt(receipt)) = outcome else {
            return XCTFail("Expected an immediate delivery, got \(String(describing: outcome))")
        }
        XCTAssertFalse(receipt.duplicate)
        XCTAssertEqual(fixture.host.sendRequests.count, 1)
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending, "A delivered message must leave nothing queued")
        XCTAssertEqual(
            projection?.lastResult?.outcome,
            .delivered(receipt),
            "The terminal outcome stays readable through poll until the next queue mutation"
        )
    }

    func testReadOnlySubscriptionSettlesQueuedSendWithoutSpendingTheKey() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let queued = await queueSend(fixture)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))

        fixture.host.sendOutcome = .blocked(.targetSubscriptionReadOnly)
        fixture.host.snapshotOverrides[fixture.target.sessionID] = .init(
            sessionID: fixture.target.sessionID,
            displayName: fixture.target.displayName,
            providerDisplayName: "Codex CLI",
            status: .idle,
            board: .init(
                runOutcome: .none, failureReason: nil,
                sendBlockers: [AgentSessionLinkSendFailure.targetSubscriptionReadOnly.rawValue],
                subagentRunning: 0, subagentFinished: 0
            ),
            idleForSend: false, pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
            visibleRowCount: 1, lastActivityAt: Date(timeIntervalSince1970: 2000)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await settleDrains { await self.pendingSend(fixture)?.lastResult != nil }
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        XCTAssertEqual(projection?.lastResult?.outcome, .failed(.targetSubscriptionReadOnly))
        let ledger = await fixture.authority.snapshot()
        XCTAssertEqual(ledger.inFlightSendCount, 0)
        XCTAssertEqual(ledger.retainedSendOutcomeCount, 0)

        stageReadyTarget(fixture)
        await publishTargetActivity(fixture, status: .idle, activity: 2001)
        guard case let .send(.receipt(receipt)) = await queueSend(fixture) else {
            return XCTFail("A refused key may be used after the target becomes writable")
        }
        XCTAssertFalse(receipt.duplicate)
    }

    func testMissingStartStopFenceRejectsQueuedSendBeforeAdmission() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        fixture.host.providesStartStopFence = false

        let outcome = await queueSend(fixture)
        XCTAssertEqual(outcome, .send(.blocked(.endpointStopFence)))
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
    }

    func testQueuedClaimFailureRemainsVisibleAfterDeferredDrain() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let queued = await queueSend(fixture)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))

        fixture.host.invokesSendCommit = true
        fixture.host.sendOutcome = .blocked(.endpointClaim)
        await publishTargetActivity(fixture, status: .idle, activity: 2000)
        await settleDrains { await (self.pendingSend(fixture))?.lastResult != nil }

        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        XCTAssertEqual(projection?.lastResult?.outcome, .failed(.endpointClaim))
        XCTAssertEqual(fixture.host.sendCommitOutcomes.last, .committed)
    }

    func testStopWithdrawalRetainsTargetStoppedOnlyForTheExactTargetEndpoint() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let queued = await queueSend(fixture)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))

        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID()
        ).domainEndpoint
        XCTAssertTrue(fixture.bridge.withdrawCancellableInboundPendingSends(to: rebound))
        let wrongEndpointProjection = await pendingSend(fixture)
        XCTAssertNotNil(wrongEndpointProjection?.pending)

        XCTAssertTrue(fixture.bridge.withdrawCancellableInboundPendingSends(
            to: fixture.target.domainEndpoint
        ))
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        XCTAssertEqual(projection?.lastResult?.outcome, .failed(.targetStopped))
        XCTAssertEqual(fixture.host.sendRequests.count, 1, "Stop never re-dispatches queued text")
    }

    /// The field case: the target is busy, so the message waits and lands on the next readiness
    /// publication rather than on a retry loop.
    func testBusyTargetHoldsOneEntryAndDeliversOnTheNextReadinessPublication() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)

        let queued = await queueSend(fixture, message: "review the diff")
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
        let queuedProjection = await pendingSend(fixture)
        let pending = try XCTUnwrap(queuedProjection?.pending)
        XCTAssertEqual(pending.idempotencyKey, "key-1")
        XCTAssertEqual(pending.messagePreview, "review the diff")
        XCTAssertEqual(pending.queuedAt, Date(timeIntervalSince1970: 1000))
        XCTAssertNil(queuedProjection?.lastResult)

        // Nothing is retried until the target actually reports it can take the message.
        stageReadyTarget(fixture)
        XCTAssertEqual(fixture.host.sendRequests.count, 1, "No polling between events")

        await publishTargetActivity(fixture, status: .idle, activity: 2000)
        // The host records entry before the asynchronous commit and receipt publication finish.
        await settleDrains { await self.pendingSend(fixture)?.lastResult != nil }
        let projection = await pendingSend(fixture)

        XCTAssertNil(projection?.pending, "The entry must be consumed by the delivery")
        guard case .delivered = try XCTUnwrap(projection?.lastResult?.outcome) else {
            return XCTFail("Expected the retained outcome to be the delivery receipt")
        }
        XCTAssertEqual(projection?.lastResult?.idempotencyKey, "key-1")
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            2,
            "Exactly one redelivery attempt, triggered by the readiness publication"
        )
        XCTAssertEqual(fixture.host.sendRequests.last?.request.message, "review the diff")
    }

    /// Queue admission is decided by the grant and the slot, not by what started the caller's turn.
    ///
    /// The exact granted observer incarnation is still required — a drifted one may not install an
    /// entry — but there is no caller-origin predicate left for admission to consult.
    func testQueueAdmissionIsGrantAuthorizedWithoutAnyCallerTurnProof() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)

        let outcome = await queueSend(fixture)

        XCTAssertEqual(outcome, .queued(replaced: false, duplicate: false))
        let projection = await pendingSend(fixture)
        XCTAssertNotNil(projection?.pending)
    }

    /// A queued entry freezes identity, payload, and workflow — and captures no observer-turn state.
    ///
    /// The drain therefore has nothing about the caller to recapture or compare, and a message the
    /// user asked for cannot be refused merely because of when the target happened to free up.
    func testQueuedDeliveryCapturesNoObserverTurnStateAndDrainsOnReadiness() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let queued = await queueSend(fixture)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))

        stageReadyTarget(fixture)
        await publishTargetActivity(fixture, status: .idle, activity: 2000)
        await settleDrains {
            guard !fixture.host.sendRequests.isEmpty else { return false }
            return await self.pendingSend(fixture)?.pending == nil
        }

        let delivered = try? XCTUnwrap(fixture.host.sendRequests.last?.request)
        XCTAssertEqual(delivered?.observerEndpoint, fixture.observer.domainEndpoint)
        XCTAssertEqual(delivered?.message, "ship it")
        let drained = await pendingSend(fixture)
        XCTAssertNil(drained?.pending)
    }

    /// One slot, and a second key has to say so explicitly.
    func testSecondKeyNeedsReplacePendingAndReplacementSwapsTheEntryAtomically() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let first = await queueSend(fixture, message: "first", key: "key-1")
        XCTAssertEqual(first, .queued(replaced: false, duplicate: false))

        let occupied = await queueSend(fixture, message: "second", key: "key-2")
        XCTAssertEqual(
            occupied,
            .result(.pendingSendExists),
            "A different key must not silently displace the message already queued"
        )
        let unchanged = await pendingSend(fixture)
        XCTAssertEqual(unchanged?.pending?.idempotencyKey, "key-1")

        let replaced = await queueSend(
            fixture,
            message: "second",
            key: "key-2",
            replacePending: true
        )
        XCTAssertEqual(replaced, .queued(replaced: true, duplicate: false))
        let projection = await pendingSend(fixture)
        let pending = try XCTUnwrap(projection?.pending)
        XCTAssertEqual(pending.idempotencyKey, "key-2")
        XCTAssertEqual(pending.messagePreview, "second")
    }

    /// Same key, same payload is a retry of the entry that already exists; same key, different
    /// payload is a conflict that queues neither.
    func testSameKeyReplaysAndADifferentPayloadUnderThatKeyConflicts() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, message: "first", key: "key-1")

        let replay = await queueSend(fixture, message: "first", key: "key-1")
        XCTAssertEqual(replay, .queued(replaced: false, duplicate: true))
        let conflict = await queueSend(fixture, message: "changed", key: "key-1")
        XCTAssertEqual(conflict, .send(.rejected(.idempotencyConflict)))
        let projection = await pendingSend(fixture)
        let pending = try XCTUnwrap(projection?.pending)
        XCTAssertEqual(
            pending.messagePreview,
            "first",
            "A conflicting call must leave the queued message exactly as it was"
        )
    }

    /// A same-key retry must not re-resolve anything: the entry already holds the workflow it was
    /// admitted with, and a user who renamed that template in the meantime has not changed the
    /// instruction they authorized.
    func testIdempotentQueueRetryDoesNotReResolveAWorkflowThatIsGone() async {
        let store = AgentWorkflowStore.shared
        let wasHidden = store.isBuiltInHidden(.deepPlan)
        store.setBuiltInVisibility(.deepPlan, isVisible: true)
        defer { store.setBuiltInVisibility(.deepPlan, isVisible: !wasHidden) }

        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let reference = AgentWorkflowReference.name(AgentWorkflow.deepPlan.displayName)
        let queued = await queueSend(fixture, workflowReference: reference)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
        let admitted = await pendingSend(fixture)
        XCTAssertEqual(
            admitted?.pending?.workflow,
            AgentWorkflow.deepPlan.definition,
            "Admission resolves the workflow once and freezes it"
        )

        store.setBuiltInVisibility(.deepPlan, isVisible: false)
        XCTAssertNil(reference.resolved(), "precondition: the workflow no longer resolves")

        let retry = await queueSend(fixture, workflowReference: reference)
        XCTAssertEqual(retry, .queued(replaced: false, duplicate: true))
        let afterRetry = await pendingSend(fixture)
        XCTAssertEqual(afterRetry?.pending?.workflow, AgentWorkflow.deepPlan.definition)
    }

    /// A replacement is validated in full before it is installed, so a bad one is a no-op rather than
    /// a way to silently drop the message the user already queued.
    func testFailedReplacementLeavesTheOriginalEntryUntouched() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, message: "first", key: "key-1")

        let outcome = await queueSend(
            fixture,
            message: "second",
            key: "key-2",
            workflowReference: .id("missing-workflow"),
            replacePending: true
        )

        XCTAssertEqual(outcome, .send(.workflowUnavailable(reference: "missing-workflow")))
        let original = await pendingSend(fixture)
        fixture.host.routeToolSupport = .none
        let refusal = await queueSend(
            fixture,
            message: "replacement",
            key: "key-3",
            workflowReference: .id(AgentWorkflow.review.canonicalID),
            replacePending: true
        )
        XCTAssertEqual(refusal, .send(.blocked(.workflowUnavailable)))
        fixture.host.routeToolSupport = .unrestricted
        fixture.host.workflowSessionPolicy = .init(isParented: true)
        let parentedRefusal = await queueSend(
            fixture,
            message: "parented replacement",
            key: "key-4",
            workflowReference: .id(AgentWorkflow.refactor.canonicalID),
            replacePending: true
        )
        XCTAssertEqual(parentedRefusal, .send(.blocked(.workflowUnavailable)))
        let projection = await pendingSend(fixture)
        let pending = try XCTUnwrap(projection?.pending)
        XCTAssertEqual(pending.idempotencyKey, "key-1")
        XCTAssertEqual(pending.messagePreview, "first")
        XCTAssertEqual(pending.revision, original?.pending?.revision)
        stageReadyTarget(fixture)
        guard case let .send(.receipt(delivered)) = await queueSend(fixture, message: "first", key: "key-1"),
              case let .send(.receipt(replayed)) = await queueSend(fixture, message: "first", key: "key-1")
        else { return XCTFail("Expected delivery and replay of the original instruction") }
        XCTAssertEqual(fixture.host.sendRequests.last?.request.message, "first")
        XCTAssertTrue(replayed.duplicate)
        XCTAssertEqual(delivered.targetItemID, replayed.targetItemID)
    }

    func testCancelMatchesTheCurrentEntryByKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)

        let resolvedEmptyTarget = await authorizedSendTarget(fixture)
        let emptyTarget = try XCTUnwrap(resolvedEmptyTarget)
        let notPending = await fixture.bridge.cancelPendingSend(
            target: emptyTarget,
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(notPending, .result(.notPending))

        _ = await queueSend(fixture, key: "key-1")
        let resolvedStaleTarget = await authorizedSendTarget(fixture)
        let staleTarget = try XCTUnwrap(resolvedStaleTarget)
        let mismatch = await fixture.bridge.cancelPendingSend(
            target: staleTarget,
            idempotencyKey: "key-0"
        )
        XCTAssertEqual(
            mismatch,
            .result(.pendingSendMismatch),
            "A stale cancel must not remove a message it does not name"
        )
        let survived = await pendingSend(fixture)
        XCTAssertNotNil(survived?.pending)

        let resolvedCancelTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedCancelTarget)
        let cancelled = await fixture.bridge.cancelPendingSend(
            target: target,
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(cancelled, .result(.cancelled))
        let afterCancel = await pendingSend(fixture)
        XCTAssertNil(afterCancel?.pending)
        XCTAssertTrue(fixture.host.sendRequests.count <= 1, "Cancelling delivers nothing")
    }

    /// Cancelling is a queue mutation under the same grant, so it needs the exact granted incarnation
    /// and the exact key — and nothing about the caller's own turn.
    ///
    /// A drifted or duplicate observer incarnation is still refused; that fence is what stops another
    /// live copy of the same session UUID from discarding a queue it never held the lease for.
    func testCancelIsGrantAuthorizedButStillRequiresTheExactObserverIncarnation() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, key: "key-1")

        let resolvedCancelTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedCancelTarget)

        // Cancelling under the grant succeeds with no condition on the caller's own turn, and it is
        // still purely a queue mutation: the cancel itself reaches no target transaction. (Admission
        // already made one refused drain attempt against the busy target; the cancel adds none.)
        let attemptsBeforeCancel = fixture.host.sendRequests.count
        let cancelled = await fixture.bridge.cancelPendingSend(target: target, idempotencyKey: "key-1")
        XCTAssertEqual(cancelled, .result(.cancelled))
        let afterCancel = await pendingSend(fixture)
        XCTAssertNil(afterCancel?.pending)
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            attemptsBeforeCancel,
            "A cancel must deliver nothing"
        )

        // A drifted observer incarnation is still refused: the exact granted identity remains the
        // fence, and it invalidates the grant rather than mutating a queue it never held.
        _ = await queueSend(fixture, key: "key-2")
        let resolvedAgainTarget = await authorizedSendTarget(fixture)
        let resolvedAgain = try XCTUnwrap(resolvedAgainTarget)
        fixture.host.candidates = [fixture.target]
        let refused = await fixture.bridge.cancelPendingSend(
            target: resolvedAgain,
            idempotencyKey: "key-2"
        )
        XCTAssertEqual(refused, .send(.rejected(.denied)))
    }

    /// Before the cutoff, a cancel wins outright: the delivery unwinds with no transcript mutation at
    /// all, exactly as a manual revocation in the same window does.
    func testCancelBeforeTheCommitCutoffStopsTheDeliveryEntirely() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)
        fixture.host.beforeSendCommit = { [weak self] in
            guard let self, let target = await authorizedSendTarget(fixture) else { return }
            _ = await fixture.bridge.cancelPendingSend(target: target, idempotencyKey: "key-1")
        }

        let outcome = await queueSend(fixture, key: "key-1")

        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.linkRevoked])
        XCTAssertEqual(
            outcome,
            .send(.rejected(.denied)),
            "The entry the caller asked about no longer exists"
        )
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.inFlightSendCount, 0)
        XCTAssertEqual(
            snapshot.retainedSendOutcomeCount,
            0,
            "A delivery stopped before the fence must retain no receipt"
        )
    }

    /// After the cutoff, a cancel is answered truthfully rather than optimistically, and the delivery
    /// settles on its own terms.
    func testCancelAfterTheCommitCutoffReportsTooLateAndTheDeliverySettles() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)
        let cancelOutcome = QueueOutcomeBox()
        fixture.host.afterSendCommit = { [weak self] in
            guard let self, let target = await authorizedSendTarget(fixture) else { return }
            cancelOutcome.value = await fixture.bridge.cancelPendingSend(
                target: target,
                idempotencyKey: "key-1"
            )
        }

        let outcome = await queueSend(fixture, key: "key-1")

        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.committed])
        XCTAssertEqual(cancelOutcome.value, .result(.tooLate))
        guard case .send(.receipt) = outcome else {
            return XCTFail("The committed delivery must still settle, got \(String(describing: outcome))")
        }
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        guard case .delivered = try XCTUnwrap(projection?.lastResult?.outcome) else {
            return XCTFail("Settlement owns the result once the cutoff is crossed")
        }
    }

    /// A queued message belongs to the exact grant that admitted it. Stopping oversight ends it, and
    /// re-adding the same pair starts empty rather than inheriting authority the user removed.
    func testUnlinkDiscardsTheEntryAndReAddingTheSamePairStartsEmpty() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, key: "key-1")
        let queued = await pendingSend(fixture)
        XCTAssertNotNil(queued?.pending)

        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        _ = await addLink(fixture)

        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending, "A re-added pair must not inherit a queued message")
        XCTAssertNil(projection?.lastResult, "Nor the outcome the previous generation retained")
        stageReadyTarget(fixture)
        await publishTargetActivity(fixture, status: .idle, activity: 2000)
        await settleDrains { fixture.host.sendRequests.count > 1 }
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "Nothing may be delivered against the new generation"
        )
    }

    /// Queued sends are pre-authorization for a delivery the user is not present for, so quitting
    /// ends them rather than carrying them across a relaunch.
    func testTerminationFreezeDiscardsQueuedSends() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, key: "key-1")
        let queued = await pendingSend(fixture)
        XCTAssertNotNil(queued?.pending)
        let resolvedCancelTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedCancelTarget)

        fixture.bridge.freezeForTermination()

        let afterFreeze = await pendingSend(fixture)
        XCTAssertNil(afterFreeze?.pending)
        let refused = await fixture.bridge.queueSend(
            target: target,
            message: "ship it",
            idempotencyKey: "key-2",
            workflowReference: nil,
            replacePending: false
        )
        XCTAssertEqual(refused, .send(.rejected(.shuttingDown)))
    }

    /// A rejection the drain can never resolve ends the entry with a retained, non-retryable outcome
    /// rather than parking it forever against something that can only be re-rejected.
    func testAKeyTakenByAConflictingImmediateSendEndsTheQueuedEntryTruthfully() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, message: "queued text", key: "key-1")

        // An immediate send spends the same key on different text, so the ledger permanently holds a
        // receipt whose payload identity the queued entry can never match.
        stageReadyTarget(fixture)
        let resolvedImmediateTarget = await authorizedSendTarget(fixture)
        let immediate = try XCTUnwrap(resolvedImmediateTarget)
        guard case .receipt = await fixture.bridge.send(
            target: immediate,
            message: "different text",
            idempotencyKey: "key-1"
        ) else { return XCTFail("precondition: the immediate send must deliver") }

        await publishTargetActivity(fixture, status: .idle, activity: 2000)
        await settleDrains { await self.pendingSend(fixture)?.pending == nil }

        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        XCTAssertEqual(projection?.lastResult?.outcome, .rejected(.idempotencyConflict))
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            2,
            "The queued text must never be delivered under a key that means something else"
        )
    }

    /// Settlement — not readiness — is what releases an entry parked behind an in-flight send.
    ///
    /// Nothing about the *target* changes while another send under the same key settles, so no
    /// readiness publication is coming to retrigger this drain. Without the ledger's own settlement
    /// trigger the entry would wait forever behind a send that already finished.
    func testAnEntryParkedBehindAnInFlightSendUnderItsKeyDrainsWhenThatSendSettles() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, message: "review the diff", key: "key-1")
        let admittedParkReason = await pendingSend(fixture)?.pending?.parkReason
        XCTAssertEqual(
            admittedParkReason,
            .targetReadiness,
            "precondition: a busy target parks the entry on the readiness event"
        )

        // An immediate retry of the very same delivery holds the ledger key the queued entry drains
        // under. From inside that reservation window the key is genuinely in flight, so the drain
        // this readiness publication schedules must park on the send rather than fail the entry.
        stageReadyTarget(fixture)
        fixture.host.beforeSendCommit = { [weak self] in
            guard let self else { return }
            await publishTargetActivity(fixture, status: .idle, activity: 2000)
            await settleDrains {
                await self.pendingSend(fixture)?.pending?.parkReason == .sendInProgress
            }
        }

        let resolvedTarget = await authorizedSendTarget(fixture)
        let immediate = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(receipt) = await fixture.bridge.send(
            target: immediate,
            message: "review the diff",
            idempotencyKey: "key-1"
        ) else { return XCTFail("precondition: the immediate send must deliver") }
        XCTAssertFalse(receipt.duplicate)

        await settleDrains { await self.pendingSend(fixture)?.pending == nil }

        let projection = await pendingSend(fixture)
        XCTAssertNil(
            projection?.pending,
            "The settlement trigger must release an entry no readiness event would have retried"
        )
        XCTAssertEqual(projection?.lastResult?.idempotencyKey, "key-1")
        guard case let .delivered(settled) = try XCTUnwrap(projection?.lastResult?.outcome) else {
            return XCTFail("Expected the parked entry to settle on the delivery that overtook it")
        }
        XCTAssertTrue(settled.duplicate, "The queued text already landed under this key")
        XCTAssertEqual(settled.targetItemID, receipt.targetItemID)
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            2,
            "The parked entry must not reach the target transaction a second time"
        )
    }

    // MARK: Mid-drain trigger fence

    /// Mutable capture for the entry state a hook observes from inside the drain.
    private final class MissedTriggerBox {
        var value: Set<AgentSessionLinkPendingSend.ParkReason>?
    }

    /// The readiness edge a drain races is the only one its park will ever wait for.
    ///
    /// A drain reads the target once, at its start, and decides how to park several awaits later. A
    /// publication that lands inside that window finds an entry that is not `.pending`, so it has
    /// nothing to schedule — and with no timer and no polling behind the queue, dropping it strands
    /// the message for good.
    func testAReadinessEdgeThatLandsMidDrainIsNotLostByThePark() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        fixture.host.beforeSendCommit = { [weak self] in
            guard let self else { return }
            // The re-drain the fence owes must find a target that now accepts the message.
            fixture.host.beforeSendCommit = { [weak self] in self?.stageReadyTarget(fixture) }
            // The target reports it is ready while this drain is already `.draining`.
            await publishTargetActivity(fixture, status: .idle, activity: 2000)
        }

        let queued = await queueSend(fixture, message: "review the diff", key: "key-1")

        XCTAssertEqual(
            queued,
            .queued(replaced: false, duplicate: false),
            "precondition: the drain that raced the edge still parked the entry"
        )
        await settleDrains { await self.pendingSend(fixture)?.pending == nil }

        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending, "the edge that landed mid-drain must still be consumed")
        guard case .delivered = try XCTUnwrap(projection?.lastResult?.outcome) else {
            return XCTFail("Expected the re-drain to deliver the queued message")
        }
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            2,
            "exactly one re-drain, caused by the edge the first drain raced — not a retry loop"
        )
        XCTAssertEqual(fixture.host.sendRequests.last?.request.message, "review the diff")
    }

    /// A settlement that lands mid-drain is captured on the same fence, and releases only a park it
    /// actually frees.
    ///
    /// Both halves matter. The capture is what stops an entry parked on the ledger from waiting for a
    /// slot that was freed while it was suspended; the reason match is what stops a drain's own
    /// settlement from re-driving every other draining entry, which would be a livelock rather than a
    /// fence. This also covers the reservation the workflow-unavailable path releases: it stages no
    /// target work at all, so the trigger it fires is the only evidence it settled the ledger.
    func testASettlementEdgeThatLandsMidDrainIsRecordedAndReleasesOnlyAMatchingPark() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let recorded = MissedTriggerBox()
        fixture.host.beforeSendCommit = { [weak self] in
            guard let self else { return }
            fixture.host.beforeSendCommit = nil
            guard let target = await authorizedSendTarget(fixture) else { return }
            // A second key reserves and releases a ledger slot on this link while the queued entry is
            // `.draining`, without ever reaching the target transaction.
            let unavailable = await fixture.bridge.send(
                target: target,
                message: "unrelated",
                idempotencyKey: "key-2",
                workflowReference: .id("missing-workflow")
            )
            XCTAssertEqual(unavailable, .workflowUnavailable(reference: "missing-workflow"))
            recorded.value = await pendingSend(fixture)?.pending?.missedDrainTriggers
        }

        let queued = await queueSend(fixture, message: "review the diff", key: "key-1")

        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
        XCTAssertEqual(
            recorded.value,
            [.sendInProgress, .ledgerSaturated],
            "a reservation released on this link must be recorded, not dropped, on a draining entry"
        )
        let projection = await pendingSend(fixture)
        XCTAssertEqual(projection?.pending?.parkReason, .targetReadiness)
        XCTAssertEqual(
            projection?.pending?.missedDrainTriggers,
            [],
            "the record is spent by the park it raced, whether or not it released it"
        )
        await settleDrains { fixture.host.sendRequests.count > 1 }
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "a settlement must not re-drive an entry that is waiting on target readiness"
        )
    }

    /// The fence's own rule, including the ledger interleavings the transaction stack cannot stage:
    /// a park only re-drives itself when the exact edge it is waiting for already passed.
    func testMidDrainTriggerRecordReleasesOnlyTheParkItMatchesAndIsSpentEitherWay() {
        var entry = slotEntry(key: "a", digest: "d1", phase: .pending)
        let otherLink = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)

        func note(settledOn settled: DomainAgentSessionLinkReference) {
            entry.beginDrainWindow()
            XCTAssertEqual(entry.phase, .draining)
            entry.noteMissedDrainTriggers(AgentSessionLinkPendingSend.parkReasonsReleased(
                bySendSettlementOn: settled,
                forEntryOn: entry.reference
            ))
        }

        // Same-link settlement: releases this link's in-flight-send park and the authority-wide one.
        note(settledOn: entry.reference)
        XCTAssertTrue(entry.park(reason: .ledgerSaturated))
        XCTAssertEqual(entry.phase, .pending)
        XCTAssertEqual(entry.parkReason, .ledgerSaturated)
        XCTAssertTrue(entry.missedDrainTriggers.isEmpty, "the record is consumed by the park that used it")
        note(settledOn: entry.reference)
        XCTAssertTrue(entry.park(reason: .sendInProgress))

        // The same edge against a park it does not free: the readiness publication this entry now
        // waits for has not happened yet and will be delivered normally.
        note(settledOn: entry.reference)
        XCTAssertFalse(entry.park(reason: .targetReadiness))
        XCTAssertTrue(entry.missedDrainTriggers.isEmpty, "a record that releases nothing is still spent")

        // Another link's settlement frees an authority-wide slot but not this link's in-flight send.
        note(settledOn: otherLink)
        XCTAssertFalse(entry.park(reason: .sendInProgress))
        note(settledOn: otherLink)
        XCTAssertTrue(entry.park(reason: .ledgerSaturated))

        // Readiness is the one trigger that is not park-reason specific: proof the target moved is
        // worth re-evaluating whatever the entry parked on.
        for reason in [
            AgentSessionLinkPendingSend.ParkReason.targetReadiness,
            .sendInProgress,
            .ledgerSaturated
        ] {
            entry.beginDrainWindow()
            entry.noteMissedDrainTriggers(
                AgentSessionLinkPendingSend.parkReasonsReleasedByTargetReadiness
            )
            XCTAssertTrue(entry.park(reason: reason))
        }
    }

    // MARK: Slot arbitration

    private func slotEntry(key: String, digest: String, phase: AgentSessionLinkPendingSend.Phase) -> AgentSessionLinkPendingSend {
        let targetEndpoint = makeCandidate(windowID: 2).domainEndpoint
        return AgentSessionLinkPendingSend(
            revision: UUID(),
            reference: DomainAgentSessionLinkReference(linkID: UUID(), generation: 1),
            observerEndpoint: makeCandidate(windowID: 1).domainEndpoint,
            targetSessionID: targetEndpoint.sessionID,
            targetEndpoint: targetEndpoint,
            message: "queued",
            idempotencyKey: key,
            requestDigest: digest,
            workflow: nil,
            queuedAt: Date(timeIntervalSince1970: 1000),
            phase: phase
        )
    }

    func testPendingSendMatchesOnlyItsCapturedTargetIncarnation() {
        let entry = slotEntry(key: "k", digest: "d", phase: .pending)
        let exact = entry.targetEndpoint
        let rebound = makeCandidate(
            windowID: exact.windowID,
            sessionID: exact.sessionID,
            workspaceID: exact.workspaceID,
            tabID: exact.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: exact.bindingTransitionGeneration
        ).domainEndpoint
        XCTAssertTrue(entry.addresses(exact))
        XCTAssertFalse(entry.addresses(rebound), "A reused session UUID cannot inherit a queued send")
    }

    /// The arbitration runs twice per admission — once before anything is resolved and again after
    /// those awaits — so it has to be one rule rather than two approximations of one.
    func testSlotArbitrationCoversEveryAdmissionCase() {
        XCTAssertEqual(
            AgentSessionLinkPendingSend.slotDecision(
                current: nil,
                idempotencyKey: "a",
                requestDigest: "d1",
                replacePending: false
            ),
            .install(replaced: false)
        )
        let entry = slotEntry(key: "a", digest: "d1", phase: .pending)
        XCTAssertEqual(
            AgentSessionLinkPendingSend.slotDecision(
                current: entry,
                idempotencyKey: "a",
                requestDigest: "d1",
                replacePending: false
            ),
            .replay(revision: entry.revision)
        )
        XCTAssertEqual(
            AgentSessionLinkPendingSend.slotDecision(
                current: entry,
                idempotencyKey: "a",
                requestDigest: "d2",
                replacePending: true
            ),
            .conflict,
            "replace_pending must not turn a same-key payload change into a replacement"
        )
        XCTAssertEqual(
            AgentSessionLinkPendingSend.slotDecision(
                current: entry,
                idempotencyKey: "b",
                requestDigest: "d2",
                replacePending: false
            ),
            .occupied
        )
        XCTAssertEqual(
            AgentSessionLinkPendingSend.slotDecision(
                current: entry,
                idempotencyKey: "b",
                requestDigest: "d2",
                replacePending: true
            ),
            .install(replaced: true)
        )
        for phase in [AgentSessionLinkPendingSend.Phase.committing, .committed] {
            XCTAssertEqual(
                AgentSessionLinkPendingSend.slotDecision(
                    current: slotEntry(key: "a", digest: "d1", phase: phase),
                    idempotencyKey: "b",
                    requestDigest: "d2",
                    replacePending: true
                ),
                .tooLate,
                "An entry past its cutoff cannot be displaced"
            )
        }
    }

    func testSendFromADriftedObserverIsDeniedWithoutReachingTheTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        // The observer's incarnation changes after the lease was issued.
        fixture.host.candidates = [fixture.target]

        let driftedOutcome = await fixture.bridge.send(
            target: target,
            message: "hi",
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(driftedOutcome, .rejected(.denied))
        XCTAssertTrue(fixture.host.sendRequests.isEmpty)
    }

    func testLocalInputBridgeReadProofConsumptionAndRevocationLeaveWakeSnapshotUnchanged() async throws {
        let fixture = makeFixture()
        fixture.host.localInputIndexes[fixture.target.domainEndpoint] = AgentSessionLinkRetainedLocalInputIndex()
        guard case .added = await addLink(fixture) else { return XCTFail("link setup failed") }
        await publishStatus(fixture, .running, at: 1001)
        let before = try XCTUnwrap(passiveSnapshot(fixture))
        let authorityBeforeStamp = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let passiveBeforeStamp = try agentSessionLinkEvidenceBytes((before, before.wakeEligibilityFingerprint))
        fixture.host.localInputIndexes[fixture.target.domainEndpoint]?.settle(
            AgentChatItem.user("Research only; do not edit.", sequenceIndex: 0, userInputOrigin: .localComposer), at: 0
        )
        XCTAssertEqual(passiveSnapshot(fixture), before, "retained input is not an observation publisher")
        let authorityAfterStamp = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let afterStamp = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(authorityAfterStamp, authorityBeforeStamp)
        XCTAssertEqual(try agentSessionLinkEvidenceBytes((afterStamp, afterStamp.wakeEligibilityFingerprint)), passiveBeforeStamp)
        await publishStatus(fixture, .idle, at: 1002)
        let snapshot = try XCTUnwrap(passiveSnapshot(fixture))
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let baseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
        let decoration = try XCTUnwrap(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline))
        XCTAssertTrue(decoration.fragment.contains("Research only; do not edit."))
        let authorityBeforeProof = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let statusBeforeProof = try agentSessionLinkEvidenceBytes((snapshot, snapshot.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: snapshot)))
        let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
        XCTAssertTrue(proof)
        let publications = fixture.host.passiveNoticePublicationCount
        XCTAssertTrue(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        XCTAssertFalse(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        XCTAssertEqual(passiveSnapshot(fixture), snapshot)
        let authorityAfterProof = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let afterProof = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(authorityAfterProof, authorityBeforeProof)
        XCTAssertEqual(try agentSessionLinkEvidenceBytes((afterProof, afterProof.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: afterProof))), statusBeforeProof)
        print("LOCAL_INPUT_AUTHORITY_BYTE_TRACE stamp=identical proof_handoff=identical authority_bytes=\(authorityBeforeProof.count) status_wake_receipt_bytes=\(statusBeforeProof.count)")
        XCTAssertNil(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline))
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let revokedProof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
        XCTAssertFalse(revokedProof)
        XCTAssertFalse(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        guard case .added = await addLink(fixture) else { return XCTFail("relink failed") }
        await publishStatus(fixture, .running, at: 1003)
        await publishStatus(fixture, .idle, at: 1004)
        let regranted = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let rebaseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: regranted, passiveNotices: passiveSnapshot(fixture)))
        XCTAssertNil(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: regranted, baseline: rebaseline), "relink is not catch-up")
    }

    func testLocalInputKnownRevocationRetiresDisclosureBeforeDurableSettlementHop() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.localInputIndexes[fixture.target.domainEndpoint] = .init()
        guard case .added = await addLink(fixture) else { return XCTFail("link setup failed") }
        await publishStatus(fixture, .running, at: 1001)
        fixture.host.localInputIndexes[fixture.target.domainEndpoint]?.settle(
            .user("Already proved; now revoked.", sequenceIndex: 0, userInputOrigin: .localComposer), at: 0
        )
        await publishStatus(fixture, .idle, at: 1002)
        let snapshot = try XCTUnwrap(passiveSnapshot(fixture))
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let baseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
        let decoration = try XCTUnwrap(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline))
        let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
        XCTAssertTrue(proof)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let bytes = try agentSessionLinkEvidenceBytes((snapshot, snapshot.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: snapshot)))
        let gate = TestReleaseFence(name: "known revocation before durable settlement")
        fixture.bridge.test_beforeDurableIntentSettlement = { _ in await gate.enterAndWait() }
        let revoke = Task { @MainActor in await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation) }
        defer { gate.release()
            fixture.bridge.test_beforeDurableIntentSettlement = nil
            revoke.cancel()
        }
        let entered = await gate.waitUntilEntered()
        guard entered else { return XCTFail("revocation must reach existing durable settlement seam") }
        XCTAssertFalse(fixture.bridge.localInputContentIsCurrent(decoration, observer: fixture.observer.domainEndpoint))
        XCTAssertFalse(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        let during = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(try agentSessionLinkEvidenceBytes((during, during.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: during))), bytes)
        gate.release()
        await revoke.value
    }

    func testLocalInputWarm30PreparationDeltaWithTenSaturatedLinksAnd300Chats() async throws {
        let fixture = makeFixture()
        let targets = [fixture.target] + (1 ..< 10).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Alpha \($0)") }
        let unrelated = (0 ..< 289).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Unrelated \($0)") }
        fixture.host.candidates = [fixture.observer] + targets + unrelated
        let text = String(repeating: "<&'\"e\u{301}", count: 120)
        for target in targets {
            fixture.host.localInputIndexes[target.domainEndpoint] = .init()
            guard case .added = await fixture.bridge.addMonitorLink(observerSessionID: fixture.observer.sessionID, rawTargetSessionID: target.sessionID.uuidString) else { return XCTFail("ten-link setup") }
            let local = Fixture(
                authority: fixture.authority,
                host: fixture.host,
                bridge: fixture.bridge,
                observer: fixture.observer,
                target: target,
                advertisement: fixture.advertisement
            )
            await publishStatus(local, .running, at: 1001)
            for row in 0 ..< 16 {
                fixture.host.localInputIndexes[target.domainEndpoint]?.settle(.user(text, sequenceIndex: row, userInputOrigin: .localComposer), at: row)
            }
            await publishStatus(local, .idle, at: 1002)
        }
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let snapshot = try XCTUnwrap(passiveSnapshot(fixture))
        let epoch = AgentSessionLinkPromptEpoch(endpoint: fixture.observer.domainEndpoint, allowsSupplement: true)
        let census = fixture.host.candidateReadCount
        let materializations = fixture.host.transcriptMaterializations
        let recordVisits = fixture.host.localInputRecordVisits
        var baselineTimes: [Double] = [], decoratedTimes: [Double] = [], proofTimes: [Double] = []
        var lastClaim: AgentSessionLinkOutboundPromptClaim?
        func prepare(decorated: Bool) throws -> Double {
            let store = AgentSessionLinkOutboundPromptClaimStore()
            let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
            let start = ProcessInfo.processInfo.systemUptime
            if decorated {
                fixture.host.localInputIndexes[fixture.target.domainEndpoint]?.settle(.user(text, sequenceIndex: 100, userInputOrigin: .localComposer), at: 100)
            }
            let outcome = store.claimOutcome(
                dispatchID: dispatch,
                epoch: epoch,
                inventory: inventory,
                passiveNotices: snapshot,
                decorateLocalInputs: { baseline in
                    decorated ? fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline) : nil
                },
                render: AgentSessionLinkPrompts.rendered
            )
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            let claim = try XCTUnwrap(outcome.claim)
            if decorated {
                let decoration = try XCTUnwrap(claim.localInput)
                XCTAssertLessThanOrEqual(decoration.markupDeltaBytes, 4096)
                XCTAssertEqual(decoration.requirements.count, 10)
                lastClaim = claim
            }
            return elapsed
        }
        for _ in 0 ..< 5 {
            _ = try prepare(decorated: false)
            _ = try prepare(decorated: true)
        }
        for sample in 0 ..< 30 {
            // Alternate ordering to avoid crediting cache/thermal drift to either variant.
            if sample.isMultiple(of: 2) {
                try baselineTimes.append(prepare(decorated: false))
                try decoratedTimes.append(prepare(decorated: true))
            } else {
                let decorated = try prepare(decorated: true)
                try baselineTimes.append(prepare(decorated: false))
                decoratedTimes.append(decorated)
            }
            let decoration = try XCTUnwrap(lastClaim?.localInput)
            let start = ProcessInfo.processInfo.systemUptime
            let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
            proofTimes.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            XCTAssertTrue(proof)
        }
        func distribution(_ values: [Double]) -> String {
            let sorted = values.sorted()
            return "p50=\(sorted[14]) p95=\(sorted[28]) max=\(sorted[29])"
        }
        let deltas = zip(decoratedTimes, baselineTimes).map { $0.0 - $0.1 }
        print("LOCAL_INPUT_WARM30 mode=Debug chats=300 windows=3 links=10 records_per_target=16 candidates=40 warmups=5 samples=30 units=ms baseline[\(distribution(baselineTimes))] decorated[\(distribution(decoratedTimes))] delta[\(distribution(deltas))] authority[\(distribution(proofTimes))] budget_p95_delta=5")
        XCTAssertEqual(fixture.host.candidateReadCount, census)
        XCTAssertEqual(fixture.host.transcriptMaterializations, materializations)
        XCTAssertLessThanOrEqual(fixture.host.localInputRecordVisits - recordVisits, (35 + 30) * 10 * 16)
        print("LOCAL_INPUT_WARM30 full_hot_census=0 transcript_materializations=0 bounded_record_visits=\(fixture.host.localInputRecordVisits - recordVisits)")
    }

    func testLocalInputRealScale300ChatsThreeWindowsThreeObserversTenLinksNoHotCensus() async throws {
        let fixture = makeFixture()
        let observers = [fixture.observer, makeCandidate(windowID: 2, displayName: "Delta"), makeCandidate(windowID: 3, displayName: "Echo")]
        let targets = [fixture.target] + (1 ..< 10).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Alpha \($0)") }
        let unrelated = (0 ..< 287).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Unrelated \($0)") }
        fixture.host.candidates = observers + targets + unrelated
        for target in targets {
            fixture.host.localInputIndexes[target.domainEndpoint] = AgentSessionLinkRetainedLocalInputIndex()
        }
        for (position, target) in targets.enumerated() {
            let result = await fixture.bridge.addMonitorLink(observerSessionID: observers[position % 3].sessionID, rawTargetSessionID: target.sessionID.uuidString)
            guard case .added = result else { return XCTFail("setup link failed") }
        }
        for target in targets {
            let localFixture = Fixture(
                authority: fixture.authority,
                host: fixture.host,
                bridge: fixture.bridge,
                observer: fixture.observer,
                target: target,
                advertisement: fixture.advertisement
            )
            await publishStatus(localFixture, .running, at: 1001)
            await publishStatus(localFixture, .idle, at: 1002)
        }
        let baselines = try observers.map { observer -> (AgentSessionLinkEndpointCandidate, AgentSessionLinkPromptInventory, AgentSessionLinkPromptRenderResult) in
            let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[observer.sessionID])
            let snapshot = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint])
            return (observer, inventory, AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot)))
        }
        let censusBefore = fixture.host.candidateReadCount
        let readsBefore = fixture.host.localInputSnapshotReads
        let visitsBefore = fixture.host.localInputRecordVisits
        let started = ProcessInfo.processInfo.systemUptime
        for turn in 0 ..< 100 {
            for target in targets {
                fixture.host.localInputIndexes[target.domainEndpoint]?.settle(
                    AgentChatItem.user("Correction \(turn): research only", sequenceIndex: turn, userInputOrigin: .localComposer), at: turn
                )
            }
            for (observer, inventory, baseline) in baselines {
                let decoration = try XCTUnwrap(fixture.bridge.localInputDecoration(observer: observer.domainEndpoint, inventory: inventory, baseline: baseline))
                let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: observer.domainEndpoint)
                XCTAssertTrue(proof)
                XCTAssertTrue(fixture.bridge.consumeLocalInputHandoff(decoration, observer: observer.domainEndpoint))
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let reads = fixture.host.localInputSnapshotReads - readsBefore
        let visits = fixture.host.localInputRecordVisits - visitsBefore
        print("LOCAL_INPUT_SCALE chats=300 windows=3 observers=3 links=10 turns=100 seconds=\(elapsed) target_reads=\(reads) bounded_record_visits=\(visits) full_hot_census=\(fixture.host.candidateReadCount - censusBefore)")
        XCTAssertEqual(fixture.host.candidateReadCount, censusBefore)
        XCTAssertEqual(reads, 3000, "ten target-local reads per harvest/preproof/handoff, independent of 300 chats")
        XCTAssertLessThanOrEqual(visits, reads * 16)
    }

    // MARK: - Two-window add/revoke/status integration

    /// Publishes one target status and settles the projection pass it triggers.
    private func publishStatus(
        _ fixture: Fixture,
        _ status: DomainAgentSessionLinkStatus,
        pendingInteraction: DomainAgentSessionLinkPendingInteractionKind? = nil,
        pendingApprovalID: UUID? = nil,
        preview: String? = nil,
        at seconds: TimeInterval
    ) async {
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: status,
            board: .empty,
            idleForSend: status == .idle && pendingInteraction == nil,
            pendingInteractionKind: pendingInteraction,
            pendingApprovalID: pendingApprovalID,
            latestVisibleAssistantPreview: preview,
            visibleRowCount: Int(seconds),
            lastActivityAt: Date(timeIntervalSince1970: seconds)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()
    }

    /// The whole point of the feature: one add in window 1 must leave window 2's Oversee rows, the
    /// observer's agent-facing inventory, and the authority's grant describing the same membership.
    ///
    /// `testAddPublishesProjectionsAtBothEndpoints` already covers the UI rows. This adds the
    /// agent-facing half: nothing else proves the bridge publishes the prompt inventory the
    /// supplement renders from, so a regression there would silently stop teaching the observer
    /// about a monitor the UI still shows.
    func testTwoWindowAddPublishesUIRowsAndPromptInventoryFromOneMembershipRevision() async throws {
        let fixture = makeFixture()
        guard case let .added(linkID, _) = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertEqual(observerProps.outbound.map(\.linkID), [linkID])
        XCTAssertEqual(targetProps.inbound.map(\.linkID), [linkID])

        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertEqual(inventory.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(inventory.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertGreaterThan(inventory.linkSetRevision, 0)
        XCTAssertFalse(inventory.isEmpty)

        // Being observed grants the target nothing, so its own outbound inventory stays empty at the
        // never-acknowledged revision and can never owe it a supplement.
        let targetInventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.target.sessionID])
        XCTAssertTrue(targetInventory.isEmpty)
        XCTAssertEqual(targetInventory.linkSetRevision, 0)
    }

    /// Either endpoint may stop the link. The target's Stop button revokes with the `linkID` and
    /// `generation` carried on its **inbound** row, so this drives revocation from exactly that data
    /// rather than from the observer's outbound row.
    func testTargetInitiatedStopFromItsInboundRowClearsBothEndpoints() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        let inboundRow = try XCTUnwrap(targetProps.inbound.first)
        await fixture.bridge.revokeLink(linkID: inboundRow.linkID, generation: inboundRow.generation)
        await fixture.bridge.test_settleProjections()

        let clearedObserver = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        let clearedTarget = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertTrue(clearedObserver.outbound.isEmpty)
        XCTAssertTrue(clearedTarget.inbound.isEmpty)
        XCTAssertEqual(
            clearedObserver.recentNotices.first?.message,
            "Oversight of Build API ended: the relationship was unlinked."
        )
        XCTAssertEqual(
            clearedTarget.recentNotices.first?.message,
            "Planning no longer oversees this session: the relationship was unlinked."
        )
        let stateAfterRevoke = await pollState(fixture)
        XCTAssertNil(stateAfterRevoke)
    }

    /// A revoked last link must publish an empty inventory at a *new* revision: that revision change
    /// is the only signal that owes the observer its single closing supplement.
    func testRevokingTheLastLinkPublishesAnEmptyInventoryAtANewRevision() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let active = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleProjections()

        let ended = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertTrue(ended.isEmpty)
        XCTAssertGreaterThan(ended.linkSetRevision, active.linkSetRevision)
    }

    /// Re-adding oversight after the last link was revoked must never leave a published inventory
    /// that says "empty" while the replacement grant is already live and callable.
    ///
    /// Pins the R7-A sequence: an inventory the observer already accepted, a final revocation that
    /// publishes empty, then a replacement activation. `activateLink` commits the grant inside the
    /// authority actor while `addMonitorLink` is suspended on the hop, so between that instant and
    /// the projection refresh the observer is genuinely linked. A dispatch composing its supplement
    /// there against the still-empty published inventory renders the *terminal* revocation notice —
    /// "you are no longer overseeing any session", "the tool is no longer available to you" — both
    /// already false, since `hasActiveOutboundLink` answers `true` and the tool is advertised again.
    ///
    /// The observation install is the assertion point because the bridge performs it after
    /// activation and before the refresh, i.e. strictly inside that window. What must hold there is
    /// that the published inventory is never a claimable *lie*: it is either withheld outright, or it
    /// already names the new target. Never empty-while-linked.
    func testReAddingAfterTheLastRevocationNeverPublishesAnEmptyInventoryWhileLinked() async throws {
        let fixture = makeFixture()
        let observerEndpoint = fixture.observer.domainEndpoint
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleProjections()
        let revoked = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observerEndpoint])
        XCTAssertTrue(revoked.isEmpty, "precondition: the closing inventory is published empty")

        var enteredWindow = false
        var publishedInWindow: AgentSessionLinkPromptInventory?
        fixture.host.duringObservationInstall = { host in
            enteredWindow = true
            publishedInWindow = host.publishedInventoriesByEndpoint[observerEndpoint]
        }
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }

        // Guards the assertion below against passing because the window was never reached.
        XCTAssertTrue(enteredWindow, "the post-activation window was never entered")
        if let publishedInWindow {
            XCTAssertEqual(
                publishedInWindow.items.map(\.targetSessionID),
                [fixture.target.sessionID],
                "an inventory published while the grant is live must name it"
            )
        }
        let settled = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observerEndpoint])
        XCTAssertEqual(settled.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertGreaterThan(settled.linkSetRevision, revoked.linkSetRevision)
    }

    /// Status churn on the target must never advance the observer's link-set revision: if it did,
    /// every streamed chunk on a busy target would re-inject an oversight supplement.
    func testTargetStatusTransitionsNeverAdvanceTheObserverLinkSetRevision() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let seeded = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])

        await publishStatus(fixture, .running, preview: "working", at: 200)
        await publishStatus(fixture, .awaitingUser, pendingInteraction: .approval, at: 300)
        await publishStatus(fixture, .idle, preview: "done", at: 400)

        let after = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertEqual(after.linkSetRevision, seeded.linkSetRevision)
        XCTAssertEqual(after.items.map(\.targetSessionID), [fixture.target.sessionID])
    }

    /// The observer's poll snapshot and Oversee row must follow the full user-visible arc, and each
    /// distinct state must advance `change_sequence` so a parked `wait` wakes on every one of them.
    func testObserverFollowsRunningThenAwaitingUserThenIdleAndWakesOnEachTransition() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let rawSeeded = await pollState(fixture)
        let seededState = try XCTUnwrap(rawSeeded)
        XCTAssertEqual(seededState.snapshot.status, .idle)

        await publishStatus(fixture, .running, preview: "working", at: 200)
        let rawRunning = await pollState(fixture)
        let running = try XCTUnwrap(rawRunning)
        XCTAssertEqual(running.snapshot.status, .running)
        XCTAssertFalse(running.snapshot.idleForSend)
        XCTAssertGreaterThan(running.changeSequence, seededState.changeSequence)
        let runningRow = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first)
        XCTAssertEqual(runningRow.status, .running)

        await publishStatus(fixture, .awaitingUser, pendingInteraction: .approval, at: 300)
        let rawAwaiting = await pollState(fixture)
        let awaiting = try XCTUnwrap(rawAwaiting)
        XCTAssertEqual(awaiting.snapshot.status, .awaitingUser)
        XCTAssertEqual(awaiting.snapshot.pendingInteractionKind, .approval)
        XCTAssertFalse(awaiting.snapshot.idleForSend)
        XCTAssertGreaterThan(awaiting.changeSequence, running.changeSequence)
        let awaitingRow = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first)
        XCTAssertEqual(awaitingRow.status, .awaitingUser)

        await publishStatus(fixture, .idle, preview: "done", at: 400)
        let rawIdle = await pollState(fixture)
        let idle = try XCTUnwrap(rawIdle)
        XCTAssertEqual(idle.snapshot.status, .idle)
        XCTAssertNil(idle.snapshot.pendingInteractionKind)
        XCTAssertTrue(idle.snapshot.idleForSend)
        XCTAssertGreaterThan(idle.changeSequence, awaiting.changeSequence)
        let idleRow = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first)
        XCTAssertEqual(idleRow.status, .idle)
    }

    func testApprovalPromotionWithSameCoarseStateAdvancesObservation() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let firstApprovalID = UUID()
        let secondApprovalID = UUID()

        await publishStatus(
            fixture,
            .awaitingUser,
            pendingInteraction: .approval,
            pendingApprovalID: firstApprovalID,
            at: 300
        )
        let firstState = await pollState(fixture)
        let first = try XCTUnwrap(firstState)
        XCTAssertEqual(first.snapshot.pendingApprovalID, firstApprovalID)

        await publishStatus(
            fixture,
            .awaitingUser,
            pendingInteraction: .approval,
            pendingApprovalID: secondApprovalID,
            at: 300
        )
        let secondState = await pollState(fixture)
        let second = try XCTUnwrap(secondState)
        XCTAssertEqual(second.snapshot.pendingInteractionKind, .approval)
        XCTAssertEqual(second.snapshot.pendingApprovalID, secondApprovalID)
        XCTAssertGreaterThan(
            second.changeSequence,
            first.changeSequence,
            "same-kind approval promotion is a real observation change, not a no-op refresh"
        )
    }

    // MARK: - Cross-window tool advertisement isolation

    /// Advertisement notifications one membership change produces.
    ///
    /// Two, on purpose: the add/revoke path notifies inline, and the change feed notifies again when
    /// it delivers the matching authority event. The inline call is what keeps the notification alive
    /// when the feed's bounded buffer drops an event; the feed call is what still covers transitions
    /// the bridge did not initiate itself, such as the stale-endpoint sweep. Both are idempotent
    /// `tools/list` notifications, so the cost of the overlap is one redundant refresh and the cost of
    /// dropping either is an observer stuck advertising the wrong catalog.
    private static let invalidationsPerMembershipChange = 2

    /// Waits for at least `count` advertisement invalidations, then returns everything recorded.
    private func awaitInvalidations(
        _ fixture: Fixture,
        count: Int,
        _ description: String
    ) async throws -> [UUID] {
        try await AsyncTestWait.waitUntil(description) {
            await fixture.advertisement.count() >= count
        }
        return await fixture.advertisement.drain()
    }

    /// Drains every invalidation recorded so far, fencing against **both** notification sources.
    ///
    /// The inline and feed notifications are not ordered against each other, so counting alone cannot
    /// prove nothing earlier is still in flight — the count can be reached by two notifications for a
    /// late change while an earlier feed event is still queued. Adding a link for an unrelated
    /// observer and waiting for *its* feed notification restores the proof: the feed is a serial
    /// `for await` loop, so its notification for the fence event cannot arrive before its notification
    /// for anything enqueued ahead of it.
    ///
    /// Returns everything recorded up to the fence, with the fence's own notifications removed.
    private func drainInvalidationsBehindFence(_ fixture: Fixture) async throws -> [UUID] {
        let fence = makeCandidate(windowID: 97, displayName: "Fence")
        fixture.host.candidates.append(fence)
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fence.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ) else {
            XCTFail("fence link add failed")
            return []
        }
        try await AsyncTestWait.waitUntil("both fence invalidations") {
            await fixture.advertisement.count(of: fence.sessionID)
                >= Self.invalidationsPerMembershipChange
        }
        return await fixture.advertisement.drain().filter { $0 != fence.sessionID }
    }

    /// The first inbound link advertises the self-scoped waiting declaration to the target; the last
    /// revocation removes it. Both endpoints therefore refresh exactly at those membership edges.
    func testAddAndRevokeInvalidateObserverAndTargetsToolAdvertisement() async throws {
        let fixture = makeFixture()
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        let afterAdd = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange * 2,
            "both add invalidations"
        )
        XCTAssertEqual(Set(afterAdd), [fixture.observer.sessionID, fixture.target.sessionID])

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)

        let afterRevoke = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange * 2,
            "both revoke invalidations"
        )
        XCTAssertEqual(Set(afterRevoke), [fixture.observer.sessionID, fixture.target.sessionID])
    }

    /// The inline notification is the half that survives a dropped change-feed event, so it has to
    /// land without the feed running at all.
    func testMembershipChangesInvalidateAdvertisementWithoutTheChangeFeed() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let afterAdd = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(afterAdd),
            [fixture.observer.sessionID, fixture.target.sessionID],
            "an add with no feed running must re-advertise both endpoints"
        )

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let afterRevoke = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(afterRevoke),
            [fixture.observer.sessionID, fixture.target.sessionID],
            "a last revoke with no feed running must re-advertise both endpoints"
        )
    }

    /// The stale-endpoint sweep is a self-repair path, so it must not be the one membership mutation
    /// that still depends on the lossy feed to re-advertise. Runs with the feed stopped, so the
    /// inline notification is the whole assertion.
    func testStaleEndpointSweepReAdvertisesWithoutTheChangeFeed() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = await fixture.advertisement.drain()

        // No lifecycle hook fires: the observer's window simply stops reporting the endpoint.
        fixture.host.candidates = [fixture.target]
        await fixture.bridge.revalidateLiveEndpoints()

        let recorded = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(recorded),
            [fixture.observer.sessionID, fixture.target.sessionID],
            "the sweep revoked the grant without telling both affected endpoints to re-advertise"
        )
    }

    /// Adding a link to a target that rebound in place makes the authority revoke the previous
    /// incarnation's inbound links from inside `reserveLink`. Those belong to a *different* observer,
    /// which loses its grant and must be re-advertised on the same call rather than through the feed.
    func testReAddingAReboundTargetReAdvertisesTheDispossessedObserver() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = await fixture.advertisement.drain()

        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration &+ 1,
            displayName: "Build API"
        )
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, secondObserver, rebound]

        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("expected added, got \(second)") }

        let recorded = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(recorded),
            [fixture.observer.sessionID, secondObserver.sessionID, fixture.target.sessionID],
            "the rebound did not re-advertise every endpoint whose tool availability changed"
        )
        let activeLinks = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeLinks, 1, "only the new observer's link survives the drift")
        let survivor = await linkReference(fixture, observer: secondObserver.sessionID)
        XCTAssertNotNil(survivor)
    }

    /// A target running, asking for approval, and going idle changes nobody's grant, so it must
    /// produce no `list_changed` traffic at all.
    ///
    /// Proven by ordering: the three status events are enqueued ahead of the fence, so draining behind
    /// the fence would surface anything they emitted.
    func testTargetStatusChangeNeverInvalidatesAnyToolAdvertisement() async throws {
        let fixture = makeFixture()
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange,
            "both add invalidations"
        )

        await publishStatus(fixture, .running, preview: "working", at: 200)
        await publishStatus(fixture, .awaitingUser, pendingInteraction: .approval, at: 300)
        await publishStatus(fixture, .idle, preview: "done", at: 400)

        let recorded = try await drainInvalidationsBehindFence(fixture)
        XCTAssertEqual(
            recorded,
            [],
            "status churn re-advertised a catalog; a status change grants nothing"
        )
    }

    /// Two observers of one target are independent grants. Adding the second must re-advertise only
    /// the second observer, leaving the first observer's connection untouched.
    func testASecondObserverInvalidatesOnlyItsOwnAdvertisement() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        _ = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange,
            "both first-add invalidations"
        )

        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        let recorded = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange,
            "both second-add invalidations"
        )
        XCTAssertEqual(Set(recorded), [secondObserver.sessionID])

        // Each observer's inventory names the shared target without referencing the other observer.
        await fixture.bridge.test_settleProjections()
        let firstInventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let secondInventory = try XCTUnwrap(fixture.host.publishedPromptInventories[secondObserver.sessionID])
        XCTAssertEqual(firstInventory.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertEqual(secondInventory.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertEqual(secondInventory.observerSessionID, secondObserver.sessionID)
    }

    /// A duplicate add creates no second generation, so it changes no grant set and must not emit a
    /// redundant `list_changed` to the observer that already holds the link.
    func testDuplicateAddDoesNotReAdvertise() async throws {
        let fixture = makeFixture()
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange,
            "both add invalidations"
        )

        guard case .alreadyLinked = await addLink(fixture) else { return XCTFail("expected alreadyLinked") }

        let recorded = try await drainInvalidationsBehindFence(fixture)
        XCTAssertEqual(
            recorded,
            [],
            "the duplicate add re-advertised despite creating no new grant"
        )
    }

    // MARK: - Overseer-created lanes

    func testRoleLaneCreationUsesDestinationAvailabilityWithoutSubstitution() async throws {
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        registry.test_reset(providerID: .cursor)
        defer { registry.test_reset(providerID: .cursor) }
        let cursorModel = AgentModelOption(
            rawValue: AgentModel.cursorAuto.rawValue, displayName: "Auto", description: nil, isDefault: true
        )
        XCTAssertTrue(registry.updateDiscoveredModels(
            .init(options: [cursorModel], currentModelRaw: cursorModel.rawValue), for: .cursor
        ))

        let store = GlobalSettingsStore.shared
        let originalProfile = store.globalAgentModelsProfile()
        defer { store.setGlobalAgentModelsProfile(originalProfile, contextBuilderWriteIntent: .preserveExistingOwnership) }
        let scenarios: [(name: String, agent: AgentProviderKind, model: String, connected: Bool)] = [
            ("connected Grok", .grokBuild, AgentModel.defaultModel.rawValue, true),
            ("connected Cursor", .cursor, cursorModel.rawValue, true),
            ("disconnected Grok", .grokBuild, AgentModel.defaultModel.rawValue, false),
            ("disconnected Codex", .codexExec, AgentModel.gpt61SolHigh.rawValue, false)
        ]
        for scenario in scenarios {
            let fixture = makeFixture()
            try installLaneIntentStore(fixture)
            guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
            let lane = prepareCreatedLane(fixture)
            let available = AgentModelCatalog.AvailabilityContext(
                claudeCodeAvailable: false,
                codexAvailable: scenario.agent == .codexExec,
                openCodeAvailable: false,
                cursorAvailable: scenario.agent == .cursor,
                grokBuildAvailable: scenario.agent == .grokBuild
            )
            // Opposite states distinguish the destination window from the observer window.
            fixture.host.modelAvailabilityByWindow[fixture.observer.windowID] = scenario.connected ? .none : available
            fixture.host.modelAvailabilityByWindow[fixture.target.windowID] = scenario.connected ? available : .none
            var profile = originalProfile
            profile.mcpAgentRoleOverrides = ["pair": AgentModelSelectionID(
                agentRaw: scenario.agent.rawValue, modelRaw: scenario.model
            ).rawValue]
            store.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)

            let receipt = await fixture.bridge.createLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: scenario.name)
            ) {
                .available(AgentSessionLaneDestination(windowID: fixture.target.windowID, workspaceID: fixture.target.workspaceID, workspaceName: "Destination"))
            }
            if scenario.connected {
                XCTAssertEqual(receipt.result, .created, "\(scenario.name): a valid destination pin must create the lane")
                XCTAssertEqual(receipt.sessionID, lane.sessionID, scenario.name)
                XCTAssertEqual(fixture.host.laneCreationCount, 1, scenario.name)
                XCTAssertEqual(fixture.host.lastLaneSelection?.agentRaw, scenario.agent.rawValue, "\(scenario.name): no provider substitution")
                XCTAssertEqual(fixture.host.lastLaneSelection?.modelRaw, scenario.model, "\(scenario.name): no model substitution")
            } else {
                XCTAssertEqual(receipt.reason, .roleUnavailable, "\(scenario.name): unavailable destination pins must fail closed")
                XCTAssertNil(receipt.sessionID, scenario.name)
                XCTAssertEqual(fixture.host.laneCreationCount, 0, "\(scenario.name): refuse before allocation")
                XCTAssertNil(fixture.host.lastLaneSelection, scenario.name)
            }
        }
    }

    @discardableResult
    private func installLaneIntentStore(
        _ fixture: Fixture,
        mode: AgentSessionOversightPersistenceMode = .enabled,
        beforeCommit: @escaping @Sendable () throws -> Void = {}
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = AgentSessionOversightIntentStore(
            fileURL: directory.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: directory.appendingPathComponent(
                AgentSessionOversightIntentStore.backupsDirectoryName, isDirectory: true
            ),
            mode: mode,
            beforeCommit: beforeCommit
        )
        laneIntentStores[directory] = store
        fixture.bridge.installIntentStore(store)
        return directory
    }

    /// Durable read-back must follow a retryable save failure (for example bounded-admission
    /// `writerBusy` under CI load) into the store's own scheduled retry. The production
    /// `serializationBarrier` deliberately awaits only the current attempt so termination never
    /// waits on a retry loop. This adds no attempt: it awaits the store's own tasks until nothing
    /// queued remains scheduled, and a store whose failures persist keeps it waiting.
    private func awaitOutboxSettled(_ store: AgentSessionOversightIntentStore) async {
        while let task = await store.test_outboxProgressTask {
            await task.value
        }
    }

    private func savedLaneIntents(
        in directory: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> [AgentSessionOversightIntent] {
        guard let original = laneIntentStores[directory] else {
            XCTFail("No installed lane continuity store", file: file, line: line)
            return []
        }
        await awaitOutboxSettled(original)
        let saveState = await original.saveState
        let saveDiagnostic = await original.diagnostic
        XCTAssertEqual(saveState, "saved", "Lane continuity was not saved: \(saveDiagnostic ?? "no diagnostic")", file: file, line: line)
        let liveIntents = await original.allIntents()
        let restored = AgentSessionOversightIntentStore(
            fileURL: directory.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: directory.appendingPathComponent(AgentSessionOversightIntentStore.backupsDirectoryName),
            mode: .enabled
        )
        let load = await restored.loadForLaunch()
        guard case .ready = load else {
            let loadDiagnostic = await restored.diagnostic
            XCTFail("Saved lane continuity did not load (\(load)): \(loadDiagnostic ?? "no diagnostic")", file: file, line: line)
            return []
        }
        let restoredIntents = await restored.allIntents()
        XCTAssertEqual(restoredIntents, liveIntents, "Saved lane continuity differs from the original store's live intents", file: file, line: line)
        return restoredIntents
    }

    private func laneRequest(_ fixture: Fixture, key: String = "create-1", message: String? = nil)
        -> AgentSessionLaneCreateRequest
    {
        AgentSessionLaneCreateRequest(
            idempotencyKey: key, role: "pair", sessionName: "New lane",
            message: message, workflowReference: nil
        )
    }

    private func createLane(
        _ fixture: Fixture,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        request: AgentSessionLaneCreateRequest,
        workspaceName: String = "Original destination"
    ) async -> AgentSessionLaneCreateReceipt {
        await fixture.bridge.createLane(observerEndpoint: observerEndpoint, request: request) {
            .available(AgentSessionLaneDestination(windowID: fixture.observer.windowID, workspaceID: fixture.observer.workspaceID, workspaceName: workspaceName))
        }
    }

    private func prepareCreatedLane(_ fixture: Fixture, saved: Bool = true) -> AgentSessionLinkEndpointCandidate {
        var lane = makeCandidate(windowID: 3, displayName: "New lane")
        let token = AgentSessionRestorationBindingToken(
            bindingIdentity: AgentPersistentSessionBindingIdentity(
                tabID: lane.tabID, sessionID: lane.sessionID,
                generation: lane.persistentBindingGeneration!
            ),
            bindingTransitionGeneration: lane.bindingTransitionGeneration
        )
        lane.restorationReadiness = .authoritative(token, .freshBindingDurablyCreated)
        fixture.host.laneCandidate = lane
        fixture.host.laneCreationOutcome = saved
            ? .created(sessionID: lane.sessionID, tabID: lane.tabID, bindingToken: token)
            : .creationIncomplete(sessionID: lane.sessionID, tabID: lane.tabID)
        return lane
    }

    func testUnknownLaneWorkflowRefusesBeforeHostAllocation() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let request = AgentSessionLaneCreateRequest(
            idempotencyKey: "unknown-workflow",
            role: "pair",
            sessionName: "Lane",
            message: "Investigate",
            workflowReference: .name("Invesitgate")
        )
        let receipt = await createLane(fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request)
        XCTAssertEqual(receipt.reason, .workflowUnavailable)
        XCTAssertNil(receipt.sessionID)
        XCTAssertFalse(receipt.linked)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLaneWithoutContinuityStoreStillReachesHostAdmission() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.reason, .hostUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 1, "Missing continuity is not a live admission veto")
    }

    func testMissingLaneCreationHostHasDistinctRefusalFromDestinationUnavailable() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let receipt = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "missing-host")
        )
        XCTAssertEqual(receipt.result, .refused)
        XCTAssertEqual(receipt.reason, .hostUnavailable)
        XCTAssertNil(receipt.sessionID)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneCreationJoinsInFlightAndReplaysBoundedReceiptWithoutSecondAllocation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let entered = expectation(description: "host creation entered")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let request = laneRequest(fixture)
        var first: AgentSessionLaneCreateReceipt?
        var second: AgentSessionLaneCreateReceipt?
        let completed = expectation(description: "joined creation completed")
        completed.expectedFulfillmentCount = 2
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: request
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        let beforeDurableProof = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(beforeDurableProof.items.isEmpty, "Add must wait for the host's first-save proof")
        Task { @MainActor in
            second = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: request,
                workspaceName: "Changed while creating"
            )
            completed.fulfill()
        }
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.result, .created)
        XCTAssertEqual(first?.sessionID, lane.sessionID)
        XCTAssertEqual(second?.sessionID, lane.sessionID)
        XCTAssertEqual(first?.workspaceName, "Original destination")
        XCTAssertEqual(second?.workspaceName, first?.workspaceName)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        let replay = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: request,
            workspaceName: "Changed before replay"
        )
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.sessionID, lane.sessionID)
        XCTAssertEqual(replay.workspaceName, first?.workspaceName)
        let conflict = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, message: "different")
        )
        XCTAssertEqual(conflict.reason, .idempotencyConflict)
    }

    func testLaneKeyIsClaimedBeforeAuthorizationCanSuspend() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let entered = expectation(description: "claim is installed")
        var release: CheckedContinuation<Void, Never>?
        fixture.bridge.test_afterLaneCreationClaim = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "both same-key callers settle")
        completed.expectedFulfillmentCount = 2
        var first: AgentSessionLaneCreateReceipt?
        var joined: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        Task { @MainActor in
            joined = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        let conflict = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, message: "different payload")
        )
        XCTAssertEqual(conflict.reason, .idempotencyConflict)
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.sessionID, lane.sessionID)
        XCTAssertEqual(joined?.sessionID, lane.sessionID)
        XCTAssertEqual(joined?.duplicate, true)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneFreezeCancelsClaimBeforeTransactionRegistration() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let entered = expectation(description: "claimed before registration")
        var release: CheckedContinuation<Void, Never>?
        fixture.bridge.test_afterLaneCreationClaim = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "frozen claim settled")
        var receipt: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            receipt = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        fixture.bridge.freezeForTermination()
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(receipt?.reason, .shuttingDown)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLanePreallocationRefusalCanRetrySameKey() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let refused = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "retry"),
            resolveDestination: { .unavailable(.callerWindowHasNoWorkspace) }
        )
        XCTAssertEqual(refused.reason, .destinationUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        try installLaneIntentStore(fixture)
        _ = prepareCreatedLane(fixture)
        let retried = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "retry")
        )
        XCTAssertEqual(retried.result, .created)
        XCTAssertFalse(retried.duplicate)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneDestinationRefusalCanRetrySameKeyAfterWorkspaceReturns() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let request = laneRequest(fixture, key: "workspace-retry")
        let unavailable = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint, request: request,
            resolveDestination: { .unavailable(.callerWindowHasNoWorkspace) }
        )
        XCTAssertEqual(unavailable.reason, .destinationUnavailable)
        let resumed = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: request
        )
        XCTAssertEqual(resumed.result, .created)
        XCTAssertFalse(resumed.duplicate)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneSaveFailureNeverCallsAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture, saved: false)
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.reason, .saveFailed)
        XCTAssertEqual(receipt.sessionID, lane.sessionID)
        XCTAssertEqual(receipt.workspaceName, "Original destination")
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertEqual(inbound.items.count, 0)
        let replay = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture),
            workspaceName: "Changed before tombstone replay"
        )
        XCTAssertEqual(replay.result, .creationIncomplete)
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.sessionID, lane.sessionID)
        XCTAssertEqual(replay.workspaceName, receipt.workspaceName)
        XCTAssertEqual(fixture.host.laneCreationCount, 1, "an incomplete key cannot allocate again")
    }

    func testAllocatedKeyTombstoneLimitIsPerEndpoint() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture, saved: false)
        for index in 0 ..< 256 {
            let receipt = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "incomplete-\(index)")
            )
            XCTAssertEqual(receipt.result, .creationIncomplete)
        }
        let full = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "incomplete-257")
        )
        XCTAssertEqual(full.reason, .ledgerFull)
        let other = await createLane(
            fixture,
            observerEndpoint: fixture.target.domainEndpoint,
            request: laneRequest(fixture, key: "other-endpoint")
        )
        XCTAssertEqual(other.result, .creationIncomplete)
        XCTAssertEqual(fixture.host.laneCreationCount, 257)
    }

    func testLaneBindingWithoutAuthoritativeFirstSaveCannotBeLinked() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        var lane = prepareCreatedLane(fixture)
        lane.restorationReadiness = .unbound
        fixture.host.laneCandidate = lane
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.reason, .addFailed)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneReadinessRegressionAfterReservationRollsBackAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        fixture.bridge.test_afterReservationBeforeActivation = { pair in
            guard pair.targetSessionID == lane.sessionID,
                  let index = fixture.host.candidates.firstIndex(where: { $0.sessionID == lane.sessionID })
            else { return }
            var regressed = fixture.host.candidates[index]
            regressed.restorationReadiness = .pending(
                regressed.restorationReadiness.bindingToken!
            )
            fixture.host.candidates[index] = regressed
        }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.reason, .addFailed)
        XCTAssertFalse(receipt.linked)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneObserverPendingAtEntryRefusesBeforeAllocationAndCanRetryAfterRestoration() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let token = try XCTUnwrap(fixture.observer.restorationReadiness.bindingToken)
        fixture.host.candidates[0].restorationReadiness = .pending(token)
        let request = laneRequest(fixture, key: "observer-hydration")

        // Existing link authority cannot substitute for the caller's missing payload proof.
        let refused = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertEqual(refused.result, .refused)
        XCTAssertEqual(refused.reason, .denied)
        XCTAssertNil(refused.sessionID)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        XCTAssertFalse(fixture.host.candidates.contains { $0.sessionID == lane.sessionID })
        let beforeRestoration = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(beforeRestoration.items.isEmpty)

        fixture.host.candidates[0].restorationReadiness = .authoritative(token, .persistedPayloadApplied)
        let created = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertEqual(created.result, .created)
        XCTAssertTrue(created.linked)
        XCTAssertEqual(created.sessionID, lane.sessionID)
        XCTAssertFalse(created.duplicate, "Pre-allocation refusal must not spend the request key")
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneReadyObserverBecomingTerminalAfterReservationTombstonesAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let token = try XCTUnwrap(fixture.observer.restorationReadiness.bindingToken)
        var reservationReached = false
        fixture.bridge.test_afterReservationBeforeActivation = { pair in
            guard pair.targetSessionID == lane.sessionID else { return }
            reservationReached = true
            fixture.host.candidates[0].restorationReadiness = .terminal(token, .loadFailed)
        }
        let request = laneRequest(fixture, key: "observer-terminal")
        let receipt = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertTrue(reservationReached, "The observer must become unavailable after allocation and reservation")
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.reason, .addFailed)
        XCTAssertFalse(receipt.linked)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)

        let replay = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertEqual(replay.result, .creationIncomplete)
        XCTAssertEqual(replay.reason, .addFailed)
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.sessionID, lane.sessionID)
        XCTAssertEqual(fixture.host.laneCreationCount, 1, "An allocated request stays tombstoned after readiness loss")
    }

    func testPublishedHydrationFailureSpendsKeyAndReplayCannotAllocateAgain() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-published-replay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        let cleanup: @MainActor () async -> Void = {
            window.agentModeViewModel.test_setAfterDurableChildTabCreation(nil)
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            try? FileManager.default.removeItem(at: root)
        }
        await window.workspaceManager.awaitInitialized()
        let destination = window.workspaceManager.createWorkspace(
            name: "Lane replay destination", repoPaths: [root.path], ephemeral: true
        )
        let elsewhere = window.workspaceManager.createWorkspace(
            name: "Lane replay elsewhere", repoPaths: [root.path], ephemeral: true
        )
        await window.workspaceManager.switchWorkspace(
            to: destination, saveState: false, reason: "laneReplayTest"
        )
        let originalTabs = Set(destination.composeTabs.map(\.id))
        var publishedTabID: UUID?
        window.agentModeViewModel.test_setAfterDurableChildTabCreation {
            publishedTabID = window.workspaceManager.activeWorkspace?.composeTabs.first(where: {
                !originalTabs.contains($0.id)
            })?.id
            await window.workspaceManager.switchWorkspace(
                to: elsewhere, saveState: false, reason: "interruptLaneHydration"
            )
        }
        fixture.host.laneCreationHandler = { windowID, workspaceID, creatorID, name, selection in
            try await WindowStatesManager.shared.sessionLinkHost.agentSessionLinkCreateLane(
                destinationWindowID: windowID, workspaceID: workspaceID,
                creatorSessionID: creatorID, sessionName: name, selection: selection
            )
        }
        let request = laneRequest(fixture, key: "published-hydration-failure")
        let first = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint, request: request,
            resolveDestination: { .available(.init(windowID: window.windowID, workspaceID: destination.id, workspaceName: destination.name)) }
        )
        XCTAssertEqual(first.result, .creationIncomplete)
        XCTAssertNotNil(first.sessionID)
        XCTAssertEqual(first.reason, .saveFailed)
        XCTAssertNotNil(publishedTabID)
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, elsewhere.id)
        let retainedDestination = window.workspaceManager.workspaces.first { $0.id == destination.id }
        XCTAssertEqual(retainedDestination?.composeTabs.count(where: {
            $0.activeAgentSessionID == first.sessionID
        }), 1)
        XCTAssertEqual(publishedTabID, retainedDestination?.composeTabs.first(where: {
            $0.activeAgentSessionID == first.sessionID
        })?.id)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        await window.workspaceManager.switchWorkspace(
            to: destination, saveState: false, reason: "restoreLaneDestination"
        )
        window.agentModeViewModel.test_setAfterDurableChildTabCreation(nil)
        let replay = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint, request: request,
            resolveDestination: { .available(.init(windowID: window.windowID, workspaceID: destination.id, workspaceName: destination.name)) }
        )
        XCTAssertEqual(replay.result, .creationIncomplete)
        XCTAssertEqual(replay.sessionID, first.sessionID)
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        let restoredDestination = window.workspaceManager.workspaces.first { $0.id == destination.id }
        XCTAssertEqual(restoredDestination?.composeTabs.count(where: {
            $0.activeAgentSessionID == first.sessionID
        }), 1)
        await cleanup()
    }

    func testLaneSameSessionRebindAfterHostSaveCannotAdoptReplacementProof() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        fixture.host.beforeLaneCreationReturn = {
            var replacement = self.makeCandidate(
                windowID: lane.windowID, sessionID: lane.sessionID,
                workspaceID: lane.workspaceID, tabID: lane.tabID,
                persistentBindingGeneration: UUID(),
                bindingTransitionGeneration: lane.bindingTransitionGeneration + 1,
                displayName: lane.displayName ?? "New lane"
            )
            let token = AgentSessionRestorationBindingToken(
                bindingIdentity: AgentPersistentSessionBindingIdentity(
                    tabID: replacement.tabID, sessionID: replacement.sessionID,
                    generation: replacement.persistentBindingGeneration!
                ),
                bindingTransitionGeneration: replacement.bindingTransitionGeneration
            )
            replacement.restorationReadiness = .authoritative(token, .freshBindingDurablyCreated)
            fixture.host.laneCandidate = replacement
        }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.reason, .addFailed)
        XCTAssertFalse(receipt.linked)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneAdmitsExactAdvertisedAntigravityModelOnlyWhenDestinationIsAvailable() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let windowID = fixture.observer.windowID
        let availability = AgentModelCatalog.AvailabilityContext.none.assumingAvailable(.antigravity)
        let catalog = AgentModelCatalogRuntime.shared
        let model = "fixture-gemini-low"
        XCTAssertTrue(catalog.record([
            AgentModelOption(rawValue: model, displayName: "Fixture Gemini", description: nil, isDefault: true)
        ], for: .antigravity, generation: catalog.productionGeneration(for: .antigravity)))
        defer { catalog.invalidate(.antigravity) }
        XCTAssertEqual(try catalog.selection("antigravity:\(model)", availability: availability).storedModelRaw, model)

        for (key, modelID, destinationAvailability) in [
            ("unadvertised", "antigravity:fixture-gemini-high", availability),
            ("unavailable", "antigravity:\(model)", .none),
            ("available", "antigravity:\(model)", availability)
        ] {
            fixture.host.modelAvailabilityByWindow[windowID] = destinationAvailability
            let receipt = await createLane(
                fixture, observerEndpoint: fixture.observer.domainEndpoint,
                request: .init(idempotencyKey: key, role: nil, modelID: modelID, sessionName: nil, message: nil, workflowReference: nil)
            )
            if key == "available" {
                XCTAssertEqual(receipt.result, .created, "Unexpected refusal: \(receipt.reason as Any)")
                XCTAssertTrue(receipt.linked)
                XCTAssertEqual(fixture.host.laneCreationCount, 1)
                XCTAssertEqual(fixture.host.lastLaneSelection?.agentRaw, "antigravity")
                XCTAssertEqual(fixture.host.lastLaneSelection?.modelRaw, model)
                XCTAssertNil(fixture.host.lastLaneSelection?.reasoningEffortRaw)
                XCTAssertTrue(fixture.host.sendRequests.isEmpty)
            } else {
                XCTAssertEqual(receipt.reason, .modelUnavailable, key)
                XCTAssertEqual(fixture.host.laneCreationCount, 0, key)
            }
        }
    }

    func testLaneModelRefusalDiagnosticEmitsOnlyFixedFields() {
        typealias Diagnostic = AgentSessionLaneModelRefusalDiagnostic
        let cases: [(Diagnostic.Stage, Diagnostic.Reason, String)] = [
            (
                .initialResolution,
                .admission(.invalidID),
                "stage=initial_resolution reason=model_id_invalid"
            ),
            (
                .initialResolution,
                .admission(.unavailable),
                "stage=initial_resolution reason=model_agent_unavailable"
            ),
            (
                .initialResolution,
                .admission(.catalogueUnavailable),
                "stage=initial_resolution reason=model_catalog_unavailable"
            ),
            (
                .preAllocationRevalidation,
                .admission(.unadvertised),
                "stage=pre_allocation_revalidation reason=model_not_advertised"
            ),
            (
                .preAllocationRevalidation,
                .selectionChanged,
                "stage=pre_allocation_revalidation reason=model_selection_changed"
            )
        ]
        for (stage, reason, expected) in cases {
            var lines: [String] = []
            Diagnostic.record(stage: stage, reason: reason) { lines.append($0) }
            XCTAssertEqual(lines, ["Lane model refused \(expected)"])
        }
    }

    func testCrossWindowAntigravityLaneRequiresCurrentAdvertisedIndex() async throws {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        XCTAssertNotEqual(lane.windowID, fixture.observer.windowID)

        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let listing = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { true },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
        let destination = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { true },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
        fixture.host.modelAvailabilityByWindow[fixture.observer.windowID] = .some(.none)
        fixture.host.modelAvailabilityByWindow[lane.windowID] = destination.agentAvailability
        let catalog = AgentModelCatalogRuntime.shared
        let registry = catalog.acpRegistry
        registry.test_reset(providerID: .antigravity)
        defer { registry.test_reset(providerID: .antigravity) }
        let raw = "gemini-3.8-flash-low"
        let id = "antigravity:\(raw)"
        let option = AgentModelOption(rawValue: raw, displayName: "Fixture Flash", description: nil, isDefault: true)
        XCTAssertTrue(registry.updateDiscoveredModels(.init(options: [option], currentModelRaw: raw), for: .antigravity))

        func listModels() {
            let entry = AgentModelCatalog.discoveryAgents(availability: listing.agentModeAvailabilityContext).first { $0.agent == .antigravity }
            XCTAssertTrue(entry?.models.contains { $0.modelID == id } == true)
        }
        func create(_ key: String) async -> AgentSessionLaneCreateReceipt {
            await fixture.bridge.createLane(observerEndpoint: fixture.observer.domainEndpoint, request: .init(
                idempotencyKey: key, role: nil, modelID: id, sessionName: nil, message: nil, workflowReference: nil
            )) {
                .available(.init(windowID: lane.windowID, workspaceID: lane.workspaceID, workspaceName: "Destination"))
            }
        }

        listModels()
        catalog.invalidate(.antigravity)
        XCTAssertThrowsError(try catalog.selection(id, availability: destination.agentAvailability)) {
            XCTAssertEqual($0 as? AgentModelCatalogRuntime.AdmissionError, .catalogueUnavailable)
        }
        let refused = await create("invalidated")
        XCTAssertEqual(refused.reason, .modelUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)

        listModels()
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = { catalog.invalidate(.antigravity) }
        let revalidationRefusal = await create("invalidated-during-admission")
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = nil
        XCTAssertEqual(revalidationRefusal.reason, .modelUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)

        listModels()
        let accepted = await create("republished")
        XCTAssertEqual(accepted.result, .created)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        XCTAssertEqual(fixture.host.lastLaneSelection?.modelRaw, raw)
    }

    func testLaneCreationWritesIntentInDormantPersistenceMode() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture, mode: .dormant)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.result, .created)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: lane.sessionID
        )))
    }

    func testLaneFirstTaskUsesOrdinaryAttributedSendAfterLiveAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        stageReadyTarget(fixture)
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, message: "Build the API")
        )
        XCTAssertEqual(receipt.result, .created)
        XCTAssertEqual(receipt.firstTask, .delivered)
        XCTAssertTrue(receipt.linked)
        let request = try XCTUnwrap(fixture.host.sendRequests.first?.request)
        XCTAssertEqual(request.message, "Build the API")
        XCTAssertEqual(request.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(fixture.host.sendRequests.first?.candidate.sessionID, lane.sessionID)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testCreatedLaneFirstTaskCanRequestAttentionFromItsCrossWindowCreator() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        // The creator starts inbound-only: creation must establish its first outbound baseline.
        let seed = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.target.sessionID,
            rawTargetSessionID: fixture.observer.sessionID.uuidString
        )
        guard case .added = seed else { return XCTFail("seed link failed") }
        XCTAssertNil(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        let lane = prepareCreatedLane(fixture)
        XCTAssertNotEqual(lane.windowID, fixture.observer.windowID)
        XCTAssertNotEqual(lane.workspaceID, fixture.observer.workspaceID)
        stageReadyTarget(fixture)
        var attentionResult: AgentSessionLinkRuntimeBridge.AttentionRequestDisposition?
        fixture.host.beforeSendCommit = {
            attentionResult = await fixture.bridge.requestAttention(
                targetEndpoint: lane.domainEndpoint,
                observerSessionID: fixture.observer.sessionID
            )
        }
        let created = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "create-and-attend", message: "Do the first task")
        ) {
            .available(AgentSessionLaneDestination(windowID: lane.windowID, workspaceID: lane.workspaceID, workspaceName: "Original destination"))
        }
        XCTAssertEqual(created.result, .created)
        XCTAssertEqual(created.firstTask, .delivered)
        XCTAssertEqual(attentionResult, .accepted(hasWaitingOn: false))
        let notices = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        XCTAssertEqual(notices.attentionRequests.map(\.targetSessionID), [lane.sessionID])
        let inverse = await fixture.authority.authorizeRequestAttention(
            requesterEndpoint: lane.domainEndpoint,
            liveEndpoints: Set(fixture.host.candidates.map(\.domainEndpoint))
        )
        XCTAssertEqual(notices.attentionRequests.first?.reference, try inverse.get().reference)
        let outbound = await fixture.authority.hasActiveOutboundLink(observerEndpoint: lane.domainEndpoint)
        XCTAssertFalse(outbound, "attention does not create a reverse grant")
    }

    func testCreatedLaneCanRetireAfterFirstTaskTurn() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        stageReadyTarget(fixture)
        let created = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "create-then-retire", message: "Run the first turn")
        )
        XCTAssertEqual(created.result, .created)
        XCTAssertEqual(created.firstTask, .delivered)
        XCTAssertEqual(fixture.host.sendRequests.first?.candidate.sessionID, lane.sessionID)
        let retired = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: lane.sessionID
        )
        XCTAssertEqual(retired, .retired(sessionID: lane.sessionID))
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
        XCTAssertFalse(fixture.host.candidates.contains(where: { $0.sessionID == lane.sessionID }))
    }

    func testLaneFreezeDuringDurableCreationKeepsSessionButNeverAdds() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let entered = expectation(description: "lane save is suspended")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "frozen creation settles")
        var outcome: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            outcome = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        fixture.bridge.freezeForTermination()
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(outcome?.result, .creationIncomplete)
        XCTAssertEqual(outcome?.reason, .shuttingDown)
        XCTAssertEqual(outcome?.sessionID, lane.sessionID)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneCreationCannotLinkAfterSoleDirectGrantStopsDuringHostSave() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        fixture.host.beforeLaneCreationReturn = {
            let stop = await fixture.bridge.stopMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint,
                expectedReference: reference
            )
            XCTAssertEqual(stop, .stopped)
        }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "revoked-before-add", message: "Do work")
        )
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.sessionID, lane.sessionID)
        XCTAssertFalse(receipt.linked)
        XCTAssertTrue(fixture.host.sendRequests.isEmpty)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneDeletionDuringCreationKeepsSavedSessionUnlinkedAndStartsNoTask() async throws {
        AgentSessionDeletionRegistry.shared.test_reset()
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        var deletion: AgentSessionDeletionRegistry.AttemptToken?
        fixture.host.beforeLaneCreationReturn = {
            do {
                deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: lane.sessionID)
            } catch {
                XCTFail("Deletion admission failed: \(error)")
                return
            }
        }
        let completed = expectation(description: "creation settles after deletion begins")
        var receipt: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            receipt = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, message: "Must not dispatch")
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        if let deletion {
            AgentSessionDeletionRegistry.shared.didFailDurableDeletion(deletion)
        }
        AgentSessionDeletionRegistry.shared.test_reset()
        XCTAssertEqual(receipt?.result, .creationIncomplete)
        XCTAssertEqual(receipt?.sessionID, lane.sessionID)
        XCTAssertFalse(receipt?.linked ?? true)
        XCTAssertTrue(fixture.host.sendRequests.isEmpty)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testConcurrentLaneCapAdmissionCountsInFlightCreations() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let admitted = expectation(description: "eight creations entered the host")
        admitted.expectedFulfillmentCount = 8
        var releases: [CheckedContinuation<Void, Never>] = []
        fixture.host.beforeLaneCreationReturn = {
            admitted.fulfill()
            await withCheckedContinuation { releases.append($0) }
        }
        let completed = expectation(description: "frozen admitted creations settled")
        completed.expectedFulfillmentCount = 8
        for index in 0 ..< 8 {
            Task { @MainActor in
                _ = await createLane(
                    fixture,
                    observerEndpoint: fixture.observer.domainEndpoint,
                    request: laneRequest(fixture, key: "cap-\(index)")
                )
                completed.fulfill()
            }
        }
        await fulfillment(of: [admitted], timeout: 4)
        let refused = expectation(description: "over-cap attempt refuses without waiting for a host save")
        var ninth: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            ninth = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "cap-9")
            )
            refused.fulfill()
        }
        await fulfillment(of: [refused], timeout: 3)
        XCTAssertEqual(ninth?.reason, .ledgerFull)
        XCTAssertEqual(fixture.host.laneCreationCount, 8)
        fixture.bridge.freezeForTermination()
        for release in releases {
            release.resume()
        }
        await fulfillment(of: [completed], timeout: 4)
    }

    func testOneRemainingLaneSlotAdmitsOnlyOneOfTwoOverlappingCreators() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 1) {
            let existing = makeCandidate(windowID: 20 + index)
            fixture.host.candidates.append(existing)
            fixture.host.laneProvenance[existing.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: existing.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        let entered = expectation(description: "one allocation entered")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "admitted creation settled")
        var first: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "one-slot-first")
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        let second = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "one-slot-second")
        )
        XCTAssertEqual(second.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.result, .created)
    }

    func testFinalLaneAuthorizationRecountsSettledCompetingReservation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 1) {
            let lane = makeCandidate(windowID: 220 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        let allocating = expectation(description: "competitor owns the final slot")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            fixture.host.beforeLaneCreationReturn = nil
            allocating.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let competitor = Task { @MainActor in
            await createLane(
                fixture, observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "final-slot-competitor")
            )
        }
        await fulfillment(of: [allocating], timeout: 3)
        var authorizationInterleaved = false
        fixture.bridge.test_beforeLaneCapCallerValidation = {
            fixture.bridge.test_beforeLaneCapCallerValidation = nil
            authorizationInterleaved = true
            release?.resume()
            release = nil
            _ = await competitor.value
            // Completion publishes lane 12 and releases its reservation while the other
            // request still holds an inventory of 11. Its last authorization may suspend.
            _ = self.prepareCreatedLane(fixture)
        }
        let refused = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "final-slot-stale-inventory")
        )
        XCTAssertTrue(authorizationInterleaved, "must finish the competitor during final authorization")
        // Settle even if admission skips the seam, so a failed witness cannot leak a parked task.
        release?.resume()
        release = nil
        let created = await competitor.value
        XCTAssertEqual(created.result, .created)
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(refused.laneCount, AgentSessionLanePolicy.agentSessionLaneMaximumCount)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testDuplicateLaneIncarnationDoesNotFreeACreatorSlot() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        var firstLane: AgentSessionLinkEndpointCandidate?
        for index in 0 ..< AgentSessionLanePolicy.agentSessionLaneMaximumCount {
            let lane = makeCandidate(windowID: 70 + index)
            if firstLane == nil {
                firstLane = lane
            }
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        let original = try XCTUnwrap(firstLane)
        fixture.host.candidates.append(makeCandidate(windowID: 90, sessionID: original.sessionID))
        _ = prepareCreatedLane(fixture)
        let refused = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "duplicate-target")
        )
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        fixture.host.candidates.removeAll { $0.domainEndpoint == original.domainEndpoint }
        let staleGrant = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "stale-target-binding")
        )
        XCTAssertEqual(staleGrant.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        guard let reference = await linkReference(fixture, target: original.sessionID) else {
            return XCTFail("linked lane reference missing")
        }
        let stopped = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: original.domainEndpoint,
            expectedReference: reference
        )
        XCTAssertEqual(stopped, .stopped)
        let retried = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "stale-target-binding")
        )
        XCTAssertEqual(retried.result, .created)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testCreatorIncarnationsShareSettledLaneCap() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let sibling = makeCandidate(windowID: 91, sessionID: fixture.observer.sessionID)
        fixture.host.candidates.append(sibling)
        for index in 0 ..< AgentSessionLanePolicy.agentSessionLaneMaximumCount {
            let lane = makeCandidate(windowID: 100 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            let creator = index.isMultiple(of: 2) ? fixture.observer : sibling
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: creator.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        let refused = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "duplicate-creator")
        )
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testExternalActivationDuringCapInventoryForcesRecount() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 1) {
            let lane = makeCandidate(windowID: 120 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        let external = makeCandidate(windowID: 129)
        fixture.host.candidates.append(external)
        fixture.host.laneProvenance[external.domainEndpoint] = fixture.observer.sessionID
        _ = prepareCreatedLane(fixture)
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = {
            fixture.bridge.test_afterLaneCapInventoryBeforeRevision = nil
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: external.domainEndpoint
            ) else { XCTFail("external Add failed")
                return
            }
        }
        let refused = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "external-add")
        )
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLaneCapChurnCancellationSettlesWithinTimeBudget() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let churnTargets = (0 ..< 4).map { makeCandidate(windowID: 180 + $0) }
        fixture.host.candidates.append(contentsOf: churnTargets)
        var churnCount = 0
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = {
            guard churnCount < churnTargets.count else { return }
            let target = churnTargets[churnCount]
            churnCount += 1
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: target.domainEndpoint
            ) else { XCTFail("authority churn Add failed")
                return
            }
            if churnCount == 3 {
                fixture.bridge.freezeForTermination()
            }
        }
        let done = expectation(description: "cancelled cap inventory settled")
        var outcome: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            let receipt = await createLane(
                fixture, observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "churn-cancel")
            )
            outcome = receipt
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(outcome?.reason, .shuttingDown)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLinkedLaneInFirstSendIsNotCountedAgainAsReservation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 2) {
            let lane = makeCandidate(windowID: 140 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        stageReadyTarget(fixture)
        let sending = expectation(description: "first lane linked and entered attributed send")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeSendCommit = {
            fixture.host.beforeSendCommit = nil
            sending.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "first creation settled")
        var first: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "first-send", message: "First task")
            )
            completed.fulfill()
        }
        await fulfillment(of: [sending], timeout: 3)
        _ = prepareCreatedLane(fixture)
        let second = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "last-slot")
        )
        XCTAssertEqual(second.result, .created)
        XCTAssertEqual(fixture.host.laneCreationCount, 2)
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.result, .created)
    }

    func testLaneRetirementStopsBareAndStashesWithinTimeBudget() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let completed = expectation(description: "retirement settles without pair-lane self-deadlock")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(outcome, .retired(sessionID: fixture.target.sessionID))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 0)
        XCTAssertFalse(fixture.host.candidates.contains(fixture.target))
    }

    func testLaneRetirementRefusesLaneWithRunningChildSession() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.host.activeChildSessionIDsByParent[fixture.target.sessionID] = [UUID()]
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseChildren))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testLaneRetirementRefusesUnindexedPersistedActiveChild() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.host.persistedActiveChildSessionIDsByParent[fixture.target.sessionID] = [UUID()]
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseDiskChild))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testRetireRemovesDurableRowAfterFencedUnchangedAddBumpedAssertion() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let inserted = expectation(description: "unchanged assertion committed")
        var release: CheckedContinuation<Void, Never>?
        fixture.bridge.test_afterAddInsertionBeforeEstablishment = { pair in
            guard pair.targetSessionID == fixture.target.sessionID else { return }
            inserted.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let addCompleted = expectation(description: "racing Add settled")
        Task { @MainActor in
            _ = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint
            )
            addCompleted.fulfill()
        }
        await fulfillment(of: [inserted], timeout: 3)
        let retirementDone = expectation(description: "retirement settles despite the paused Add")
        var retired: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            retired = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            retirementDone.fulfill()
        }
        await fulfillment(of: [retirementDone], timeout: 3)
        XCTAssertEqual(retired, .retired(sessionID: fixture.target.sessionID))
        release?.resume()
        await fulfillment(of: [addCompleted], timeout: 3)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertFalse(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: fixture.target.sessionID
        )))
    }

    func testLaneRetirementRefusesBusyAndOtherRelationshipsWithoutStopping() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        fixture.host.retirePreflightAllowed = false
        let busy = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(busy, .notRetired(sessionID: fixture.target.sessionID, reason: .laneBusy))
        fixture.host.retirePreflightAllowed = true
        let other = makeCandidate(windowID: 4)
        fixture.host.candidates.append(other)
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: other.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else { return XCTFail("second link failed") }
        let inUse = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(inUse, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseInboundCount))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 2)
    }

    func testLaneRetirementRequiresCreatorProvenanceAndUniqueLiveIncarnation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let ordinary = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(ordinary, .notRetired(sessionID: fixture.target.sessionID, reason: .notRetirable))
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        let duplicate = makeCandidate(
            windowID: 5,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID()
        )
        fixture.host.candidates.append(duplicate)
        let ambiguous = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(ambiguous, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseBindings))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testRetirementRejectsDuplicateBindingInInactiveWorkspace() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        fixture.host.hiddenBindingsBySessionID[fixture.target.sessionID] = 1
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseBindings))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testRetiringFenceRejectsLaneAsObserverAtFinalCutoff() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let other = makeCandidate(windowID: 44)
        fixture.host.candidates.append(other)
        var racedAdd: AgentMonitorAddOutcome?
        fixture.bridge.test_afterRetireRelationshipPrecheck = {
            racedAdd = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.target.domainEndpoint,
                targetEndpoint: other.domainEndpoint
            )
        }
        let completed = expectation(description: "retirement settles after observer-side race")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        if case .failed(.closing) = racedAdd {} else {
            XCTFail("retiring observer Add was not fenced")
        }
        XCTAssertEqual(outcome, .retired(sessionID: fixture.target.sessionID))
        let outbound = await fixture.authority.links(forObserver: fixture.target.sessionID)
        XCTAssertTrue(outbound.items.isEmpty)
    }

    func testRetiringFenceRejectsSecondIncarnationOfLaneAsObserver() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let other = makeCandidate(windowID: 44)
        fixture.host.candidates.append(other)
        var racedAdd: AgentMonitorAddOutcome?
        fixture.bridge.test_afterRetireRelationshipPrecheck = {
            let duplicate = self.makeCandidate(
                windowID: 45, sessionID: fixture.target.sessionID,
                displayName: "Second incarnation"
            )
            fixture.host.candidates.append(duplicate)
            racedAdd = await fixture.bridge.addMonitorLink(
                observerEndpoint: duplicate.domainEndpoint,
                targetEndpoint: other.domainEndpoint
            )
            fixture.host.candidates.removeAll { $0.domainEndpoint == duplicate.domainEndpoint }
        }
        _ = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        if case .failed(.closing) = racedAdd {} else {
            XCTFail("second incarnation escaped the retirement fence: \(String(describing: racedAdd))")
        }
        let outbound = await fixture.authority.links(forObserver: fixture.target.sessionID)
        XCTAssertTrue(outbound.items.isEmpty)
    }

    func testLaneStashRefusalAfterStopReportsUnlinkedNotStashed() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let transcript = AgentSessionLinkTranscriptPage(
            items: [AgentSessionLinkTranscriptItem(
                itemID: UUID().uuidString, sequenceIndex: 0, role: .assistant,
                text: "Retained transcript", toolName: nil, toolStatus: nil,
                attachmentNote: nil, timestamp: Date(timeIntervalSince1970: 100)
            )],
            nextAnchor: nil, hasMore: false, cursorReset: false, cursorResetReason: nil,
            omittedThinkingCount: 0, truncated: false, outputUTF8Bytes: 19
        )
        fixture.host.transcriptPages[fixture.target.sessionID] = transcript
        fixture.host.beforeRetireCommit = { fixture.host.retireCommitAllowed = false }
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .unlinkedNotStashed(sessionID: fixture.target.sessionID))
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
        XCTAssertEqual(fixture.host.transcriptPages[fixture.target.sessionID]?.items.first?.text, "Retained transcript")
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testUserStopAndReAddAfterRetireAuthorizationNeverStashesReplacementGeneration() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let originalReference = await linkReference(fixture)
        let original = try XCTUnwrap(originalReference)
        fixture.bridge.test_afterRetireAuthorizationBeforeFence = {
            let stopped = await fixture.bridge.stopMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint,
                expectedReference: original
            )
            guard case .stopped = stopped else { return XCTFail("user Stop failed: \(stopped)") }
            guard case .added = await self.addLink(fixture) else { return XCTFail("user re-Add failed") }
        }
        let completed = expectation(description: "retirement rejects stale generation")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseInboundLink))
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
        let replacementReference = await linkReference(fixture)
        let replacement = try XCTUnwrap(replacementReference)
        XCTAssertNotEqual(replacement, original)
    }

    func testCommittedDeletionAfterRetireAuthorizationNeverStashes() async throws {
        AgentSessionDeletionRegistry.shared.test_reset()
        defer { AgentSessionDeletionRegistry.shared.test_reset() }
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        fixture.bridge.test_afterRetireRelationshipPrecheck = {
            do {
                let deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(
                    sessionID: fixture.target.sessionID
                )
                await AgentSessionDeletionRegistry.shared.didCommitDurableDeletion(deletion)
            } catch {
                XCTFail("Deletion admission failed: \(error)")
                return
            }
        }
        let completed = expectation(description: "retirement settles after committed deletion")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertNotEqual(outcome, .retired(sessionID: fixture.target.sessionID))
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
    }

    func testRetiringFenceRejectsRacingAddPastPreflightAndReservationForBothDirections() async throws {
        let cases: [(label: String, windowID: Int, laneIsObserver: Bool)] = [
            ("inbound Add targeting retiring lane", 4, false),
            ("outbound Add observed by retiring lane", 45, true)
        ]

        for scenario in cases {
            let fixture = makeFixture()
            try installLaneIntentStore(fixture)
            fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await addLink(fixture) else {
                XCTFail("seed link failed (\(scenario.label))")
                continue
            }
            let other = makeCandidate(windowID: scenario.windowID)
            fixture.host.candidates.append(other)
            let observer = scenario.laneIsObserver ? fixture.target : other
            let target = scenario.laneIsObserver ? other : fixture.target
            let reserved = expectation(description: "racing Add owns a reservation (\(scenario.label))")
            var releaseAdd: CheckedContinuation<Void, Never>?
            fixture.bridge.test_afterReservationBeforeActivation = { pair in
                guard pair.observerSessionID == observer.sessionID else { return }
                reserved.fulfill()
                await withCheckedContinuation { releaseAdd = $0 }
            }
            let addCompleted = expectation(description: "racing Add settled (\(scenario.label))")
            var addOutcome: AgentMonitorAddOutcome?
            Task { @MainActor in
                addOutcome = await fixture.bridge.addMonitorLink(
                    observerEndpoint: observer.domainEndpoint,
                    targetEndpoint: target.domainEndpoint
                )
                addCompleted.fulfill()
            }
            await fulfillment(of: [reserved], timeout: 3)
            fixture.host.beforeRetireCommit = {
                releaseAdd?.resume()
                await self.fulfillment(of: [addCompleted], timeout: 3)
            }
            let retired = expectation(description: "retire settled with racing Add fenced (\(scenario.label))")
            var retireOutcome: AgentSessionLaneRetireOutcome?
            Task { @MainActor in
                retireOutcome = await fixture.bridge.retireLane(
                    observerEndpoint: fixture.observer.domainEndpoint,
                    targetSessionID: fixture.target.sessionID
                )
                retired.fulfill()
            }
            await fulfillment(of: [retired], timeout: 3)
            XCTAssertEqual(retireOutcome, .retired(sessionID: fixture.target.sessionID), scenario.label)
            XCTAssertEqual(addOutcome, .failed(.closing), scenario.label)
            if scenario.laneIsObserver {
                let outbound = await fixture.authority.links(forObserver: fixture.target.sessionID)
                XCTAssertTrue(outbound.items.isEmpty, scenario.label)
            } else {
                let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
                XCTAssertTrue(inbound.items.isEmpty, scenario.label)
            }
        }
    }
}

// MARK: - Helpers

private extension AgentSessionLinkRuntimeBridge {
    /// Sends with no per-message workflow.
    ///
    /// Every case above this line predates the override and exercises the plain path; the workflow
    /// cases call the full API. Deliberately a forwarding overload rather than a production default:
    /// a real caller that forgets to pass a workflow must not silently drop the user's one.
    func send(
        target: AuthorizedTarget,
        message: String,
        idempotencyKey: String
    ) async -> SendOutcome {
        await send(
            target: target,
            message: message,
            idempotencyKey: idempotencyKey,
            workflowReference: nil
        )
    }
}

/// Uses the existing fake endpoint host with the production shared bridge/authority. The native
/// adapters' final synchronous consume therefore cannot be replaced by an always-true test hook.
@MainActor
final class AgentSessionLinkTransportLocalInputFixture {
    let viewModel: AgentModeViewModel
    let host = AgentSessionLinkRuntimeBridgeTests.FakeEndpointHost()
    let bridge = AgentSessionLinkRuntimeBridge.shared
    let observer: DomainAgentSessionLinkEndpointIdentity
    let target: AgentSessionLinkEndpointCandidate
    private var tick: TimeInterval = 1000
    private var lastBaseline: AgentSessionLinkPromptRenderResult?

    private init(viewModel: AgentModeViewModel, observer: DomainAgentSessionLinkEndpointIdentity) {
        self.viewModel = viewModel
        self.observer = observer
        func candidate(_ endpoint: DomainAgentSessionLinkEndpointIdentity, name: String) -> AgentSessionLinkEndpointCandidate {
            let readiness: AgentSessionRestorationReadiness
            if let generation = endpoint.persistentBindingGeneration {
                let token = AgentSessionRestorationBindingToken(
                    bindingIdentity: AgentPersistentSessionBindingIdentity(
                        tabID: endpoint.tabID, sessionID: endpoint.sessionID, generation: generation
                    ),
                    bindingTransitionGeneration: endpoint.bindingTransitionGeneration
                )
                readiness = .authoritative(token, .persistedPayloadApplied)
            } else {
                readiness = .unbound
            }
            return .init(
                windowID: endpoint.windowID,
                workspaceID: endpoint.workspaceID,
                tabID: endpoint.tabID,
                sessionID: endpoint.sessionID,
                persistentBindingGeneration: endpoint.persistentBindingGeneration,
                bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
                isTopLevel: true,
                hasLoadedPersistedState: true,
                bindingTransitionInProgress: false,
                isClosing: false,
                isMCPControlled: false,
                isMCPOriginated: false,
                roleAllowsOutboundMonitoring: true,
                displayName: name,
                providerDisplayName: "Fake",
                locationLabel: nil,
                restorationReadiness: readiness
            )
        }
        target = candidate(.init(
            windowID: 702,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        ), name: "Alpha")
        host.candidates = [candidate(observer, name: "Delta"), target]
        host.promptViewModel = viewModel
        host.localInputIndexes[target.domainEndpoint] = .init()
    }

    static func install(on viewModel: AgentModeViewModel, session: AgentTabSession) async throws -> AgentSessionLinkTransportLocalInputFixture {
        // These tests exercise existing manually permitted transports, not automatic scheduling.
        // Explicit fixture state prevents a saved default from launching a competing fake run.
        session.oversight.autoWakeOnUpdates = false
        session.oversight.retirePeriodicScheduling()
        let endpoint = try XCTUnwrap(viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: session.tabID))
        let fixture = AgentSessionLinkTransportLocalInputFixture(viewModel: viewModel, observer: endpoint)
        fixture.bridge.attach(host: fixture.host)
        guard case .added = await fixture.bridge.addMonitorLink(observerSessionID: endpoint.sessionID, rawTargetSessionID: fixture.target.sessionID.uuidString) else {
            throw NSError(domain: "LocalInputTransportFixture", code: 1)
        }
        await fixture.status(.running)
        return fixture
    }

    func status(_ status: DomainAgentSessionLinkStatus) async {
        tick += 1
        host.snapshotOverrides[target.sessionID] = .init(
            sessionID: target.sessionID,
            displayName: "Alpha",
            providerDisplayName: "Fake",
            status: status,
            board: .empty,
            idleForSend: status == .idle,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "Summary complete.",
            visibleRowCount: Int(tick),
            lastActivityAt: Date(timeIntervalSince1970: tick)
        )
        host.fireObservation(for: target.sessionID)
        await bridge.test_settleProjections()
    }

    func correction(_ text: String) async {
        await status(.running)
        host.localInputIndexes[target.domainEndpoint]?.settle(.user(text, sequenceIndex: Int(tick), userInputOrigin: .localComposer), at: Int(tick))
        await status(.idle)
        if let inventory = host.publishedPromptInventories[observer.sessionID], let snapshot = host.publishedPassiveNoticesByEndpoint[observer] {
            lastBaseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
            XCTAssertNotNil(bridge.localInputDecoration(observer: observer, inventory: inventory, baseline: lastBaseline!))
        } else { XCTFail("Expected an existing selected status entry") }
    }

    func assertConsumed(file: StaticString = #filePath, line: UInt = #line) throws {
        let inventory = try XCTUnwrap(host.publishedPromptInventories[observer.sessionID], file: file, line: line)
        // Acceptance may have removed the row. Probe the frozen real baseline so this cannot pass
        // vacuously simply because the status receipt was accepted.
        let baseline = try XCTUnwrap(lastBaseline, file: file, line: line)
        XCTAssertNil(bridge.localInputDecoration(observer: observer, inventory: inventory, baseline: baseline), file: file, line: line)
    }

    func cleanup() async {
        let links = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observer.sessionID)
        for link in links.items {
            await bridge.revokeLink(linkID: link.linkID, generation: link.generation)
        }
        WindowStatesManager.shared.attachAgentSessionLinkBridge()
        await bridge.test_settleProjections()
    }
}

private extension Result {
    var failure: Failure? {
        guard case let .failure(error) = self else { return nil }
        return error
    }

    var success: Success? {
        guard case let .success(value) = self else { return nil }
        return value
    }
}

extension AgentSessionLinkRuntimeBridgeTests {
    func testWatchOnlyPassiveSampleOmitsManagedMetadataFromAcceptedObservation() async throws {
        let fixture = makeFixture()
        guard case let .reserved(reservation, _) = await fixture.authority.reserveLink(
            observer: fixture.observer.domainEndpoint, target: fixture.target.domainEndpoint, capabilities: [.poll]
        ), case .activated = await fixture.authority.activateLink(
            reservation: reservation, initialSnapshot: .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil,
                status: .awaitingUser, board: .empty, idleForSend: false,
                pendingInteractionKind: .approval, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            ), sourcePublicationSequence: 1
        ) else { return XCTFail("watch-only activation failed") }
        var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0) }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        fixture.bridge.test_onPassiveSample = nil
        let sample = try XCTUnwrap(samples.last)
        XCTAssertNil(sample.managedMetadata)
        XCTAssertTrue(sample.hasPendingInteraction)
        XCTAssertNil(sample.runFacts)
    }

    func testSupplementalWaitSeedPublishesInitialProofLossWithoutPublicChange() async throws {
        for pending in [false, true] {
            for lossIsFirstReplay in [false, true] {
                let fixture = makeFixture()
                fixture.host.runFacts[fixture.target.sessionID] = .init(
                    settledThrough: 8, ordinaryThrough: 8, supplementalNeedsUser: pending
                )
                guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
                await fixture.bridge.test_settleProjections()
                let initial = await pollState(fixture)
                let sequence = try XCTUnwrap(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID))
                if !lossIsFirstReplay {
                    fixture.host.fireObservation(for: fixture.target.sessionID)
                    await fixture.bridge.test_settleTargetPublications()
                    XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence)
                }
                fixture.host.runFacts.removeValue(forKey: fixture.target.sessionID)
                fixture.host.fireObservation(for: fixture.target.sessionID)
                await fixture.bridge.test_settleTargetPublications()
                let envelope = await fixture.authority.observationSnapshot(forTargetEndpoint: fixture.target.domainEndpoint)
                XCTAssertNil(try XCTUnwrap(envelope).runFacts)
                XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence + 1)
                let final = await pollState(fixture)
                XCTAssertEqual(final?.changeSequence, initial?.changeSequence)
            }
        }
    }

    func testNeedsUserPublicationReachesManagedAndWatchObserversWithIndependentReceipts() async throws {
        for supplementary in [false, true] {
            let fixture = makeFixture()
            let other = makeCandidate(windowID: 3, displayName: "Watch observer")
            fixture.host.candidates.append(other)
            func observation(_ pending: Bool) -> DomainAgentSessionObservationSnapshot {
                .init(
                    sessionID: fixture.target.sessionID,
                    displayName: "Worker",
                    providerDisplayName: nil,
                    status: .awaitingUser,
                    board: .empty,
                    idleForSend: false,
                    pendingInteractionKind: pending ? .approval : nil,
                    latestVisibleAssistantPreview: nil,
                    visibleRowCount: 0,
                    lastActivityAt: .distantPast
                )
            }
            fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(false)
            if supplementary {
                fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 0, ordinaryThrough: 0, supplementalNeedsUser: false)
            }
            guard case .added = await addLink(fixture),
                  case let .reserved(reservation, _) = await fixture.authority.reserveLink(observer: other.domainEndpoint, target: fixture.target.domainEndpoint, capabilities: [.poll]),
                  case .activated = await fixture.authority.activateLink(reservation: reservation, initialSnapshot: observation(false), sourcePublicationSequence: 1)
            else { return XCTFail("observer setup failed") }
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, other.sessionID])
            let initial = await pollState(fixture)
            if supplementary {
                fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 0, ordinaryThrough: 0, supplementalNeedsUser: true)
            } else {
                fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(true)
            }
            fixture.host.fireObservation(for: fixture.target.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            if !supplementary {
                // No change feed runs in this fixture; public changes need its scoped refresh.
                // Supplemental-only publications must refresh both observers automatically.
                await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, other.sessionID])
            }
            let managed = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
            let watch = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[other.domainEndpoint])
            XCTAssertEqual(managed.attentionRequests.map(\.reason), [.needsUser])
            XCTAssertEqual(watch.attentionRequests.map(\.reason), [.needsUser])
            XCTAssertNil(watch.attentionRequests.first?.managedMetadata)
            XCTAssertTrue(managed.entries.isEmpty)
            XCTAssertTrue(watch.entries.isEmpty)
            if supplementary {
                let final = await pollState(fixture)
                XCTAssertEqual(final?.changeSequence, initial?.changeSequence)
            }
            fixture.bridge.applyPassiveMonitorNoticeReceipt(.init(snapshot: managed), observerEndpoint: fixture.observer.domainEndpoint)
            XCTAssertTrue(try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint]).attentionRequests.isEmpty)
            XCTAssertEqual(fixture.host.publishedPassiveNoticesByEndpoint[other.domainEndpoint]?.attentionRequests, watch.attentionRequests)
        }
    }

    func testManagedPassiveSampleUsesAcceptedCachedObservationWithoutExtraTargetReads() async throws {
        let fixture = makeFixture()
        let observation = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil, status: .idle,
            board: .init(runOutcome: .cancelled, failureReason: .cancelled, sendBlockers: [], subagentRunning: 0, subagentFinished: 1, subagentCountsKnown: true),
            idleForSend: false, pendingInteractionKind: .approval, latestVisibleAssistantPreview: nil,
            visibleRowCount: 0, lastActivityAt: Date(timeIntervalSince1970: 1000),
            context: .init(usedTokens: 75, windowTokens: 100, confidence: .bestEffort)
        )
        fixture.host.snapshotOverrides[fixture.target.sessionID] = observation
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let reads = fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0]
        var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0) }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        fixture.bridge.test_onPassiveSample = nil
        let metadata = try XCTUnwrap(samples.last?.managedMetadata)
        XCTAssertEqual(metadata.contextUsedPercent, 75)
        XCTAssertEqual(metadata.contextCountConfidence, .bestEffort)
        XCTAssertEqual(metadata.runOutcome, .cancelled)
        XCTAssertTrue(metadata.hasPendingInteraction)
        XCTAssertEqual(metadata.directRunningHelperCount, 0)
        XCTAssertEqual(fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0], reads)
    }

    func testPrivateCensusAvailabilityRefreshesObserverMetadataWithoutPublicChange() async throws {
        let fixture = makeFixture()
        func observation(known: Bool) -> DomainAgentSessionObservationSnapshot {
            .init(
                sessionID: fixture.target.sessionID,
                displayName: "Worker",
                providerDisplayName: nil,
                status: .idle,
                board: .init(runOutcome: .completed, failureReason: nil, sendBlockers: [], subagentRunning: 0, subagentFinished: 0, subagentCountsKnown: known),
                idleForSend: true,
                pendingInteractionKind: nil,
                latestVisibleAssistantPreview: nil,
                visibleRowCount: 0,
                lastActivityAt: .distantPast
            )
        }
        fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(known: false)
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let initial = await pollState(fixture)
        var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0) }
        defer { fixture.bridge.test_onPassiveSample = nil }
        for known in [true, false] {
            samples.removeAll()
            fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(known: known)
            fixture.host.fireObservation(for: fixture.target.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            let metadata = try XCTUnwrap(samples.last?.managedMetadata, "unchanged-publication fanout must refresh private metadata")
            XCTAssertEqual(metadata.directRunningHelperCount, known ? 0 : nil)
            let refreshed = await pollState(fixture)
            XCTAssertEqual(refreshed?.changeSequence, initial?.changeSequence)
            let passive = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
            XCTAssertTrue(passive.entries.isEmpty, "private availability is not new passive status debt")
        }
    }

    func testChildActivityRefreshesPollWithoutPublicChangeOrPassiveDebt() async throws {
        let fixture = makeFixture()
        let child = UUID()
        func publish(activity: Date) {
            fixture.host.snapshotOverrides[fixture.target.sessionID] = .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil, status: .idle,
                board: .init(
                    runOutcome: .completed, failureReason: nil, sendBlockers: [],
                    subagentRunning: 0, subagentFinished: 1, subagentCountsKnown: true,
                    children: [.init(sessionID: child, name: "Child", running: false, lastActivityAt: activity)]
                ),
                idleForSend: true, pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            )
        }
        publish(activity: .distantPast)
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let initial = await pollState(fixture)
        let activity = Date(timeIntervalSince1970: 500)
        publish(activity: activity)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let refreshed = await pollState(fixture)
        XCTAssertEqual(refreshed?.snapshot.board.children.first?.lastActivityAt, activity)
        XCTAssertEqual(refreshed?.changeSequence, initial?.changeSequence)
        let passive = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        XCTAssertTrue(passive.entries.isEmpty)
    }

    func testFactsOnlyPublicationPairsWithoutPublicSequenceOrReadinessActivityAndDeduplicates() async throws {
        let fixture = makeFixture()
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 8, ordinaryThrough: 8)
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let seedValue = await pollState(fixture)
        let seed = try XCTUnwrap(seedValue)
        let reads = fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0]
        let discoveries = fixture.host.candidateReadCount
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 9, ordinaryThrough: 8)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let quietValue = await pollState(fixture)
        let quiet = try XCTUnwrap(quietValue)
        XCTAssertEqual(quiet.changeSequence, seed.changeSequence, "private facts never forge public activity")
        XCTAssertEqual(fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0], reads + 1)
        XCTAssertEqual(fixture.host.candidateReadCount, discoveries, "facts fanout uses existing inbound index, not discovery")
        XCTAssertTrue(try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint]).entries.isEmpty)
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 10, ordinaryThrough: 10)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let snapshot = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        let entry = try XCTUnwrap(snapshot.entries.first)
        XCTAssertEqual(entry.fromStatus, .idle)
        XCTAssertEqual(entry.toStatus, .idle)
        XCTAssertEqual(entry.runFacts, .init(settledThrough: 10, ordinaryThrough: 10))
        let sequence = fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence)
        XCTAssertEqual(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint], snapshot)
    }

    func testW0dAuthorityAwaitConsumesTheExactPointInTimePairInBothOrderings() async throws {
        for afterAuthorityRead in [false, true] {
            let fixture = makeFixture()
            let old = try XCTUnwrap(AgentRunQuietFacts(settledThrough: 8, ordinaryThrough: 8))
            let newer = try XCTUnwrap(AgentRunQuietFacts(settledThrough: 9, ordinaryThrough: 9))
            fixture.host.runFacts[fixture.target.sessionID] = old
            guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
            fixture.host.snapshotOverrides[fixture.target.sessionID] = quietSnapshot(fixture, status: .awaitingUser)
            fixture.host.fireObservation(for: fixture.target.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            var interleaved = false
            var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
            fixture.bridge.test_onPassiveSample = { samples.append($0) }
            let accepted = expectation(description: "newer publication accepted")
            fixture.bridge.test_afterTargetPublicationAcceptance = { _ in accepted.fulfill() }
            let interleave: @MainActor (DomainAgentSessionLinkEndpointIdentity) async -> Void = { endpoint in
                guard endpoint == fixture.target.domainEndpoint, !interleaved else { return }
                interleaved = true
                fixture.host.runFacts[fixture.target.sessionID] = newer
                fixture.host.snapshotOverrides[fixture.target.sessionID] = self.quietSnapshot(fixture, status: .idle)
                fixture.host.fireObservation(for: fixture.target.sessionID)
                await self.fulfillment(of: [accepted], timeout: 5)
            }
            if afterAuthorityRead { fixture.bridge.test_afterPassiveObservationSnapshot = interleave }
            else { fixture.bridge.test_beforePassiveObservationSnapshot = interleave }
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
            fixture.bridge.test_beforePassiveObservationSnapshot = nil
            fixture.bridge.test_afterPassiveObservationSnapshot = nil
            fixture.bridge.test_afterTargetPublicationAcceptance = nil
            XCTAssertTrue(interleaved)
            let first = try XCTUnwrap(samples.first)
            XCTAssertEqual(first.status, afterAuthorityRead ? .waiting : .idle)
            XCTAssertEqual(
                first.runFacts,
                afterAuthorityRead ? old : newer,
                "No status/facts mixing or downgrade to nil; accepted older same-owner pair is legitimate"
            )
            // Public-change completion uses the existing change feed, not a facts-only retry.
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
            XCTAssertEqual(samples.last?.status, .idle)
            XCTAssertEqual(samples.last?.runFacts, newer)
            fixture.bridge.test_onPassiveSample = nil
        }
    }

    func testW0dSupersededKnownTenThenUnchangedNilElevenActuallyFansOut() async {
        let fixture = makeFixture()
        fixture.host.runFacts[fixture.target.sessionID] = .zero
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        for value in 2 ... 9 {
            fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: UInt64(value), ordinaryThrough: 0)
            fixture.host.fireObservation(for: fixture.target.sessionID)
            await fixture.bridge.test_settleTargetPublications()
        }
        let publicBefore = await pollState(fixture)
        let completionGate = TestReleaseFence(name: "known ten accepted, completion not applied")
        let sampleGate = TestReleaseFence(name: "known ten sampled, application not started")
        defer { completionGate.release()
            sampleGate.release()
        }
        let tenAccepted = expectation(description: "ten accepted")
        let elevenAccepted = expectation(description: "eleven accepted")
        fixture.bridge.test_afterTargetPublicationAcceptance = { sequence in
            if sequence == 10 { tenAccepted.fulfill()
                await completionGate.enterAndWait()
            }
            if sequence == 11 { elevenAccepted.fulfill() }
        }
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 10, ordinaryThrough: 0)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fulfillment(of: [tenAccepted], timeout: 5)
        let sampled = expectation(description: "ten sampled")
        var heldSample = false
        fixture.bridge.test_afterPassiveObservationSnapshot = { _ in
            guard !heldSample else { return }
            heldSample = true
            sampled.fulfill()
            await sampleGate.enterAndWait()
        }
        var samples: [AgentRunQuietFacts?] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0.runFacts) }
        let refresh = Task { await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID]) }
        await fulfillment(of: [sampled], timeout: 5)
        fixture.host.runFacts.removeValue(forKey: fixture.target.sessionID)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), 11)
        completionGate.release() // ten's completion is obsolete; no private cache is available/needed.
        await fulfillment(of: [elevenAccepted], timeout: 5)
        sampleGate.release()
        await refresh.value
        await fixture.bridge.test_settleTargetPublications()
        fixture.bridge.test_afterPassiveObservationSnapshot = nil
        fixture.bridge.test_afterTargetPublicationAcceptance = nil
        fixture.bridge.test_onPassiveSample = nil
        XCTAssertEqual(samples.count, 2, "one sampled pass plus the actual queued nil fanout; no latest-batch retry")
        XCTAssertEqual(samples.first, .init(settledThrough: 10, ordinaryThrough: 0))
        guard let closingFacts = samples.last else { return XCTFail("missing closing sample container") }
        XCTAssertNil(closingFacts)
        let envelope = await fixture.authority.observationSnapshot(forTargetEndpoint: fixture.target.domainEndpoint)
        XCTAssertEqual(envelope?.sourcePublicationSequence, 11)
        XCTAssertNil(envelope?.runFacts)
        let publicAfter = await pollState(fixture)
        XCTAssertEqual(publicAfter?.changeSequence, publicBefore?.changeSequence)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), 11, "identical nil pair remains deduplicated")
    }

    func testInitialBaselineRejectsAnAbsentObservationOwnerReplacedBeforePublication() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let restoredBridge = AgentSessionLinkRuntimeBridge(authority: fixture.authority, host: fixture.host, toolAdvertisementInvalidator: { _ in })
        defer { restoredBridge.freezeForTermination() }
        var installed = false
        var applied: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        restoredBridge.test_onPassiveSample = { applied.append($0) }
        restoredBridge.test_afterMonitorProjection = {
            guard !installed else { return }
            installed = true
            restoredBridge.test_reinstallObservation(for: fixture.target)
        }
        let publications = fixture.host.passiveNoticePublicationCount
        await restoredBridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        XCTAssertTrue(installed, "The initial atomic pair must be collected before installing its local chain")
        XCTAssertTrue(applied.isEmpty, "An absent owner is a witness, not permission to ignore a later installation")
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        restoredBridge.test_afterMonitorProjection = nil
        await restoredBridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        XCTAssertEqual(applied.count, 1, "A fresh pass may baseline under the now-current exact owner")
    }

    func testW0dRejectedObserverDoesNotAbortAnotherObserverInTheSamePass() async {
        let fixture = makeFixture()
        let second = makeCandidate(windowID: 3, displayName: "Second observer")
        fixture.host.candidates.append(second)
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(observerEndpoint: second.domainEndpoint, targetEndpoint: fixture.target.domainEndpoint)
        else { return XCTFail("add failed") }
        await fixture.bridge.test_settleTargetPublications()
        var replaced = false
        var applied: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { applied.append($0) }
        fixture.bridge.test_afterPassiveObservationSnapshot = { _ in
            guard !replaced else { return }
            replaced = true
            fixture.bridge.test_reinstallObservation(for: fixture.target)
        }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, second.sessionID])
        fixture.bridge.test_afterPassiveObservationSnapshot = nil
        fixture.bridge.test_onPassiveSample = nil
        XCTAssertTrue(replaced)
        XCTAssertEqual(applied.count, 1, "Reject only the first observer's obsolete pair; the other observer must still receive this same refresh pass")
    }

    func testW0dObsoleteObservationOwnerRejectsTheWholeEnvelopeWithoutPayingDebt() async throws {
        let fixture = makeFixture()
        fixture.host.runFacts[fixture.target.sessionID] = .zero
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 1, ordinaryThrough: 1)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let before = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(before.entries.first?.ordinaryThrough, 1)
        let publications = fixture.host.passiveNoticePublicationCount
        var replaced = false
        var applied: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { applied.append($0) }
        fixture.bridge.test_afterPassiveObservationSnapshot = { _ in
            guard !replaced else { return }
            replaced = true
            fixture.host.runFacts.removeValue(forKey: fixture.target.sessionID)
            fixture.bridge.test_reinstallObservation(for: fixture.target)
        }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        XCTAssertTrue(replaced)
        XCTAssertTrue(applied.isEmpty, "must not apply obsolete status with nil facts")
        XCTAssertEqual(passiveSnapshot(fixture), before, "rejecting ownership does not rebaseline or clear unpaid debt")
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        fixture.bridge.test_afterPassiveObservationSnapshot = nil
        fixture.bridge.test_onPassiveSample = nil
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 2, ordinaryThrough: 2)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        XCTAssertEqual(passiveSnapshot(fixture)?.entries.first?.ordinaryThrough, 2)
    }

    private func quietSnapshot(_ fixture: Fixture, status: DomainAgentSessionLinkStatus) -> DomainAgentSessionObservationSnapshot {
        .init(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: status,
            board: .empty,
            idleForSend: status == .idle,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "unchanged",
            visibleRowCount: 2,
            lastActivityAt: Date(timeIntervalSince1970: 100)
        )
    }
}

extension AgentSessionLinkRuntimeBridgeTests {
    /// Fixed headless topology. Time values are diagnostic evidence, not hardware-dependent CI
    /// assertions. The asserted work bounds cover exact lookup/publication/queue behavior.
    func testQuietScaleThreeHundredChatsThirtyFourWindowsTenLinksSixObservers() async throws {
        let started = ContinuousClock.now
        let fixture = makeFixture()
        let replay = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
        let sources = (0 ..< 300).map { _ in replay.makeSession(agent: .codexExec) }
        let candidates = sources.enumerated().map { index, source in
            makeCandidate(windowID: index % 34 + 1, tabID: source.tabID, displayName: "Task \(index)")
        }
        for (source, candidate) in zip(sources, candidates) {
            source.testInstallPersistentSessionBinding(sessionID: candidate.sessionID)
            for index in 0 ..< 6 {
                source.appendItem(.user("retained request \(index)"))
                source.appendItem(.assistant("retained response \(index)"))
            }
        }
        let dormant = AgentTranscript(turns: (0 ..< 8).map { _ in AgentQuietCheckInReplay.toolHeavyTurn(date: .distantPast) })
        let dormantOldCache = AgentTranscriptProjectionBuilder.buildWithCaches(from: dormant, protection: .none, turnCaches: [:])
        sources[299].transcript = AgentTranscriptCompactor.compact(dormant)
        XCTAssertTrue(sources[299].transcript.allActivities.isEmpty)
        let dormantInputs = dormantOldCache.updatedTurnCaches.values.flatMap(\.workingBlocks).flatMap(\.displaySummaryInputs)
        XCTAssertEqual(dormantInputs.flatMap(\.rows).count, 400)
        XCTAssertEqual(dormantInputs.flatMap(\.rows).reduce(0) { $0 + ($1.narration?.utf8.count ?? 0) }, 1968)
        fixture.host.candidates = candidates
        for candidate in candidates {
            fixture.host.runFacts[candidate.sessionID] = .zero
        }
        let links = [(0, 6), (0, 7), (1, 6), (1, 8), (2, 7), (2, 9), (3, 8), (4, 9), (5, 6), (5, 7)]
        for (observer, target) in links {
            guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: candidates[observer].domainEndpoint, targetEndpoint: candidates[target].domainEndpoint) else { return XCTFail("scale link failed") }
        }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleTargetPublications()
        let setup = started.duration(to: .now)
        let fullReads = fixture.host.candidateReadCount
        let visits = fixture.host.boundedCandidateVisits
        let observers = Set(candidates.prefix(6).map(\.sessionID))
        let store = AgentSessionLinkOutboundPromptClaimStore()
        // Isolate synchronous production-reducer cost using the real integrated bridge samples.
        // The whole indexed refresh awaits authority per linked target, so its wall duration is
        // retained separately and must not be mislabeled synchronous actor work.
        var capturedSamples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { capturedSamples.append($0) }
        await fixture.bridge.test_refreshStatus(sessionIDs: observers)
        func exactSamples(_ inventory: AgentSessionLinkPromptInventory) throws -> [AgentSessionLinkPassiveStatusNotices.Sample] {
            try inventory.items.map { item in
                try XCTUnwrap(capturedSamples.last(where: { $0.reference == item.reference }))
            }
        }
        var timingReducers: [AgentSessionLinkPassiveStatusNotices] = []
        for observer in candidates.prefix(6) {
            let inventory = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observer.domainEndpoint])
            var reducer = AgentSessionLinkPassiveStatusNotices(observerEndpoint: observer.domainEndpoint)
            try reducer.enable(samples: exactSamples(inventory), linkSetRevision: inventory.linkSetRevision, observedAt: .distantPast)
            timingReducers.append(reducer)
        }
        var claimMS: [Double] = [], receiptMS: [Double] = [], sealMS: [Double] = [], displayMS: [Double] = [], frameMS: [Double] = [], refreshWallMS: [Double] = [], reducerMS: [Double] = []
        var physicalDispatches = 0
        var warmClaimMS: [Double] = []
        func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        for iteration in 0 ..< 64 {
            capturedSamples.removeAll(keepingCapacity: true)
            let index = 6 + iteration % 4
            let source = sources[index]
            let candidate = candidates[index]
            source.runState = .running
            source.installRunID(UUID())
            let owner = source.beginRunAttempt(source: "quiet-scale")
            source.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: UUID(), routineQuietCheckIn: true, alreadyAcquired: false)
            if iteration % 8 == 0 { source.noteAcceptedTaskInput() }
            let sealStart = ContinuousClock.now
            source.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
            sealMS.append(milliseconds(sealStart.duration(to: .now)))
            // Commit the same sealed owner through the real terminal barrier. No second classification.
            _ = await AgentRunTerminalCommitBarrier().commit(.init(
                binding: replay.hooks.bindTerminalSession(source), ownership: owner, expectedRunID: source.runID,
                terminalState: .completed, source: "quiet-scale", attachmentDisposition: .deleteFiles,
                finalizeNonCodexUsage: false, supportsFollowUp: false, notifyTurnComplete: true, classifiesQuietCheckIn: true
            ))
            fixture.host.runFacts[candidate.sessionID] = source.quietLedger.facts
            let frameStart = ContinuousClock.now
            fixture.host.fireObservation(for: candidate.sessionID)
            frameMS.append(milliseconds(frameStart.duration(to: .now)))
            await fixture.bridge.test_settleTargetPublications()
            let refreshStart = ContinuousClock.now
            await fixture.bridge.test_refreshStatus(sessionIDs: observers)
            // Includes actor hops/queueing, so this is a conservative wall measurement, NOT a
            // claim that await duration is synchronous MainActor work or provider latency.
            refreshWallMS.append(milliseconds(refreshStart.duration(to: .now)))
            for (observerIndex, observer) in candidates.prefix(6).enumerated() {
                let snapshot = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint])
                XCTAssertLessThanOrEqual(snapshot.entries.count, 16)
                let inventory = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observer.domainEndpoint])
                let samples = try exactSamples(inventory)
                let reducerStart = ContinuousClock.now
                timingReducers[observerIndex].reconcile(samples: samples, linkSetRevision: inventory.linkSetRevision, deliverable: true, observedAt: .distantPast)
                let timedSnapshot = timingReducers[observerIndex].snapshot
                reducerMS.append(milliseconds(reducerStart.duration(to: .now)))
                XCTAssertLessThanOrEqual(timedSnapshot.entries.count, inventory.items.count)
                guard snapshot.entries.contains(where: \.isRoutineWakeEligible) else { continue }
                let claimStart = ContinuousClock.now
                let claim = try XCTUnwrap(store.claim(
                    dispatchID: .autoWake(wakeID: UUID()), epoch: .init(endpoint: observer.domainEndpoint, allowsSupplement: true, providerContext: .claudeCode),
                    inventory: inventory, passiveNotices: snapshot, routineQuietMode: .selfNoopTool, render: AgentSessionLinkPrompts.rendered
                ))
                claimMS.append(milliseconds(claimStart.duration(to: .now)))
                XCTAssertLessThanOrEqual(claim.fragment.utf8.count, 24 * 1024)
                if warmClaimMS.isEmpty {
                    // Separate warm-render qualification from the small-N integrated samples:
                    // 200 UNIQUE, unaccepted claims render the SAME actually owed full envelope.
                    // This is not a same-ID cache-hit benchmark or 200 invented provider calls.
                    let epoch = AgentSessionLinkPromptEpoch(endpoint: observer.domainEndpoint, allowsSupplement: true, providerContext: .claudeCode)
                    var renderCalls = 0
                    for _ in 0 ..< 200 {
                        // A fresh store excludes the existing shared rendered-fingerprint cache,
                        // not merely the same-dispatch claim cache. Count REAL renderer calls.
                        let warmStore = AgentSessionLinkOutboundPromptClaimStore()
                        let start = ContinuousClock.now
                        let warm = warmStore.claim(dispatchID: .autoWake(wakeID: UUID()), epoch: epoch, inventory: inventory, passiveNotices: snapshot, routineQuietMode: .selfNoopTool, render: { request in
                            renderCalls += 1
                            return AgentSessionLinkPrompts.rendered(request)
                        })
                        warmClaimMS.append(milliseconds(start.duration(to: .now)))
                        XCTAssertEqual(warm?.fragment, claim.fragment)
                        XCTAssertEqual(warm?.passive?.receipt, claim.passive?.receipt)
                    }
                    XCTAssertEqual(renderCalls, 200)
                }
                // This bounded fake transport accepts exactly the immutable chosen envelope.
                physicalDispatches += 1
                let receiptStart = ContinuousClock.now
                store.accept(claim)
                try fixture.bridge.applyPassiveMonitorNoticeReceipt(XCTUnwrap(claim.passive?.receipt), observerEndpoint: observer.domainEndpoint)
                receiptMS.append(milliseconds(receiptStart.duration(to: .now)))
            }
            let materialized = AgentTranscriptProjectionBuilder.build(from: AgentTranscriptIO.buildTranscript(from: source.items, compact: false))
            let presentation = AgentTranscriptPresentationSnapshot(revision: iteration, visibleBlocks: materialized.workingBlocks, workingBlocks: materialized.workingBlocks, visibleRows: materialized.workingRows, workingRows: materialized.workingRows, rowAnchorIndex: materialized.rowAnchorIndex, anchorBlockIndex: materialized.anchorBlockIndex)
            let displayStart = ContinuousClock.now
            _ = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation, archivedBlocks: [], hiddenSourceIDs: source.quietLedger.hiddenSourceIDs)
            displayMS.append(milliseconds(displayStart.duration(to: .now)))
        }
        XCTAssertEqual(fixture.host.candidateReadCount, fullReads, "No discovery scans of 300 chats/34 windows on critical work")
        XCTAssertLessThanOrEqual(fixture.host.boundedCandidateVisits - visits, 64 * 150, "Indexed live-link fanout, not topology-sized work")
        fixture.bridge.test_onPassiveSample = nil
        let pubs = fixture.host.passiveNoticePublicationCount
        let snapshot = fixture.host.publishedPassiveNoticesByEndpoint
        let sequences = candidates[6 ..< 10].map { fixture.bridge.test_sourcePublicationSequence(for: $0.sessionID) }
        for _ in 0 ..< 32 {
            for target in candidates[6 ..< 10] {
                fixture.host.fireObservation(for: target.sessionID)
            }
            await fixture.bridge.test_settleTargetPublications()
            await fixture.bridge.test_refreshStatus(sessionIDs: observers)
        }
        XCTAssertEqual(fixture.host.candidateReadCount, fullReads, "Unchanged passes also perform zero discovery scans")
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, pubs)
        XCTAssertEqual(fixture.host.publishedPassiveNoticesByEndpoint, snapshot)
        XCTAssertEqual(candidates[6 ..< 10].map { fixture.bridge.test_sourcePublicationSequence(for: $0.sessionID) }, sequences)
        XCTAssertGreaterThan(physicalDispatches, 0)
        func percentile(_ values: [Double]) -> Double {
            values.sorted()[min(values.count - 1, Int(Double(values.count) * 0.99))]
        }
        print("QUIET_C5_SCALE chats=300 windows=34 links=10 observers=6 samples=64 setupMS=\(milliseconds(setup)) totalMS=\(milliseconds(started.duration(to: .now))) criticalDiscoveryScans=0 candidateVisits=\(fixture.host.boundedCandidateVisits - visits) physicalFakeAccepted=\(physicalDispatches) claimSamples=\(claimMS.count) warmFullRenderSamples=\(warmClaimMS.count) warmFullRenderP99MS=\(percentile(warmClaimMS)) warmFullRenderMaxMS=\(warmClaimMS.max()!) frameCaptureP99MS=\(percentile(frameMS)) synchronousReducerReplaySamples=\(reducerMS.count) synchronousReducerReplayP99MS=\(percentile(reducerMS)) indexedRefreshWallP99MS=\(percentile(refreshWallMS)) claimP99MS=\(percentile(claimMS)) receiptP99MS=\(percentile(receiptMS)) directSealP99MS=\(percentile(sealMS)) pureDisplayP99MS=\(percentile(displayMS)) displayMaxMS=\(displayMS.max()!) dormantHelperRows=400 dormantNarrationUTF8=1968 dormantRawPayloadFields=0")
        print("QUIET_C5_CLAIM_TIMING integratedMS=\(claimMS) warmFullRenderMS=\(warmClaimMS)")
        withExtendedLifetime(dormantOldCache) {}
    }
}

/// W0(d) local feasibility recorder only. It observes real authority loop visits; it is not a
/// product metric, a benchmark registry, an authority cache or an input to any decision.
private final class W0dScanRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var measurements: [DomainAgentSessionLinkAuthority.TestScanMeasurement] = []

    func append(_ value: DomainAgentSessionLinkAuthority.TestScanMeasurement) {
        lock.withLock { measurements.append(value) }
    }

    func take() -> [DomainAgentSessionLinkAuthority.TestScanMeasurement] {
        lock.withLock {
            defer { measurements.removeAll(keepingCapacity: true) }
            return measurements
        }
    }
}

extension AgentSessionLinkRuntimeBridgeTests {
    func testW0dReciprocalRealGrantsPreserveFrozenDebtAttentionAndNonpropagatingQuietPairs() async throws {
        let fixture = makeFixture()
        fixture.host.runFacts[fixture.observer.sessionID] = .zero
        fixture.host.runFacts[fixture.target.sessionID] = .zero
        guard case .added = await addLink(fixture) else { return XCTFail("first grant") }
        guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: fixture.target.domainEndpoint, targetEndpoint: fixture.observer.domainEndpoint) else { return XCTFail("reciprocal grant") }
        fixture.bridge.test_startChangeFeed()
        func snapshot(_ observer: AgentSessionLinkEndpointCandidate) throws -> AgentSessionLinkPassiveStatusNotices.Snapshot {
            try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint])
        }
        func publish(_ source: AgentSessionLinkEndpointCandidate, status: DomainAgentSessionLinkStatus, facts: AgentRunQuietFacts?) async {
            let expectedStatus: AgentSessionLinkPassiveStatusNotices.Status = switch status {
            case .idle: .idle
            case .running: .running
            case .awaitingUser: .waiting
            }
            let applied = expectation(description: "actual directional publication applied")
            applied.assertForOverFulfill = false
            fixture.bridge.test_onPassiveSample = { sample in
                if sample.targetEndpoint == source.domainEndpoint,
                   sample.status == expectedStatus, sample.runFacts == facts { applied.fulfill() }
            }
            fixture.host.runFacts[source.sessionID] = facts
            fixture.host.snapshotOverrides[source.sessionID] = .init(
                sessionID: source.sessionID, displayName: source.displayName, providerDisplayName: source.providerDisplayName,
                status: status, board: .empty, idleForSend: status == .idle, pendingInteractionKind: nil,
                latestVisibleAssistantPreview: "unchanged", visibleRowCount: 2, lastActivityAt: .distantPast
            )
            fixture.host.fireObservation(for: source.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            await fulfillment(of: [applied], timeout: 5)
            fixture.bridge.test_onPassiveSample = nil
        }
        await publish(fixture.target, status: .idle, facts: .init(settledThrough: 1, ordinaryThrough: 1))
        let ordinary = try snapshot(fixture.observer)
        let frozen = AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: ordinary)
        let failureIdentity = ordinary.wakeEligibilityFingerprint
        let attention = await fixture.bridge.requestAttention(targetEndpoint: fixture.target.domainEndpoint, observerSessionID: fixture.observer.sessionID)
        XCTAssertEqual(attention, .accepted(hasWaitingOn: false))
        for (source, observer) in [(fixture.target, fixture.observer), (fixture.observer, fixture.target)] {
            let opening: AgentRunQuietFacts = source.sessionID == fixture.target.sessionID ? .init(settledThrough: 1, ordinaryThrough: 1)! : .zero
            let closing: AgentRunQuietFacts = source.sessionID == fixture.target.sessionID ? .init(settledThrough: 2, ordinaryThrough: 1)! : .init(settledThrough: 1, ordinaryThrough: 0)!
            await publish(source, status: .running, facts: opening)
            if observer.sessionID == fixture.target.sessionID {
                XCTAssertTrue(try snapshot(observer).entries.isEmpty, "idle→running is not independently admitting")
            }
            await publish(source, status: .idle, facts: closing)
        }
        let quiet = try snapshot(fixture.observer)
        XCTAssertEqual(quiet.entries.first?.ordinaryThrough, 1)
        XCTAssertEqual(quiet.attentionRequests.count, 1)
        XCTAssertEqual(quiet.entries.first?.edgeSequence, ordinary.entries.first?.edgeSequence, "quiet does not reset failed occurrence identity")
        // Compare the status component without pretending purposeful attention is the old batch.
        XCTAssertEqual(quiet.wakeEligibilityFingerprint.edges, failureIdentity.edges)
        XCTAssertTrue(try snapshot(fixture.target).entries.isEmpty)
        await publish(fixture.target, status: .running, facts: .init(settledThrough: 2, ordinaryThrough: 1))
        fixture.bridge.applyPassiveMonitorNoticeReceipt(frozen, observerEndpoint: fixture.observer.domainEndpoint)
        XCTAssertEqual(try snapshot(fixture.observer).attentionRequests.count, 1, "old status acceptance cannot pay separate attention")
        await publish(fixture.target, status: .idle, facts: .init(settledThrough: 3, ordinaryThrough: 3))
        fixture.bridge.applyPassiveMonitorNoticeReceipt(frozen, observerEndpoint: fixture.observer.domainEndpoint)
        XCTAssertEqual(try snapshot(fixture.observer).entries.first?.ordinaryThrough, 3, "old cutoff cannot pay newer ordinary close")
        let correct = try AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: snapshot(fixture.observer))
        fixture.bridge.applyPassiveMonitorNoticeReceipt(correct, observerEndpoint: fixture.observer.domainEndpoint)
        XCTAssertFalse(try snapshot(fixture.observer).hasDeliverableContent)
        for _ in 0 ..< 4 {
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, fixture.target.sessionID])
        }
        XCTAssertFalse(try snapshot(fixture.observer).hasDeliverableContent)
        XCTAssertFalse(try snapshot(fixture.target).hasDeliverableContent)
        print("W0D_RECIPROCAL directionalGrants=2 quietPairs=2 oldCutoffCannotPayNewOrdinary=true independentAttention=true finalQueues=0")
    }

    /// Local, opt-in Debug feasibility evidence, not a provider latency or production benchmark.
    /// Same affected inbound observers at both link sizes; the extra 90 links are unrelated.
    func testW0dMeasuredInheritedScansAtTenAndHundredDirectionalLinks() async throws {
        let fixture = makeFixture()
        let replay = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
        let sources = (0 ..< 300).map { _ in replay.makeSession(agent: .codexExec) }
        let candidates = sources.enumerated().map { index, source in
            makeCandidate(windowID: index % 3 + 1, tabID: source.tabID, displayName: "Task \(index)")
        }
        for (source, candidate) in zip(sources, candidates) {
            source.testInstallPersistentSessionBinding(sessionID: candidate.sessionID)
            source.appendItem(.user("retained request"))
            source.appendItem(.assistant("retained response"))
        }
        fixture.host.candidates = candidates
        for candidate in candidates {
            fixture.host.runFacts[candidate.sessionID] = .zero
        }
        let links = [(0, 6), (0, 7), (1, 6), (1, 8), (2, 7), (2, 9), (3, 8), (4, 9), (5, 6), (5, 7)]
        for (observer, target) in links {
            guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: candidates[observer].domainEndpoint, targetEndpoint: candidates[target].domainEndpoint) else { return XCTFail("measurement grant") }
        }
        let recorder = W0dScanRecorder()
        func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        func stats(_ values: [Double]) -> [String: Double] {
            let sorted = values.sorted()
            return ["median": sorted[sorted.count / 2], "p95": sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1], "max": sorted.last!]
        }
        for linkCount in [10, 100] {
            if linkCount == 100 {
                for index in 0 ..< 90 {
                    // All outside the six affected overseers and four measured targets.
                    guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: candidates[30 + index % 6].domainEndpoint, targetEndpoint: candidates[50 + index / 6].domainEndpoint) else { return XCTFail("unrelated measurement grant") }
                }
            }
            await fixture.bridge.test_settleProjections()
            await fixture.bridge.test_settleTargetPublications()
            try await settleMonitorRefreshWithinBudget(fixture.bridge)
            let inventory = await fixture.authority.snapshot()
            XCTAssertEqual(inventory.activeLinkCount, linkCount)
            let discovery = fixture.host.candidateReadCount
            let sourceReads = fixture.host.observationSnapshotCalls.values.reduce(0, +)
            var fanout: [Double] = [], scans: [Double] = [], total: [Double] = []
            var visits: [Int] = [], applied: [Int] = [], warmup = 8
            var sampleCount = 0
            fixture.bridge.test_onPassiveSample = { _ in sampleCount += 1 }
            var currentFanout: Duration?
            fixture.bridge.test_onFactsFanout = { currentFanout = $0 }
            await fixture.authority.test_observeScans { recorder.append($0) }
            for iteration in 0 ..< 72 {
                _ = recorder.take()
                sampleCount = 0
                currentFanout = nil
                let start = ContinuousClock.now
                let targetIndex = 6 + iteration % 4
                let source = sources[targetIndex]
                let target = candidates[targetIndex]
                source.runState = .running
                source.installRunID(UUID())
                let owner = source.beginRunAttempt(source: "W0(d) measured host wake")
                source.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: UUID(), routineQuietCheckIn: true, alreadyAcquired: false)
                // An ordinary control every fourth wake exercises actual claim/receipt work too.
                if iteration % 4 == 0 { source.noteAcceptedTaskInput() }
                _ = await AgentRunTerminalCommitBarrier().commit(.init(
                    binding: replay.hooks.bindTerminalSession(source), ownership: owner, expectedRunID: source.runID,
                    terminalState: .completed, source: "W0(d) measured close", attachmentDisposition: .deleteFiles,
                    finalizeNonCodexUsage: false, supportsFollowUp: false, notifyTurnComplete: true, classifiesQuietCheckIn: true
                ))
                fixture.host.runFacts[target.sessionID] = source.quietLedger.facts
                fixture.host.fireObservation(for: target.sessionID)
                await fixture.bridge.test_settleTargetPublications() // actual directional fanout, no manual refresh
                for observer in candidates.prefix(6) {
                    let snapshot = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint])
                    guard snapshot.entries.contains(where: \.isRoutineWakeEligible) else { continue }
                    let store = AgentSessionLinkOutboundPromptClaimStore()
                    let inventory = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observer.domainEndpoint])
                    let claim = try XCTUnwrap(store.claim(
                        dispatchID: .autoWake(wakeID: UUID()), epoch: .init(endpoint: observer.domainEndpoint, allowsSupplement: true, providerContext: .claudeCode),
                        inventory: inventory, passiveNotices: snapshot, routineQuietMode: .selfNoopTool, render: AgentSessionLinkPrompts.rendered
                    ))
                    store.accept(claim) // deterministic transport accepts the immutable actual batch
                    try fixture.bridge.applyPassiveMonitorNoticeReceipt(XCTUnwrap(claim.passive?.receipt), observerEndpoint: observer.domainEndpoint)
                }
                let elapsed = milliseconds(start.duration(to: .now))
                let measured = recorder.take()
                let scanMS = measured.reduce(0.0) { $0 + milliseconds($1.elapsed) }
                let recordVisits = measured.reduce(0) { $0 + $1.recordVisits }
                let measuredFanout = try XCTUnwrap(currentFanout)
                XCTAssertEqual(measured.count, 2, "one inherited inbound scan and one presentation pass")
                XCTAssertEqual(recordVisits, linkCount * 2)
                let affectedObservers = Set(links.filter { $0.1 == targetIndex }.map(\.0))
                let affectedUnits = links.count(where: { affectedObservers.contains($0.0) })
                XCTAssertEqual(sampleCount, affectedUnits, "reduction visits only affected observers' outbound units")
                if warmup > 0 { warmup -= 1
                    continue
                }
                fanout.append(milliseconds(measuredFanout))
                scans.append(scanMS)
                total.append(elapsed)
                visits.append(recordVisits)
                applied.append(sampleCount)
            }
            await fixture.authority.test_observeScans(nil)
            fixture.bridge.test_onFactsFanout = nil
            fixture.bridge.test_onPassiveSample = nil
            XCTAssertEqual(fixture.host.candidateReadCount, discovery, "no hot all-chat discovery")
            XCTAssertEqual(fixture.host.observationSnapshotCalls.values.reduce(0, +) - sourceReads, 72, "one exact producer frame per wake, independent of unrelated chats/links")
            let scanSum = scans.reduce(0, +)
            let fanoutSum = fanout.reduce(0, +)
            let wakeSum = total.reduce(0, +)
            let report: [String: Any] = [
                "links": linkCount, "chatOwners": 300, "windows": 3, "overseers": 6, "samples": fanout.count, "warmup": 8,
                "fanoutWallMS": stats(fanout), "authorityScanMS": stats(scans), "hostFakeWakeMS": stats(total),
                "authorityVisitCounts": visits, "affectedSampleCounts": applied,
                "scanShareOfHostFakeWake": scanSum / wakeSum,
                "fanoutShareOfHostFakeWake": fanoutSum / wakeSum,
                "rawFanoutWallMS": fanout, "rawAuthorityScanMS": scans, "rawHostFakeWakeMS": total
            ]
            let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            print("W0D_SCAN_FEASIBILITY " + String(decoding: data, as: UTF8.self))
        }
    }
}
