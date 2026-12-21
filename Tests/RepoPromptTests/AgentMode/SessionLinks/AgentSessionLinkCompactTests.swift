import Combine
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

@MainActor
final class TestLinkExecutionCommands: AgentSessionLinkExecutionCommands {
    let input: AgentSessionProviderInputRuntime
    private let workspaceIDValue: UUID?
    private let isAvailableCheck: @MainActor () -> Bool
    private let inputWorkspaceHandler: (@MainActor (AgentTabSession, AgentSessionRuntimeStore.Command?) async throws -> AgentSessionProviderInputRuntime.WorkspaceSource?)?
    private let initialThreadInputHandler: (@MainActor (AgentTabSession, AgentSessionRuntimeStore.Command?) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput?)?
    private let startHandler: @MainActor (
        AgentSessionRuntimeStore.Command,
        String,
        [AgentFileAttachment],
        AgentDirectRunStartOptions,
        AgentRunStartOutcomeRecorder?,
        AgentProviderSwitchSendPreparation?
    ) async -> CodexAgentModeCoordinator.NativeSendOutcome?
    private let managedInputEnvironmentHandler: (@MainActor (AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment?)?

    init(
        scope: AgentSessionRuntimeStore.Scope,
        workspaceID: UUID?,
        isAvailable: @escaping @MainActor () -> Bool = { true },
        inputWorkspace: (@MainActor (AgentTabSession, AgentSessionRuntimeStore.Command?) async throws -> AgentSessionProviderInputRuntime.WorkspaceSource?)? = nil,
        initialThreadInput: (@MainActor (AgentTabSession, AgentSessionRuntimeStore.Command?) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput?)? = nil,
        managedInputEnvironment: (@MainActor (AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment?)? = nil,
        start: @escaping @MainActor (
            AgentSessionRuntimeStore.Command,
            String,
            [AgentFileAttachment],
            AgentDirectRunStartOptions,
            AgentRunStartOutcomeRecorder?,
            AgentProviderSwitchSendPreparation?
        ) async -> CodexAgentModeCoordinator.NativeSendOutcome?
    ) {
        input = scope.providerInput(skillCatalog: AgentSkillCatalog(), perfRecorder: NoopAgentModePerfRecorder())
        workspaceIDValue = workspaceID
        isAvailableCheck = isAvailable
        inputWorkspaceHandler = inputWorkspace
        initialThreadInputHandler = initialThreadInput
        managedInputEnvironmentHandler = managedInputEnvironment
        startHandler = start
    }

    func isAvailable() -> Bool {
        isAvailableCheck()
    }

    func modelAvailability() -> AgentModelCatalog.AvailabilityContext? {
        .init()
    }

    func workspaceID(_: AgentTabSession) -> UUID? {
        workspaceIDValue
    }

    func inputWorkspace(
        _ session: AgentTabSession,
        _ command: AgentSessionRuntimeStore.Command?
    ) async throws -> AgentSessionProviderInputRuntime.WorkspaceSource? {
        try await inputWorkspaceHandler?(session, command)
    }

    func initialThreadInput(
        _ session: AgentTabSession,
        _ command: AgentSessionRuntimeStore.Command?
    ) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput? {
        try await initialThreadInputHandler?(session, command)
    }

    func start(
        _ command: AgentSessionRuntimeStore.Command,
        _ initialMessage: String,
        _ attachments: [AgentFileAttachment],
        _ directStartOptions: AgentDirectRunStartOptions,
        _ startOutcome: AgentRunStartOutcomeRecorder?,
        _ providerSwitchPreparation: AgentProviderSwitchSendPreparation?
    ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
        await startHandler(
            command,
            initialMessage,
            attachments,
            directStartOptions,
            startOutcome,
            providerSwitchPreparation
        )
    }

    func managedInputEnvironment(_ session: AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment? {
        managedInputEnvironmentHandler?(session)
    }
}

/// Live-view-model coverage for the overseer `compact` transaction.
///
/// Compaction reuses the send contract — the same readiness gate, composer claim, commit fence, and
/// durable-before-dispatch ordering — and differs only in what it records and dispatches: an
/// attributed `.system` request row and a RepoPrompt-constructed native command instead of a user
/// row and an envelope.
@MainActor
final class AgentSessionLinkCompactTransactionTests: XCTestCase {
    private struct Fixture {
        let viewModel: AgentModeViewModel
        let manager: WorkspaceManagerViewModel
        let tabID: UUID
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
        let events: LiveSendEventLog
        let claude: CompactRecordingNativeController
        let codexRecorder: LifecycleRecorder
        let driftHook: AgentSessionLinkSendTransactionLiveTests.LiveSendDriftHook
        let managesCodexTooling: Bool
    }

    @MainActor
    private final class FirstSaveGate {
        private var entered = false
        private var enteredWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func pause() async {
            entered = true
            enteredWaiter?.resume()
            enteredWaiter = nil
            await withCheckedContinuation { releaseWaiter = $0 }
        }

        func waitUntilEntered() async {
            if entered { return }
            await withCheckedContinuation { enteredWaiter = $0 }
        }

        func release() {
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    private var retainedViewModels: [AgentModeViewModel] = []

    override func tearDown() {
        retainedViewModels.removeAll()
        super.tearDown()
    }

    private func makeFixture(
        agent: AgentProviderKind = .claudeCode,
        providerConversation: Bool = true,
        shouldManageCodexTooling: Bool = false,
        codexResumeGate: TestReleaseFence? = nil,
        saverBehavior: LiveSendEventLog.SaverBehavior = .succeed,
        storagePath: URL? = nil,
        firstSaveGate: FirstSaveGate? = nil,
        secondSaveGate: FirstSaveGate? = nil,
        codexStallWatchdogProbeThreshold: TimeInterval? = nil,
        codexStallWatchdogRecoveryThreshold: TimeInterval? = nil,
        codexStallWatchdogPollIntervalNanos: UInt64? = nil,
        codexSnapshotLatestTurnStatus: CodexNativeSessionController.TurnStatus? = nil
    ) throws -> Fixture {
        // These fixtures persist provider model pins without launching the app bootstrap.
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let events = LiveSendEventLog()
        let driftHook = AgentSessionLinkSendTransactionLiveTests.LiveSendDriftHook()
        let claude = CompactRecordingNativeController()
        let codexRecorder = LifecycleRecorder()
        let tabID = UUID()
        let fileManager = WorkspaceFilesViewModel()
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        let prompt = PromptViewModel(
            fileManager: fileManager,
            apiSettingsViewModel: apiSettings,
            windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        let manager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = WorkspaceModel(
            name: "Overseer compaction",
            repoPaths: [],
            customStoragePath: storagePath,
            ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID)],
            activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace

        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            shouldManageCodexTooling: shouldManageCodexTooling,
            codexControllerFactory: { _, _, _, _, _, _ in
                events.record(.providerControllerCreated)
                return LifecycleNoopCodexController(
                    recorder: codexRecorder,
                    resumeGate: codexResumeGate,
                    snapshotLatestTurnStatus: codexSnapshotLatestTurnStatus
                )
            },
            claudeControllerFactory: { _, _, _, _ in
                events.record(.providerControllerCreated)
                return claude
            },
            connectionPolicyInstaller: { clientName, windowID, restrictedTools, oneShot, reason, ttl, tabID, runID, additionalTools, purpose, taskLabelKind, allowsExternalControl, requiresExpectedPID in
                guard shouldManageCodexTooling else { return }
                await ServerNetworkManager.shared.installClientConnectionPolicy(
                    for: clientName, windowID: windowID, restrictedTools: restrictedTools,
                    oneShot: oneShot, reason: reason, ttl: ttl, tabID: tabID, runID: runID,
                    additionalTools: additionalTools, purpose: purpose, taskLabelKind: taskLabelKind,
                    allowsAgentExternalControlTools: allowsExternalControl,
                    requiresExpectedAgentPID: requiresExpectedPID
                )
            },
            mcpServerEnabler: { true },
            testCodexStallWatchdogPollIntervalNanos: codexStallWatchdogPollIntervalNanos,
            testCodexStallWatchdogProbeThreshold: codexStallWatchdogProbeThreshold,
            testCodexStallWatchdogRecoveryThreshold: codexStallWatchdogRecoveryThreshold
        )
        retainedViewModels.append(viewModel)
        // This fixture explicitly owns an empty MCP execution set.
        viewModel.linkExecutionRuntime.activeMCPToolProbe = { _ in false }
        viewModel.workspaceManager = manager
        viewModel.test_setCurrentTabIDOverride(tabID)
        viewModel.test_setAgentSessionSaver { agentSession, _, _ in
            let saveIndex = events.recordSave(items: agentSession.toLiveItems())
            if saveIndex == 0 {
                driftHook.duringDeliveryFlush?()
                await firstSaveGate?.pause()
            } else if saveIndex == 1 {
                await secondSaveGate?.pause()
            }
            switch saverBehavior {
            case .succeed:
                break
            case .fail:
                throw LiveSendEventLog.SaveFailure()
            case .failFirst:
                if saveIndex == 0 { throw LiveSendEventLog.SaveFailure() }
            }
            return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID().uuidString).json")
        }

        let session = viewModel.session(for: tabID)
        session.selectedAgent = agent
        session.hasLoadedPersistedState = true
        if providerConversation {
            session.providerSessionID = "provider-conversation"
            session.codexConversationID = "codex-thread"
        }
        // This transaction starts from an existing restored session, not an unfinished allocation.
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        XCTAssertNotNil(session.operationAdmissionFailureMessage)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.operationAdmissionFailureMessage == nil ? session : nil,
            "The restored fixture must admit operations before exercising transaction gates"
        )
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: "Build API",
            isWindowClosing: false
        ))
        if shouldManageCodexTooling {
            addTeardownBlock { @MainActor in
                let runID = session.runID
                await viewModel.test_codexCoordinator.shutdownCodexSession(session)
                if let runID, let clientName = AgentProviderKind.codexExec.mcpClientNameHint {
                    await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                        for: clientName, windowID: 1, runID: runID
                    )
                    await MCPRoutingWaiter.shared.cleanup(runID: runID)
                }
                _ = manager
            }
        }
        return Fixture(
            viewModel: viewModel,
            manager: manager,
            tabID: tabID,
            session: session,
            candidate: candidate,
            events: events,
            claude: claude,
            codexRecorder: codexRecorder,
            driftHook: driftHook,
            managesCodexTooling: shouldManageCodexTooling
        )
    }

    private static let observerEndpoint = DomainAgentSessionLinkEndpointIdentity(
        windowID: 2,
        workspaceID: UUID(),
        tabID: UUID(),
        sessionID: UUID(),
        persistentBindingGeneration: UUID(),
        bindingTransitionGeneration: 1
    )

    private static let liveLiveness = AgentSessionLinkSendLiveness(
        observerEndpointIsLive: true,
        targetEndpointIsLive: true,
        targetWindowIsClosing: false
    )

    private let request = AgentSessionLinkCompactRequest(
        linkID: UUID(),
        linkGeneration: 1,
        observerEndpoint: AgentSessionLinkCompactTransactionTests.observerEndpoint,
        observerDisplayName: "Planning"
    )

    private func compact(
        _ fixture: Fixture,
        liveness: @escaping AgentSessionLinkSendLivenessProbe = { liveLiveness },
        commit: @escaping @MainActor () async -> AgentSessionLinkSendCommitOutcome = { .committed }
    ) async -> AgentSessionLinkSendTransactionOutcome {
        let routing = fixture.managesCodexTooling ? Task {
            do {
                try await AsyncTestWait.waitUntil("managed compact resume staged", timeout: 4) {
                    fixture.viewModel.test_codexCoordinator.test_hasPendingCodexStart(for: fixture.session)
                }
                if !Task.isCancelled, let runID = fixture.session.runID {
                    await MCPRoutingWaiter.shared.notifyRouted(runID: runID)
                }
            } catch {
                if !Task.isCancelled { XCTFail("Managed compact routing fixture failed: \(error)") }
            }
        } : nil
        let outcome = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformCompact(
            to: fixture.candidate,
            request: request,
            liveness: liveness,
            commitAuthorization: commit
        )
        routing?.cancel()
        await routing?.value
        return outcome
    }

    // MARK: - Support

    func testOnlyClaudeCodeAndCodexWithAProviderConversationAreSupported() async throws {
        for agent in AgentProviderKind.allCases {
            let fixture = try makeFixture(agent: agent)
            let expected: AgentSessionLinkCompactSupport = switch agent {
            case .claudeCode: .claudeCode
            case .codexExec: .codex
            case .devin, .grokBuild, .antigravity:
                // A remembered ACP conversation with no live session yet is retryable, not
                // incapable: one ordinary turn brings the provider session and its command
                // advertisement up.
                .noProviderSession
            default: .notSupported
            }
            let support = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkCompactSupport(for: fixture.session)
            XCTAssertEqual(support, expected, "\(agent)")
        }
        for agent in [AgentProviderKind.claudeCode, .codexExec] {
            let fixture = try makeFixture(agent: agent, providerConversation: false)
            let support = await fixture.viewModel.linkExecutionRuntime.agentSessionLinkCompactSupport(for: fixture.session)
            XCTAssertEqual(
                support,
                .noProviderSession,
                "\(agent) with nothing to compact"
            )
        }
    }

    // MARK: - Claude Code

    func testClaudeCompactionRecordsAnAttributedSystemRowThenSendsTheBareNativeCommand() async throws {
        let fixture = try makeFixture()
        let before = fixture.session.items.count

        let outcome = await compact(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected an accepted compaction, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
        XCTAssertFalse(
            delivery.compactionRunsInBackground,
            "Claude compacts inside the turn it was sent on; there is no background work to cancel"
        )
        XCTAssertEqual(fixture.session.items.count, before + 1)
        let row = try XCTUnwrap(fixture.session.items.last)
        XCTAssertEqual(row.id, delivery.targetItemID)
        XCTAssertEqual(row.kind, .system, "RepoPrompt issued the command, not the target's user")
        XCTAssertEqual(row.text, AgentChatItem.overseerCompactionRequestText)
        XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, request.observerSessionID)
        XCTAssertEqual(row.crossSessionAttribution?.sourceName, "Planning")
        XCTAssertTrue(fixture.session.items.allSatisfy { $0.kind != .user }, "No /compact user row is fabricated")
        XCTAssertTrue(fixture.events.savedItemsContainAttributedRow(id: row.id))
        XCTAssertTrue(fixture.events.saveHappenedBeforeProviderStart())
        // The run is started through the ordinary pipeline; the exact provider bytes are pinned by
        // `AgentSessionLinkCompactClaudeDispatchTests`, which drives the raw lane directly.
        XCTAssertEqual(fixture.session.runState, .running)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt, "The composer claim is released")
    }

    func testAgentSelfOversizeAdmissionReportsEnforcedWindowBasis() async throws {
        let fixture = try makeFixture()
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.noteLimit")
        let endpoint = fixture.candidate.domainEndpoint
        let origin = AgentSelfMCPCallOrigin(endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID)
        let cases: [(Int?, Int, String)] = [
            (1000, 400, "10% of context window at 4 UTF-8 bytes/token"),
            (nil, 65536, "unknown context window fallback")
        ]
        for (window, maximum, basis) in cases {
            fixture.session.contextUsageSnapshot = nil
            if let window {
                fixture.session.contextUsageSnapshot = ContextUsageSnapshot(
                    used: 1, window: window, confidence: .exact, source: .claudeUsageEvent, compactedAt: nil
                )
                fixture.session.noteLiveContextUsageReport(contextUsedTokens: 1, promptTokens: nil, modelContextWindow: window)
            }
            let admission = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
                endpoint: endpoint, origin: origin,
                note: String(repeating: "x", count: maximum + 1), idempotencyKey: "oversized"
            )
            guard case let .noteTooLong(byteCount, enforcedMaximum, enforcedBasis) = admission else {
                return XCTFail("Expected an oversized-note refusal from real VM admission")
            }
            XCTAssertEqual(byteCount, maximum + 1)
            XCTAssertEqual(enforcedMaximum, maximum)
            XCTAssertEqual(enforcedBasis, basis)
            XCTAssertNil(fixture.session.selfCompactState.active)
        }
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    /// No AgentModeViewModel, WindowState or presentation is constructed in this fixture.
    private func runtimeOnlySelfCompact(terminalState: AgentSessionRunState = .failed) throws -> (AgentSessionRuntimeStore.Scope, AgentSessionLinkExecutionRuntime, AgentTabSession, AgentRunTerminalCommitRevision) {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = scope.makeSession(tabID: UUID())
        let workspaceID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        session.installRunID(UUID())
        session.runState = .running
        scope.replaceSessions([session.tabID: session])
        let links = scope.makeLinkExecution(
            routeID: 401,
            commands: TestLinkExecutionCommands(
                scope: scope,
                workspaceID: workspaceID,
                start: { _, _, _, _, _, _ in
                    XCTFail("A refused terminal must not start a provider")
                    return nil
                }
            ),
            diagnostics: NoopAgentSessionLinkCatalogEventSink()
        )
        let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: session.tabID))
        let ownership = session.beginRunAttempt(source: "test.runtimeOnlySelfCompact")
        guard case .scheduled = try links.agentSelfCompactSchedule(
            command: XCTUnwrap(links.admit(endpoint: endpoint)), endpoint: endpoint,
            runID: XCTUnwrap(session.runID), runAttemptID: ownership.attemptID,
            note: "runtime-owned note", idempotencyKey: "runtime-only", support: .claudeCode
        ) else { throw XCTUnwrapError.unexpectedReservation }
        session.runState = terminalState
        _ = session.endRunAttempt(ifCurrent: ownership, source: "test.runtimeOnlySelfCompact.terminal")
        let revision = AgentRunTerminalCommitRevision(
            commitID: UUID(), ownership: ownership, terminalState: terminalState, failureReason: nil,
            expectedRunID: session.runID, sourceItemsRevision: session.sourceItemsRevision,
            assistantDeltaFlushGeneration: session.assistantDeltaFlushGeneration,
            providerDrainGeneration: session.providerTerminalDrainGeneration,
            mcpPublicationEnvelope: nil, successorKind: nil, providerSuccessorID: nil
        )
        return (scope, links, session, revision)
    }

    private enum XCTUnwrapError: Error { case unexpectedReservation }

    func testRuntimeOnlyTerminalCancellationPublishesWithoutPresentation() throws {
        let (scope, links, session, revision) = try runtimeOnlySelfCompact()
        links.agentSelfCompactTerminalSettled(session: session, revision: revision, publication: .accepted(successorEpoch: nil), teardownSettled: { true })
        XCTAssertNil(session.selfCompactState.active)
        XCTAssertEqual(session.selfCompactState.latest?.outcome, .cancelled)
        XCTAssertTrue(session.items.contains { $0.kind == .system && $0.text.contains("cancelled") })
        XCTAssertFalse(links.agentSelfCompactHoldsWakeAcquisition(session))
        withExtendedLifetime(scope) {}
    }

    func testRuntimeOnlyNestedCompletionRejectsConflictingWriterWithoutLegacyAdapter() throws {
        let (scope, links, session, _) = try runtimeOnlySelfCompact()
        defer { withExtendedLifetime(scope) {} }
        XCTAssertNotNil(links.agentSessionLinkObserverEndpoint(tabID: session.tabID))
        session.selfCompactState.active?.phase = .parked
        session.selfCompactState.active?.compactTurnSucceeded = true
        let replica = scope.makeSession(tabID: UUID())
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        replica.installPersistentSessionBinding(.init(tabID: replica.tabID, sessionID: binding.sessionID, workspaceID: binding.workspaceID))
        replica.recordRestorationAuthoritative(.persistedPayloadApplied)
        scope.replaceSessions([session.tabID: session, replica.tabID: replica])
        var state = session.selfCompactState
        XCTAssertFalse(state.cancelStaleParkedNote(for: session), "The local-binding shortcut must not settle this test")
        // The local binding still matches. The nested completion's exact-owner capability must
        // discover the conflicting writer and settle the unattempted note, without a VM callback.
        links.agentSelfCompactSettleStaleParkedNote(session)
        XCTAssertNil(session.selfCompactState.active)
        XCTAssertEqual(session.selfCompactState.latest?.outcome, .cancelled)
        XCTAssertFalse(links.agentSelfCompactBlocksNotificationWake(session))
    }

    func testAggregateSelfCompactJoinRetainsRemovedBeforeRetirementObjectAndExcludesSiblingAcknowledgment() async throws {
        let (scope, links, removed, _) = try runtimeOnlySelfCompact()
        defer { withExtendedLifetime(scope) {} }
        let sibling = AgentTabSession(tabID: UUID())
        scope.replaceSessions([removed.tabID: removed, sibling.tabID: sibling])
        let removedGate = FirstSaveGate()
        let siblingGate = FirstSaveGate()
        let requestID = UUID()
        var removedReturned = false
        let removedTask = Task { @MainActor in
            await removedGate.pause()
            XCTAssertFalse(Task.isCancelled, "Cancelling a drain waiter cannot cancel original IO")
            removedReturned = true
        }
        let siblingTask = Task { @MainActor in await siblingGate.pause() }
        links.trackSelfCompactProducer(removedTask, for: removed, requestID: requestID)
        links.trackSelfCompactProducer(siblingTask, for: sibling, requestID: requestID)
        await removedGate.waitUntilEntered()
        await siblingGate.waitUntilEntered()
        // Removal happens BEFORE the host takes its retirement snapshot. Current sessions cannot
        // rediscover the original producer; only the executor's existing receipt table owns it.
        scope.replaceSessions([sibling.tabID: sibling])
        scope.beginRetirement()
        XCTAssertNil(scope.sessions[removed.tabID])
        XCTAssertTrue(links.hasPendingSelfCompactEffects())
        var resourcesMayRelease = false
        let entered = expectation(description: "aggregate join entered")
        let completed = expectation(description: "aggregate join completed")
        let waiter = Task { @MainActor in
            entered.fulfill()
            await links.drainPendingSelfCompactEffects()
            XCTAssertTrue(removedReturned, "Aggregate acknowledgment requires original removed-object producer exit")
            resourcesMayRelease = true
            completed.fulfill()
        }
        waiter.cancel() // A pre-cancelled waiter must still join actual producers, not acknowledge.
        await fulfillment(of: [entered], timeout: 10)
        XCTAssertFalse(resourcesMayRelease)
        siblingGate.release()
        await links.drainPendingSelfCompactEffects(for: sibling)
        XCTAssertFalse(links.hasPendingSelfCompactEffects(for: sibling))
        XCTAssertTrue(links.hasPendingSelfCompactEffects(for: removed, requestID: requestID))
        XCTAssertTrue(links.hasPendingSelfCompactEffects(), "Shared resources still belong to removed-object IO")
        XCTAssertFalse(removedReturned)
        XCTAssertFalse(resourcesMayRelease)
        removedGate.release()
        await fulfillment(of: [completed], timeout: 10)
        await waiter.value
        XCTAssertTrue(removedReturned)
        XCTAssertTrue(resourcesMayRelease)
        XCTAssertFalse(links.hasPendingSelfCompactEffects())
    }

    func testNativeProducerJoinSurvivesRetirementSupersessionAndCancelledWaiter() async throws {
        for supersede in [false, true] {
            let (scope, links, session, revision) = try runtimeOnlySelfCompact(terminalState: .completed)
            defer { withExtendedLifetime(scope) {} }
            let requestID = try XCTUnwrap(session.selfCompactState.active?.id)
            let noteGate = FirstSaveGate()
            let siblingGate = FirstSaveGate()
            var producerReturns = 0
            var births = 0
            session.selfCompactState.active?.phase = .dispatchingCompact
            let coordinator = AgentSelfCompactNativeCompletionCoordinator(
                host: SessionSelfCompactNativeCompletionTestHost(
                    session: session,
                    isCurrentOwner: { _ in !scope.isRetiring },
                    dispatchNote: { id, admissible in
                        XCTAssertTrue(admissible())
                        session.selfCompactState.active?.phase = .dispatchingNote
                        let dispatch = AgentSelfCompactionDispatchID(requestID: id, stage: .note)
                        XCTAssertTrue(session.selfCompactState.noteWillAttempt(dispatch))
                        await noteGate.pause() // Physical producer deliberately ignores task cancellation.
                        producerReturns += 1
                        if session.selfCompactState.active?.id == id {
                            XCTAssertTrue(session.selfCompactState.noteTransportFailed(dispatch))
                        }
                        return false
                    },
                    producerStarted: { id, task in
                        births += 1
                        links.trackSelfCompactProducer(task, for: session, requestID: id)
                    }
                )
            )
            XCTAssertTrue(coordinator.bindCompact(.init(requestID: requestID, stage: .compact), runID: revision.expectedRunID, runAttemptID: revision.ownership.attemptID))
            coordinator.compactTurnSettled(revision: revision, publication: .accepted(successorEpoch: nil), teardownSettled: { true })
            await noteGate.waitUntilEntered()
            XCTAssertGreaterThanOrEqual(births, 2, "Both the actual native timer and note producer are registered")
            XCTAssertTrue(session.selfCompactState.active?.noteDispatchStarted == true)
            let sibling = AgentTabSession(tabID: UUID())
            let siblingTask = Task { @MainActor in await siblingGate.pause() }
            links.trackSelfCompactProducer(siblingTask, for: sibling, requestID: requestID)
            await siblingGate.waitUntilEntered()
            let replacement = AgentTabSession(tabID: session.tabID)
            XCTAssertFalse(links.hasPendingSelfCompactEffects(for: replacement))

            scope.beginRetirement()
            coordinator.cancelRuntimeWork() // Clears private handles, not original effect receipts.
            let successorID: UUID?
            if supersede {
                session.selfCompactState = AgentSelfCompactState()
                _ = session.selfCompactState.reserve(note: "parked recovery", idempotencyKey: "successor", maximumNoteUTF8Bytes: 1024)
                session.selfCompactState.active?.phase = .parked
                successorID = session.selfCompactState.active?.id
                XCTAssertFalse(links.hasPendingSelfCompactEffects(for: session, requestID: successorID))
            } else {
                successorID = nil
                XCTAssertFalse(session.selfCompactState.releaseForRuntimeTeardown(), "An attempted note remains ambiguous until its sender returns")
            }
            var finalWake = false
            let observation = session.observeMonitorObservationSignal {
                if !links.hasPendingSelfCompactEffects(for: session, requestID: requestID) { finalWake = true }
            }
            defer { observation.cancel() }
            var joined = false
            let entered = expectation(description: "exact producer join entered")
            let completed = expectation(description: "exact producer join completed")
            let waiter = Task { @MainActor in
                entered.fulfill()
                await links.drainPendingSelfCompactEffects(for: session, requestID: requestID)
                XCTAssertEqual(producerReturns, 1, "Waiter cancellation is not producer completion")
                joined = true
                completed.fulfill()
            }
            if supersede { waiter.cancel() } // Also cover cancellation before the join enters.
            await fulfillment(of: [entered], timeout: 10)
            waiter.cancel()
            XCTAssertFalse(joined)
            XCTAssertEqual(producerReturns, 0)
            XCTAssertTrue(links.hasPendingSelfCompactEffects(for: session, requestID: requestID), "Retirement, phase disappearance and cancelled waiter cannot acknowledge original IO")
            noteGate.release()
            await fulfillment(of: [completed], timeout: 10)
            await waiter.value
            XCTAssertEqual(producerReturns, 1)
            XCTAssertFalse(links.hasPendingSelfCompactEffects(for: session))
            XCTAssertTrue(finalWake, "Completion notification follows exact receipt release")
            XCTAssertTrue(links.hasPendingSelfCompactEffects(for: sibling), "Sibling IO neither blocks nor acknowledges this session")
            if supersede {
                XCTAssertEqual(session.selfCompactState.active?.id, successorID)
                XCTAssertEqual(session.selfCompactState.active?.phase, .parked)
            } else {
                XCTAssertEqual(session.selfCompactState.latest?.noteDelivery, .deliveryUnknown)
                XCTAssertNil(session.selfCompactState.active)
            }
            XCTAssertTrue(session.isDirty, "Producer join never acknowledges note durability")
            siblingGate.release()
            await links.drainPendingSelfCompactEffects(for: sibling)
        }
    }

    func testSelfTerminalBoundaryStartsNativeCommandPipelineAfterPersistingFixedRow() async throws {
        let fixture = try makeFixture()
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.origin")
        let reservation = try fixture.viewModel.linkExecutionRuntime.agentSelfCompactSchedule(
            command: XCTUnwrap(fixture.viewModel.linkExecutionRuntime.admit(fixture.candidate)),
            endpoint: fixture.candidate.domainEndpoint,
            runID: runID,
            runAttemptID: ownership.attemptID,
            note: "verbatim private continuation",
            idempotencyKey: "self-compact-integration",
            support: .claudeCode
        )
        guard case .scheduled = reservation else {
            return XCTFail("Expected a correlated self-compaction reservation")
        }
        fixture.session.runState = .completed
        _ = fixture.session.endRunAttempt(ifCurrent: ownership, source: "test.selfCompact.terminal")
        let revision = AgentRunTerminalCommitRevision(
            commitID: UUID(),
            ownership: ownership,
            terminalState: .completed,
            failureReason: nil,
            expectedRunID: runID,
            sourceItemsRevision: fixture.session.sourceItemsRevision,
            assistantDeltaFlushGeneration: fixture.session.assistantDeltaFlushGeneration,
            providerDrainGeneration: fixture.session.providerTerminalDrainGeneration,
            mcpPublicationEnvelope: nil,
            successorKind: nil,
            providerSuccessorID: nil
        )
        fixture.viewModel.linkExecutionRuntime.agentSelfCompactTerminalSettled(
            session: fixture.session,
            revision: revision,
            publication: .accepted(successorEpoch: nil),
            teardownSettled: { true }
        )
        XCTAssertEqual(fixture.session.selfCompactState.active?.phase, .compactDispatchPending)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated), "No inline provider start")

        for _ in 0 ..< 500 {
            if fixture.session.selfCompactState.active?.phase == .awaitingCompactTurn { break }
            await Task.yield()
        }
        // The run-start recorder is pipeline admission, not physical transport acceptance. The
        // raw Claude dispatch suite separately pins the provider-bound bytes to exactly `/compact`.
        XCTAssertEqual(fixture.session.selfCompactState.active?.phase, .awaitingCompactTurn)
        XCTAssertTrue(fixture.session.selfCompactState.active?.compactDispatchStarted == true)
        let row = try XCTUnwrap(fixture.session.items.first {
            $0.kind == .system && $0.text == "Context compaction was requested by this session."
        })
        XCTAssertFalse(row.text.contains("verbatim private continuation"))
        XCTAssertTrue(fixture.events.saveHappenedBeforeProviderStart())
    }

    func testWriterBoundAfterReceiptBeforeDeferredNativeDispatchPreventsProviderStart() async throws {
        let gate = FirstSaveGate()
        let fixture = try makeFixture(secondSaveGate: gate)
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.lateWriter")
        let endpoint = fixture.candidate.domainEndpoint
        let origin = AgentSelfMCPCallOrigin(endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID)
        guard case .scheduled = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: origin, note: "private continuation", idempotencyKey: "late-writer"
        ) else { return XCTFail("Expected a durable scheduled receipt") }

        fixture.session.runState = .completed
        _ = fixture.session.endRunAttempt(ifCurrent: ownership, source: "test.selfCompact.lateWriterTerminal")
        let revision = AgentRunTerminalCommitRevision(
            commitID: UUID(), ownership: ownership, terminalState: .completed,
            failureReason: nil, expectedRunID: runID,
            sourceItemsRevision: fixture.session.sourceItemsRevision,
            assistantDeltaFlushGeneration: fixture.session.assistantDeltaFlushGeneration,
            providerDrainGeneration: fixture.session.providerTerminalDrainGeneration,
            mcpPublicationEnvelope: nil, successorKind: nil, providerSuccessorID: nil
        )
        fixture.viewModel.linkExecutionRuntime.agentSelfCompactTerminalSettled(
            session: fixture.session, revision: revision,
            publication: .accepted(successorEpoch: nil), teardownSettled: { true }
        )
        await gate.waitUntilEntered()
        let links = fixture.viewModel.linkExecutionRuntime
        let requestID = try XCTUnwrap(fixture.session.selfCompactState.active?.id)
        XCTAssertTrue(links.hasPendingSelfCompactEffects(for: fixture.session, requestID: requestID))
        let joinEntered = expectation(description: "scheduler producer join entered")
        let joinCompleted = expectation(description: "scheduler producer joined")
        var joined = false
        let waiter = Task { @MainActor in
            joinEntered.fulfill()
            await links.drainPendingSelfCompactEffects(for: fixture.session, requestID: requestID)
            joined = true
            joinCompleted.fulfill()
        }
        await fulfillment(of: [joinEntered], timeout: 10)
        waiter.cancel()
        XCTAssertFalse(joined)
        XCTAssertTrue(links.hasPendingSelfCompactEffects(for: fixture.session, requestID: requestID))
        let otherTabID = UUID()
        let competing = fixture.viewModel.session(for: otherTabID)
        competing.installPersistentSessionBinding(AgentPersistentSessionBindingIdentity(
            tabID: otherTabID, sessionID: endpoint.sessionID
        ))
        gate.release()
        await fulfillment(of: [joinCompleted], timeout: 10)
        await waiter.value
        XCTAssertFalse(links.hasPendingSelfCompactEffects(for: fixture.session, requestID: requestID))
        for _ in 0 ..< 500 {
            if fixture.session.selfCompactState.active == nil { break }
            await Task.yield()
        }
        XCTAssertNil(fixture.session.selfCompactState.active)
        XCTAssertEqual(fixture.session.selfCompactState.latest?.outcome, .cancelled)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testWindowFreeWriterOrRetirementAfterReceiptPreventsDeferredDispatch() async throws {
        for retires in [false, true] {
            let fixture = try makeFixture()
            let runID = UUID()
            fixture.session.installRunID(runID)
            fixture.session.runState = .running
            let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.runtimeOwnerFence")
            let endpoint = fixture.candidate.domainEndpoint
            let origin = AgentSelfMCPCallOrigin(endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID)
            guard case let .scheduled(attempt) = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
                endpoint: endpoint, origin: origin, note: "preserve continuation", idempotencyKey: "runtime-owner-fence"
            ) else { return XCTFail("Expected an acknowledged reservation") }
            let scope = AgentSessionRuntimeStore.shared.makeScope()
            defer {
                fixture.session.saveDebounceTask?.cancel()
                scope.replaceSessions([:])
            }
            if retires {
                retireRuntime(in: fixture)
                let replay = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
                    endpoint: endpoint, origin: origin, note: "preserve continuation", idempotencyKey: "runtime-owner-fence"
                )
                guard case let .duplicate(id, _) = replay else { return XCTFail("Retirement must not erase an already-acknowledged receipt") }
                XCTAssertEqual(id, attempt.id)
            } else {
                let competing = AgentTabSession(tabID: UUID())
                competing.installPersistentSessionBinding(.init(
                    tabID: competing.tabID, sessionID: endpoint.sessionID, workspaceID: endpoint.workspaceID
                ))
                scope.replaceSessions([competing.tabID: competing])
            }
            fixture.session.runState = .completed
            _ = fixture.session.endRunAttempt(ifCurrent: ownership, source: "test.selfCompact.runtimeOwnerTerminal")
            let revision = AgentRunTerminalCommitRevision(
                commitID: UUID(), ownership: ownership, terminalState: .completed,
                failureReason: nil, expectedRunID: runID,
                sourceItemsRevision: fixture.session.sourceItemsRevision,
                assistantDeltaFlushGeneration: fixture.session.assistantDeltaFlushGeneration,
                providerDrainGeneration: fixture.session.providerTerminalDrainGeneration,
                mcpPublicationEnvelope: nil, successorKind: nil, providerSuccessorID: nil
            )
            fixture.viewModel.linkExecutionRuntime.agentSelfCompactTerminalSettled(
                session: fixture.session, revision: revision,
                publication: .accepted(successorEpoch: nil), teardownSettled: { true }
            )
            try await AsyncTestWait.waitUntil("runtime owner refusal settles deferred compaction", timeout: 3) {
                fixture.session.selfCompactState.active == nil
            }
            XCTAssertEqual(fixture.session.selfCompactState.latest?.outcome, .cancelled)
            XCTAssertEqual(fixture.session.selfCompactState.latest?.recoveryNote, "preserve continuation")
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testSelfMCPAdmissionPersistsExactOriginBeforeReceiptAndReplaysOnlyIdenticalKey() async throws {
        let fixture = try makeFixture()
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.mcp")
        let endpoint = fixture.candidate.domainEndpoint
        let origin = AgentSelfMCPCallOrigin(
            endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID
        )
        fixture.session.isDirty = false // The reservation itself must make the required save necessary.

        let first = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: origin,
            note: "continue exactly", idempotencyKey: "self-mcp-key"
        )
        guard case let .scheduled(attempt) = first else {
            return XCTFail("Expected a durable scheduled receipt")
        }
        XCTAssertEqual(attempt.admittedSupport, .claudeCode)
        XCTAssertTrue(fixture.events.contains(.save), "reservation must persist before receipt")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated), "no inline native dispatch")

        let replay = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: origin,
            note: "continue exactly", idempotencyKey: "self-mcp-key"
        )
        guard case let .duplicate(requestID, status) = replay else {
            return XCTFail("Expected same-key retry to replay")
        }
        XCTAssertEqual(requestID, attempt.id)
        XCTAssertEqual(status?.phase, AgentSelfCompactAttempt.Phase.scheduled.rawValue)

        let conflict = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: origin,
            note: "changed", idempotencyKey: "self-mcp-key"
        )
        guard case let .blocked(reason) = conflict else { return XCTFail("Expected conflict") }
        XCTAssertEqual(reason, "idempotency_conflict")
        let rebound = AgentSelfMCPCallOrigin(
            endpoint: endpoint, runID: runID, runAttemptID: UUID()
        )
        let unavailable = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: rebound,
            note: "continue exactly", idempotencyKey: "other-key"
        )
        guard case .unavailable = unavailable else { return XCTFail("Rebound attempt must be denied") }
        XCTAssertEqual(fixture.session.selfCompactState.active?.id, attempt.id)
    }

    func testSameKeyRetryCannotClaimScheduledWhileFirstReservationSaveIsPending() async throws {
        let gate = FirstSaveGate()
        let fixture = try makeFixture(firstSaveGate: gate)
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.pendingSave")
        fixture.session.isDirty = false
        let endpoint = fixture.candidate.domainEndpoint
        let origin = AgentSelfMCPCallOrigin(
            endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID
        )
        let first = Task { @MainActor in
            await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
                endpoint: endpoint, origin: origin,
                note: "pending note", idempotencyKey: "same-key-pending"
            )
        }
        await gate.waitUntilEntered()
        XCTAssertNotNil(fixture.session.selfCompactAdmissionPendingID)
        var observedClearedAdmission = false
        let observation = fixture.session.observeMonitorObservationSignal {
            if fixture.session.selfCompactAdmissionPendingID == nil { observedClearedAdmission = true }
        }
        defer { observation.cancel() }
        let retry = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: origin,
            note: "pending note", idempotencyKey: "same-key-pending"
        )
        guard case let .blocked(reason) = retry else {
            gate.release()
            return XCTFail("A retry must not claim scheduled before the first save commits")
        }
        XCTAssertEqual(reason, "persistence_pending")
        gate.release()
        guard case let .scheduled(attempt) = await first.value else {
            return XCTFail("Expected the first admission after its save")
        }
        XCTAssertNil(fixture.session.selfCompactAdmissionPendingID)
        XCTAssertTrue(observedClearedAdmission, "Drain must receive a readiness event after the matching admission blocker is cleared")
        let committedRetry = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: origin,
            note: "pending note", idempotencyKey: "same-key-pending"
        )
        guard case let .duplicate(requestID, _) = committedRetry else {
            return XCTFail("Expected idempotent replay after commit")
        }
        XCTAssertEqual(requestID, attempt.id)
    }

    func testSelfAdmissionFinalizerCannotClearSuccessorAdmissionBlocker() async throws {
        let gate = FirstSaveGate()
        defer { gate.release() }
        let fixture = try makeFixture(firstSaveGate: gate)
        fixture.session.isDirty = false
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.successorAdmission")
        let endpoint = fixture.candidate.domainEndpoint
        let origin = AgentSelfMCPCallOrigin(endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID)
        let first = Task { @MainActor in
            await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
                endpoint: endpoint, origin: origin, note: "original", idempotencyKey: "original-admission"
            )
        }
        await gate.waitUntilEntered()
        let originalID = try XCTUnwrap(fixture.session.selfCompactAdmissionPendingID)
        let successorID = UUID()
        XCTAssertNotEqual(originalID, successorID)
        // A newer producer owns this runtime-only blocker. The original save may finish, but its
        // finalizer must neither clear that producer nor publish a false cleared-blocker event.
        fixture.session.selfCompactAdmissionPendingID = successorID
        var observedFalseClear = false
        let observation = fixture.session.observeMonitorObservationSignal {
            if fixture.session.selfCompactAdmissionPendingID == nil { observedFalseClear = true }
        }
        defer {
            observation.cancel()
            fixture.session.selfCompactAdmissionPendingID = nil // Release only the injected fixture blocker.
        }
        gate.release()
        _ = await first.value
        XCTAssertEqual(fixture.session.selfCompactAdmissionPendingID, successorID)
        XCTAssertFalse(observedFalseClear)
    }

    func testSelfMCPAdmissionRefusesWindowFreeWriterBeforeReservationOrDiskEffect() async throws {
        let fixture = try makeFixture()
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.windowFreeWriter")
        fixture.session.isDirty = false
        let endpoint = fixture.candidate.domainEndpoint
        let origin = AgentSelfMCPCallOrigin(endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID)
        let scope = AgentSessionRuntimeStore.shared.makeScope()
        let competing = AgentTabSession(tabID: UUID())
        competing.installPersistentSessionBinding(.init(
            tabID: competing.tabID, sessionID: endpoint.sessionID, workspaceID: endpoint.workspaceID
        ))
        scope.replaceSessions([competing.tabID: competing])
        defer {
            fixture.session.saveDebounceTask?.cancel()
            scope.replaceSessions([:])
        }

        let refused = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: origin, note: "keep this note", idempotencyKey: "window-free-conflict"
        )
        guard case .conflicting = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: endpoint.sessionID) else {
            return XCTFail("The fixture must retain both runtime claims")
        }
        guard case .unavailable = refused else { return XCTFail("A conflicting writer makes the canonical endpoint unavailable") }
        XCTAssertNil(fixture.session.selfCompactState.active)
        XCTAssertNil(fixture.session.selfCompactState.latest, "Pre-admission refusal must not consume a reservation or produce a recovery record")
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))

        scope.replaceSessions([:])
        let retry = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: origin, note: "keep this note", idempotencyKey: "window-free-conflict"
        )
        guard case let .scheduled(attempt) = retry else { return XCTFail("Removing the competing claim permits a fresh admission with the unused key") }
        XCTAssertEqual(attempt.idempotencyKey, "window-free-conflict")
        XCTAssertTrue(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testSelfCompactSupportAwaitCannotAdoptAnotherWriterOrRun() async throws {
        for drift in ["reacquired", "conflict", "retiring", "run"] {
            let fixture = try makeFixture()
            let session = fixture.session
            let runtime = fixture.viewModel.linkExecutionRuntime
            session.installRunID(UUID())
            session.runState = .running
            let ownership = session.beginRunAttempt(source: "support origin")
            let endpoint = fixture.candidate.domainEndpoint
            let origin = try AgentSelfMCPCallOrigin(endpoint: endpoint, runID: XCTUnwrap(session.runID), runAttemptID: ownership.attemptID)
            let command = try XCTUnwrap(runtime.admit(fixture.candidate))
            let scope = command.writer.scope
            let gate = FirstSaveGate()
            runtime.test_selfCompactAfterSupport = { await gate.pause() }
            session.isDirty = false
            let admission = Task { await runtime.agentSelfCompactMCPAdmission(endpoint: endpoint, origin: origin, note: "same key remains available", idempotencyKey: "support-held") }
            defer {
                gate.release()
                runtime.test_selfCompactAfterSupport = nil
                admission.cancel()
                session.saveDebounceTask?.cancel()
            }
            await gate.waitUntilEntered()
            switch drift {
            case "reacquired":
                scope.replaceSessions([:])
                scope.replaceSessions([session.tabID: session])
                XCTAssertFalse(command.isCurrent)
            case "conflict":
                let other = scope.makeSession(tabID: UUID())
                other.installPersistentSessionBinding(.init(tabID: other.tabID, sessionID: endpoint.sessionID, workspaceID: endpoint.workspaceID))
                scope.replaceSessions([session.tabID: session, other.tabID: other])
            case "retiring": scope.beginRetirement()
            default: _ = session.beginRunAttempt(source: "successor run")
            }
            gate.release()
            let result = await admission.value
            switch result {
            case let .blocked(reason):
                XCTAssertTrue(drift == "reacquired" || drift == "retiring")
                XCTAssertEqual(reason, "session_not_exclusive")
            case .unavailable: XCTAssertTrue(drift == "conflict" || drift == "run")
            default: XCTFail("Support drift must refuse before reserving: \(drift)")
            }
            XCTAssertNil(session.selfCompactState.active)
            XCTAssertNil(session.selfCompactState.latest)
            XCTAssertFalse(fixture.events.contains(.save))
            XCTAssertNil(runtime.agentSelfCompactSchedule(command: command, endpoint: endpoint, runID: origin.runID, runAttemptID: origin.runAttemptID, note: "stale", idempotencyKey: "stale", support: .claudeCode))
            if drift == "reacquired" {
                runtime.test_selfCompactAfterSupport = nil
                guard case .scheduled = await runtime.agentSelfCompactMCPAdmission(endpoint: endpoint, origin: origin, note: "same key remains available", idempotencyKey: "support-held") else {
                    return XCTFail("A fresh admission may use the unspent key")
                }
            }
        }
    }

    func testSelfCompactRequiredSaveCannotCreditReacquiredOrReboundOwners() async throws {
        for drift in ["reacquired", "replacement", "rebound"] {
            let gate = FirstSaveGate()
            let fixture = try makeFixture(firstSaveGate: gate)
            let runtime = fixture.viewModel.linkExecutionRuntime
            let session = fixture.session
            session.installRunID(UUID())
            session.runState = .running
            let ownership = session.beginRunAttempt(source: "save origin")
            let command = try XCTUnwrap(runtime.admit(fixture.candidate))
            let scope = command.writer.scope
            let debounce = TestReleaseFence(name: "unrelated coalesced save")
            scope.persistence.debounce = { await debounce.enterAndWait()
                try Task.checkCancellation()
            }
            let endpoint = fixture.candidate.domainEndpoint
            let origin = try AgentSelfMCPCallOrigin(endpoint: endpoint, runID: XCTUnwrap(session.runID), runAttemptID: ownership.attemptID)
            let admission = Task { await runtime.agentSelfCompactMCPAdmission(endpoint: endpoint, origin: origin, note: "retain original evidence", idempotencyKey: "save-held") }
            var successor: AgentTabSession?
            defer {
                gate.release()
                admission.cancel()
                session.saveDebounceTask?.cancel()
                successor?.saveDebounceTask?.cancel()
                debounce.release()
            }
            await gate.waitUntilEntered()
            let originalState = session.selfCompactState
            switch drift {
            case "reacquired":
                scope.replaceSessions([:])
                scope.replaceSessions([session.tabID: session])
            case "replacement":
                let next = scope.makeSession(tabID: session.tabID)
                try next.installPersistentSessionBinding(XCTUnwrap(session.persistentSessionBindingIdentity))
                next.recordRestorationAuthoritative(.persistedPayloadApplied)
                next.selfCompactState = originalState
                next.isDirty = false
                successor = next
                scope.replaceSessions([next.tabID: next])
            default:
                session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: endpoint.workspaceID))
                session.isDirty = false
            }
            XCTAssertFalse(command.isCurrent)
            gate.release()
            guard case let .blocked(reason) = await admission.value else { return XCTFail("A stale save cannot acknowledge scheduling") }
            XCTAssertEqual(reason, "persistence_indeterminate")
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
            if drift == "rebound" {
                XCTAssertEqual(session.selfCompactState, originalState, "Old cleanup cannot rewrite a new record, even when its transient fields still contain the old attempt")
                XCTAssertFalse(session.isDirty)
                XCTAssertFalse(try XCTUnwrap(originalState.active?.owner).matchesLocalBinding(session), "The old attempt is not executable on the new binding")
            } else {
                XCTAssertNil(session.selfCompactState.active)
                XCTAssertEqual(session.selfCompactState.latest?.outcome, .recoveryRequired)
                XCTAssertEqual(session.selfCompactState.latest?.recoveryNote, "retain original evidence")
                XCTAssertTrue(session.isDirty)
            }
            if let successor {
                XCTAssertEqual(successor.selfCompactState, originalState)
                XCTAssertFalse(successor.isDirty)
            }
            if drift == "reacquired" {
                let pending = try XCTUnwrap(session.saveDebounceTask, "The owner's pre-existing save request must survive a failed exact write")
                XCTAssertNotNil(session.saveDebounceRequestID)
                XCTAssertFalse(pending.isCancelled)
                debounce.release()
                await pending.value
                XCTAssertFalse(session.isDirty, "The independently pending request may save through the current owner")
            }
        }
    }

    func testExactRequiredSaveKeepsItsWriterAcrossTheInFlightQueue() async throws {
        let fixture = try makeFixture()
        let session = fixture.session
        let runtime = fixture.viewModel.linkExecutionRuntime
        let command = try XCTUnwrap(runtime.admit(fixture.candidate))
        let scope = command.writer.scope
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        let persistence = scope.persistence
        session.isDirty = true
        let debounce = TestReleaseFence(name: "ordinary owner save while exact flush waits")
        persistence.debounce = { await debounce.enterAndWait()
            try Task.checkCancellation()
        }
        persistence.scheduleSave(for: session)
        let pendingID = try XCTUnwrap(session.saveDebounceRequestID)
        XCTAssertTrue(persistence.queue.begin(sessionID: sessionID))
        var ownsQueueSlot = true
        let entered = expectation(description: "required flush entered before queue wait")
        let flush = Task {
            await persistence.flushSaveRequired(for: session.tabID, workspaceID: fixture.candidate.workspaceID, writer: .exact(command.writer), observingSavePhase: { phase in
                if phase == .beforeWrite { entered.fulfill() }
            })
        }
        defer {
            if ownsQueueSlot { _ = persistence.queue.finish(sessionID: sessionID) }
            flush.cancel()
            session.saveDebounceTask?.cancel()
            debounce.release()
        }
        await fulfillment(of: [entered], timeout: 3)
        scope.replaceSessions([:])
        scope.replaceSessions([session.tabID: session])
        _ = persistence.queue.finish(sessionID: sessionID)
        ownsQueueSlot = false
        guard case .failure = await flush.value else { return XCTFail("The queue must not substitute today's writer") }
        XCTAssertEqual(session.saveDebounceRequestID, pendingID, "A queued stale flush must not cancel the owner's ordinary timer")
        XCTAssertEqual(session.saveDebounceTask?.isCancelled, false)
        XCTAssertFalse(fixture.events.contains(.save))
        guard case .failure = await persistence.flushSaveRequired(for: session.tabID, workspaceID: fixture.candidate.workspaceID, writer: .exact(command.writer)) else {
            return XCTFail("An already stale exact writer is refused at entry")
        }
        XCTAssertFalse(fixture.events.contains(.save))
        let fresh = try XCTUnwrap(runtime.admit(fixture.candidate))
        guard case .success = await persistence.flushSaveRequired(for: session.tabID, workspaceID: fixture.candidate.workspaceID, writer: .exact(fresh.writer)) else {
            return XCTFail("The fresh command can request its own write")
        }
        XCTAssertTrue(fixture.events.contains(.save))
    }

    private func retireRuntime(in fixture: Fixture) {
        let endpoint = fixture.candidate.domainEndpoint
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            workspaceID: endpoint.workspaceID, sessionID: endpoint.sessionID
        ) else { return XCTFail("Expected the fixture's exact runtime writer") }
        // This fixture is not a prepared WindowState: exercise the runtime's own admission
        // state, not the guarded UI adapter that only retires prepared workspace projections.
        writer.scope.beginRetirement()
        XCTAssertTrue(writer.scope.isRetiring)
    }

    func testSelfMCPAdmissionRefusesRetirementWhileOriginatingWriterCanStillFlush() async throws {
        let fixture = try makeFixture()
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.retiringWriter")
        fixture.session.isDirty = false
        let endpoint = fixture.candidate.domainEndpoint
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            workspaceID: endpoint.workspaceID, sessionID: endpoint.sessionID
        ) else { return XCTFail("Expected the originating runtime writer") }
        retireRuntime(in: fixture)
        let result = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint,
            origin: .init(endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID),
            note: "do not admit during drain", idempotencyKey: "retiring-runtime"
        )
        guard case let .blocked(reason) = result else { return XCTFail("Retirement must refuse new work") }
        XCTAssertEqual(reason, "session_not_exclusive")
        XCTAssertNil(fixture.session.selfCompactState.active)
        XCTAssertNil(fixture.session.selfCompactState.latest)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertTrue(writer.isCurrent, "Refusing commands cannot revoke the originating final-write capability")

        fixture.session.isDirty = true
        let save = await fixture.viewModel.persistenceRuntime.flushSaveRequired(for: fixture.tabID, workspaceID: endpoint.workspaceID)
        guard case .success = save else { return XCTFail("Retiring writer must still acknowledge its final save") }
        XCTAssertFalse(fixture.session.isDirty)
        XCTAssertTrue(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testRetirementDuringReservationSaveRejectsDispatchWithoutRevokingFinalWrite() async throws {
        let gate = FirstSaveGate()
        let fixture = try makeFixture(firstSaveGate: gate)
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.retirementDuringSave")
        fixture.session.isDirty = false
        let endpoint = fixture.candidate.domainEndpoint
        let admission = Task { @MainActor in
            await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
                endpoint: endpoint, origin: .init(endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID),
                note: "keep after retirement", idempotencyKey: "retirement-during-save"
            )
        }
        await gate.waitUntilEntered()
        retireRuntime(in: fixture)
        gate.release()
        let result = await admission.value
        guard case let .blocked(reason) = result else { return XCTFail("Retirement must prevent a scheduled receipt") }
        XCTAssertEqual(reason, "session_not_exclusive", "The originating save still acknowledges; new work does not")
        XCTAssertNil(fixture.session.selfCompactState.active)
        XCTAssertEqual(fixture.session.selfCompactState.latest?.outcome, .cancelled)
        XCTAssertEqual(fixture.session.selfCompactState.latest?.recoveryNote, "keep after retirement")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        await fixture.session.saveDebounceTask?.value
        XCTAssertFalse(fixture.session.isDirty, "The final cancellation state can still be flushed by its retiring owner")
    }

    func testSelfMCPAdmissionRejectsCompetingWriterArrivingDuringRequiredSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9CompactWrite-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = FirstSaveGate()
        let fixture = try makeFixture(storagePath: root)
        let service = AgentSessionDataService()
        var savedURL: URL?
        var writes = 0
        fixture.viewModel.test_setAgentSessionSaver { payload, workspace, count in
            writes += 1
            let url = try await service.saveAgentSession(
                payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
            )
            savedURL = url
            if writes == 1 { await gate.pause() }
            return url
        }
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.writerDuringSave")
        fixture.session.isDirty = false
        let endpoint = fixture.candidate.domainEndpoint
        let origin = AgentSelfMCPCallOrigin(
            endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID
        )
        let admission = Task { @MainActor in
            await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
                endpoint: endpoint, origin: origin,
                note: "retain for recovery", idempotencyKey: "writer-during-save"
            )
        }
        await gate.waitUntilEntered()
        let persistedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: XCTUnwrap(savedURL))) as? [String: Any])
        let persistedState = try JSONDecoder().decode(
            AgentSelfCompactState.self,
            from: JSONSerialization.data(withJSONObject: XCTUnwrap(persistedJSON["selfCompactState"]))
        )
        XCTAssertEqual(persistedState.active?.note, "retain for recovery")
        XCTAssertEqual(persistedState.active?.idempotencyKey, "writer-during-save")
        let otherTabID = UUID()
        let competing = fixture.viewModel.session(for: otherTabID)
        competing.installPersistentSessionBinding(AgentPersistentSessionBindingIdentity(
            tabID: otherTabID, sessionID: endpoint.sessionID
        ))
        gate.release()

        let result = await admission.value
        guard case let .blocked(reason) = result else {
            return XCTFail("A new competing writer must prevent a scheduled receipt")
        }
        // The payload already reached disk, but the new writer invalidates its acknowledgment.
        // This failed flush must retain recovery evidence rather than report an acknowledged reservation.
        XCTAssertEqual(reason, "persistence_indeterminate")
        XCTAssertNil(fixture.session.selfCompactState.active)
        XCTAssertEqual(fixture.session.selfCompactState.latest?.outcome, .recoveryRequired)
        XCTAssertEqual(fixture.session.selfCompactState.latest?.recoveryNote, "retain for recovery")
        XCTAssertEqual(fixture.session.selfCompactState.latest?.noteDelivery, .notSent)
        XCTAssertTrue(fixture.session.isDirty)
        await fixture.session.saveDebounceTask?.value
        XCTAssertEqual(writes, 1, "Writer conflict must not start a compensating write or repeat native dispatch")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        let restored = try await service.loadAgentSession(from: XCTUnwrap(savedURL))
        XCTAssertNil(restored.selfCompactState?.active, "A durable reservation cannot execute after reload")
        XCTAssertEqual(restored.selfCompactState?.latest?.outcome, .recoveryRequired)
        XCTAssertEqual(restored.selfCompactState?.latest?.recoveryNote, "retain for recovery")
    }

    func testSelfMCPAdmissionPersistenceFailureNeverLeavesExecutableRequest() async throws {
        let gate = FirstSaveGate()
        let fixture = try makeFixture(saverBehavior: .fail, firstSaveGate: gate)
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.failedSave")
        fixture.session.isDirty = false
        let endpoint = fixture.candidate.domainEndpoint
        let origin = AgentSelfMCPCallOrigin(
            endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID
        )

        let first = Task { @MainActor in
            await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
                endpoint: endpoint, origin: origin,
                note: "retain after failed save", idempotencyKey: "failed-save-key"
            )
        }
        await gate.waitUntilEntered()
        let retry = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: origin,
            note: "retain after failed save", idempotencyKey: "failed-save-key"
        )
        guard case let .blocked(pendingReason) = retry else {
            gate.release()
            return XCTFail("A retry must not claim scheduled before a failing save")
        }
        XCTAssertEqual(pendingReason, "persistence_pending")
        gate.release()
        let result = await first.value
        guard case let .blocked(reason) = result else {
            return XCTFail("Expected an indeterminate persistence refusal")
        }
        XCTAssertEqual(reason, "persistence_indeterminate")
        XCTAssertNil(fixture.session.selfCompactState.active)
        XCTAssertEqual(fixture.session.selfCompactState.latest?.outcome, .recoveryRequired)
        XCTAssertEqual(fixture.session.selfCompactState.latest?.recoveryNote, "retain after failed save")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testSelfMCPAdmissionRefusesDuplicateWriterEvenWithinOneWindow() async throws {
        let fixture = try makeFixture()
        let runID = UUID()
        fixture.session.installRunID(runID)
        fixture.session.runState = .running
        let ownership = fixture.session.beginRunAttempt(source: "test.selfCompact.duplicateWriter")
        let endpoint = fixture.candidate.domainEndpoint
        let otherTabID = UUID()
        let other = fixture.viewModel.session(for: otherTabID)
        other.installPersistentSessionBinding(AgentPersistentSessionBindingIdentity(
            tabID: otherTabID, sessionID: endpoint.sessionID
        ))
        let origin = AgentSelfMCPCallOrigin(
            endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID
        )

        let result = await fixture.viewModel.linkExecutionRuntime.agentSelfCompactMCPAdmission(
            endpoint: endpoint, origin: origin,
            note: "continue", idempotencyKey: "duplicate-writer-key"
        )
        guard case .conflicting = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: endpoint.sessionID) else {
            return XCTFail("The fixture must retain both runtime claims")
        }
        guard case .unavailable = result else { return XCTFail("A duplicate runtime claim must not produce an endpoint") }
        XCTAssertNil(fixture.session.selfCompactState.active)
        XCTAssertFalse(fixture.events.contains(.save))
    }

    func testProviderControlOptionsSkipEveryUserAugmentationAndOnlyClaudeCodeDispatchesThem() {
        let command = AgentProviderControlCommand.compact(
            expectedBinding: AgentPersistentSessionBindingIdentity(tabID: UUID(), sessionID: UUID()),
            expectedProviderConversation: "conversation"
        )
        let options = AgentDirectRunStartOptions.providerControl(command)
        XCTAssertTrue(options.skipsUserAugmentation)
        XCTAssertTrue(options.ignoresPendingHandoff, "A compaction never spends the target's staged handoff")
        XCTAssertFalse(options.isLaneUpdate)
        XCTAssertEqual(command.providerText, "/compact", "Fixed text: the conversation binding never reaches the provider")
        for agent in AgentProviderKind.allCases {
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            session.selectedAgent = agent
            XCTAssertEqual(
                AgentModeRunService.dispatchesProviderControlCommand(command, for: session),
                agent == .claudeCode,
                "\(agent) without a live advertising ACP session"
            )
        }
    }

    func testAFailedLastRunIsAdmittedBecauseThatIsWhenCompactionIsNeeded() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .failed

        let outcome = await compact(fixture)

        guard case .delivered = outcome else {
            return XCTFail("A target whose last turn failed is idle and must be admissible: \(outcome)")
        }
    }

    func testBusyWaitingOrInteractionTargetsAreRefusedWithoutMutation() async throws {
        for runState: AgentSessionRunState in [.running, .waitingForUser, .waitingForApproval, .waitingForQuestion] {
            let fixture = try makeFixture()
            fixture.session.runState = runState
            let before = fixture.session.items.count

            let outcome = await compact(fixture)

            XCTAssertEqual(outcome, .blocked(.targetNotIdle), "\(runState)")
            XCTAssertEqual(fixture.session.items.count, before, "\(runState)")
            XCTAssertFalse(fixture.events.contains(.save), "\(runState)")
        }
    }

    func testUnsupportedOrConversationlessTargetsAreRefusedBeforeAnythingIsRecorded() async throws {
        for (agent, conversation, expected) in [
            (AgentProviderKind.claudeCodeGLM, true, AgentSessionLinkSendFailure.notSupported),
            // A stored Devin conversation with no live provider session (e.g. right after a
            // relaunch) is retryable: it is not yet knowable whether the provider compacts.
            (.devin, true, .noProviderSession),
            (.claudeCode, false, .noProviderSession),
            (.codexExec, false, .noProviderSession)
        ] {
            let fixture = try makeFixture(agent: agent, providerConversation: conversation)
            let before = fixture.session.items.count

            let outcome = await compact(fixture)

            XCTAssertEqual(outcome, .blocked(expected), "\(agent)")
            XCTAssertEqual(fixture.session.items.count, before, "\(agent)")
            XCTAssertFalse(fixture.events.contains(.save), "\(agent)")
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated), "\(agent)")
        }
    }

    func testLosingTheCommitFenceRecordsAndDispatchesNothing() async throws {
        let fixture = try makeFixture()
        let before = fixture.session.items.count

        let outcome = await compact(fixture, commit: { .linkRevoked })

        XCTAssertEqual(outcome, .blocked(.linkRevoked))
        XCTAssertEqual(fixture.session.items.count, before)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt, "The composer claim is released")
        let sent = await fixture.claude.sentMessages
        XCTAssertTrue(sent.isEmpty)
    }

    func testAFailedDurableWriteRollsTheRequestRowBack() async throws {
        let fixture = try makeFixture(saverBehavior: .failFirst)
        let before = fixture.session.items.count

        let outcome = await compact(fixture)

        XCTAssertEqual(outcome, .blocked(.persistenceFailed))
        XCTAssertEqual(fixture.session.items.count, before)
        let sent = await fixture.claude.sentMessages
        XCTAssertTrue(sent.isEmpty)
    }

    func testCompactRejectsRetirementAtAuthorizationWithoutPartialEffects() async throws {
        let fixture = try makeFixture()
        let before = fixture.session.items.count
        let outcome = await compact(fixture, commit: {
            self.retireRuntime(in: fixture)
            return .committed
        })
        XCTAssertEqual(outcome, .blocked(.endpointInvalidated))
        XCTAssertEqual(fixture.session.items.count, before)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertFalse(fixture.session.isComposerSubmissionInFlight)
    }

    func testCompactFailedSaveAfterWriterReplacementNeverCompensatesAgainstSuccessor() async throws {
        let fixture = try makeFixture(saverBehavior: .failFirst)
        let before = fixture.session.items.count
        let replacementID = UUID()
        fixture.driftHook.duringDeliveryFlush = {
            do {
                _ = try XCTUnwrap(fixture.viewModel.test_installPersistentSessionBinding(
                    sessionID: replacementID, on: fixture.session, updateWorkspaceMetadata: true
                ))
                fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
            } catch { XCTFail("Replacement fixture failed: \(error)") }
        }
        let outcome = await compact(fixture)
        XCTAssertEqual(outcome, .blocked(.persistenceIndeterminate))
        XCTAssertEqual(fixture.session.activeAgentSessionID, replacementID)
        XCTAssertEqual(fixture.events.count(.save), 1, "No compensating save may target the successor")
        XCTAssertEqual(fixture.session.items.count, before + 1, "Unconfirmed originating row is not rolled back into the successor")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertFalse(fixture.session.isComposerSubmissionInFlight)
    }

    func testCompactRetirementDuringSaveRetainsRequestButWithholdsDispatch() async throws {
        let fixture = try makeFixture()
        fixture.driftHook.duringDeliveryFlush = { self.retireRuntime(in: fixture) }
        let outcome = await compact(fixture)
        guard case let .delivered(delivery) = outcome else { return XCTFail("Originating save must settle: \(outcome)") }
        XCTAssertEqual(delivery.deliveryState, .persisted)
        XCTAssertTrue(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertFalse(fixture.session.isComposerSubmissionInFlight)
    }

    func testDriftAfterTheDurableRecordWithholdsDispatch() async throws {
        let fixture = try makeFixture()
        var observerIsLive = true
        fixture.driftHook.duringDeliveryFlush = { observerIsLive = false }

        let outcome = await compact(fixture, liveness: {
            AgentSessionLinkSendLiveness(
                observerEndpointIsLive: observerIsLive,
                targetEndpointIsLive: true,
                targetWindowIsClosing: false
            )
        })

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("The durable request stays recorded: \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .persisted)
        let sent = await fixture.claude.sentMessages
        XCTAssertTrue(sent.isEmpty, "A target that became busy must not receive the command")
    }

    func testCompactionLeavesTheTargetsWaitingOnDeclarationAlone() async throws {
        let fixture = try makeFixture()
        let declaration = try XCTUnwrap(
            DomainAgentSessionWaitingOn(summary: "CI artifact", declaredAt: Date(timeIntervalSince1970: 50))
        )
        fixture.session.oversight.waitingOn = declaration

        guard case .delivered = await compact(fixture) else { return XCTFail("Expected an accepted compaction") }

        XCTAssertEqual(
            fixture.session.oversight.waitingOn,
            declaration,
            "Compaction resolves no dependency, so it must not retire the target's declaration"
        )
    }

    func testTheAttributedRequestRowNeverRevealsItsObserverToTranscriptReaders() {
        let row = AgentChatItem.overseerCompactionRequest(attribution: request.attribution, sequenceIndex: 3)
        for reader in [request.observerSessionID, UUID(), nil] {
            XCTAssertNil(
                AgentSessionLinkTranscriptSanitizer.crossSessionOrigin(for: row, readerSessionID: reader),
                "A system row carries no cross-session origin for any reader"
            )
        }
        XCTAssertEqual(row.text, AgentChatItem.overseerCompactionRequestText, "Replay sees only the fixed text")
    }

    // MARK: - Codex

    /// A failed Codex compaction start unwinds queued fallback follow-ups, which belong to the
    /// target's own user, so an overseer compaction is refused while any exist.
    func testCodexCompactionIsRefusedWhileTheTargetUsersFallbackFollowUpsAreQueued() async throws {
        let fixture = try makeFixture(agent: .codexExec)
        fixture.session.codexFallbackQueue = [AgentTabSession.CodexFallbackQueueEntry(
            id: UUID(),
            providerText: "queued follow-up",
            attachments: [],
            taggedFileAttachments: [],
            model: nil,
            reasoningEffort: nil,
            serviceTier: nil,
            attachmentReservationID: nil,
            optimisticUserItemID: nil,
            draftText: "queued follow-up",
            origin: .manual,
            fallbackReason: .staleAuthoritativeIdentity,
            originThreadID: "codex-thread",
            originControllerInstanceID: ObjectIdentifier(fixture.viewModel),
            originControllerGeneration: fixture.session.codexControllerGeneration,
            originRunID: UUID(),
            originRunAttemptID: UUID(),
            blockingTurn: nil,
            state: .queued
        )]
        let before = fixture.session.items.count

        let outcome = await compact(fixture)

        XCTAssertEqual(outcome, .blocked(.targetNotIdle))
        XCTAssertEqual(fixture.session.items.count, before)
        XCTAssertEqual(fixture.session.codexFallbackQueue.count, 1, "The user's queued follow-up survives")
        XCTAssertFalse(fixture.codexRecorder.events.contains("codex:compact"))
    }

    /// A resume that lands on any other thread (a fresh-thread fallback included) must not be
    /// compacted: the conversation the overseer meant is no longer the one attached.
    func testCodexCompactionIsWithheldWhenResumeLandsOnADifferentThread() async throws {
        let fixture = try makeFixture(agent: .codexExec)
        // The stub controller always resumes into its own "lifecycle" thread.
        fixture.session.codexConversationID = "a-thread-that-will-not-come-back"

        let outcome = await compact(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("The durable request stays recorded: \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .persisted, "Nothing was sent to the provider")
        XCTAssertFalse(fixture.codexRecorder.events.contains("codex:compact"))
    }

    func testIdleManagedCodexCompactionResumesExactThreadWithRoutingWithoutUserTurn() async throws {
        let fixture = try makeFixture(agent: .codexExec, shouldManageCodexTooling: true)
        fixture.session.codexConversationID = "lifecycle"
        XCTAssertNil(fixture.session.codexController, "Exercise idle controller restoration")

        let outcome = await compact(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected an accepted Codex compaction, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
        XCTAssertEqual(fixture.codexRecorder.events.count(where: { $0 == "codex:compact" }), 1)
        XCTAssertFalse(fixture.codexRecorder.events.contains("codex:send"))
        XCTAssertEqual(fixture.session.codexConversationID, "lifecycle")
    }

    func testCancellationDuringCodexResumeWithholdsCompactionAfterExactThreadReturns() async throws {
        let gate = TestReleaseFence(name: "compact Codex resume")
        let fixture = try makeFixture(agent: .codexExec, shouldManageCodexTooling: true, codexResumeGate: gate)
        fixture.session.codexConversationID = "lifecycle"
        let operation = Task { await compact(fixture) }
        defer {
            operation.cancel()
            gate.release()
        }
        guard await gate.waitUntilEntered() else { return }
        XCTAssertEqual(fixture.session.items.last?.text, AgentChatItem.overseerCompactionRequestText)

        let runID = try XCTUnwrap(fixture.session.runID)
        operation.cancel()
        gate.release()
        let outcome = await operation.value
        let policies = try await ServerNetworkManager.shared.debugPendingPolicySnapshot(
            for: XCTUnwrap(AgentProviderKind.codexExec.mcpClientNameHint)
        )
        XCTAssertFalse(policies.contains { $0.runID == runID })
        let routingOutcome = await MCPRoutingWaiter.currentTerminalOutcome(runID: runID)
        XCTAssertNil(routingOutcome)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("The durable request survives cancellation: \(outcome)")
        }
        XCTAssertEqual(fixture.session.codexConversationID, "lifecycle")
        XCTAssertNil(fixture.session.codexController, "Cancelled uncommitted resume is retired")
        XCTAssertEqual(delivery.deliveryState, .persisted, "The cancelled caller must not dispatch")
        XCTAssertFalse(fixture.codexRecorder.events.contains("codex:compact"))
        XCTAssertFalse(fixture.codexRecorder.events.contains("codex:send"))
        XCTAssertNil(fixture.session.codexPendingTurnKind)
        XCTAssertFalse(fixture.session.isComposerSubmissionInFlight, "The claim is released")
    }

    func testWorkspaceBindingTransitionDuringCodexResumeWithholdsCompactionAfterExactThreadReturns() async throws {
        let gate = TestReleaseFence(name: "compact Codex resume")
        let fixture = try makeFixture(agent: .codexExec, shouldManageCodexTooling: true, codexResumeGate: gate)
        fixture.session.codexConversationID = "lifecycle"
        let operation = Task { await compact(fixture) }
        defer {
            operation.cancel()
            gate.release()
        }
        guard await gate.waitUntilEntered() else { return }

        // A real workspace transition invalidates the runtime binding; changing only the
        // sidebar's active workspace is a presentation edit, not a writer handoff.
        _ = fixture.session.beginPersistentBindingTransition()
        fixture.manager.activeWorkspace = nil
        gate.release()
        let outcome = await operation.value

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("The durable request survives workspace drift: \(outcome)")
        }
        XCTAssertEqual(fixture.session.codexConversationID, "lifecycle")
        XCTAssertEqual(fixture.session.codexController?.hasActiveThread, true, "Resume still completed")
        XCTAssertEqual(delivery.deliveryState, .persisted)
        XCTAssertFalse(fixture.codexRecorder.events.contains("codex:compact"))
        XCTAssertNil(fixture.session.codexPendingTurnKind)
        XCTAssertFalse(fixture.session.isComposerSubmissionInFlight, "The claim is released")
    }

    func testCodexCompactionStartsNativeThreadCompactionAndNeverSendsAMessage() async throws {
        let fixture = try makeFixture(agent: .codexExec)
        // The thread the stub controller resumes into, so preparation keeps the admitted thread.
        fixture.session.codexConversationID = "lifecycle"

        let outcome = await compact(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected an accepted Codex compaction, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
        XCTAssertEqual(fixture.codexRecorder.events.count(where: { $0 == "codex:compact" }), 1)
        XCTAssertFalse(fixture.codexRecorder.events.contains("codex:send"))
        XCTAssertEqual(fixture.session.codexPendingTurnKind, .compact)
        XCTAssertEqual(fixture.session.items.last?.text, AgentChatItem.overseerCompactionRequestText)
    }

    func testManagedCodexOverseerCompactionCompletionMarksReconnectForNextTurn() async throws {
        for shouldManage in [true, false] {
            let fixture = try makeFixture(agent: .codexExec, shouldManageCodexTooling: shouldManage)
            fixture.session.codexConversationID = "lifecycle"

            let outcome = await compact(fixture)
            guard case let .delivered(delivery) = outcome else {
                return XCTFail("shouldManage=\(shouldManage): expected delivered compact, got \(outcome)")
            }
            XCTAssertEqual(delivery.deliveryState, .runStarted)
            let controller = try XCTUnwrap(fixture.session.codexController)

            await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                .turnStarted(turnID: "overseer-compact-1"),
                session: fixture.session,
                sourceController: controller
            )
            await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                .turnCompleted(turnID: "overseer-compact-1", status: .completed),
                session: fixture.session,
                sourceController: controller
            )

            XCTAssertNotNil(fixture.session.contextCompactedAt, "shouldManage=\(shouldManage)")
            XCTAssertEqual(
                fixture.session.codexTurnState.compactionReconnect?.threadID,
                shouldManage ? "lifecycle" : nil,
                "Managed Codex sessions must reconnect after overseer compaction to re-apply MCP overrides"
            )
            await fixture.viewModel.test_codexCoordinator.shutdownCodexSession(fixture.session)
        }
    }

    /// Regression: a dispatched compaction whose provider lifecycle events never arrive must
    /// still settle — the stall watchdog reconciles through `thread/read` instead of leaving
    /// the lane `running` forever (cold Codex compact hang, 2026-10-01).
    func testSilentCodexCompactionSettlesThroughTheStallWatchdog() async throws {
        let fixture = try makeFixture(
            agent: .codexExec,
            codexStallWatchdogProbeThreshold: 0.05,
            codexStallWatchdogRecoveryThreshold: 0.25,
            codexStallWatchdogPollIntervalNanos: 10_000_000,
            codexSnapshotLatestTurnStatus: .completed
        )
        fixture.session.codexConversationID = "lifecycle"

        let outcome = await compact(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected an accepted Codex compaction, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
        XCTAssertEqual(fixture.session.runState, .running)

        try await AsyncTestWait.waitUntil("silent Codex compaction settles via the stall watchdog", timeout: 5) {
            fixture.session.runState == .completed
        }
        XCTAssertEqual(fixture.session.codexPendingTurnKind, nil)
        XCTAssertEqual(
            fixture.codexRecorder.events.count(where: { $0 == "codex:compact" }),
            1,
            "Recovery reconciles the miss — it must never re-dispatch compaction"
        )
        XCTAssertFalse(fixture.codexRecorder.events.contains("codex:send"))
    }
}

/// The raw provider-command lane of the Claude coordinator, driven directly.
@MainActor
final class AgentSessionLinkCompactClaudeDispatchTests: XCTestCase {
    private var retained: [AnyObject] = []

    override func tearDown() {
        retained.removeAll()
        super.tearDown()
    }

    private func makeViewModel(
        controller: MonitorFakeNativeController
    ) throws -> (AgentModeViewModel, AgentModeViewModel.TabSession, MonitorInventoryPublisher, UUID) {
        let tabID = UUID()
        let fileManager = WorkspaceFilesViewModel()
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        let prompt = PromptViewModel(
            fileManager: fileManager,
            apiSettingsViewModel: apiSettings,
            windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        let manager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = WorkspaceModel(
            name: "Raw command lane",
            repoPaths: [],
            ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID)],
            activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
            claudeControllerFactory: { _, _, _, _ in controller },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true },
            testPromptManager: prompt, testWorkspaceManager: manager
        )
        retained.append(viewModel)
        retained.append(manager)
        XCTAssertEqual(viewModel.managedInputEnvironment().workspaceID, workspace.id)
        viewModel.test_setCurrentTabIDOverride(tabID)
        viewModel.test_setAgentSessionSaver { _, _, _ in
            URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID().uuidString).json")
        }
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        // This transaction starts from an existing restored session, not an unfinished allocation.
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        XCTAssertNotNil(session.operationAdmissionFailureMessage)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.operationAdmissionFailureMessage == nil ? session : nil,
            "The restored fixture must admit operations before exercising transaction gates"
        )
        session.claudeController = controller
        let inventory = MonitorInventoryPublisher(viewModel: viewModel, observerSessionID: sessionID, tabID: tabID)
        return (viewModel, session, inventory, tabID)
    }

    private func intent(for session: AgentModeViewModel.TabSession) throws -> ClaudeNativeSessionIntent {
        if session.runID == nil { session.installRunID(UUID()) }
        let runID = try XCTUnwrap(session.runID)
        session.runState = .running
        let ownership = session.beginRunAttempt(source: "test.compact.raw")
        return .runAttempt(ownership: ownership, runID: runID)
    }

    func testRawCommandSendsExactlyTheNativeTextAndLeavesTheOversightSupplementOwed() async throws {
        let controller = MonitorFakeNativeController()
        let (viewModel, session, inventory, _) = try makeViewModel(controller: controller)
        // The fake controller's live conversation, so preparation keeps the same conversation.
        session.providerSessionID = "monitor-native-session"
        inventory.publish(revision: 1, targetCount: 1)
        let runIntent = try intent(for: session)
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)

        let outcome = await viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
            session: session,
            text: "/compact",
            attachments: [],
            intent: runIntent,
            allowsCatalogRouteControllerRecovery: false,
            providerControlCommand: .compact(
                expectedBinding: binding,
                expectedProviderConversation: "monitor-native-session"
            )
        )

        XCTAssertEqual(outcome, .sent)
        let sent = await controller.sentMessages
        XCTAssertEqual(sent, ["/compact"])

        // The supplement this turn skipped is still owed to the next ordinary turn.
        _ = await viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
            session: session,
            text: "next turn",
            attachments: [],
            intent: runIntent,
            allowsCatalogRouteControllerRecovery: false
        )
        let after = await controller.sentMessages
        try MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(XCTUnwrap(after.last), userContent: "next turn")
    }

    /// A failed resume falls back to a fresh provider conversation. There is then nothing to compact,
    /// so the command must not run against the empty conversation.
    func testRawCommandFailsClosedWhenTheConversationCannotBeResumed() async throws {
        let controller = MonitorFakeNativeController()
        await controller.setRejectResume(true)
        let (viewModel, session, _, _) = try makeViewModel(controller: controller)
        session.providerSessionID = "conversation-to-compact"
        let runIntent = try intent(for: session)
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)

        let outcome = await viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
            session: session,
            text: "/compact",
            attachments: [],
            intent: runIntent,
            allowsCatalogRouteControllerRecovery: false,
            providerControlCommand: .compact(
                expectedBinding: binding,
                expectedProviderConversation: "conversation-to-compact"
            )
        )

        guard case .failed = outcome else { return XCTFail("Expected a fail-closed refusal, got \(outcome)") }
        let sent = await controller.sentMessages
        XCTAssertTrue(sent.isEmpty, "Nothing may run against a conversation the command was not for")
    }

    /// Run preparation can suspend after the admitting transaction's last fence. A rebind in that
    /// window may keep the provider conversation, so the command is bound to the exact binding too.
    func testRawCommandFailsClosedAfterARebindThatKeepsTheProviderConversation() async throws {
        let controller = MonitorFakeNativeController()
        let (viewModel, session, _, _) = try makeViewModel(controller: controller)
        session.providerSessionID = "monitor-native-session"
        let admittedBinding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let runIntent = try intent(for: session)
        // Rebound to the same session UUID: a new binding identity, same provider conversation.
        session.installPersistentSessionBinding(
            AgentPersistentSessionBindingIdentity(tabID: session.tabID, sessionID: admittedBinding.sessionID)
        )

        // This deliberately invalidates admission before entry. Keep exercising the production
        // refusal directly rather than letting the positive-fixture admission helper refuse it.
        let outcome = await viewModel.test_claudeCoordinator.sendClaudeNativeMessage(
            session: session,
            text: "/compact",
            attachments: [],
            intent: runIntent,
            allowsCatalogRouteControllerRecovery: false,
            providerControlCommand: .compact(
                expectedBinding: admittedBinding,
                expectedProviderConversation: "monitor-native-session"
            )
        )

        XCTAssertNotEqual(outcome, .sent, "A rebound session must never receive the command")
        let sent = await controller.sentMessages
        XCTAssertTrue(sent.isEmpty)
    }

    private func armSelfNote(
        session: AgentModeViewModel.TabSession,
        note: String
    ) throws -> AgentSelfCompactionDispatchID {
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let owner = try AgentSelfCompactOwner(
            windowID: 1,
            workspaceID: UUID(),
            tabID: session.tabID,
            sessionID: binding.sessionID,
            persistentBindingGeneration: binding.generation,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            runID: XCTUnwrap(session.runID),
            runAttemptID: XCTUnwrap(session.activeRunAttemptID)
        )
        var state = AgentSelfCompactState()
        _ = state.reserve(note: note, idempotencyKey: "native-note-test", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes, owner: owner)
        state.active?.phase = .dispatchingNote
        state.active?.compactProviderConversation = "monitor-native-session"
        let id = try XCTUnwrap(state.active?.id)
        session.selfCompactState = state
        return .init(requestID: id, stage: .note)
    }

    func testDedicatedClaudeNoteSendsExactFrameAndAcknowledgesAtProviderSeam() async throws {
        let controller = MonitorFakeNativeController()
        let (viewModel, session, _, _) = try makeViewModel(controller: controller)
        session.providerSessionID = "monitor-native-session"
        let declaration = try XCTUnwrap(
            DomainAgentSessionWaitingOn(summary: "CI artifact", declaredAt: Date(timeIntervalSince1970: 50))
        )
        let handoff = AgentModeViewModel.PendingHandoffState(
            payload: "keep staged handoff",
            createdAt: Date(timeIntervalSince1970: 7),
            sourceItemID: UUID()
        )
        let workflow = AgentWorkflowDefinition(
            customID: UUID(), displayName: "Keep workflow", template: "keep"
        )
        let attachment = AgentFileAttachment(
            source: .localFile(path: "/tmp/self-compact-keep.png"),
            title: "self-compact-keep.png"
        )
        session.oversight.waitingOn = declaration
        session.pendingHandoff = handoff
        session.lastUserMessageAt = Date(timeIntervalSince1970: 9)
        session.draftText = "unsent draft"
        session.selectedWorkflow = workflow
        session.pendingFileAttachments = [attachment]
        let commandIntent = try intent(for: session)
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let command = AgentProviderControlCommand.compact(
            expectedBinding: binding, expectedProviderConversation: "monitor-native-session"
        )
        let commandOutcome = await viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
            session: session, text: command.providerText, attachments: [], intent: commandIntent,
            allowsCatalogRouteControllerRecovery: false, providerControlCommand: command
        )
        XCTAssertEqual(commandOutcome, .sent)
        let note = "line one\nβeta line two"
        let noteIntent = try intent(for: session)
        let dispatchID = try armSelfNote(session: session, note: note)
        let outcome = await viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
            session: session, text: AgentSelfCompactNoteEnvelope.frame(note), attachments: [],
            intent: noteIntent, allowsCatalogRouteControllerRecovery: false,
            selfCompactDispatchID: dispatchID
        )
        XCTAssertEqual(outcome, .sent)
        let sent = await controller.sentMessages
        XCTAssertEqual(sent, ["/compact", AgentSelfCompactNoteEnvelope.frame(note)])
        XCTAssertEqual(session.selfCompactState.latest?.outcome, .noteAccepted)
        XCTAssertEqual(session.selfCompactState.latest?.noteDelivery, .accepted)
        XCTAssertEqual(session.oversight.waitingOn, declaration)
        XCTAssertEqual(session.pendingHandoff, handoff)
        XCTAssertEqual(session.lastUserMessageAt, Date(timeIntervalSince1970: 9))
        XCTAssertEqual(session.draftText, "unsent draft")
        XCTAssertEqual(session.selectedWorkflow, workflow)
        XCTAssertEqual(session.pendingFileAttachments, [attachment])
    }

    func testDedicatedClaudeNoteRefusesLateLostWriterAndReleasesTheHold() async throws {
        let controller = MonitorFakeNativeController()
        let (viewModel, session, _, _) = try makeViewModel(controller: controller)
        session.providerSessionID = "monitor-native-session"
        let runIntent = try intent(for: session)
        let dispatchID = try armSelfNote(session: session, note: "private continuation")
        session.selfCompactDispatchIsCurrent = { false } // Another tab bound after note pipeline admission.
        session.selfCompactNativeCompletion = AgentSelfCompactNativeCompletionCoordinator(
            host: SessionSelfCompactNativeCompletionTestHost(
                session: session,
                isCurrentOwner: { _ in false },
                dispatchNote: { _, _ in
                    XCTFail("No second note dispatch")
                    return false
                }
            )
        )
        defer { session.selfCompactNativeCompletion = nil }

        let outcome = await viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
            session: session, text: AgentSelfCompactNoteEnvelope.frame("private continuation"),
            attachments: [], intent: runIntent, allowsCatalogRouteControllerRecovery: false,
            selfCompactDispatchID: dispatchID
        )
        XCTAssertEqual(outcome, .superseded)
        let sent = await controller.sentMessages
        XCTAssertEqual(sent, [])
        XCTAssertNil(session.selfCompactState.active)
        XCTAssertEqual(session.selfCompactState.latest?.outcome, .cancelled)
        XCTAssertFalse(session.selfCompactState.blocksOverseerDelivery)
        XCTAssertFalse(session.selfCompactState.blocksAutomaticWake)
    }

    func testClaudeAmbiguousNoteTransportRetainsRecoveryWithoutRetry() async throws {
        let controller = MonitorFakeNativeController()
        let (viewModel, session, _, _) = try makeViewModel(controller: controller)
        session.providerSessionID = "monitor-native-session"
        let commandIntent = try intent(for: session)
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let command = AgentProviderControlCommand.compact(
            expectedBinding: binding, expectedProviderConversation: "monitor-native-session"
        )
        _ = await viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
            session: session, text: command.providerText, attachments: [], intent: commandIntent,
            allowsCatalogRouteControllerRecovery: false, providerControlCommand: command
        )
        let noteIntent = try intent(for: session)
        let dispatchID = try armSelfNote(session: session, note: "recover me")
        await controller.setFailSendAfterRecord(true)
        let outcome = await viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
            session: session, text: AgentSelfCompactNoteEnvelope.frame("recover me"), attachments: [],
            intent: noteIntent, allowsCatalogRouteControllerRecovery: false,
            selfCompactDispatchID: dispatchID
        )
        guard case .failed = outcome else { return XCTFail("Expected transport error") }
        XCTAssertEqual(session.selfCompactState.latest?.outcome, .deliveryUnknown)
        XCTAssertEqual(session.selfCompactState.latest?.recoveryNote, "recover me")
        XCTAssertNil(session.selfCompactState.parkedNote)
        let sent = await controller.sentMessages
        XCTAssertEqual(sent.count, 2)
    }

    func testRawCommandFailsClosedInsteadOfInterruptingAnInFlightTurn() async throws {
        let controller = MonitorFakeNativeController()
        await controller.setTurnInFlight(true)
        let (viewModel, session, _, _) = try makeViewModel(controller: controller)
        session.providerSessionID = "monitor-native-session"
        let runIntent = try intent(for: session)
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)

        let outcome = await viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(
            session: session,
            text: "/compact",
            attachments: [],
            intent: runIntent,
            allowsCatalogRouteControllerRecovery: false,
            providerControlCommand: .compact(
                expectedBinding: binding,
                expectedProviderConversation: "monitor-native-session"
            )
        )

        guard case let .failed(message) = outcome else {
            return XCTFail("Expected a fail-closed refusal, got \(outcome)")
        }
        XCTAssertTrue(message.contains("still in flight"), message)
        let sent = await controller.sentMessages
        XCTAssertTrue(sent.isEmpty)
    }
}

/// A native runtime stub with an active session that records every provider-bound message.
actor CompactRecordingNativeController: NativeAgentRuntimeControlling {
    private var configuration = SessionLinkNativeConfigurationFixture()
    private(set) var sentMessages: [String] = []
    private let stream: AsyncStream<NativeAgentRuntimeEvent>

    init() {
        stream = AsyncStream { $0.finish() }
    }

    var hasActiveSession: Bool {
        true
    }

    var hasTurnInFlight: Bool {
        false
    }

    var events: AsyncStream<NativeAgentRuntimeEvent> {
        stream
    }

    func ensureEventsStreamReady() {}
    func resetEventsStreamForNewRun() {}

    func startOrResume(
        existingSessionID: String?,
        model _: String?,
        effortLevel _: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride _: String?
    ) async throws -> NativeAgentRuntimeSessionRef {
        configuration.replaceProcess()
        return NativeAgentRuntimeSessionRef(sessionID: existingSessionID ?? "compact-recording")
    }

    func currentSessionRef() -> NativeAgentRuntimeSessionRef {
        NativeAgentRuntimeSessionRef(sessionID: "compact-recording")
    }

    func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {
        _ = configuration.apply()
    }

    func applyModelAndEffortWithProof(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> NativeAgentRuntimeConfigurationApplication {
        configuration.apply()
    }

    func sendUserMessage(_ text: String, configuration proof: NativeAgentRuntimeConfigurationProof) async throws -> UUID {
        try configuration.validate(proof)
        sentMessages.append(text)
        return UUID()
    }

    func sendUserMessage(_ text: String) async throws -> UUID {
        sentMessages.append(text)
        return UUID()
    }

    func interruptTurn(reason _: String) -> NativeAgentRuntimeInterruptOutcome {
        .noTurnInFlight
    }

    func shutdown() {
        configuration.replaceProcess()
    }

    func respondToPermissionRequest(id _: String, decision _: AgentApprovalDecision) {}
}

/// Actor-owned fake receipt state. Every application intent supersedes earlier receipts, even
/// identical values. Tests that replace a process rotate its lifetime rather than reuse counters.
struct SessionLinkNativeConfigurationFixture {
    private var lifetime = UUID()
    private var generation: UInt64 = 0
    private var current: NativeAgentRuntimeConfigurationProof?

    mutating func apply() -> NativeAgentRuntimeConfigurationApplication {
        generation &+= 1
        let proof = NativeAgentRuntimeConfigurationProof(
            lifetime: lifetime, intentGeneration: generation, requestGeneration: generation
        )
        current = proof
        return .applied(proof)
    }

    mutating func replaceProcess() {
        lifetime = UUID()
        current = nil
    }

    func validate(_ proof: NativeAgentRuntimeConfigurationProof) throws {
        guard current == proof else { throw NativeAgentRuntimeControllerError.configurationNotCurrent }
    }
}
