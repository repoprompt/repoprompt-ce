import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

@MainActor
final class CodexResumeWedgeCommitTests: XCTestCase {
    private static let oldThreadID = "old-committed-thread"
    private static let oldRolloutPath = "/tmp/old-committed-rollout.jsonl"
    private static let missingRolloutMessage =
        "failed to resolve rollout path /tmp/old-committed-rollout.jsonl: file does not exist"

    @MainActor
    private struct Fixture {
        let viewModel: AgentModeViewModel
        let workspaceManager: WorkspaceManagerViewModel
        let session: AgentTabSession
        let factory: WedgeControllerFactory

        var coordinator: CodexAgentModeCoordinator {
            viewModel.test_codexCoordinator
        }
    }

    private func makeFixture(
        restored: Bool = false,
        _ plans: [[WedgeFakeCodexController.Response]],
        windowID: Int = 1,
        mcpServerEnabler: @escaping @MainActor @Sendable () async -> Bool = { true },
        routeOwnerValidator: @escaping CodexAgentModeCoordinator.CodexRouteOwnerValidator = { _, _, _, _ in true },
        runtimeUnavailableMessage: @escaping () -> String? = { nil },
        runtimePreflight: (() async -> String?)? = nil,
        companionReady: @escaping () -> Bool = { true },
        freshSession: Bool = false,
        shouldManageCodexTooling: Bool = true,
        authRecovery: (any CodexManagedAuthRecovering)? = nil,
        watchdogProbeThreshold: TimeInterval? = nil,
        watchdogRecoveryThreshold: TimeInterval? = nil
    ) -> Fixture {
        let factory = WedgeControllerFactory(plans: plans)
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: windowID,
            testWorkspacePath: FileManager.default.temporaryDirectory.path,
            shouldManageCodexTooling: shouldManageCodexTooling,
            codexControllerFactory: { runID, _, _, _, _, _ in factory.make(runID: runID) },
            codexControllerFactoryWithComputerUse: { runID, _, _, _, _, _, enabled, _, _ in
                factory.make(runID: runID, computerUseEnabled: enabled)
            },
            mcpServerEnabler: mcpServerEnabler,
            testCodexManagedAuthRecovery: authRecovery,
            testCodexComputerUseRuntimeUnavailableMessage: runtimeUnavailableMessage,
            testCodexComputerUseRuntimePreflight: runtimePreflight,
            testCodexComputerUseCompanionReady: companionReady,
            testCodexComputerUseReservedEntryExists: { false },
            testCodexLeaseRoutingTimeoutMs: 5000,
            testCodexRouteOwnerValidator: routeOwnerValidator,
            // Positive thresholds would start the background watchdog loop; park it so only the
            // explicit recovery probes in a test drive decisions.
            testCodexStallWatchdogPollIntervalNanos: watchdogProbeThreshold == nil ? nil : 3_600_000_000_000,
            testCodexStallWatchdogProbeThreshold: watchdogProbeThreshold,
            testCodexStallWatchdogRecoveryThreshold: watchdogRecoveryThreshold
        )
        let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel,
            tabID: tabID,
            name: "Codex resume wedge test"
        )
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.hasLoadedPersistedState = true
        if restored {
            XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: session, updateWorkspaceMetadata: true
            ))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            XCTAssertTrue(session.permitsBoundOperationAndSave)
        }
        if freshSession {
            session.runState = .idle
        } else {
            session.codexConversationID = Self.oldThreadID
            session.codexRolloutPath = Self.oldRolloutPath
            session.providerCleanupHandle = ProviderConversationCleanupHandle(
                provider: AgentProviderKind.codexExec.rawValue,
                conversationID: Self.oldThreadID,
                rolloutPath: Self.oldRolloutPath
            )
            session.codexNeedsReconnect = true
            session.runState = .running
            session.beginRunAttempt(source: "codex-resume-wedge-test")
        }
        // These fixtures dispatch directly to the native coordinator, so compose the same
        // terminal owner that the production command entrypoints install before dispatch.
        _ = viewModel.runService
        return Fixture(
            viewModel: viewModel,
            workspaceManager: workspaceManager,
            session: session,
            factory: factory
        )
    }

    /// Event-only replays bypass startup, which normally binds and admits the writer before
    /// creating its attempt. Keep persistence enabled without racing a synthetic unbound attempt
    /// against first save. This does not qualify any foreign turn, thread or stale controller.
    private func makeQuietEventFixture() throws -> Fixture {
        let fixture = makeFixture(restored: true, [])
        let sessionID = try XCTUnwrap(fixture.session.activeAgentSessionID)
        let command = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: sessionID))
        let ownership = try XCTUnwrap(fixture.session.activeRunOwnership)
        XCTAssertTrue(command.isCurrent)
        XCTAssertTrue(fixture.session.isCurrentRunAttemptForCurrentBinding(ownership))
        return fixture
    }

    func testRunStartupPreservesContextOnlyFenceThroughCodexFallbackDrain() async throws {
        let fixture = makeFixture(restored: true, [[.success(Self.oldThreadID)]], shouldManageCodexTooling: false)
        let session = fixture.session
        await fixture.coordinator.ensureCodexNativeSession(session: session)
        try await enableStartupWithFakeCodex(fixture)
        let controller = try XCTUnwrap(fixture.factory.controllers.first)
        addTeardownBlock { @MainActor in
            await fixture.coordinator.shutdownCodexSession(session)
        }

        // The active attempt has no authoritative steer target, so startup must enqueue.
        var routeIsCurrent = true
        let fence = AgentDispatchFence { routeIsCurrent }
        let context = AgentTabSession.CodexFallbackSubmissionContext(
            queueID: UUID(), providerText: "external follow-up", attachments: [], taggedFileAttachments: [],
            draftText: "", optimisticUserItemID: nil, origin: .manual, dispatchTicket: nil,
            isLocalUserInput: false, externalInputFence: fence
        )
        let outcome = await fixture.viewModel.startAgentRun(
            tabID: session.tabID, initialMessage: context.providerText, codexFallbackContext: context
        )
        guard case let .queuedFallback(queueID, _) = outcome else {
            return XCTFail("Expected startup to queue the input, got \(String(describing: outcome))")
        }
        XCTAssertEqual(queueID, context.queueID)
        let head = try XCTUnwrap(session.codexFallbackQueue.first)
        XCTAssertEqual(head.id, queueID)
        XCTAssertNil(head.blockingTurn)
        XCTAssertEqual(controller.startedTurnCount, 0)
        XCTAssertTrue(controller.steeredTexts.isEmpty)

        routeIsCurrent = false
        let claimed = await fixture.coordinator.test_dispatchCodexFallbackHead(
            session: session, expectedQueueID: queueID, beginsSuccessorAttempt: false
        )
        XCTAssertFalse(claimed)
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)
        XCTAssertNil(session.codexFallbackDispatchInFlight)
        XCTAssertEqual(controller.startedTurnCount, 0)
        XCTAssertTrue(controller.steeredTexts.isEmpty)
    }

    func testRunStartupRechecksContextOnlyFenceBeforeDirectCodexDispatch() async throws {
        var routeIsCurrent = true
        let fixture = makeFixture(
            restored: true, [[.success("fresh-thread")]],
            mcpServerEnabler: { routeIsCurrent = false
                return true
            }, freshSession: true
        )
        try await enableStartupWithFakeCodex(fixture)
        let context = AgentTabSession.CodexFallbackSubmissionContext(
            queueID: UUID(), providerText: "external direct input", attachments: [], taggedFileAttachments: [],
            draftText: "", optimisticUserItemID: nil, origin: .manual, dispatchTicket: nil,
            isLocalUserInput: false, externalInputFence: AgentDispatchFence { routeIsCurrent }
        )
        let outcome = await fixture.viewModel.startAgentRun(
            tabID: fixture.session.tabID, initialMessage: context.providerText, codexFallbackContext: context
        )
        guard case let .preDispatchRejected(message) = outcome else {
            return XCTFail("Expected rejection before Codex dispatch, got \(String(describing: outcome))")
        }
        XCTAssertFalse(routeIsCurrent, "The test must reach the coordinator after MCP preparation")
        XCTAssertEqual(message, "The input resource generation changed before Codex dispatch.")
        XCTAssertTrue(fixture.factory.controllers.isEmpty)
        XCTAssertTrue(fixture.session.codexFallbackQueue.isEmpty)
    }

    private func enableStartupWithFakeCodex(_ fixture: Fixture) async throws {
        let prompt = fixture.workspaceManager.promptViewModel
        await prompt.awaitInitialModelRefreshCompletion()
        fixture.viewModel.promptManager = prompt
        try XCTUnwrap(prompt.apiSettingsViewModel).isCodexConnected = true
    }

    func testContextWindowSnapshotSurvivesReconnectAndResetsWithConversation() async throws {
        let suite = "codex-window-reconnect-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        CodexContextWindowPreferences.setSelection(.tokens500K, defaults: defaults)
        let fixture = makeFixture([], shouldManageCodexTooling: false)
        let factory = WedgeControllerFactory(plans: [[.timeout], [.success(Self.oldThreadID)], [.success("new-thread")]])
        var received: [CodexContextWindowPreferences.Selection] = []
        let coordinator = CodexAgentModeCoordinator(
            windowID: 1,
            runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
            codexControllerFactory: { runID, _, _, _, _, _, enabled, _, selection in
                received.append(selection)
                return factory.make(runID: runID, computerUseEnabled: enabled)
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            routeOwnerValidator: { _, _, _, _ in true },
            shouldManageCodexTooling: false,
            codexHookApprovalSettings: GlobalSettingsStore.shared,
            preferenceDefaults: defaults
        )
        fixture.viewModel.configureCodexRuntime(coordinator)
        await coordinator.ensureCodexNativeSession(session: fixture.session)
        XCTAssertEqual(received, [.tokens500K])
        CodexContextWindowPreferences.setSelection(.tokens1M, defaults: defaults)
        await coordinator.ensureCodexNativeSession(session: fixture.session)
        XCTAssertEqual(received, [.tokens500K, .tokens500K])
        coordinator.clearCodexSessionState(fixture.session)
        await coordinator.ensureCodexNativeSession(session: fixture.session)
        XCTAssertEqual(received, [.tokens500K, .tokens500K, .tokens1M])
        await coordinator.shutdownCodexSession(fixture.session)
    }

    func testProviderSwitchClearsContextWindowSnapshotForNewConversation() async throws {
        let suite = "codex-window-provider-switch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        CodexContextWindowPreferences.setSelection(.tokens500K, defaults: defaults)
        let fixture = makeFixture([], freshSession: true, shouldManageCodexTooling: false)
        let factory = WedgeControllerFactory(plans: [[.success("first-thread")], [.success("new-thread")]])
        var received: [CodexContextWindowPreferences.Selection] = []
        let coordinator = CodexAgentModeCoordinator(
            windowID: 1,
            runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
            codexControllerFactory: { runID, _, _, _, _, _, enabled, _, selection in
                received.append(selection)
                return factory.make(runID: runID, computerUseEnabled: enabled)
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            routeOwnerValidator: { _, _, _, _ in true },
            shouldManageCodexTooling: false,
            codexHookApprovalSettings: GlobalSettingsStore.shared,
            preferenceDefaults: defaults
        )
        fixture.viewModel.configureCodexRuntime(coordinator)
        await coordinator.ensureCodexNativeSession(session: fixture.session)
        XCTAssertEqual(received, [.tokens500K])
        CodexContextWindowPreferences.setSelection(.tokens1M, defaults: defaults)
        coordinator.handleProviderSwitch(from: .codexExec, to: .claudeCode, session: fixture.session)
        fixture.session.selectedAgent = .claudeCode
        coordinator.handleProviderSwitch(from: .claudeCode, to: .codexExec, session: fixture.session)
        fixture.session.selectedAgent = .codexExec
        await coordinator.ensureCodexNativeSession(session: fixture.session)
        XCTAssertEqual(received, [.tokens500K, .tokens1M])
        await coordinator.shutdownCodexSession(fixture.session)
    }

    private final class RuntimeHookSettings: CodexHookApprovalSettingsProviding {
        let strictWorkspaceID = UUID()
        var lastWorkspaceID: UUID?
        func codexHookApprovalStrictModeEnabled(workspaceID: UUID?) -> Bool {
            lastWorkspaceID = workspaceID
            return workspaceID == strictWorkspaceID
        }
    }

    func testNativeExecutionUsesBoundSettingsAndRestoresOnlyOriginalDraftWithoutPresentation() {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = AgentTabSession(tabID: UUID())
        session.selectedAgent = .codexExec
        let settings = RuntimeHookSettings()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: settings.strictWorkspaceID))
        scope.replaceSessions([session.tabID: session])
        let factory = WedgeControllerFactory(plans: [[]])
        let coordinator = CodexAgentModeCoordinator(
            windowID: 1, runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
            codexControllerFactory: { runID, _, _, _, _, _, _, _, _ in factory.make(runID: runID) },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            shouldManageCodexTooling: false, codexHookApprovalSettings: settings
        )
        coordinator.installExecutionServices(
            drafts: scope.drafts, mcpServerEnabler: { false }, modelRouterSettingsStore: .shared
        )
        XCTAssertTrue(coordinator.isCodexHookApprovalStrictModeEnabled(for: session))
        XCTAssertEqual(settings.lastWorkspaceID, settings.strictWorkspaceID)
        let unbound = AgentTabSession(tabID: UUID())
        XCTAssertTrue(coordinator.isCodexHookApprovalStrictModeEnabled(for: unbound))
        XCTAssertEqual(settings.lastWorkspaceID, settings.strictWorkspaceID, "Unknown placement must not query a permissive global fallback")
        let unrelatedWorkspaceID = UUID()
        XCTAssertFalse(coordinator.isCodexHookApprovalStrictModeEnabled(workspaceID: unrelatedWorkspaceID))
        XCTAssertTrue(coordinator.isCodexHookApprovalStrictModeEnabled(for: session), "A presentation query must not retarget runtime approval policy")
        let controller = factory.make(runID: UUID())
        let entry = AgentTabSession.CodexFallbackQueueEntry(
            id: UUID(), providerText: "Unsent work", attachments: [], taggedFileAttachments: [],
            model: nil, reasoningEffort: nil, serviceTier: nil, attachmentReservationID: nil,
            optimisticUserItemID: nil, draftText: "Unsent work", origin: .manual,
            fallbackReason: .staleAuthoritativeIdentity, originThreadID: Self.oldThreadID,
            originControllerInstanceID: ObjectIdentifier(controller), originControllerGeneration: session.codexControllerGeneration,
            originRunID: UUID(), originRunAttemptID: UUID(), blockingTurn: nil, state: .queued
        )
        session.codexFallbackQueue = [entry]
        coordinator.handleMCPControlReset(for: session, reason: "Restore original local input")
        XCTAssertEqual(scope.drafts.text(for: session.tabID), "Unsent work")
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)
        let replacement = AgentTabSession(tabID: session.tabID)
        replacement.draftText = "Replacement input"
        scope.replaceSessions([replacement.tabID: replacement])
        session.codexFallbackQueue = [entry]
        coordinator.handleMCPControlReset(for: session, reason: "Old controller teardown")
        XCTAssertEqual(replacement.draftText, "Replacement input")
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)
    }

    func testStreamEndCancelsOnlyCurrentControllersTransportFallback() async throws {
        for retired in [true, false] {
            let fixture = makeFixture([[.success("listener-thread")]], shouldManageCodexTooling: false)
            let session = fixture.session
            let coordinator = fixture.coordinator
            await coordinator.ensureCodexNativeSession(session: session)
            let controller = try XCTUnwrap(session.codexController as? WedgeFakeCodexController)
            let listener = try XCTUnwrap(session.codexEventTask)
            let release = AgentSessionLinkStopSignal<Void>()
            let fallback = Task { await release.value() }
            defer { release.finish(())
                fallback.cancel()
            }
            let detached: CodexAgentModeCoordinator.DetachedCodexController?
            if retired {
                detached = coordinator.detachForWorkspaceSwitchFinalizeSync(session, runIDs: [])
                session.codexController = WedgeFakeCodexController(runID: UUID(), responses: [])
            } else { detached = nil }
            // No suspension between retirement and installing the successor's spy: the old
            // listener must execute its real stream-end branch after this registration.
            coordinator.test_installTransportClosedFallback(fallback, tabID: session.tabID)
            session.runState = .idle
            controller.finishEventsForTest()
            await listener.value
            XCTAssertEqual(
                fallback.isCancelled,
                !retired,
                retired ? "Retired listener must not cancel its successor's fallback" : "Current listener must still cancel its own fallback"
            )
            release.finish(())
            await fallback.value
            if let detached { await coordinator.retireDetachedControllerForWorkspaceSwitch(detached) }
            await coordinator.shutdownCodexSession(session)
            session.endCurrentRunAttempt(source: "test.cleanup")
        }
    }

    func testComposerRechecksEligibilityAfterSuspendedRuntimePreflight() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(false)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        var release: CheckedContinuation<String?, Never>?
        let fixture = makeFixture([], runtimePreflight: {
            await withCheckedContinuation { continuation in
                release = continuation
            }
        }, freshSession: true)
        var prompted = false
        let arming = Task {
            await fixture.viewModel.armComputerUseForLocalUser(session: fixture.session, confirmOptIn: {
                prompted = true
                return true
            })
        }
        try await AsyncTestWait.waitUntil("composer runtime preflight reaches suspension", timeout: 3) { release != nil }
        XCTAssertNotNil(fixture.session.codexComputerUseArmingRequestID)
        fixture.session.parentSessionID = UUID()
        release?.resume(returning: nil)
        let message = await arming.value
        XCTAssertEqual(message, CodexComputerUseWorkflow.ineligibleMessage)
        XCTAssertFalse(prompted)
        XCTAssertNil(fixture.session.codexComputerUseArmingRequestID)
        XCTAssertNil(fixture.session.pendingCodexComputerUseActivation)
        XCTAssertTrue(fixture.factory.controllers.isEmpty)
    }

    func testProviderSwitchRollbackDoesNotResurrectCompletedComputerUseArming() async throws {
        var release: CheckedContinuation<String?, Never>?
        let fixture = makeFixture([], runtimePreflight: {
            await withCheckedContinuation { release = $0 }
        }, freshSession: true, shouldManageCodexTooling: false)
        let arming = Task {
            await fixture.viewModel.armComputerUseForLocalUser(session: fixture.session, confirmOptIn: { XCTFail("Rejected preflight must not prompt")
                return false
            })
        }
        try await AsyncTestWait.waitUntil("Arming request reaches fake preflight", timeout: 3) { release != nil }
        XCTAssertNotNil(fixture.session.codexComputerUseArmingRequestID)
        fixture.session.selectedAgent = .claudeCode
        let rollback = AgentSessionHandoffRuntime.ProviderSwitchRollback(fixture.session)
        release?.resume(returning: CodexComputerUseWorkflow.runtimeRequirementMessage)
        _ = await arming.value
        XCTAssertNil(fixture.session.codexComputerUseArmingRequestID)
        rollback.restore(fixture.session)
        XCTAssertEqual(fixture.session.selectedAgent, .claudeCode)
        XCTAssertNil(fixture.session.codexComputerUseArmingRequestID, "Rollback must not resurrect a request whose async owner has finished")
        XCTAssertNil(fixture.session.pendingCodexComputerUseActivation)
        XCTAssertTrue(fixture.factory.controllers.isEmpty)
    }

    func testProviderSwitchRollbackPreservesCurrentComputerUseArmingOwner() {
        let session = AgentTabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        let captured = UUID()
        session.codexComputerUseArmingRequestID = captured
        let rollback = AgentSessionHandoffRuntime.ProviderSwitchRollback(session)
        let successor = UUID()
        session.codexComputerUseArmingRequestID = successor
        rollback.restore(session)
        XCTAssertEqual(session.codexComputerUseArmingRequestID, successor, "Rollback must not replace a later arming owner")
        session.codexComputerUseArmingRequestID = nil
        rollback.restore(session)
        XCTAssertNil(session.codexComputerUseArmingRequestID)
    }

    func testRuntimeRejectionPrecedesComposerOptInAndSessionCreation() async {
        CodexComputerUseWorkflow.setEnabledForTesting(false)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([], runtimeUnavailableMessage: { CodexComputerUseWorkflow.runtimeRequirementMessage }, freshSession: true)
        let session = fixture.session
        let bindingBefore = session.persistentSessionBindingIdentity
        var prompted = false
        let result = await fixture.viewModel.armComputerUseForLocalUser(session: session, confirmOptIn: {
            prompted = true
            return true
        })
        XCTAssertEqual(result, CodexComputerUseWorkflow.runtimeRequirementMessage)
        XCTAssertFalse(prompted)
        XCTAssertFalse(CodexComputerUseWorkflow.isEnabled)
        XCTAssertEqual(session.persistentSessionBindingIdentity, bindingBefore)
        XCTAssertNil(session.codexComputerUseArmingRequestID)
        XCTAssertNil(session.pendingCodexComputerUseActivation)
        XCTAssertTrue(fixture.factory.controllers.isEmpty)
    }

    func testRequiredRepoPromptDiscoveryFailureIsVisibleAndTerminatesBeforeDispatch() async throws {
        for resuming in [false, true] {
            let fixture = makeFixture(restored: true, [[.discoveryFailure]])
            if !resuming {
                fixture.session.codexConversationID = nil
                fixture.session.codexRolloutPath = nil
                fixture.session.providerCleanupHandle = nil
            }
            var sendFinished = false
            let send = Task {
                let result = await fixture.coordinator.test_sendCodexNativeMessage(
                    session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
                    text: "continue",
                    attachments: []
                )
                sendFinished = true
                return result
            }
            defer { send.cancel() }
            try await AsyncTestWait.waitUntil("discovery failure terminates", timeout: 4) {
                sendFinished
            }
            guard case .failed = await send.value else {
                return XCTFail("Discovery failure must reject the send")
            }
            let errors = fixture.session.items.filter { $0.kind == .error }
            XCTAssertEqual(errors.count, 1)
            let message = try XCTUnwrap(errors.first).text
            XCTAssertTrue(message.contains("RepoPromptCE"))
            XCTAssertTrue(message.contains("required MCP servers failed to initialize"))
            XCTAssertTrue(message.contains("Tool catalog not ready. Please retry."))
            XCTAssertFalse(fixture.coordinator.test_hasPendingCodexStart(for: fixture.session))
            XCTAssertEqual(fixture.factory.controllers.count, 1)
            XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
        }
    }

    func testLocalComposerResendsUndeliveredCodexSwitchHandover() async throws {
        try await assertCodexSwitchStartup(.rejected, reload: true)
    }

    func testCodexSwitchRejectionAllowsImmediateManualRetry() async throws {
        try await assertCodexSwitchStartup(.rejected)
    }

    func testCodexSwitchStartupTimeoutKeepsDeliveryUnconfirmed() async throws {
        try await assertCodexSwitchStartup(.timeout)
    }

    func testCodexSwitchRejectionCannotCrossStop() async throws {
        try await assertCodexSwitchStartup(.stopped)
    }

    func testCodexSwitchRejectionCannotCrossControllerGeneration() async throws {
        try await assertCodexSwitchStartup(.staleGeneration)
    }

    func testCodexSwitchRejectionPreservesNewerDraft() async throws {
        try await assertCodexSwitchStartup(.newerDraft)
    }

    func testCodexSwitchRecoversFromRejectedReplacementController() async throws {
        try await assertCodexSwitchStartup(.rejectedReplacement)
    }

    func testCodexSwitchRecoversWhenAuthGuidanceReplacesStartupError() async throws {
        try await assertCodexSwitchStartup(.guidance)
    }

    func testCodexSwitchRecoverySaveFailureKeepsUnconfirmedCarrier() async throws {
        try await assertCodexSwitchStartup(.saveFailure)
    }

    func testCodexSwitchRejectionCannotCrossReplacementWriter() async throws {
        try await assertCodexSwitchStartup(.replacedWriter)
    }

    func testCodexSwitchRefreshCannotRetireSuccessorController() async throws {
        try await assertCodexSwitchStartup(.replacedDuringRefresh)
    }

    private enum SwitchStartup {
        case rejected, timeout, stopped, staleGeneration, newerDraft, replacedWriter, saveFailure
        case rejectedReplacement, guidance, replacedDuringRefresh
    }

    private struct SwitchRefresh: CodexManagedAuthRecovering {
        let gate: TestReleaseFence?
        let guidance: String?

        func refreshManagedAccount() async -> CodexManagedAuthRefreshResult {
            await gate?.enterAndWait()
            if let guidance { return .requiresUserLogin(message: guidance) }
            return .recovered(account: nil)
        }

        func managedAccountSnapshot() async -> CodexManagedAccount? {
            nil
        }

        func startManagedChatgptLogin(
            openURL _: @escaping @Sendable (URL) async -> Void
        ) async -> CodexManagedChatgptLoginResult {
            .failed(message: "unused")
        }

        func startManagedChatgptDeviceCodeLogin(
            presentDeviceCode _: @escaping @Sendable (CodexManagedChatgptDeviceCode, Bool) async -> Void
        ) async -> CodexManagedChatgptLoginResult {
            .failed(message: "unused")
        }

        func logoutManagedAccount() async -> CodexManagedAuthLogoutResult {
            .signedOut
        }
    }

    private func assertCodexSwitchStartup(_ scenario: SwitchStartup, reload: Bool = false) async throws {
        let gate = TestReleaseFence(name: "Fresh Codex handover startup")
        defer { gate.release() }
        let response: WedgeFakeCodexController.Response = switch scenario {
        case .rejected, .saveFailure: .discoveryFailure
        case .timeout: .startTimeout
        case .stopped, .staleGeneration, .newerDraft, .replacedWriter: .suspendedDiscoveryFailure(gate)
        case .rejectedReplacement, .guidance, .replacedDuringRefresh: .startupAuthFailure
        }
        let guidance = scenario == .guidance ? "Fixture requires an explicit sign-in." : nil
        let refresh = SwitchRefresh(gate: scenario == .replacedDuringRefresh ? gate : nil, guidance: guidance)
        let retry = WedgeFakeCodexController.Response.success("retried-thread")
        let fixture = try await makeCanonicalSwitchSubmissionFixture(
            plans: scenario == .rejectedReplacement ? [[response], [.discoveryFailure, retry], [retry]] : [[response, retry], [retry]],
            authRecovery: refresh
        )
        let vm = fixture.viewModel
        let session = fixture.session
        let api = try XCTUnwrap(fixture.workspaceManager.promptViewModel.apiSettingsViewModel)
        api.isCodexConnected = true
        vm.providerSwitchExactOwnerProbe = { [weak session] candidate in candidate === session }
        session.selectedAgent = .claudeCode
        session.providerSessionID = "prior-claude-conversation"
        session.runState = .completed
        let history = "Prior conversation context retained on retry"
        session.appendItem(.user(history, sequenceIndex: session.nextSequenceIndex))
        session.appendItem(.assistant("Prior answer", sequenceIndex: session.nextSequenceIndex))
        let historyIDs = session.items.map(\.id)
        let text = "Retry this local composer message"
        vm.storeDraftText(for: session.tabID, text)
        let opened = await vm.openProviderSwitchPreview(agent: .codexExec, model: AgentModel.gpt61SolMedium.rawValue, tabID: session.tabID)
        let previewID = try XCTUnwrap(opened)
        vm.selectProviderSwitchChoice(.newestTurns, previewID: previewID)
        guard await vm.applyProviderSwitch(previewID) else { return XCTFail(vm.providerSwitchPreview?.failure ?? "Switch refused") }
        let payload = try XCTUnwrap(session.pendingHandoff.payload)
        XCTAssertTrue(payload.contains(history))

        var inputID: UUID?
        var readySave: AgentSession?
        var refusedSave = false
        vm.test_setAgentSessionSaver { saved, workspace, _ in
            if scenario == .saveFailure, inputID != nil, saved.pendingHandoffProviderSwitchDelivery == .ready {
                refusedSave = true
                throw CocoaError(.fileWriteUnknown)
            }
            let url = try await AgentSessionDataService.shared.saveAgentSession(saved, for: AgentSessionWorkspaceDescriptor(workspace))
            if saved.pendingHandoffProviderSwitchDelivery == .sending, inputID == nil {
                inputID = saved.transcript?.turns.last(where: { $0.request?.text == text })?.request?.id
            } else if saved.pendingHandoffProviderSwitchDelivery == .ready, inputID != nil {
                readySave = saved
            }
            return url
        }
        func submitDraft() async throws {
            api.isCodexConnected = true
            let draft = session.draftText
            let claim = try claimLocalComposerTurn(draft, session: session, viewModel: vm, presented: true)
            let submission = await vm.executePresentedComposerSubmitAttempt(text: draft, claim: claim)
            XCTAssertEqual(submission, .submitted)
        }
        try await submitDraft()
        if [.newerDraft, .stopped, .staleGeneration, .replacedWriter, .replacedDuringRefresh].contains(scenario) {
            guard await gate.waitUntilEntered(timeout: 4) else { return XCTFail("Startup did not reach the rejection gate") }
            let task = try XCTUnwrap(session.agentTask)
            var successor: WedgeFakeCodexController?
            if scenario == .replacedDuringRefresh {
                successor = WedgeFakeCodexController(runID: UUID(), responses: [])
                successor?.setRecoverySnapshotFailure()
                session.codexController = successor
                session.codexNeedsReconnect = false
            } else if scenario == .replacedWriter {
                let replacement = AgentTabSession(tabID: session.tabID)
                try replacement.testInstallPersistentSessionBinding(sessionID: XCTUnwrap(session.activeAgentSessionID))
                vm.test_replaceSessionForDeferredHydration(tabID: session.tabID, with: replacement)
            } else if scenario == .newerDraft {
                vm.storeDraftText(for: session.tabID, "Newer draft")
            } else if scenario == .stopped {
                session.stopState.invalidateScheduledStarts()
            } else {
                // Reinstall the same controller so only the generation distinguishes the stale result.
                let controller = try XCTUnwrap(session.codexController)
                let generation = session.codexControllerGeneration
                session.codexController = nil
                session.codexController = controller
                XCTAssertNotEqual(session.codexControllerGeneration, generation)
            }
            gate.release()
            await task.value
            await vm.runtimeSessionStore.messageDelivery.drain(for: ObjectIdentifier(session))
            if let successor {
                XCTAssertTrue(session.codexController === successor)
                XCTAssertTrue(successor.hasActiveThread)
                XCTAssertFalse(session.codexNeedsReconnect)
                XCTAssertEqual(successor.startedTurnCount, 0)
            }
            if scenario == .replacedWriter {
                XCTAssertTrue(vm.sessions[session.tabID]?.items.isEmpty == true)
                await fixture.coordinator.shutdownCodexSession(session)
            } else {
                XCTAssertNil(session.activeRunOwnership)
                XCTAssertNil(session.agentTask)
            }
        } else {
            let detail = guidance ?? (scenario == .timeout ? "timed out" : "Tool catalog not ready")
            try await AsyncTestWait.waitUntil("Fresh startup failure settles", timeout: 10) {
                session.items.contains { $0.kind == .error && $0.text.contains(detail) }
                    && session.activeRunOwnership == nil && session.agentTask == nil
            }
        }
        let rejectedID = try XCTUnwrap(inputID)
        let starts = scenario == .rejectedReplacement ? 2 : 1
        XCTAssertEqual(fixture.factory.controllers.flatMap(\.receivedExistingIDs), Array(repeating: nil, count: starts))
        XCTAssertTrue(fixture.factory.controllers.allSatisfy { $0.startedTurnCount == 0 })
        XCTAssertEqual(session.pendingHandoff.payload, payload)
        if scenario == .newerDraft {
            XCTAssertEqual(session.draftText, "Newer draft")
            XCTAssertTrue(session.items.contains { $0.id == rejectedID })
            XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
            XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(session))
            return
        }
        if scenario == .saveFailure {
            XCTAssertTrue(refusedSave)
            XCTAssertNil(readySave)
            XCTAssertTrue(AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session))
            XCTAssertEqual(session.draftText, text)
            return
        }
        guard [.rejected, .rejectedReplacement, .guidance].contains(scenario) else {
            XCTAssertNil(readySave)
            XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
            XCTAssertTrue(session.items.contains { $0.id == rejectedID })
            XCTAssertTrue(session.draftText.isEmpty)
            return
        }
        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready)
        XCTAssertEqual(session.draftText, text)
        let saved = try XCTUnwrap(readySave)
        XCTAssertEqual(saved.pendingHandoffPayload, payload)
        XCTAssertFalse(try XCTUnwrap(saved.transcript).turns.contains { $0.request?.id == rejectedID })

        if reload {
            // Clear the in-memory carrier so only hydration can restore it. The open tab owns the draft.
            await vm.runtimeSessionStore.persistence.flushSave(for: session.tabID)
            session.pendingHandoff = .init()
            session.hasLoadedPersistedState = false
            let restored = await vm.ensureSessionReady(tabID: session.tabID, reconnectActiveProviders: false)
            XCTAssertTrue(restored === session)
            XCTAssertTrue(restored.hasLoadedPersistedState)
            XCTAssertEqual(restored.pendingHandoff.providerSwitchDelivery, .ready)
            XCTAssertEqual(restored.pendingHandoff.payload, payload)
            XCTAssertEqual(restored.draftText, text)
        }
        XCTAssertEqual(session.items.prefix(historyIDs.count).map(\.id), historyIDs)
        XCTAssertFalse(session.items.contains { $0.id == rejectedID })
        XCTAssertFalse(AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(session))
        try await submitDraft()
        try await AsyncTestWait.waitUntil("Explicit retry clears the handover", timeout: 10) {
            session.pendingHandoff.providerSwitchDelivery == nil && fixture.factory.controllers.contains { $0.startedTurnCount > 0 }
        }
        XCTAssertEqual(fixture.factory.controllers.flatMap(\.receivedExistingIDs), Array(repeating: nil, count: starts + 1))
        XCTAssertEqual(fixture.factory.controllers.reduce(0) { $0 + $1.startedTurnCount }, 1)
        let turns = fixture.factory.controllers.flatMap(\.startedTexts)
        XCTAssertEqual(turns.count, 1)
        let sent = try XCTUnwrap(turns.first)
        XCTAssertEqual(sent.components(separatedBy: history).count, 2)
        XCTAssertEqual(sent.components(separatedBy: text).count, 2)
        XCTAssertEqual(session.items.count(where: { $0.kind == .user && $0.text == text }), 1)
    }

    func testLocalCompactResumesIdlePersistedThreadWithoutStartingTurn() async throws {
        let fixture = makeFixture([[.policyRequiredResume]])
        if let ownership = fixture.session.activeRunOwnership {
            _ = fixture.session.endRunAttempt(ifCurrent: ownership, source: "cold-local-compact")
        }
        fixture.session.runState = .idle
        fixture.session.codexNeedsReconnect = false
        addTeardownBlock { @MainActor in
            let runID = fixture.session.runID
            await fixture.coordinator.shutdownCodexSession(fixture.session)
            if let runID, let clientName = AgentProviderKind.codexExec.mcpClientNameHint {
                await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                    for: clientName, windowID: 1, runID: runID
                )
            }
        }
        var finished = false
        let compact = Task {
            let result = await fixture.coordinator.executeNativeSlashCommand(.compact, argumentsText: "", session: fixture.session)
            finished = true
            return result
        }
        addTeardownBlock {
            compact.cancel()
            _ = await compact.value
        }
        try await AsyncTestWait.waitUntil("local compact staged or completed", timeout: 4) {
            finished || fixture.coordinator.test_hasPendingCodexStart(for: fixture.session)
        }
        let controller = try XCTUnwrap(fixture.factory.controllers.last)
        XCTAssertEqual(controller.receivedExistingIDs, [Self.oldThreadID])
        XCTAssertEqual(controller.startedTurnCount, 0)
        XCTAssertEqual(controller.compactCount, 0)
        XCTAssertEqual(fixture.session.runState, .idle)
        try await MCPRoutingWaiter.shared.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
        let result = await compact.value
        guard case .succeeded = result else {
            return XCTFail("Local compact must resume the persisted idle thread: \(result)")
        }
        XCTAssertEqual(controller.compactCount, 1)
        XCTAssertEqual(controller.startedTurnCount, 0)
        XCTAssertEqual(fixture.factory.controllers.count, 1)
        assertOldTuple(fixture.session)
    }

    func testColdCompactionAfterRouteRevocationInstallsPolicyBeforeDiscovery() async throws {
        let fixture = makeFixture(restored: true, [
            [.success(Self.oldThreadID)],
            [.policyRequiredResume],
            [.policyRequiredResume]
        ])
        addTeardownBlock { @MainActor in
            let runID = fixture.session.runID
            await fixture.coordinator.shutdownCodexSession(fixture.session)
            if let runID,
               let clientName = AgentProviderKind.codexExec.mcpClientNameHint
            {
                await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                    for: clientName,
                    windowID: 1,
                    runID: runID
                )
            }
        }
        // Host composition installs terminal ownership before dispatch; native execution
        // must not depend on an attached presentation to bootstrap, compact or send.
        _ = fixture.viewModel.runService
        fixture.viewModel.detachRunPresentation()
        let failedStart = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        addTeardownBlock {
            failedStart.cancel()
            await failedStart.value
        }
        try await waitForPendingStart(fixture, description: "initial route to revoke")
        let revokedRunID = try XCTUnwrap(fixture.session.runID)
        await MCPRoutingWaiter.shared.notifyFailed(runID: revokedRunID)
        await failedStart.value
        let oldPolicyRemains = await hasPendingPolicy(for: revokedRunID)
        XCTAssertFalse(oldPolicyRemains)
        XCTAssertNil(fixture.session.codexController)
        assertOldTuple(fixture.session)

        fixture.session.runState = .idle
        let compact = Task {
            await fixture.coordinator.startOversightCompaction(
                session: fixture.session,
                expectedThreadID: Self.oldThreadID,
                isStillAdmissible: { true }
            )
        }
        addTeardownBlock {
            compact.cancel()
            _ = await compact.value
        }
        try await waitForPendingStart(fixture, description: "cold compact after revocation")
        let controller = try XCTUnwrap(fixture.factory.controllers.last)
        XCTAssertEqual(fixture.factory.controllers.count, 2)
        XCTAssertEqual(controller.receivedExistingIDs, [Self.oldThreadID])
        XCTAssertEqual(controller.startedTurnCount, 0)
        XCTAssertEqual(controller.compactCount, 0, "Compaction must wait for owned routing")
        XCTAssertEqual(fixture.session.runState, .idle, "Resume must not manufacture an active model turn")
        let compactRunID = try XCTUnwrap(fixture.session.runID)
        XCTAssertNotEqual(compactRunID, revokedRunID)
        await MCPRoutingWaiter.shared.notifyRouted(runID: compactRunID)
        let outcome = await compact.value
        XCTAssertEqual(outcome, .started)
        XCTAssertEqual(controller.compactCount, 1)
        XCTAssertEqual(controller.startedTurnCount, 0)
        assertOldTuple(fixture.session)
        XCTAssertFalse(fixture.coordinator.test_hasPendingCodexStart(for: fixture.session))
        XCTAssertFalse(fixture.session.items.contains { $0.text.contains("Started a fresh thread") })

        if let ownership = fixture.session.activeRunOwnership {
            _ = fixture.session.endRunAttempt(ifCurrent: ownership, source: "fake-compact-completed")
        }
        _ = try installRestoredBinding(fixture)
        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "send-after-cold-compact")
        let send = Task {
            await fixture.coordinator.test_sendCodexNativeMessage(
                session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "continue", attachments: []
            )
        }
        addTeardownBlock {
            send.cancel()
            _ = await send.value
        }
        // Synthetic routing left no live app connection, so the ordinary send must rebind.
        try await waitForPendingStart(fixture, description: "send after cold compact")
        XCTAssertEqual(fixture.factory.controllers.count, 3)
        let sendController = try XCTUnwrap(fixture.factory.controllers.last)
        XCTAssertEqual(sendController.receivedExistingIDs, [Self.oldThreadID])
        XCTAssertEqual(sendController.startedTurnCount, 0)
        try await MCPRoutingWaiter.shared.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
        let sendOutcome = await send.value
        XCTAssertTrue(sendOutcome.didSend)
        XCTAssertEqual(sendController.startedTurnCount, 1)
        XCTAssertEqual(sendController.compactCount, 0)
        assertOldTuple(fixture.session)
    }

    /// Routing is synthetic; assert pending-policy cleanup rather than live socket admission.
    func testColdResumeFailureAfterRoutedCleansOnlyItsOwnedStartup() async throws {
        for superseded in [false, true] {
            let gate = TestReleaseFence(name: "routed compact resume failure")
            let fixture = makeFixture([[.routedThenResumeFailure(gate)]])
            fixture.session.runState = .idle
            addTeardownBlock { @MainActor in
                let runID = fixture.session.runID
                await fixture.coordinator.shutdownCodexSession(fixture.session)
                if let runID, let clientName = AgentProviderKind.codexExec.mcpClientNameHint {
                    await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                        for: clientName, windowID: 1, runID: runID
                    )
                    await MCPRoutingWaiter.shared.cleanup(runID: runID)
                }
            }
            let compact = Task {
                await fixture.coordinator.startOversightCompaction(
                    session: fixture.session,
                    expectedThreadID: Self.oldThreadID,
                    isStillAdmissible: { true }
                )
            }
            addTeardownBlock {
                compact.cancel()
                gate.release()
                _ = await compact.value
            }
            let entered = await gate.waitUntilEntered(timeout: 4)
            XCTAssertTrue(entered)
            let controller = try XCTUnwrap(fixture.factory.controllers.first)
            let runID = try XCTUnwrap(fixture.session.runID)
            let successor = WedgeFakeCodexController(runID: runID, responses: [])
            if superseded {
                fixture.session.beginRunAttempt(source: "compact-successor")
                fixture.session.codexController = successor
                try await ServerNetworkManager.shared.installClientConnectionPolicy(
                    for: XCTUnwrap(AgentProviderKind.codexExec.mcpClientNameHint),
                    windowID: 1, restrictedTools: [], tabID: fixture.session.tabID,
                    runID: runID, purpose: .agentModeRun, requiresExpectedAgentPID: true
                )
            }
            let attemptBeforeFailure = fixture.session.activeRunAttemptID
            let itemsBeforeFailure = fixture.session.items.count
            gate.release()
            let outcome = await compact.value
            try await AsyncTestWait.waitUntil("failed compact controller retired", timeout: 4) {
                controller.shutdownCount == 1
            }
            let pendingPolicyRemains = await hasPendingPolicy(for: runID)
            XCTAssertEqual(pendingPolicyRemains, superseded)
            if superseded {
                XCTAssertEqual(fixture.session.codexController.map(ObjectIdentifier.init), ObjectIdentifier(successor))
                XCTAssertEqual(successor.shutdownCount, 0)
                XCTAssertEqual(fixture.session.items.count, itemsBeforeFailure)
            } else {
                XCTAssertNil(fixture.session.codexController)
            }
            XCTAssertEqual(fixture.factory.controllers.count, 1)
            XCTAssertEqual(controller.receivedExistingIDs, [Self.oldThreadID])
            XCTAssertEqual(outcome, .notStarted)
            XCTAssertFalse(fixture.coordinator.test_hasPendingCodexStart(for: fixture.session))
            XCTAssertEqual(controller.startedTurnCount, 0)
            XCTAssertEqual(controller.compactCount, 0)
            XCTAssertEqual(fixture.session.runState, .idle)
            XCTAssertEqual(fixture.session.activeRunAttemptID, attemptBeforeFailure)
            assertOldTuple(fixture.session)
        }
    }

    func testAcquisitionFailureRetiresPreparedColdCompactController() async throws {
        let fixture = makeFixture([[]], mcpServerEnabler: { false })
        fixture.session.runState = .idle
        addTeardownBlock { @MainActor in
            await fixture.coordinator.shutdownCodexSession(fixture.session)
        }
        let outcome = await fixture.coordinator.startOversightCompaction(
            session: fixture.session, expectedThreadID: Self.oldThreadID, isStillAdmissible: { true }
        )
        let controller = try XCTUnwrap(fixture.factory.controllers.first)
        XCTAssertEqual(outcome, .notStarted)
        XCTAssertNil(fixture.session.codexController, "Failed provisioning must not strand the prepared idle controller")
        XCTAssertEqual(controller.shutdownCount, 1)
        XCTAssertEqual(controller.startedTurnCount, 0)
        XCTAssertEqual(controller.compactCount, 0)
        XCTAssertTrue(controller.receivedExistingIDs.isEmpty)
        XCTAssertFalse(fixture.coordinator.test_hasPendingCodexStart(for: fixture.session))
        assertOldTuple(fixture.session)
    }

    func testRoutingQualificationSupersessionPreservesSameRunPolicy() async throws {
        let gate = TestReleaseFence(name: "cold compact route-owner validation")
        let fixture = makeFixture([[.policyRequiredResume]], routeOwnerValidator: { _, _, _, _ in
            await gate.enterAndWait()
            return true
        })
        fixture.session.runState = .idle
        let compact = Task {
            await fixture.coordinator.startOversightCompaction(
                session: fixture.session, expectedThreadID: Self.oldThreadID, isStillAdmissible: { true }
            )
        }
        addTeardownBlock { @MainActor in
            compact.cancel()
            gate.release()
            _ = await compact.value
            let runID = fixture.session.runID
            await fixture.coordinator.shutdownCodexSession(fixture.session)
            if let runID, let clientName = AgentProviderKind.codexExec.mcpClientNameHint {
                await ServerNetworkManager.shared.revokeClientConnectionPolicy(for: clientName, windowID: 1, runID: runID)
                await MCPRoutingWaiter.shared.cleanup(runID: runID)
            }
        }
        try await waitForPendingStart(fixture)
        let runID = try XCTUnwrap(fixture.session.runID)
        await MCPRoutingWaiter.shared.notifyRouted(runID: runID)
        let entered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered)
        let original = try XCTUnwrap(fixture.factory.controllers.first)
        let successor = WedgeFakeCodexController(runID: runID, responses: [])
        fixture.session.beginRunAttempt(source: "cold compact route successor")
        fixture.session.codexController = successor
        try await ServerNetworkManager.shared.installClientConnectionPolicy(
            for: XCTUnwrap(AgentProviderKind.codexExec.mcpClientNameHint), windowID: 1,
            restrictedTools: [], tabID: fixture.session.tabID, runID: runID,
            purpose: .agentModeRun, requiresExpectedAgentPID: true
        )
        await MCPRoutingWaiter.shared.cleanup(runID: runID)
        await MCPRoutingWaiter.register(runID: runID)
        await MCPRoutingWaiter.notifyRouted(runID: runID)
        let successorAttempt = fixture.session.activeRunAttemptID
        let successorItems = fixture.session.items.count
        gate.release()
        let outcome = await compact.value
        let policyRemains = await hasPendingPolicy(for: runID)
        XCTAssertEqual(outcome, .notStarted)
        XCTAssertTrue(policyRemains, "A stale compact routing callback must not revoke the successor's policy")
        XCTAssertEqual(fixture.session.codexController.map(ObjectIdentifier.init), ObjectIdentifier(successor))
        XCTAssertEqual(successor.shutdownCount, 0)
        let routingOutcome = await MCPRoutingWaiter.currentTerminalOutcome(runID: runID)
        XCTAssertEqual(routingOutcome, .routed)
        XCTAssertEqual(fixture.session.activeRunAttemptID, successorAttempt)
        XCTAssertEqual(fixture.session.items.count, successorItems)
        try await AsyncTestWait.waitUntil("superseded controller retired", timeout: 4) { original.shutdownCount == 1 }
        XCTAssertEqual(original.compactCount, 0)
        XCTAssertEqual(original.startedTurnCount, 0)
        assertOldTuple(fixture.session)
    }

    func testComputerUseLegacyApprovalSurfacesAndRejectsRememberedAnswers() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(false)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([])
        let session = fixture.session
        let controller = WedgeFakeCodexController(runID: UUID(), responses: [])
        session.codexController = controller
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
        let request = makeLegacyApprovalRequest()
        let questionID = try XCTUnwrap(request.questions.first?.id)
        let command = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: installRestoredBinding(fixture)))
        await fixture.coordinator.test_handleCodexNativeEvent(.requestUserInput(request), session: session, sourceController: controller)
        XCTAssertEqual(session.pendingUserInputRequest?.id, request.id, "Frozen armed scope must surface approval even with the global setting OFF")
        XCTAssertEqual(session.pendingUserInputRequest?.questions.first?.options.map(\.label), ["Allow", "Deny"], "Remembered and unknown approval options must not be offered")
        // Continue probing submission even on the known-bad autoanswer path.
        if session.pendingUserInputRequest == nil { session.pendingUserInputRequest = request }
        for remembered in ["Allow for this session", "AlwaysAllow", "Allow forever", "user_note: Allow for this session"] {
            fixture.viewModel.interactionRuntime.submitUserInputResponse(command: command, requestID: request.id, response: .init(answersByQuestionID: [questionID: [remembered]]))
            XCTAssertEqual(session.pendingUserInputRequest?.id, request.id, "Rejected answers must preserve the pending review: \(remembered)")
            if session.pendingUserInputRequest == nil { session.pendingUserInputRequest = request }
        }
        fixture.viewModel.interactionRuntime.submitUserInputResponse(command: command, requestID: UUID(), response: .init(answersByQuestionID: [questionID: ["Allow"]]))
        XCTAssertEqual(session.pendingUserInputRequest?.id, request.id, "A stale request ID must not consume the prompt")
        fixture.viewModel.interactionRuntime.submitUserInputResponse(command: command, requestID: request.id, response: .init(answersByQuestionID: [questionID: ["Allow"]]))
        try await AsyncTestWait.waitUntil("explicit one-shot legacy answer", timeout: 4) { controller.qaUserInputAnswers[questionID] == ["Allow"] }
        XCTAssertEqual(controller.qaResponseCount, 1, "Only the explicit one-shot response may reach the controller")
        XCTAssertNil(session.pendingUserInputRequest)
        await fixture.coordinator.shutdownCodexSession(session)
    }

    func testOrdinaryLegacyApprovalRetainsAutomaticSessionAnswer() async throws {
        for optedIn in [false, true] {
            CodexComputerUseWorkflow.setEnabledForTesting(optedIn)
            let fixture = makeFixture([])
            let session = fixture.session
            let controller = WedgeFakeCodexController(runID: UUID(), responses: [])
            session.codexController = controller
            session.codexControllerFeatureState = .init(computerUseEnabled: false, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
            let request = makeLegacyApprovalRequest()
            let questionID = try XCTUnwrap(request.questions.first?.id)
            await fixture.coordinator.test_handleCodexNativeEvent(.requestUserInput(request), session: session, sourceController: controller)
            try await AsyncTestWait.waitUntil("ordinary automatic legacy answer", timeout: 4) { controller.qaResponseCount == 1 }
            XCTAssertNil(session.pendingUserInputRequest)
            XCTAssertEqual(controller.qaUserInputAnswers[questionID], ["Allow for this session"])
            await fixture.coordinator.shutdownCodexSession(session)
        }
        CodexComputerUseWorkflow.setEnabledForTesting(nil)
    }

    func testArmedLegacyApprovalsRequireRepoPromptProvenanceAndRemainOneShot() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let cases: [(String?, String, Bool, Bool)] = [
            ("RepoPromptCE", "apply_edits", true, true),
            ("computer-use", "apply_edits", true, true),
            ("computer-use", "apply_edits", false, false),
            ("NotRepoPromptCE", "mcp__RepoPromptCE__apply_edits", false, true),
            (nil, "apply_edits", false, true),
            ("RepoPromptCE", "mcp__OtherServer__apply_edits", false, true)
        ]
        for (server, tool, autoApproved, fullAccess) in cases {
            let fixture = makeFixture([])
            fixture.session.permissionProfile = .providerOverride(.codex(fullAccess ? .fullAccess : .autoReview))
            let controller = WedgeFakeCodexController(runID: UUID(), responses: [])
            fixture.session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
            fixture.session.codexController = controller
            fixture.session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
            var params: [String: Any] = [
                "threadId": Self.oldThreadID, "turnId": "legacy-turn", "itemId": "legacy-approval", "toolName": tool,
                "questions": [["id": "mcp_tool_call_approval_apply_edits", "header": "MCP approval", "question": "Allow this tool?", "options": [
                    ["label": "Allow for this session", "description": "Remember"],
                    ["label": "Allow", "description": "One call"],
                    ["label": "Cancel", "description": "Refuse"]
                ]]]
            ]
            if let server { params["serverName"] = server }
            let request = try XCTUnwrap(CodexNativeSessionController.parseRequestUserInputRequest(receipt: .fixture(.int(91)), method: "item/tool/requestUserInput", params: params, activeThreadID: Self.oldThreadID, currentTurnID: "legacy-turn"))
            await fixture.coordinator.test_handleCodexNativeEvent(.requestUserInput(request), session: fixture.session, sourceController: controller)
            if autoApproved {
                XCTAssertNil(fixture.session.pendingUserInputRequest, "Verified RepoPrompt tools must retain their normal approval policy")
                try await AsyncTestWait.waitUntil("verified RepoPrompt one-shot answer", timeout: 2) { controller.qaResponseCount == 1 }
                XCTAssertEqual(controller.qaUserInputAnswers, ["mcp_tool_call_approval_apply_edits": ["Allow"]], "Arming must not add remembered permission")
            } else {
                XCTAssertEqual(fixture.session.pendingUserInputRequest?.id, request.id)
                XCTAssertEqual(controller.qaResponseCount, 0)
            }
            await fixture.coordinator.shutdownCodexSession(fixture.session)
        }
    }

    func testArmedRequestUserInputCardSubmitRequiresOneShotSelection() {
        let request = makeLegacyApprovalRequest()
        let questionID = "mcp_tool_call_approval_read_file"
        let empty = [questionID: AgentRequestUserInputQuestionDraft()]
        let allowOnce = [questionID: AgentRequestUserInputQuestionDraft(selectedOptionIndex: 0)]
        let remembered = [questionID: AgentRequestUserInputQuestionDraft(selectedOptionIndex: 1)]

        XCTAssertFalse(AgentRequestUserInputCard.canSubmit(request: request, drafts: empty, allowsRememberedDecision: false))
        XCTAssertTrue(AgentRequestUserInputCard.canSubmit(request: request, drafts: allowOnce, allowsRememberedDecision: false))
        XCTAssertFalse(AgentRequestUserInputCard.canSubmit(request: request, drafts: remembered, allowsRememberedDecision: false))
        XCTAssertTrue(AgentRequestUserInputCard.canSubmit(request: request, drafts: empty, allowsRememberedDecision: true))
    }

    private func makeLegacyApprovalRequest() -> AgentRequestUserInputRequest {
        .init(receipt: .fixture(.int(91)), method: "item/tool/requestUserInput", threadID: Self.oldThreadID, turnID: "legacy-turn", itemID: "legacy-approval", questions: [
            .init(id: "mcp_tool_call_approval_read_file", header: "MCP approval", question: "Allow this tool?", isOther: true, isSecret: false, options: [
                .init(label: "Allow", description: "One call"),
                .init(label: "Allow for this session", description: "Remember"),
                .init(label: "AlwaysAllow", description: "Remember"),
                .init(label: "Allow forever", description: "Unknown persistent choice"),
                .init(label: "Deny", description: "Refuse")
            ])
        ])
    }

    func testComputerUseIconProjectionIsPureAndHidesIneligibleChats() throws {
        var discoveries = 0
        let fixture = makeFixture([], companionReady: { discoveries += 1
            return true
        })
        let vm = fixture.viewModel
        let session = fixture.session
        session.runState = .idle
        XCTAssertTrue(vm.computerUseComposerProps(session: session).isVisible)
        XCTAssertFalse(vm.computerUseComposerProps(session: session).isOn)
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        XCTAssertTrue(vm.computerUseComposerProps(session: session).isOn)
        for provider in [AgentProviderKind.claudeCode, .cursor] {
            session.selectedAgent = provider
            XCTAssertEqual(vm.computerUseComposerProps(session: session), .hidden)
        }
        session.selectedAgent = .codexExec
        session.parentSessionID = UUID()
        XCTAssertEqual(vm.computerUseComposerProps(session: session), .hidden)
        session.parentSessionID = nil
        session.mcpControlActivationGeneration = 1
        XCTAssertTrue(vm.computerUseComposerProps(session: session).isVisible)
        session.mcpControlActivationGeneration = 0
        session.createdByOverseerSessionID = UUID()
        XCTAssertTrue(vm.computerUseComposerProps(session: session).isVisible)
        session.createdByOverseerSessionID = nil
        _ = try XCTUnwrap(vm.test_ensureSessionBoundToTab(session))
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: session.tabID)
        vm.monitorPillPropsByEndpoint[endpoint] = .init(
            sessionID: session.activeAgentSessionID, endpoint: endpoint, outbound: [],
            inbound: [.init(
                linkID: UUID(),
                generation: 1,
                observerSessionID: UUID(),
                observerEndpoint: endpoint,
                displayName: "Observer",
                providerDisplayName: nil
            )], recentNotices: [], canAddReason: nil
        )
        XCTAssertTrue(vm.computerUseComposerProps(session: session).isVisible)
        XCTAssertEqual(discoveries, 0, "Painting must never discover or provision the companion")
    }

    func testComputerUseMCPTopLevelCanArmButChildAndDeliveredCommandsCannot() async {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([])
        let vm = fixture.viewModel
        let session = fixture.session
        session.runState = .idle
        session.isMCPOriginated = true
        session.createdByOverseerSessionID = UUID()
        session.mcpControlActivationGeneration = 1
        for local in [false, true] {
            let result = vm.submitUserTurn(text: "/computer-use inspect the screen", tabID: session.tabID, isLocalComposerInput: local)
            guard case .blocked = result else { return XCTFail("Only an admitted composer claim may arm") }
            XCTAssertFalse(session.isCodexComputerUseArmed)
        }
        await vm.toggleComputerUse(tabID: session.tabID, expectedSessionIdentity: ObjectIdentifier(session))
        XCTAssertTrue(session.isCodexComputerUseArmed)
        let activation = session.pendingCodexComputerUseActivation?.id
        let delivered = vm.submitUserTurn(text: "/computer-use inspect the screen", tabID: session.tabID, isLocalComposerInput: false)
        guard case .blocked = delivered else { return XCTFail("Delivered /computer-use cannot acquire local consent") }
        XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activation)
        let admitted = await fixture.coordinator.test_computerUseForNextTurn(session: session)
        XCTAssertTrue(admitted)
        await vm.toggleComputerUse(tabID: session.tabID, expectedSessionIdentity: ObjectIdentifier(session))
        session.parentSessionID = UUID()
        await vm.toggleComputerUse(tabID: session.tabID, expectedSessionIdentity: ObjectIdentifier(session))
        XCTAssertFalse(session.isCodexComputerUseArmed)
        let childMessage = await vm.armComputerUseForLocalUser(session: session)
        XCTAssertEqual(childMessage, CodexComputerUseWorkflow.ineligibleMessage)
        let detached = AgentTabSession(tabID: UUID())
        detached.selectedAgent = .codexExec
        let detachedMessage = await vm.armComputerUseForLocalUser(session: detached)
        XCTAssertEqual(detachedMessage, CodexComputerUseWorkflow.ineligibleMessage)
        XCTAssertEqual(CodexComputerUseWorkflow.ineligibleMessage, "Computer Use requires a top-level native Codex session with its own tab, the feature enabled, and an available companion. Enable it locally in that tab.")
    }

    func testLocalComputerUseComposerFirstSendArmsOnlyFreshDestinationAndStartsProvider() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let preflight = CodexComputerUseWorkflow.RuntimeAdmissionPreflight(load: { nil })
        XCTAssertEqual(preflight.cachedMessage, CodexComputerUseWorkflow.checkingRuntimeMessage)
        let fixture = try makeSubmissionFixture(runtimeUnavailableMessage: { preflight.cachedMessage }, runtimePreflight: { await preflight.check() })
        let vm = fixture.viewModel
        let source = fixture.session
        // The endpoint-only fixture does not install foreground creation composition. Supply the
        // real prompt/carrier and isolated durable storage before exercising configured creation.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ComputerUseFirstSend-\(UUID())")
        let root = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        await fixture.workspaceManager.awaitInitialized()
        var workspace = try XCTUnwrap(fixture.workspaceManager.activeWorkspace)
        workspace.ephemeralFlag = false
        workspace.customStoragePath = root
        fixture.workspaceManager.workspaces = [workspace]
        fixture.workspaceManager.activeWorkspace = workspace
        let prompt = fixture.workspaceManager.promptViewModel
        prompt.loadComposeTabsFromWorkspace(workspace)
        vm.promptManager = prompt
        let api = try XCTUnwrap(prompt.apiSettingsViewModel)
        api.isCodexConnected = true // Availability belongs to this fixture's fake controller.
        let text = "/computer-use inspect the screen"
        let claim = try claimLocalComposerTurn(text, session: source, viewModel: vm)
        XCTAssertEqual(claim.attempt.target.route, .createAgentSessionFromSourceTab)

        let result = await vm.executeComposerSubmitAttempt(
            text: text,
            claim: claim,
            createAndActivateSessionTab: {
                // Exercise production creation/configuration/save before the pending-start alias
                // is installed. Only focus uses the fixture override; no binding is repaired here.
                let created = await vm.createAndActivateSessionTab()
                // Initial settings discovery can complete across creation's awaits. Publish the
                // fake controller's availability at the returned creation boundary as well.
                api.isCodexConnected = true
                XCTAssertTrue(vm.agentAvailabilityContext.codexAvailable)
                if let created { vm.test_setCurrentTabIDOverride(created) }
                return created
            }
        )
        XCTAssertEqual(result, .submitted)
        let destination = try XCTUnwrap(vm.sessions.values.first { $0 !== source })
        XCTAssertNotNil(destination.persistentSessionBindingIdentity)
        XCTAssertTrue(destination.isCodexComputerUseArmed)
        XCTAssertFalse(source.isCodexComputerUseArmed)
        XCTAssertTrue(source.items.isEmpty, "The source must not receive the destination's turn")
        try await assertComputerUseProviderStart(fixture, session: destination)
        let controller = try XCTUnwrap(fixture.factory.controllers.first)
        let approval = AgentApprovalRequest(requestID: .codex(.fixture(.int(91))), method: "item/commandExecution/requestApproval", kind: .commandExecution, threadID: "submission-thread", turnID: "first-turn", itemID: "first-approval")
        await fixture.coordinator.test_handleCodexNativeEvent(.approvalRequest(approval), session: destination, sourceController: controller)
        XCTAssertEqual(destination.pendingApproval?.id, approval.id)
        // This is the card's capture expression, without test-only restoration or binding repair:
        // first-save admission must complete before the first provider prompt is answerable.
        let responseCommand = try XCTUnwrap(vm.activeSession?.activeAgentSessionID.flatMap { try? vm.runtimeCommand(sessionID: $0) })
        XCTAssertTrue(responseCommand.writer.session === destination)
        XCTAssertTrue(vm.interactionRuntime.submitApprovalDecision(command: responseCommand, requestID: approval.id, decision: .accept))
        XCTAssertFalse(vm.interactionRuntime.submitApprovalDecision(command: responseCommand, requestID: approval.id, decision: .accept))
        await vm.interactionRuntime.drainPendingEffects(for: destination)
        XCTAssertEqual(controller.qaResponseCount, 1)
        XCTAssertNil(destination.pendingApproval)
    }

    func testLocalComputerUseComposerExistingSessionArmsAndStartsProvider() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = try makeSubmissionFixture()
        let vm = fixture.viewModel
        let session = fixture.session
        _ = try installRestoredBinding(fixture)
        let text = "/computer-use inspect the screen"
        let claim = try claimLocalComposerTurn(text, session: session, viewModel: vm)
        XCTAssertNotEqual(claim.attempt.target.route, .createAgentSessionFromSourceTab)
        let result = await vm.executeComposerSubmitAttempt(
            text: text,
            claim: claim,
            createAndActivateSessionTab: {
                XCTFail("An existing session must not create a destination")
                return nil
            }
        )
        XCTAssertEqual(result, .submitted)
        XCTAssertTrue(session.isCodexComputerUseArmed)
        try await assertComputerUseProviderStart(fixture, session: session)
    }

    func testStoppedComputerUseComposerCannotArmAfterFinalPreflight() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let gate = AgentSessionLinkStopSignal<Void>()
        var preflights = 0
        let fixture = try makeSubmissionFixture(runtimePreflight: {
            preflights += 1
            if preflights == 2 { await gate.value() }
            return nil
        })
        let vm = fixture.viewModel
        let session = fixture.session
        _ = try installRestoredBinding(fixture)
        let text = "/computer-use inspect the screen"
        let claim = try claimLocalComposerTurn(text, session: session, viewModel: vm)
        let submission = Task { await vm.executeComposerSubmitAttempt(text: text, claim: claim) }
        defer { gate.finish(())
            submission.cancel()
        }
        try await AsyncTestWait.waitUntil("suspend the final Computer Use preflight", timeout: 3) { preflights == 2 }
        await vm.cancelAgentRun(tabID: session.tabID)
        XCTAssertTrue(claim.cancellation.isWithdrawn)
        gate.finish(())
        _ = await submission.value
        XCTAssertNil(session.pendingCodexComputerUseActivation)
        XCTAssertTrue(fixture.factory.controllers.isEmpty)
    }

    func testLocallyArmedChatRunsRemoteSessionLinkSendWithComputerUse() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = try makeSubmissionFixture()
        let vm = fixture.viewModel
        let session = fixture.session
        let sessionID = try installRestoredBinding(fixture)
        let candidate = try XCTUnwrap(vm.agentSessionLinkCandidate(
            tabID: session.tabID, sessionID: sessionID, tabName: "Target", isWindowClosing: false
        ))
        vm.test_setAgentSessionSaver { _, _, _ in
            FileManager.default.temporaryDirectory.appendingPathComponent("linked-send-test.json")
        }
        await vm.toggleComputerUse(tabID: session.tabID, expectedSessionIdentity: ObjectIdentifier(session))
        let request = computerUseRemoteRequest("inspect the screen")
        let outcome = await vm.linkExecutionRuntime.agentSessionLinkPerformSend(
            to: candidate, request: request,
            liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
            commitAuthorization: { .committed }
        )
        guard case let .delivered(delivery) = outcome else { return XCTFail("Expected delivery: \(outcome)") }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
        try await assertComputerUseProviderStart(fixture, session: session)
        let envelope = AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: request.observerSessionID, sourceName: request.observerDisplayName,
            linkID: request.linkID, linkGeneration: request.linkGeneration,
            message: request.message, framing: request.framing
        )
        let expected = CodexComputerUseWorkflow.renderProviderPrompt(userInstructions: envelope)
        XCTAssertEqual(fixture.factory.controllers.first?.startedTexts, [expected])
        XCTAssertEqual(session.items.first(where: { $0.kind == .user })?.dispatchedProviderText, expected)
    }

    func testManagedSteerStoresExactProviderPayloadInArmedAndUnarmedChats() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        for (armed, external) in [(true, false), (false, false), (true, true), (false, true)] {
            let fixture = try makeSubmissionFixture()
            let vm = fixture.viewModel
            let session = fixture.session
            let sessionID = try installRestoredBinding(fixture)
            let candidate = try XCTUnwrap(vm.agentSessionLinkCandidate(
                tabID: session.tabID, sessionID: sessionID, tabName: "Target", isWindowClosing: false
            ))
            if armed {
                await vm.toggleComputerUse(tabID: session.tabID, expectedSessionIdentity: ObjectIdentifier(session))
            }
            XCTAssertEqual(vm.submitUserTurn(text: "inspect the screen", tabID: session.tabID), .submitted)
            try await AsyncTestWait.waitUntil("initial turn reaches fake provider", timeout: 4) {
                fixture.factory.controllers.first?.startedTurnCount == 1
            }
            let controller = try XCTUnwrap(fixture.factory.controllers.first)
            await fixture.coordinator.test_handleCodexNativeEvent(
                .turnStarted(turnID: "armed-turn"), session: session, sourceController: controller
            )
            let request = computerUseRemoteRequest("continue remotely")
            let metadata: AgentExternalInputMetadata? = external ? .init(origin: .externalClient, context: "ref <x>") : nil
            let envelope = if external {
                AgentModeViewModel.externalClientMessageFrame(request.message, context: metadata?.context)
            } else {
                AgentSessionLinkMessageEnvelope.render(
                    sourceSessionID: request.observerSessionID, sourceName: request.observerDisplayName,
                    linkID: request.linkID, linkGeneration: request.linkGeneration,
                    message: request.message, framing: .management
                )
            }
            let sink = AgentSessionLinkManagedSteerSink()
            if external {
                XCTAssertTrue(vm.submitNoncomposerSteer(
                    tabID: session.tabID,
                    session: session,
                    displayText: request.message,
                    turn: .init(endpoint: candidate.domainEndpoint, providerText: envelope, externalInputMetadata: metadata, sink: sink),
                    route: .codex
                ))
            } else {
                XCTAssertTrue(vm.submitAgentSessionLinkManagedSteer(
                    tabID: session.tabID, session: session, displayText: request.message,
                    turn: .init(candidate: candidate, providerText: envelope, attribution: request.attribution, sink: sink),
                    route: .codex
                ))
            }
            let outcome = await sink.awaitOutcome(timeoutSeconds: 4)
            XCTAssertEqual(outcome, .delivered(.steered))
            let expected = armed ? CodexComputerUseWorkflow.renderProviderPrompt(userInstructions: envelope) : envelope
            XCTAssertEqual(controller.steeredTexts, [expected])
            let row = try XCTUnwrap(session.items.last(where: { $0.kind == .user }))
            XCTAssertEqual(row.dispatchedProviderText, controller.steeredTexts.last, "Stored managed payload must equal transport payload (armed: \(armed))")
            XCTAssertEqual(row.dispatchedProviderText, expected)
            XCTAssertEqual(row.text, request.message)
            XCTAssertEqual(row.externalInputMetadata, metadata)
            XCTAssertEqual(row.crossSessionAttribution, external ? nil : request.attribution)
            XCTAssertNil(row.userInputOrigin)
            XCTAssertEqual(fixture.factory.computerUseEnabledFlags, [armed])
            XCTAssertEqual(session.isCodexComputerUseArmed, armed)
            XCTAssertEqual(controller.startedTurnCount, 1)
        }
    }

    private func computerUseRemoteRequest(_ text: String) -> AgentSessionLinkSendRequest {
        .init(
            linkID: UUID(), linkGeneration: 1,
            observerEndpoint: DomainAgentSessionLinkEndpointIdentity(
                windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            ),
            observerDisplayName: "Observer", message: text, workflow: nil
        )
    }

    func testRemoteMCPGoalInLocallyArmedChatStartsComputerUseController() async throws {
        try await assertRemoteMCPGoalStart(locallyArmed: true)
    }

    func testRemoteMCPGoalInUnarmedChatStartsOrdinaryControllerWithoutArming() async throws {
        try await assertRemoteMCPGoalStart(locallyArmed: false)
    }

    func testDeliveredComputerUseCannotArmOrStartControllerInUnarmedChat() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = try makeSubmissionFixture()
        let vm = fixture.viewModel
        let session = fixture.session
        let sessionID = try installRestoredBinding(fixture)
        _ = try await vm.mcpActivateControlContext(
            forTabID: session.tabID, sessionID: sessionID, originatingConnectionID: nil
        )
        do {
            _ = try await vm.mcpDispatchInstruction(
                sessionID: sessionID, text: "/computer-use inspect the screen", allowStartingRun: true
            )
            XCTFail("Delivered /computer-use must not acquire local consent")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Enable Computer Use in this tab before submitting /computer-use."))
        }
        XCTAssertFalse(session.isCodexComputerUseArmed)
        XCTAssertNil(session.codexController)
        XCTAssertNil(session.codexControllerFeatureState)
        XCTAssertTrue(fixture.factory.controllers.isEmpty)
        XCTAssertEqual(fixture.factory.computerUseEnabledFlags, [])
        XCTAssertTrue(session.items.isEmpty)
    }

    /// These control and delivery tests start with an existing restored app session, even when
    /// its provider conversation is new. Fresh composer creation is exercised separately.
    private func installRestoredBinding(_ fixture: Fixture) throws -> UUID {
        let sessionID = UUID()
        _ = try XCTUnwrap(fixture.viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: fixture.session, updateWorkspaceMetadata: true
        ))
        XCTAssertFalse(fixture.session.permitsBoundOperationAndSave)
        XCTAssertNotNil(fixture.session.operationAdmissionFailureMessage)
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertTrue(fixture.session.permitsBoundOperationAndSave)
        XCTAssertNil(fixture.session.operationAdmissionFailureMessage)
        return sessionID
    }

    private func makeCanonicalSwitchSubmissionFixture(
        plans: [[WedgeFakeCodexController.Response]], authRecovery: any CodexManagedAuthRecovering
    ) async throws -> Fixture {
        let factory = WedgeControllerFactory(plans: plans)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CanonicalCodexSwitch-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tabID = UUID()
        let sessionID = UUID()
        let vm = AgentModeViewModel(
            testWindowID: 1, testWorkspacePath: root.path, shouldManageCodexTooling: false,
            codexControllerFactory: { runID, _, _, _, _, _ in factory.make(runID: runID) },
            mcpServerEnabler: { true }, testCodexManagedAuthRecovery: authRecovery
        )
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: vm, tabID: tabID, name: "Canonical Codex switch")
        let workspace = WorkspaceModel(
            name: "Canonical Codex switch", repoPaths: [], customStoragePath: root,
            composeTabs: [.init(id: tabID, name: "Source", activeAgentSessionID: sessionID)], activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        let prompt = manager.promptViewModel
        prompt.loadComposeTabsFromWorkspace(workspace)
        vm.promptManager = prompt
        let api = try XCTUnwrap(prompt.apiSettingsViewModel)
        let lease = try XCTUnwrap(APISettingsRuntimeLease.acquire(from: api))
        let domain = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-codex-switch-\(UUID())", storageDirectory: root,
            workspaceStorageDirectory: root.appendingPathComponent("workspaces"),
            eventDirectory: root.appendingPathComponent("events"), temporaryDirectory: root.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        addTeardownBlock { @MainActor in
            for session in vm.sessions.values {
                await vm.test_codexCoordinator.shutdownCodexSession(session)
            }
            await vm.runtimeHost.workspaceActivation?.release()
            lease.release()
            _ = await domain.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
        try await domain.start()
        let authority = DomainWorkspaceAuthorityClient(store: domain.workspaceStore, windowID: vm.runtimeHost.routeID)
        _ = try await authority.create(workspace, fileURL: root.appendingPathComponent("workspace.json"))
        let activations = AgentWorkspaceSessionIndexStore()
        activations.receiveWorkspaceSwitchNotification(workspace)
        vm.runtimeSessionStore.attachments.configuration = nil
        try await vm.runtimeHost.installWorkspaceActivation(
            .init(
                windowID: vm.runtimeHost.routeID,
                authority: authority,
                activations: activations,
                resources: .init(files: prompt.workspaceFileContextStore, contexts: domain.contextStore),
                settings: lease
            ),
            attachmentWorkspaceDirectory: root, suppressesAttachmentPersistence: true
        )
        try await vm.runtimeHost.workspaceActivation?.retainHostFileResources(rootIDs: [])
        let session = vm.session(for: tabID)
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: sessionID, on: session, updateWorkspaceMetadata: true))
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        vm.test_setAgentSessionSaver { _, _, _ in root.appendingPathComponent("switch-retry.json") }
        return .init(viewModel: vm, workspaceManager: manager, session: session, factory: factory)
    }

    private func makeSubmissionFixture(
        runtimeUnavailableMessage: @escaping () -> String? = { nil },
        runtimePreflight: (() async -> String?)? = nil
    ) throws -> Fixture {
        let fixture = makeFixture([[.success("submission-thread")]], runtimeUnavailableMessage: runtimeUnavailableMessage, runtimePreflight: runtimePreflight, freshSession: true, shouldManageCodexTooling: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suiteName = "CodexResumeWedge.composer.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        )
        store.setModelRouterEnabled(false)
        store.setUsageBalancingEnabled(false)
        store.setAutoEffortEnabled(false)
        fixture.viewModel.modelRouterSettingsStore = store
        addTeardownBlock { @MainActor in
            for session in Array(fixture.viewModel.sessions.values) {
                if let context = session.mcpControlContext {
                    await fixture.viewModel.mcpDeactivateControlContext(sessionID: context.sessionID, cleanupSessionStore: true)
                }
                await fixture.coordinator.shutdownCodexSession(session)
            }
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        return fixture
    }

    private func claimLocalComposerTurn(
        _ text: String,
        session: AgentTabSession,
        viewModel: AgentModeViewModel,
        presented: Bool = false
    ) throws -> AgentModeViewModel.AgentComposerSubmitClaim {
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: session.tabID, session: session))
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: text
        )
        let result = presented ? viewModel.claimComposerSubmitForImmediatePresentation(attempt)
            : viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: true)
        guard case let .claimed(claim) = result else {
            throw NSError(domain: "CodexResumeWedge.composerClaim", code: 1)
        }
        return claim
    }

    private func assertComputerUseProviderStart(_ fixture: Fixture, session: AgentTabSession) async throws {
        try await AsyncTestWait.waitUntil("claimed Computer Use turn reaches fake provider", timeout: 4) {
            fixture.factory.controllers.first?.startedTurnCount == 1
        }
        let controller = try XCTUnwrap(fixture.factory.controllers.first)
        XCTAssertEqual(fixture.factory.controllers.count, 1)
        XCTAssertEqual(fixture.factory.computerUseEnabledFlags, [true])
        XCTAssertTrue(session.codexController === controller)
        XCTAssertEqual(session.codexControllerFeatureState?.computerUseEnabled, true)
        XCTAssertEqual(controller.receivedExistingIDs.count, 1)
        XCTAssertEqual(controller.receivedExistingIDs, [nil])
        XCTAssertEqual(controller.startedTurnCount, 1)
        let providerText = try XCTUnwrap(controller.startedTexts.first)
        XCTAssertTrue(providerText.contains("inspect the screen"))
        XCTAssertFalse(session.items.contains { $0.kind == .error })
    }

    private func assertRemoteMCPGoalStart(locallyArmed: Bool) async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        CodexGoalSupport.setEnabledForTesting(true)
        defer {
            CodexComputerUseWorkflow.setEnabledForTesting(nil)
            CodexGoalSupport.setEnabledForTesting(nil)
        }
        let fixture = try makeSubmissionFixture()
        let vm = fixture.viewModel
        let session = fixture.session
        let sessionID = try installRestoredBinding(fixture)
        if locallyArmed {
            await vm.toggleComputerUse(tabID: session.tabID, expectedSessionIdentity: ObjectIdentifier(session))
            XCTAssertTrue(session.isCodexComputerUseArmed)
        }
        let activationID = session.pendingCodexComputerUseActivation?.id
        _ = try await vm.mcpActivateControlContext(
            forTabID: session.tabID, sessionID: sessionID, originatingConnectionID: nil
        )
        let delivery = try await vm.mcpDispatchInstruction(
            sessionID: sessionID, text: "/goal inspect the screen", allowStartingRun: true
        )
        XCTAssertEqual(delivery, .startedRun)
        try await AsyncTestWait.waitUntil("remote goal reaches fake native controller", timeout: 4) {
            fixture.factory.controllers.first?.goalObjectives == ["inspect the screen"]
                && session.items.contains { $0.text == "Set Codex goal: inspect the screen" }
        }
        let controller = try XCTUnwrap(fixture.factory.controllers.first)
        XCTAssertEqual(fixture.factory.controllers.count, 1)
        XCTAssertEqual(fixture.factory.computerUseEnabledFlags, [locallyArmed])
        XCTAssertEqual(session.codexControllerFeatureState?.computerUseEnabled, locallyArmed)
        XCTAssertTrue(session.codexController === controller)
        XCTAssertEqual(controller.receivedExistingIDs.count, 1)
        XCTAssertEqual(controller.receivedExistingIDs, [nil])
        XCTAssertEqual(controller.goalObjectives, ["inspect the screen"])
        XCTAssertEqual(controller.startedTurnCount, 0, "/goal uses native control, not an ordinary model turn")
        XCTAssertEqual(session.isCodexComputerUseArmed, locallyArmed)
        XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activationID)
        XCTAssertFalse(session.items.contains { $0.kind == .error })
    }

    func testComputerUseIconOptInCancelArmAndDisarm() async {
        CodexComputerUseWorkflow.setEnabledForTesting(nil)
        let settings = GlobalSettingsStore.shared
        let wasEnabled = settings.codexComputerUseEnabled()
        settings.setCodexComputerUseEnabled(false, commit: false)
        defer { settings.setCodexComputerUseEnabled(wasEnabled, commit: false) }
        var discoveries = 0
        let fixture = makeFixture([], companionReady: { discoveries += 1
            return true
        })
        let session = fixture.session
        let vm = fixture.viewModel
        XCTAssertEqual(vm.currentTabID, session.tabID)
        session.runState = .idle
        let cancelled = await vm.armComputerUseForLocalUser(session: session, confirmOptIn: { false })
        XCTAssertEqual(cancelled, "")
        XCTAssertFalse(settings.codexComputerUseEnabled())
        XCTAssertNil(session.pendingCodexComputerUseActivation)
        XCTAssertEqual(discoveries, 0)
        let accepted = await vm.armComputerUseForLocalUser(session: session, confirmOptIn: { true })
        XCTAssertNil(accepted)
        XCTAssertTrue(settings.codexComputerUseEnabled())
        XCTAssertTrue(vm.computerUseComposerProps(session: session).isOn)
        XCTAssertGreaterThan(discoveries, 0)
        await vm.toggleComputerUse(tabID: session.tabID, expectedSessionIdentity: ObjectIdentifier(session))
        XCTAssertNil(session.pendingCodexComputerUseActivation)
        XCTAssertFalse(vm.computerUseComposerProps(session: session).isOn)
        XCTAssertTrue(settings.codexComputerUseEnabled(), "Per-chat off must not change the global preference")
    }

    func testComputerUsePersistsAcrossCompletedLocalUserTurns() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture(restored: true, [])
        let responseSessionID = try installRestoredBinding(fixture)
        // This coordinator-level fixture starts its synthetic attempt before binding. Reopen it
        // against the restored binding now required by the real interaction command boundary.
        let restoredOwnership = fixture.session.beginRunAttempt(source: "computer-use.restored-response-fixture")
        XCTAssertTrue(fixture.session.isCurrentRunAttemptForCurrentBinding(restoredOwnership, expectedRunID: fixture.session.runID))
        var flags: [Bool] = []
        var controllers: [WedgeFakeCodexController] = []
        let coordinator = makeComputerUseCoordinator(fixture: fixture) { runID, enabled in
            flags.append(enabled)
            let controller = WedgeFakeCodexController(runID: runID, responses: [.success("computer-use-thread")])
            controllers.append(controller)
            return controller
        }
        let session = fixture.session
        var publications = 0
        let barrier = AgentRunTerminalCommitBarrier()
        coordinator.installTerminalCommitBarrier(barrier, terminalSessionBinder: { owned in
            AgentRunTerminalSessionBinding(
                tabID: owned.tabID, lifecycle: owned.runLifecycle,
                hooks: .init(
                    flushPendingAssistantDelta: {},
                    finalizeStreamingItems: {},
                    finalizePendingToolCalls: { _ in },
                    finalizeNonCodexTurnUsage: {},
                    cancelPendingInteractions: { _ in },
                    finalizeAttachments: { _, _ in },
                    setAgentRunInactive: {},
                    prepareTerminalPublication: {},
                    makeTerminalPublicationEnvelope: { _, _, _, _ in nil },
                    updateBindings: {},
                    notifyAgentTurnComplete: {},
                    scheduleSave: {},
                    publishTerminalCommit: { _, _ in publications += 1
                        return .accepted(successorEpoch: nil)
                    },
                    startFollowUpRun: { _ in }
                ),
                validatesOwnership: { owned.isCurrentRunAttemptForCurrentBinding($0, expectedRunID: $1) },
                providerDrainGeneration: { owned.providerTerminalDrainGeneration },
                terminalTurnID: { nil }, queuedFollowUp: { nil }, setFollowUpPending: { _ in },
                removeFirstQueuedFollowUp: { nil }, appendError: { _ in },
                finishActiveState: { ownership, state, source in
                    owned.runState = state
                    _ = owned.endRunAttempt(ifCurrent: ownership, source: source)
                }, retainProcessRunIdentity: { _, _ in }, sourceItemsRevision: { owned.items.count },
                assistantDeltaFlushGeneration: { 0 }, latestFailureText: { nil }
            )
        })
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        await coordinator.ensureCodexNativeSession(session: session)
        let controller = try XCTUnwrap(controllers.first)
        session.runState = .idle
        func context(_ local: Bool, origin: AgentTabSession.CodexFallbackOrigin = .manual) -> AgentTabSession.CodexFallbackSubmissionContext {
            .init(queueID: UUID(), providerText: "continue locally", attachments: [], taggedFileAttachments: [], draftText: "continue locally", optimisticUserItemID: nil, origin: origin, dispatchTicket: nil, isLocalUserInput: local)
        }
        let first = await coordinator.test_sendCodexNativeMessage(session: session, ownership: session.activeRunOwnership ?? session.beginRunAttempt(source: "test.codex.send"), text: "perform the operation", attachments: [], fallbackContext: context(true))
        XCTAssertTrue(first.didSend)
        await coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "computer-use-turn"), session: session, sourceController: controller)
        let permission = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(90))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "computer-use-thread",
            turnID: "computer-use-turn",
            itemID: "qa-permission"
        )
        await coordinator.test_handleCodexNativeEvent(.approvalRequest(permission), session: session, sourceController: controller)
        XCTAssertEqual(session.pendingApproval?.id, permission.id)
        XCTAssertEqual(controller.qaResponseCount, 0)
        let command = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: responseSessionID))
        fixture.viewModel.interactionRuntime.submitApprovalDecision(command: command, requestID: permission.id, decision: .acceptForSession)
        XCTAssertEqual(session.pendingApproval?.id, permission.id, "Remembered permission must remain rejected")
        fixture.viewModel.interactionRuntime.submitApprovalDecision(command: command, requestID: permission.id, decision: .accept)
        try await AsyncTestWait.waitUntil("one explicit permission response", timeout: 4) { controller.qaResponseCount == 1 }
        XCTAssertNil(session.pendingApproval)
        let followUp = await coordinator.test_sendCodexNativeMessage(session: session, ownership: session.activeRunOwnership ?? session.beginRunAttempt(source: "test.codex.send"), text: "continue locally", attachments: [], fallbackContext: context(true))
        XCTAssertTrue(followUp.didSend, "Plain local input must steer an active Computer Use operation")
        XCTAssertEqual(controller.startedTurnCount, 1)
        XCTAssertEqual(controller.steeredTexts, ["continue locally"])
        // This direct coordinator call bypasses the producer that normally claims MCP dispatch.
        let tracker = session.codexSteerAckTracker
        let attempt = tracker.beginAttempt()
        tracker.authorizeDispatch(attemptID: attempt)
        let authorized = await tracker.awaitDispatchAuthorization(attemptID: attempt)
        XCTAssertTrue(authorized)
        for nonLocal in [nil, context(false), context(true, origin: .mcp(attemptID: attempt))] {
            let result = await coordinator.test_sendCodexNativeMessage(session: session, ownership: session.activeRunOwnership ?? session.beginRunAttempt(source: "test.codex.send"), text: "untrusted input", attachments: [], fallbackContext: nonLocal)
            XCTAssertTrue(result.didSend, "Local consent authorizes remote turns in the armed chat")
        }
        let receipt = await tracker.awaitTerminalState(attemptID: attempt)
        XCTAssertEqual(receipt, .steerAccepted)
        XCTAssertEqual(controller.steeredTexts, ["continue locally", "untrusted input", "untrusted input", "untrusted input"])
        XCTAssertEqual(controller.startedTurnCount, 1)
        XCTAssertEqual(session.codexControllerFeatureState?.computerUseEnabled, true)

        await coordinator.test_handleCodexNativeEvent(.turnCompleted(turnID: "computer-use-turn", status: .completed), session: session, sourceController: controller)
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(session.runState, .completed)
        let activationID = try XCTUnwrap(session.pendingCodexComputerUseActivation?.id)
        XCTAssertTrue(session.codexController === controller)
        XCTAssertEqual(session.codexControllerFeatureState?.computerUseEnabled, true)
        XCTAssertEqual(controller.shutdownCount, 0)
        session.beginRunAttempt(source: "computer-use.next-local-send")
        let next = await coordinator.test_sendCodexNativeMessage(session: session, ownership: session.activeRunOwnership ?? session.beginRunAttempt(source: "test.codex.send"), text: "ordinary local follow-up", attachments: [], fallbackContext: context(true))
        XCTAssertTrue(next.didSend)
        XCTAssertEqual(flags, [true], "Later local turns must reuse the armed controller without reconnecting")
        XCTAssertEqual(controller.startedTurnCount, 2)
        XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activationID)
        let nonLocal = await coordinator.test_sendCodexNativeMessage(session: session, ownership: session.activeRunOwnership ?? session.beginRunAttempt(source: "test.codex.send"), text: "non-local second-turn steer", attachments: [], fallbackContext: context(false))
        XCTAssertTrue(nonLocal.didSend, "Arming authorizes remote input on later turns")
        XCTAssertEqual(controller.startedTurnCount, 2)
        await coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "second-local-turn"), session: session, sourceController: controller)
        await coordinator.test_handleCodexNativeEvent(.turnCompleted(turnID: "second-local-turn", status: .completed), session: session, sourceController: controller)
        XCTAssertEqual(session.runState, .completed)
        await coordinator.revokeCodexComputerUse(session: session, reason: "user-off")
        XCTAssertEqual(session.runState, .completed, "Disarming an idle chat must not overwrite successful completion")
        XCTAssertNil(session.pendingCodexComputerUseActivation)
        session.beginRunAttempt(source: "computer-use.disarmed-local-send")
        let ordinary = await coordinator.test_sendCodexNativeMessage(session: session, ownership: session.activeRunOwnership ?? session.beginRunAttempt(source: "test.codex.send"), text: "ordinary after off", attachments: [], fallbackContext: context(true))
        XCTAssertTrue(ordinary.didSend)
        XCTAssertEqual(flags, [true, false], "An ordinary turn after disarming must have no companion")
        await coordinator.shutdownCodexSession(session)
    }

    func testComputerUseOffAndSettingsOffRevokeBeforeRetirementCompletes() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        for trigger in ["command", "setting"] {
            CodexComputerUseWorkflow.setEnabledForTesting(true)
            let fixture = makeFixture([])
            let session = fixture.session
            let otherChat = fixture.viewModel.session(for: UUID())
            otherChat.selectedAgent = .codexExec
            otherChat.runState = .idle
            otherChat.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
            let controller = WedgeFakeCodexController(runID: AgentModeProcessRunIdentity.startFreshProcessRun(for: session), responses: [])
            let gate = TestReleaseFence(name: "session-scoped Computer Use off retirement")
            controller.shutdownGate = gate
            session.codexController = controller
            session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
            session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
            await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "armed-turn"), session: session, sourceController: controller)
            if trigger == "command" {
                let rejected = fixture.viewModel.submitUserTurn(text: "/computer-use off", tabID: session.tabID, isLocalComposerInput: false)
                guard case .blocked = rejected else { return XCTFail("Non-local input cannot toggle Computer Use") }
                XCTAssertTrue(session.isCodexComputerUseArmed)
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "/computer-use off", tabID: session.tabID), .submitted)
            } else {
                CodexComputerUseWorkflow.setEnabledForTesting(false)
                CodexComputerUseWorkflow.postDidChangeIfNeeded(previousValue: true, currentValue: false)
                // Re-enabling globally must not undo this chat's revocation or admission fence.
                CodexComputerUseWorkflow.setEnabledForTesting(true)
            }
            XCTAssertFalse(session.codexComputerUseOwnershipTransitionHolds.isEmpty)
            let entered = await gate.waitUntilEntered(timeout: 4)
            XCTAssertTrue(entered)
            XCTAssertFalse(session.isCodexComputerUseArmed)
            XCTAssertNil(session.codexController)
            XCTAssertNil(session.codexControllerFeatureState)
            XCTAssertEqual(controller.interruptedTurnIDs, ["armed-turn"])
            XCTAssertEqual(controller.startedTurnCount, 0, "Off must not dispatch a model turn")
            XCTAssertTrue(fixture.factory.controllers.isEmpty, "Off must not start or reconnect Codex")
            if trigger == "setting" {
                try await AsyncTestWait.waitUntil("Global off disarms every chat", timeout: 4) {
                    !otherChat.isCodexComputerUseArmed
                }
            } else {
                XCTAssertTrue(otherChat.isCodexComputerUseArmed, "Local off affects only this chat")
            }
            gate.release()
            try await AsyncTestWait.waitUntil("Computer Use off retirement releases admission", timeout: 4) {
                controller.shutdownCount == 1 && session.codexComputerUseOwnershipTransitionHolds.isEmpty
            }
            await fixture.coordinator.shutdownCodexSession(session)
        }
    }

    func testComputerUseProviderSwitchRevokesApprovalBeforeAsyncRetirement() async {
        let fixture = makeFixture([])
        let session = fixture.session
        let controller = WedgeFakeCodexController(runID: AgentModeProcessRunIdentity.startFreshProcessRun(for: session), responses: [])
        session.codexController = controller
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        fixture.coordinator.handleProviderSwitch(from: .codexExec, to: .claudeCode, session: session)
        XCTAssertTrue(controller.computerUseAutoApprovalRevoked, "Provider change must revoke before the retirement task can run")
        XCTAssertFalse(session.isCodexComputerUseArmed)
        await fixture.coordinator.shutdownCodexSession(session)
    }

    /// Regression for the 2026-10-28 incident: a Codex controller reconnect while Computer Use
    /// is armed used to permanently disarm the tab. `ensureCodexNativeSession` runs
    /// `computerUseForNextTurn` before `prepareCodexController` awaits the in-flight
    /// CU-including retirement; the retirement is a transient fence that must only defer the
    /// decision, never disarm.
    func testComputerUseArmedSurvivesReconnectRetirementStillInFlight() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([], shouldManageCodexTooling: false)
        _ = try installRestoredBinding(fixture)
        let session = fixture.session
        let otherChat = fixture.viewModel.session(for: UUID())
        otherChat.selectedAgent = .codexExec
        otherChat.runState = .idle
        otherChat.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        let gate = TestReleaseFence(name: "armed Computer Use controller retirement")
        let controller = WedgeFakeCodexController(
            runID: AgentModeProcessRunIdentity.startFreshProcessRun(for: session),
            responses: []
        )
        controller.shutdownGate = gate
        controller.setRecoverySnapshot(.init(
            conversationID: "armed-cu-thread", rolloutPath: nil, model: nil, reasoningEffort: nil,
            runtimeStatus: .idle, currentTurnID: nil, activeTurnIDs: [], latestTurnStatus: nil
        ))
        session.codexController = controller
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        let activationID = try XCTUnwrap(session.pendingCodexComputerUseActivation?.id)
        var flags: [Bool] = []
        var replacement: WedgeFakeCodexController?
        let coordinator = makeComputerUseCoordinator(fixture: fixture) { runID, enabled in
            flags.append(enabled)
            let controller = WedgeFakeCodexController(runID: runID, responses: [.success("armed-cu-thread")])
            replacement = controller
            return controller
        }

        let ensure = Task { await coordinator.ensureCodexNativeSession(session: session) }
        defer {
            gate.release()
            ensure.cancel()
        }
        let gateEntered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(gateEntered, "reconnect must retire the CU controller")
        XCTAssertTrue(session.isCodexComputerUseArmed, "A transient retirement fence must not disarm Computer Use")
        XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activationID)

        gate.release()
        await ensure.value
        XCTAssertTrue(session.isCodexComputerUseArmed, "Arming must survive the transient retirement fence")
        XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activationID)
        XCTAssertEqual(flags, [true], "The replacement controller must activate Computer Use")
        XCTAssertEqual(replacement?.developerInstructionAttempts, [AgentModePrompts.codexNativeDeveloperNote()])
        XCTAssertEqual(session.codexControllerFeatureState?.computerUseEnabled, true)
        XCTAssertEqual(controller.shutdownCount, 1)
        XCTAssertFalse(session.items.contains { $0.kind == .error && $0.text == CodexComputerUseWorkflow.ineligibleMessage })
        XCTAssertTrue(otherChat.isCodexComputerUseArmed, "A reconnect in one tab must not disarm another tab")
        await coordinator.shutdownCodexSession(session)
    }

    /// The managed-auth recovery retry ("Refreshing Codex authentication…") registers the same
    /// CU-including retirement before calling `ensureCodexNativeSession`; it must keep Computer
    /// Use armed and activate it once the retirement completes.
    func testComputerUseArmedSurvivesManagedAuthRecoveryRetirement() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture(
            [[.success(Self.oldThreadID)]],
            shouldManageCodexTooling: false,
            authRecovery: MonitorStubCodexAuthRecovery()
        )
        _ = try installRestoredBinding(fixture)
        let session = fixture.session
        let gate = TestReleaseFence(name: "managed-auth Computer Use retirement")
        let controller = WedgeFakeCodexController(
            runID: AgentModeProcessRunIdentity.startFreshProcessRun(for: session),
            responses: []
        )
        controller.shutdownGate = gate
        controller.setRecoverySnapshot(.init(
            conversationID: Self.oldThreadID, rolloutPath: nil, model: nil, reasoningEffort: nil,
            runtimeStatus: .idle, currentTurnID: nil, activeTurnIDs: [], latestTurnStatus: nil
        ))
        session.codexController = controller
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        session.codexPendingAuthRetryTurn = .init(
            text: "recover auth", attachments: [], model: nil, reasoningEffort: nil, serviceTier: nil,
            attachmentReservationID: nil, expectedTurnID: nil, auditTurnID: nil
        )

        let recovery = Task {
            await fixture.coordinator.test_handleCodexNativeEvent(
                .error("account/chatgptAuthTokens/refresh"),
                session: session,
                sourceController: controller
            )
        }
        defer {
            gate.release()
            recovery.cancel()
        }
        let gateEntered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(gateEntered, "auth recovery must retire the CU controller")
        XCTAssertTrue(session.isCodexComputerUseArmed, "The managed-auth retirement fence must not disarm Computer Use")

        gate.release()
        await recovery.value
        XCTAssertTrue(session.isCodexComputerUseArmed, "Arming must survive the managed-auth retirement fence")
        XCTAssertEqual(fixture.factory.computerUseEnabledFlags, [true])
        XCTAssertEqual(session.codexControllerFeatureState?.computerUseEnabled, true)
        XCTAssertEqual(fixture.factory.controllers.last?.startedTexts, ["recover auth"], "The recovered session must replay the pending auth-retry turn")
        XCTAssertFalse(session.items.contains { $0.kind == .error && $0.text == CodexComputerUseWorkflow.ineligibleMessage })
        await fixture.coordinator.shutdownCodexSession(session)
    }

    /// In production `handleCodexNativeEvent` runs on `session.codexEventTask`, so managed-auth
    /// recovery retires the controller — and tears down the listener — from inside the listener
    /// task itself. That intentional teardown must not count as supersession: Computer Use stays
    /// armed through the retirement and the pending turn replays on the replacement controller.
    func testManagedAuthRecoveryInsideEventTaskKeepsComputerUseArmed() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture(
            [[.success(Self.oldThreadID)]],
            shouldManageCodexTooling: false,
            authRecovery: MonitorStubCodexAuthRecovery()
        )
        _ = try installRestoredBinding(fixture)
        let session = fixture.session
        let gate = TestReleaseFence(name: "managed-auth event-task Computer Use retirement")
        let controller = WedgeFakeCodexController(
            runID: AgentModeProcessRunIdentity.startFreshProcessRun(for: session),
            responses: []
        )
        controller.shutdownGate = gate
        controller.setRecoverySnapshot(.init(
            conversationID: Self.oldThreadID, rolloutPath: nil, model: nil, reasoningEffort: nil,
            runtimeStatus: .idle, currentTurnID: nil, activeTurnIDs: [], latestTurnStatus: nil
        ))
        session.codexController = controller
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        session.codexPendingAuthRetryTurn = .init(
            text: "recover auth", attachments: [], model: nil, reasoningEffort: nil, serviceTier: nil,
            attachmentReservationID: nil, expectedTurnID: nil, auditTurnID: nil
        )

        session.codexEventTaskRunID = session.runID
        session.codexEventTask = Task {
            await fixture.coordinator.test_handleCodexNativeEvent(
                .error("account/chatgptAuthTokens/refresh"),
                session: session,
                sourceController: controller,
                dispatchedOnEventTask: true
            )
        }
        let recovery = try XCTUnwrap(session.codexEventTask)
        defer {
            gate.release()
            recovery.cancel()
        }
        let gateEntered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(gateEntered, "auth recovery must retire the CU controller")
        XCTAssertTrue(session.isCodexComputerUseArmed, "The managed-auth retirement fence must not disarm Computer Use")

        gate.release()
        await recovery.value
        XCTAssertTrue(session.isCodexComputerUseArmed, "Retiring the listener's own controller must not disarm Computer Use")
        XCTAssertEqual(fixture.factory.computerUseEnabledFlags, [true])
        XCTAssertEqual(session.codexControllerFeatureState?.computerUseEnabled, true)
        XCTAssertEqual(fixture.factory.controllers.last?.startedTexts, ["recover auth"], "The recovered session must replay the pending auth-retry turn")
        XCTAssertFalse(session.items.contains { $0.kind == .error && $0.text == CodexComputerUseWorkflow.ineligibleMessage })
        XCTAssertNotNil(session.codexEventTask, "The replacement controller must install its own listener")
        XCTAssertEqual(session.codexEventTaskRunID, session.runID)
        await fixture.coordinator.shutdownCodexSession(session)
    }

    /// A structural ineligibility arriving while a transient fence is still resolving must
    /// refuse and disarm once the fence clears, never wait forever and never activate.
    func testComputerUseStructuralIneligibilityArrivingDuringTransientWaitStillDisarms() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([], shouldManageCodexTooling: false)
        _ = try installRestoredBinding(fixture)
        let session = fixture.session
        let gate = TestReleaseFence(name: "armed Computer Use controller retirement")
        let controller = WedgeFakeCodexController(
            runID: AgentModeProcessRunIdentity.startFreshProcessRun(for: session),
            responses: []
        )
        controller.shutdownGate = gate
        controller.setRecoverySnapshot(.init(
            conversationID: "armed-cu-thread", rolloutPath: nil, model: nil, reasoningEffort: nil,
            runtimeStatus: .idle, currentTurnID: nil, activeTurnIDs: [], latestTurnStatus: nil
        ))
        session.codexController = controller
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        var flags: [Bool] = []
        let coordinator = makeComputerUseCoordinator(fixture: fixture) { runID, enabled in
            flags.append(enabled)
            return WedgeFakeCodexController(runID: runID, responses: [.success("armed-cu-thread")])
        }

        let ensure = Task { await coordinator.ensureCodexNativeSession(session: session) }
        defer {
            gate.release()
            ensure.cancel()
        }
        let gateEntered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(gateEntered)
        session.parentSessionID = UUID()
        gate.release()
        await ensure.value
        XCTAssertFalse(session.isCodexComputerUseArmed)
        XCTAssertNil(session.pendingCodexComputerUseActivation)
        XCTAssertTrue(
            session.items.contains { $0.kind == .error && $0.text == CodexComputerUseWorkflow.ineligibleMessage },
            "Structural ineligibility surfacing during the transient wait must still refuse"
        )
        await coordinator.shutdownCodexSession(session)
    }

    /// Structural ineligibility with no transient fence refuses exactly as before.
    func testComputerUseStructuralIneligibilityStillDisarms() async {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([], shouldManageCodexTooling: false)
        let session = fixture.session
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        session.parentSessionID = UUID()
        let admitted = await fixture.coordinator.test_computerUseForNextTurn(session: session)
        XCTAssertFalse(admitted)
        XCTAssertNil(session.pendingCodexComputerUseActivation)
        XCTAssertFalse(session.isCodexComputerUseArmed)
    }

    func testRestoringDifferentCodexConversationClearsOnlyItsWindowSnapshot() {
        let fixture = makeFixture([])
        fixture.session.codexContextWindowSelection = .tokens500K
        var persisted = AgentSession(id: UUID(), name: "Hydration")
        persisted.codexConversationID = Self.oldThreadID
        persisted.codexRolloutPath = Self.oldRolloutPath
        fixture.coordinator.restoreCodexMetadata(from: persisted, session: fixture.session)
        XCTAssertEqual(fixture.session.codexContextWindowSelection, .tokens500K)
        persisted.codexConversationID = "another-thread"
        persisted.codexRolloutPath = "/tmp/another-rollout.jsonl"
        fixture.coordinator.restoreCodexMetadata(from: persisted, session: fixture.session)
        XCTAssertEqual(fixture.session.codexConversationID, "another-thread")
        XCTAssertNil(fixture.session.codexContextWindowSelection)
        XCTAssertEqual(fixture.session.codexContextWindowForBinding(current: .tokens1M), .tokens1M)
        persisted.codexConversationID = nil
        persisted.codexRolloutPath = nil
        fixture.session.codexConversationID = nil
        fixture.session.codexRolloutPath = nil
        fixture.coordinator.restoreCodexMetadata(from: persisted, session: fixture.session)
        XCTAssertNil(fixture.session.codexContextWindowSelection)
    }

    func testComputerUseSessionShutdownAndPersistedRestoreDoNotRearm() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([])
        fixture.session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        var saved = AgentSession(id: UUID(), name: "Computer Use persistence test")
        fixture.coordinator.applyCodexPersistence(from: fixture.session, to: &saved)
        let encoded = try JSONEncoder().encode(saved)
        await fixture.coordinator.shutdownCodexSession(fixture.session)
        XCTAssertFalse(fixture.session.isCodexComputerUseArmed)
        let restored = makeFixture([])
        try restored.coordinator.restoreCodexMetadata(from: JSONDecoder().decode(AgentSession.self, from: encoded), session: restored.session)
        var flags: [Bool] = []
        let coordinator = makeComputerUseCoordinator(fixture: restored) { runID, enabled in
            flags.append(enabled)
            return WedgeFakeCodexController(runID: runID, responses: [.success("restored-thread")])
        }
        await coordinator.ensureCodexNativeSession(session: restored.session)
        XCTAssertFalse(restored.session.isCodexComputerUseArmed)
        XCTAssertEqual(flags, [false], "Restoring the same Codex conversation with the setting on must not restore Computer Use authority")
        await coordinator.shutdownCodexSession(restored.session)
    }

    func testComputerUseMidTurnDisarmInterruptsAndRetiresController() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        for reason in ["user-off", "setting-off"] {
            let fixture = makeFixture([])
            _ = try installRestoredBinding(fixture)
            let coordinator = makeComputerUseCoordinator(fixture: fixture) { runID, _ in
                WedgeFakeCodexController(runID: runID, responses: [.success("computer-use-thread")])
            }
            let session = fixture.session
            session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
            await coordinator.ensureCodexNativeSession(session: session)
            let controller = try XCTUnwrap(session.codexController as? WedgeFakeCodexController)
            await coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "computer-use-turn"), session: session, sourceController: controller)
            await coordinator.revokeCodexComputerUse(session: session, reason: reason)
            XCTAssertNil(session.pendingCodexComputerUseActivation)
            XCTAssertNil(session.codexController)
            XCTAssertNil(session.codexControllerFeatureState)
            XCTAssertEqual(session.runState, .failed)
            XCTAssertEqual(controller.interruptedTurnIDs, ["computer-use-turn"])
            XCTAssertEqual(controller.shutdownCount, 1)
            XCTAssertFalse(controller.hasActiveThread)
            XCTAssertEqual(controller.startedTurnCount, 0)
            await coordinator.shutdownCodexSession(session)
        }
    }

    private func makeComputerUseCoordinator(
        fixture: Fixture,
        factory: @escaping (UUID, Bool) -> WedgeFakeCodexController
    ) -> CodexAgentModeCoordinator {
        let coordinator = CodexAgentModeCoordinator(
            windowID: 1, runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
            codexControllerFactory: { runID, _, _, _, _, _, enabled, _, _ in factory(runID, enabled) },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            shouldManageCodexTooling: false, computerUseRuntimeUnavailableMessage: { nil }, computerUseCompanionReady: { true },
            computerUseReservedEntryExists: { false },
            codexHookApprovalSettings: GlobalSettingsStore.shared
        )
        fixture.viewModel.configureCodexRuntime(coordinator)
        return coordinator
    }

    func testComputerUseRouteOwnershipLossDuringScopeValidationCannotPublish() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([])
        let gate = TestReleaseFence(name: "Computer Use final scope validation")
        var routeOwned = true
        var routeChecks = 0
        let coordinator = CodexAgentModeCoordinator(
            windowID: 1, runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
            codexControllerFactory: { runID, _, _, _, _, _, _, _, _ in
                WedgeFakeCodexController(runID: runID, responses: [.success("uncommitted-computer-use")])
            },
            connectionPolicyInstaller: { clientName, windowID, tools, oneShot, reason, ttl, tabID, runID, additional, purpose, label, externalControl, requiresPID in
                await ServerNetworkManager.shared.installClientConnectionPolicy(
                    for: clientName, windowID: windowID, restrictedTools: tools,
                    oneShot: oneShot, reason: reason, ttl: ttl, tabID: tabID,
                    runID: runID, additionalTools: additional, purpose: purpose,
                    taskLabelKind: label, allowsAgentExternalControlTools: externalControl,
                    requiresExpectedAgentPID: requiresPID
                )
            },
            routeOwnerValidator: { _, _, _, _ in
                routeChecks += 1
                if routeChecks == 2 { await gate.enterAndWait() }
                return routeOwned
            },
            shouldManageCodexTooling: true, computerUseRuntimeUnavailableMessage: { nil }, computerUseCompanionReady: { true },
            computerUseReservedEntryExists: { false }, codexHookApprovalSettings: GlobalSettingsStore.shared
        )
        fixture.viewModel.configureCodexRuntime(coordinator)
        let session = fixture.session
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        let startup = Task { await coordinator.ensureCodexNativeSession(session: session) }
        addTeardownBlock { @MainActor in
            gate.release()
            startup.cancel()
            await startup.value
            await coordinator.shutdownCodexSession(session)
        }
        try await AsyncTestWait.waitUntil("Computer Use pending start", timeout: 4) { coordinator.test_hasPendingCodexStart(for: session) }
        try await MCPRoutingWaiter.shared.notifyRouted(runID: XCTUnwrap(session.runID))
        let entered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered, "Probe must suspend after the lease's original routing ownership check")
        let controller = try XCTUnwrap(session.codexController as? WedgeFakeCodexController)
        routeOwned = false
        gate.release()
        await startup.value
        XCTAssertEqual(session.codexConversationID, Self.oldThreadID)
        XCTAssertFalse(coordinator.test_hasPendingCodexStart(for: session))
        XCTAssertNil(session.codexController)
        XCTAssertEqual(controller.startedTurnCount, 0)
        await coordinator.shutdownCodexSession(session)
    }

    func testComputerUseStaleStartupCannotRetryAgainstSuccessorAttempt() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        for replaceRunID in [false, true] {
            let fixture = makeFixture([])
            let gate = TestReleaseFence(name: "Computer Use resume failure")
            let coordinator = makeComputerUseCoordinator(fixture: fixture) { runID, _ in
                WedgeFakeCodexController(runID: runID, responses: [.suspendedMissingRollout(gate), .success("stale-retry")])
            }
            let session = fixture.session
            let activation = CodexComputerUseActivation(id: UUID(), createdAt: Date())
            session.pendingCodexComputerUseActivation = activation
            let startup = Task { await coordinator.ensureCodexNativeSession(session: session) }
            let entered = await gate.waitUntilEntered(timeout: 4)
            XCTAssertTrue(entered)
            let controller = try XCTUnwrap(session.codexController as? WedgeFakeCodexController)
            session.beginRunAttempt(source: "successor-during-computer-use-startup")
            if replaceRunID { _ = AgentModeProcessRunIdentity.startFreshProcessRun(for: session) }
            let successorRunID = session.runID
            let successorAttemptID = session.activeRunAttemptID
            gate.release()
            await startup.value
            XCTAssertEqual(controller.receivedExistingIDs.count, 1, "A stale caller must not physically retry using its successor's identities")
            XCTAssertEqual(session.runID, successorRunID)
            XCTAssertEqual(session.activeRunAttemptID, successorAttemptID)
            XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activation.id)
            XCTAssertTrue(session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller))
            XCTAssertEqual(session.codexConversationID, Self.oldThreadID)
            await coordinator.shutdownCodexSession(session)
        }
    }

    func testComputerUseOrdinaryStopBlocksMCPControlUntilRetirementCompletes() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([])
        let session = fixture.session
        let sessionID = try installRestoredBinding(fixture)
        let controller = WedgeFakeCodexController(
            runID: AgentModeProcessRunIdentity.startFreshProcessRun(for: session), responses: []
        )
        let gate = TestReleaseFence(name: "ordinary Stop companion retirement before MCP control")
        controller.shutdownGate = gate
        session.codexController = controller
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
        session.codexConversationID = "armed-thread"
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        let activation = session.pendingCodexComputerUseActivation?.id
        session.beginRunAttempt(source: "armed-stop-test")
        await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "armed-turn"), session: session, sourceController: controller)
        addTeardownBlock { @MainActor in
            gate.release()
            await fixture.viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
            await fixture.coordinator.shutdownCodexSession(session)
        }
        await fixture.viewModel.cancelAgentRun(tabID: session.tabID)
        let entered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered)
        XCTAssertNil(session.codexController)
        XCTAssertNil(session.codexControllerFeatureState)
        XCTAssertNotNil(session.pendingCodexComputerUseActivation, "Per-chat arming survives ordinary Stop")
        let generation = session.mcpControlActivationGeneration
        var acquisitionBegan = false
        var acquisitionCompleted = false
        let acquisition = Task {
            acquisitionBegan = true
            let context = try await fixture.viewModel.mcpActivateControlContext(
                forTabID: session.tabID, sessionID: sessionID, originatingConnectionID: nil
            )
            acquisitionCompleted = true
            return context
        }
        addTeardownBlock { @MainActor in
            gate.release()
            _ = try? await acquisition.value
        }
        try await AsyncTestWait.waitUntil("MCP acquisition enters revocation", timeout: 4) { acquisitionBegan }
        XCTAssertFalse(acquisitionCompleted)
        XCTAssertEqual(session.mcpControlActivationGeneration, generation, "Control must not publish before the armed controller stops")
        XCTAssertNil(session.mcpControlContext)
        gate.release()
        _ = try await acquisition.value
        XCTAssertTrue(acquisitionCompleted)
        XCTAssertNotNil(session.mcpControlContext)
        XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activation)
        XCTAssertEqual(controller.shutdownCount, 1)
        XCTAssertEqual(controller.interruptedTurnIDs, ["armed-turn"])
    }

    func testComputerUseDisarmJoinsAlreadyDetachedCompanionRetirement() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([])
        let gate = TestReleaseFence(name: "detached companion retirement")
        let coordinator = makeComputerUseCoordinator(fixture: fixture) { runID, _ in
            WedgeFakeCodexController(runID: runID, responses: [.success("computer-use-thread")])
        }
        let session = fixture.session
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        await coordinator.ensureCodexNativeSession(session: session)
        let controller = try XCTUnwrap(session.codexController as? WedgeFakeCodexController)
        controller.shutdownGate = gate
        coordinator.clearCodexSessionState(session)
        let entered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered)
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        let rearmedCheck = Task { await coordinator.test_computerUseForNextTurn(session: session) }
        var claimBegan = false
        var claimCompleted = false
        let claim = Task {
            claimBegan = true
            await coordinator.revokeCodexComputerUse(session: session, reason: "setting-off")
            claimCompleted = true
        }
        try await AsyncTestWait.waitUntil("ownership claim begins", timeout: 4) { claimBegan }
        XCTAssertFalse(claimCompleted, "A detached companion must finish retiring before control can publish")
        gate.release()
        let rearmed = await rearmedCheck.value
        XCTAssertFalse(rearmed)
        await claim.value
        XCTAssertEqual(controller.shutdownCount, 1)
        await coordinator.shutdownCodexSession(session)
    }

    func testComputerUseConcurrentRevocationWaitsForRetirementAndBlocksRearming() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture([])
        let gate = TestReleaseFence(name: "companion shutdown")
        let coordinator = makeComputerUseCoordinator(fixture: fixture) { runID, _ in
            WedgeFakeCodexController(runID: runID, responses: [.success("computer-use-thread")])
        }
        let session = fixture.session
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        await coordinator.ensureCodexNativeSession(session: session)
        let controller = try XCTUnwrap(session.codexController as? WedgeFakeCodexController)
        controller.shutdownGate = gate
        let first = Task { await coordinator.revokeCodexComputerUse(session: session, reason: "user-off") }
        let entered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered)
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        let rearmedCheck = Task { await coordinator.test_computerUseForNextTurn(session: session) }
        var secondBegan = false
        var secondCompleted = false
        let second = Task {
            secondBegan = true
            await coordinator.revokeCodexComputerUse(session: session, reason: "setting-off")
            secondCompleted = true
        }
        try await AsyncTestWait.waitUntil("second revocation begins", timeout: 4) { secondBegan }
        XCTAssertFalse(secondCompleted, "Already disarmed is not proof that physical retirement has completed")
        gate.release()
        let rearmed = await rearmedCheck.value
        XCTAssertFalse(rearmed, "An activation staged during a revoke's retirement must lose to the disarm")
        await first.value
        await second.value
        XCTAssertEqual(controller.shutdownCount, 1)
        XCTAssertTrue(session.codexComputerUseOwnershipTransitionHolds.isEmpty)
        XCTAssertEqual(session.codexComputerUseRevocationDepth, 0)
        await coordinator.shutdownCodexSession(session)
    }

    private func waitForPendingStart(_ fixture: Fixture, description: String = "Codex start staged") async throws {
        try await AsyncTestWait.waitUntil(description, timeout: 4) {
            fixture.coordinator.test_hasPendingCodexStart(for: fixture.session)
        }
    }

    private func routePendingReplacement(
        _ fixture: Fixture,
        replacing previousRunID: UUID,
        prepare: (WedgeFakeCodexController) -> Void = { _ in }
    ) async throws -> WedgeFakeCodexController {
        // Controller construction precedes lease acquisition. Wait for the staged resume so the
        // exact replacement's routing waiter already exists before publishing the fixture signal.
        try await waitForPendingStart(fixture, description: "Replacement Codex resume staged")
        let pending = try XCTUnwrap(fixture.coordinator.pendingCodexStartsByTabID[fixture.session.tabID])
        let controller = try XCTUnwrap(fixture.factory.controllers.last)
        XCTAssertEqual(fixture.factory.controllers.count, 2)
        XCTAssertNotEqual(pending.runID, previousRunID)
        XCTAssertEqual(pending.runID, fixture.session.runID)
        XCTAssertEqual(pending.runAttemptID, fixture.session.activeRunAttemptID)
        XCTAssertEqual(pending.controllerID, ObjectIdentifier(controller))
        XCTAssertEqual(pending.controllerGeneration, fixture.session.codexControllerGeneration)
        let generation = await MCPRoutingWaiter.generation(runID: pending.runID)
        let activeGeneration = try XCTUnwrap(generation)
        prepare(controller)
        await MCPRoutingWaiter.notifyRouted(runID: pending.runID, generation: activeGeneration)
        return controller
    }

    private func assertOldTuple(_ session: AgentTabSession, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(session.codexConversationID, Self.oldThreadID, file: file, line: line)
        XCTAssertEqual(session.codexRolloutPath, Self.oldRolloutPath, file: file, line: line)
        XCTAssertEqual(session.providerCleanupHandle?.conversationID, Self.oldThreadID, file: file, line: line)
        XCTAssertEqual(session.providerCleanupHandle?.rolloutPath, Self.oldRolloutPath, file: file, line: line)
    }

    func testResumeTimeoutRejectsSendWithOneActionableFailureAndPreservesThread() async throws {
        let fixture = makeFixture(restored: true, [[.timeout], [.timeout], [.discoveryFailure]], authRecovery: MonitorStubCodexAuthRecovery())
        var notifications: [String?] = []
        var reasons: [DomainAgentRunSnapshot.FailureReason?] = []
        fixture.session.appendItem(.user("continue the task"))
        let barrier = AgentRunTerminalCommitBarrier()
        let makeBinding: (AgentTabSession) -> AgentRunTerminalSessionBinding = { owned in
            AgentRunTerminalSessionBinding(
                tabID: owned.tabID, lifecycle: owned.runLifecycle,
                hooks: .init(
                    flushPendingAssistantDelta: {}, finalizeStreamingItems: {}, finalizePendingToolCalls: { _ in },
                    finalizeNonCodexTurnUsage: {}, cancelPendingInteractions: { _ in }, finalizeAttachments: { _, _ in },
                    setAgentRunInactive: {}, prepareTerminalPublication: {},
                    makeTerminalPublicationEnvelope: { _, _, _, _ in nil }, updateBindings: {},
                    notifyAgentTurnComplete: {}, notifyAgentTurnFailed: { notifications.append($0) }, scheduleSave: {},
                    publishTerminalCommit: { revision, _ in
                        reasons.append(revision.failureReason)
                        return .accepted(successorEpoch: nil)
                    }, startFollowUpRun: { _ in }
                ),
                validatesOwnership: { owned.isCurrentRunAttemptForCurrentBinding($0, expectedRunID: $1) },
                providerDrainGeneration: { owned.providerTerminalDrainGeneration },
                terminalTurnID: { owned.items.last(where: { $0.kind == .user })?.id },
                queuedFollowUp: { nil }, setFollowUpPending: { _ in }, removeFirstQueuedFollowUp: { nil },
                appendError: { owned.appendItem(.error($0, sequenceIndex: owned.nextSequenceIndex)) },
                finishActiveState: { ownership, state, source in
                    owned.runState = state
                    _ = owned.endRunAttempt(ifCurrent: ownership, source: source)
                }, retainProcessRunIdentity: { _, _ in }, sourceItemsRevision: { owned.sourceItemsRevision },
                assistantDeltaFlushGeneration: { owned.assistantDeltaFlushGeneration },
                latestFailureText: { AgentTranscriptIO.latestErrorText(from: owned.transcript, latestTurnOnly: true) }
            )
        }
        fixture.coordinator.installTerminalCommitBarrier(barrier, terminalSessionBinder: makeBinding)
        guard case let .failed(message) = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "continue the task", attachments: []
        ) else { return XCTFail("A timed-out resume must reject the send") }
        assertOldTuple(fixture.session)
        XCTAssertTrue(message.contains("No new thread was started"))
        XCTAssertTrue(message.contains("Retry"))
        XCTAssertTrue(message.contains("Handoff to New Chat"))
        XCTAssertTrue(message.contains("thread/resume: Request timed out after 120.0s"))
        XCTAssertTrue(message.contains("agent_run start with a handoff summary"))
        XCTAssertNil(fixture.session.codexNativeStartupDisposition, "terminal settlement consumes the failure")
        XCTAssertEqual(fixture.session.items.filter { $0.kind == .error }.map(\.text), [message])
        XCTAssertEqual(notifications, [message])
        XCTAssertEqual(reasons.map { $0?.rawValue }, ["resume_timed_out"])
        XCTAssertEqual(fixture.factory.controllers.count, 1)
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
        XCTAssertTrue(fixture.session.codexNeedsReconnect)
        XCTAssertFalse(fixture.coordinator.test_hasPendingCodexStart(for: fixture.session))

        let notice = try XCTUnwrap(fixture.session.items.first { $0.kind == .error })
        XCTAssertEqual(notice.recoveryDiagnostic?.reason, AgentTranscriptRecoveryDiagnostic.resumeTimedOutReason)
        XCTAssertEqual(notice.recoveryDiagnostic?.outcome, AgentTranscriptRecoveryDiagnostic.resumeStoppedOutcome)
        XCTAssertEqual(notice.recoveryDiagnostic?.previousConversationID, Self.oldThreadID)
        XCTAssertNil(notice.recoveryDiagnostic?.replacementConversationID)
        var transcript = AgentTranscriptIO.importLegacyItems([.user("continue the task"), notice], terminalState: .failed)
        transcript.turns[0].retentionTier = .summary
        let compacted = AgentTranscriptCompactor.compact(transcript)
        let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(compacted))
        let projection = AgentTranscriptProjectionBuilder.build(from: restored)
        let retained = (projection.workingRows + projection.archivedRows).filter { $0.id == notice.id }
        XCTAssertEqual(retained.count, 1)
        XCTAssertEqual(retained.first?.kind, .error)
        XCTAssertEqual(retained.first?.text, notice.text)
        XCTAssertEqual(retained.first?.recoveryDiagnostic?.reason, AgentTranscriptRecoveryDiagnostic.resumeTimedOutReason)
        XCTAssertEqual(retained.first?.recoveryDiagnostic?.outcome, AgentTranscriptRecoveryDiagnostic.resumeStoppedOutcome)
        XCTAssertEqual(AgentTranscriptIO.latestErrorText(from: restored, latestTurnOnly: true), notice.text)
        XCTAssertEqual(DomainAgentRunSnapshot.FailureReason.classify(status: .failed, statusText: notice.text), .resumeTimedOut)
        XCTAssertEqual(DomainAgentRunSnapshot.FailureReason.classify(status: .failed, statusText: "Request timed out after 120.0s"), .timeout)

        // A successful auth refresh followed by a resume timeout must not add login guidance.
        fixture.session.runState = .running
        fixture.session.beginRunAttempt(source: "auth-recovery-timeout")
        _ = AgentModeProcessRunIdentity.startFreshProcessRun(for: fixture.session)
        fixture.session.appendItem(.user("recover auth", sequenceIndex: fixture.session.nextSequenceIndex))
        fixture.session.codexPendingAuthRetryTurn = .init(
            text: "recover auth", attachments: [], model: nil, reasoningEffort: nil, serviceTier: nil,
            attachmentReservationID: nil, expectedTurnID: nil, auditTurnID: nil
        )
        await fixture.coordinator.test_handleCodexNativeEvent(.error("account/chatgptAuthTokens/refresh"), session: fixture.session)
        let authErrors = fixture.session.transcript.turns.last?.allActivities.filter { $0.itemKind == .error } ?? []
        XCTAssertEqual(authErrors.count, 1)
        let authMessage = authErrors.first?.text
        XCTAssertTrue(authMessage?.contains("Prefer Handoff") == true)
        XCTAssertFalse(authMessage?.contains(CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage) == true)
        XCTAssertEqual(notifications, [message, authMessage])
        XCTAssertEqual(reasons, [.resumeTimedOut, .resumeTimedOut])
        XCTAssertNil(fixture.session.codexNativeStartupDisposition)

        // A later, different startup failure must not inherit the timeout classification.
        fixture.session.runState = .running
        fixture.session.beginRunAttempt(source: "retry-after-timeout")
        fixture.session.appendItem(.user("retry the task", sequenceIndex: fixture.session.nextSequenceIndex))
        guard case let .failed(retryMessage) = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "retry the task", attachments: []
        ) else { return XCTFail("Discovery failure must reject the retry") }
        XCTAssertTrue(retryMessage.contains("Tool catalog not ready"))
        XCTAssertEqual(notifications, [message, authMessage, retryMessage])
        XCTAssertEqual(reasons, [.resumeTimedOut, .resumeTimedOut, .agentError])
        XCTAssertEqual(fixture.session.transcript.turns.last?.allActivities.filter { $0.itemKind == .error }.map(\.text), [retryMessage])
        assertOldTuple(fixture.session)

        // The shared barrier must not use an earlier turn's error for another provider.
        fixture.session.selectedAgent = .claudeCode
        fixture.session.runState = .running
        fixture.session.codexNativeStartupDisposition = .resumeTimedOut
        let ownership = fixture.session.beginRunAttempt(source: "unrelated-provider-failure")
        XCTAssertNil(fixture.session.codexNativeStartupDisposition, "new attempts clear even unconsumed startup failures")
        fixture.session.appendItem(.user("unrelated task", sequenceIndex: fixture.session.nextSequenceIndex))
        _ = await barrier.commit(.init(
            binding: makeBinding(fixture.session), ownership: ownership, expectedRunID: fixture.session.runID,
            terminalState: .failed, source: "test.unrelated-provider",
            attachmentDisposition: .restoreToPending, finalizeNonCodexUsage: false, supportsFollowUp: false,
            notifyTurnComplete: false, providerDrainGeneration: fixture.session.providerTerminalDrainGeneration,
            providerBuffersAreDrained: { true }
        ))
        XCTAssertEqual(notifications, [message, authMessage, retryMessage, nil])
        XCTAssertEqual(reasons, [.resumeTimedOut, .resumeTimedOut, .agentError, .agentError])
    }

    func testRepeatedResumeTimeoutsPreservePersistedTupleAndExplicitRetryResumesSameThread() async throws {
        let fixture = makeFixture([
            [.initializationTimeout], [.timeout], [.timeout], [.success(Self.oldThreadID)]
        ], shouldManageCodexTooling: false)
        for count in 1 ... 3 {
            await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
            assertOldTuple(fixture.session)
            XCTAssertEqual(fixture.factory.controllers.count, count, "one resume attempt per explicit retry")
            XCTAssertEqual(fixture.factory.controllers.last?.receivedExistingIDs, [Self.oldThreadID])
            XCTAssertEqual(fixture.factory.controllers.last?.startedTurnCount, 0)
            XCTAssertTrue(fixture.session.codexNeedsReconnect)
            XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, count)
            XCTAssertEqual(fixture.session.codexNativeStartupDisposition, .resumeTimedOut)
            let notice = try XCTUnwrap(fixture.session.items.last)
            XCTAssertLessThanOrEqual(notice.text.count, AgentTranscriptRecoveryDiagnostic.maximumTextLength)
            XCTAssertEqual(notice.recoveryDiagnostic?.text, notice.text)
            if count == 1 {
                XCTAssertTrue(notice.text.contains("initialize: Request timed out after"))
                XCTAssertFalse(notice.text.contains("timed out while loading"))
            } else {
                XCTAssertTrue(notice.text.contains("Prefer Handoff"))
                XCTAssertTrue(notice.text.contains("Retry only if conditions improve"))
            }
            XCTAssertFalse(fixture.coordinator.test_hasPendingCodexStart(for: fixture.session))
        }
        try await AsyncTestWait.waitUntil("timed-out controllers retired", timeout: 4) {
            fixture.factory.controllers.allSatisfy { $0.shutdownCount == 1 }
        }
        var saved: AgentSession?
        fixture.viewModel.test_setAgentSessionSaver { agentSession, _, _ in
            saved = agentSession
            return FileManager.default.temporaryDirectory.appendingPathComponent("codex-wedge-\(UUID().uuidString).json")
        }
        await fixture.viewModel.persistenceRuntime.flushSave(for: fixture.session.tabID)
        XCTAssertEqual(saved?.codexConversationID, Self.oldThreadID)
        XCTAssertEqual(saved?.codexRolloutPath, Self.oldRolloutPath)
        XCTAssertEqual(saved?.providerCleanupHandle?.conversationID, Self.oldThreadID)

        await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
        XCTAssertEqual(fixture.factory.controllers.count, 4)
        XCTAssertEqual(fixture.factory.controllers[3].receivedExistingIDs, [Self.oldThreadID])
        XCTAssertEqual(fixture.session.codexConversationID, Self.oldThreadID)
        XCTAssertEqual(fixture.session.codexNativeStartupDisposition, .resumed)
        XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, 0)
        XCTAssertFalse(fixture.session.codexNeedsReconnect)
        XCTAssertFalse(fixture.session.items.contains { $0.text.contains("Started a fresh thread") })
    }

    func testExplicitRetryAfterTimeoutRenewsAdmissionAndDiscardsOldRoutingSignal() async throws {
        let responseGate = TestReleaseFence(name: "retry response")
        let fixture = makeFixture([
            [.routedTimeout],
            [.suspendedSuccess(Self.oldThreadID, responseGate)]
        ])
        await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
        assertOldTuple(fixture.session)
        XCTAssertEqual(fixture.factory.controllers.count, 1, "timeout must stop instead of replacing the thread")
        let startup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer {
            responseGate.release()
            startup.cancel()
        }
        let entered = await responseGate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered)
        let runID = try XCTUnwrap(fixture.session.runID)
        let clientName = try XCTUnwrap(AgentProviderKind.codexExec.mcpClientNameHint)
        let staleOutcome = await MCPRoutingWaiter.shared.currentTerminalOutcome(runID: runID)
        XCTAssertNil(staleOutcome, "the retired process's routed signal must not satisfy the retry wait")
        let pendingPolicies = await ServerNetworkManager.shared.debugPendingPolicySnapshot(for: clientName)
        XCTAssertTrue(pendingPolicies.contains { $0.runID == runID }, "retry needs fresh admission")
        assertOldTuple(fixture.session)
        XCTAssertEqual(fixture.factory.controllers[0].shutdownCount, 1)
        XCTAssertEqual(fixture.factory.controllers[1].receivedExistingIDs, [Self.oldThreadID])

        responseGate.release()
        try await waitForPendingStart(fixture)
        assertOldTuple(fixture.session)
        await MCPRoutingWaiter.shared.notifyRouted(runID: runID)
        await startup.value
        XCTAssertEqual(fixture.session.codexConversationID, Self.oldThreadID)
        XCTAssertEqual(fixture.session.providerCleanupHandle?.conversationID, Self.oldThreadID)
        XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, 0)
        XCTAssertEqual(fixture.session.codexNativeStartupDisposition, .resumed)
        XCTAssertFalse(fixture.session.items.contains { $0.text.contains("Started a fresh thread") })
        let retainedPolicies = await ServerNetworkManager.shared.debugPendingPolicySnapshot(for: clientName)
        XCTAssertTrue(retainedPolicies.contains { $0.runID == runID }, "old lease cleanup must not revoke successor admission")
        await ServerNetworkManager.shared.revokeClientConnectionPolicy(for: clientName, windowID: 1, runID: runID)
        await MCPRoutingWaiter.shared.cleanup(runID: runID)
    }

    func testTimeoutAndOversizedResumePoliciesRemainDistinctForSameReference() async {
        let fixture = makeFixture([
            [.timeout], [.oversizedResume], [.success(Self.oldThreadID)]
        ], shouldManageCodexTooling: false)
        await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
        assertOldTuple(fixture.session)
        XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, 1)
        XCTAssertEqual(fixture.session.codexNativeStartupDisposition, .resumeTimedOut)
        XCTAssertNil(fixture.session.codexOversizedResumeTarget)

        await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
        assertOldTuple(fixture.session)
        XCTAssertEqual(fixture.factory.controllers.count, 2)
        XCTAssertEqual(fixture.factory.controllers.map(\.receivedExistingIDs), [[Self.oldThreadID], [Self.oldThreadID]])
        XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, 0)
        XCTAssertNil(fixture.session.codexNativeStartupDisposition, "overflow must not inherit the timeout outcome")
        XCTAssertNotNil(fixture.session.codexOversizedResumeTarget)
        XCTAssertEqual(fixture.session.items.filter { $0.kind == .error }.compactMap { $0.recoveryDiagnostic?.reason }, [
            AgentTranscriptRecoveryDiagnostic.resumeTimedOutReason,
            AgentTranscriptRecoveryDiagnostic.resumeFrameTooLargeReason
        ])
        await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
        XCTAssertEqual(fixture.factory.controllers.count, 2, "the same oversized target remains blocked")
        XCTAssertFalse(fixture.session.items.contains { $0.text.contains("Started a fresh thread") })

        fixture.session.codexRolloutPath = "/tmp/changed-reference-after-overflow.jsonl"
        await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
        XCTAssertEqual(fixture.factory.controllers.count, 3, "a changed target may resume")
        XCTAssertEqual(fixture.factory.controllers[2].receivedExistingIDs, [Self.oldThreadID])
        XCTAssertEqual(fixture.session.codexNativeStartupDisposition, .resumed)
        XCTAssertNil(fixture.session.codexOversizedResumeTarget)
        XCTAssertEqual(fixture.session.codexConversationID, Self.oldThreadID)
    }

    func testOversizedResumeStopsWithoutReplacingTheConversation() async throws {
        let fixture = makeFixture(restored: true, [
            [.oversizedResume],
            [.success("unexpected-replacement")]
        ])
        var reasons: [DomainAgentRunSnapshot.FailureReason?] = []
        var notifications: [String?] = []
        fixture.session.appendItem(.user("continue the current task"))
        fixture.coordinator.installTerminalCommitBarrier(AgentRunTerminalCommitBarrier(), terminalSessionBinder: { owned in
            AgentRunTerminalSessionBinding(
                tabID: owned.tabID, lifecycle: owned.runLifecycle,
                hooks: .init(
                    flushPendingAssistantDelta: {}, finalizeStreamingItems: {}, finalizePendingToolCalls: { _ in },
                    finalizeNonCodexTurnUsage: {}, cancelPendingInteractions: { _ in }, finalizeAttachments: { _, _ in },
                    setAgentRunInactive: {}, prepareTerminalPublication: {},
                    makeTerminalPublicationEnvelope: { _, _, _, _ in nil }, updateBindings: {},
                    notifyAgentTurnComplete: {}, notifyAgentTurnFailed: { notifications.append($0) }, scheduleSave: {},
                    publishTerminalCommit: { revision, _ in
                        reasons.append(revision.failureReason)
                        return .accepted(successorEpoch: nil)
                    }, startFollowUpRun: { _ in }
                ),
                validatesOwnership: { owned.isCurrentRunAttemptForCurrentBinding($0, expectedRunID: $1) },
                providerDrainGeneration: { owned.providerTerminalDrainGeneration },
                terminalTurnID: { owned.items.last(where: { $0.kind == .user })?.id },
                queuedFollowUp: { nil }, setFollowUpPending: { _ in }, removeFirstQueuedFollowUp: { nil },
                appendError: { owned.appendItem(.error($0, sequenceIndex: owned.nextSequenceIndex)) },
                finishActiveState: { ownership, state, source in
                    owned.runState = state
                    _ = owned.endRunAttempt(ifCurrent: ownership, source: source)
                }, retainProcessRunIdentity: { _, _ in }, sourceItemsRevision: { owned.sourceItemsRevision },
                assistantDeltaFlushGeneration: { owned.assistantDeltaFlushGeneration },
                latestFailureText: { AgentTranscriptIO.latestErrorText(from: owned.transcript, latestTurnOnly: true) }
            )
        })
        let send = Task {
            await fixture.coordinator.test_sendCodexNativeMessage(
                session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
                text: "continue the current task",
                attachments: []
            )
        }
        defer { send.cancel() }
        guard case let .failed(failureText) = await send.value else {
            return XCTFail("An oversized resume must reject the send without dispatch")
        }

        assertOldTuple(fixture.session)
        XCTAssertEqual(fixture.factory.controllers.count, 1, "overflow must not create a taskless replacement")
        XCTAssertEqual(fixture.factory.controllers[0].receivedExistingIDs, [Self.oldThreadID])
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
        try await AsyncTestWait.waitUntil("oversized-resume controller retired", timeout: 4) {
            fixture.factory.controllers[0].shutdownCount == 1
        }
        XCTAssertTrue(fixture.session.codexNeedsReconnect)
        XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, 0)
        XCTAssertFalse(fixture.coordinator.test_hasPendingCodexStart(for: fixture.session))
        XCTAssertFalse(fixture.session.items.contains { $0.text.contains("Started a fresh thread") })
        let notice = try XCTUnwrap(fixture.session.items.first { $0.text.contains("No new thread was started") })
        XCTAssertEqual(failureText, notice.text)
        XCTAssertEqual(fixture.session.items.count(where: { $0.kind == .error }), 1)
        XCTAssertEqual(notifications, [notice.text])
        XCTAssertEqual(reasons, [.resumeHistoryTooLarge])
        XCTAssertTrue(notice.text.contains("Handoff to New Chat"))
        XCTAssertFalse(notice.text.contains("Retry"))
        XCTAssertEqual(notice.recoveryDiagnostic?.reason, AgentTranscriptRecoveryDiagnostic.resumeFrameTooLargeReason)
        XCTAssertEqual(notice.recoveryDiagnostic?.outcome, AgentTranscriptRecoveryDiagnostic.resumeStoppedOutcome)
        XCTAssertEqual(notice.recoveryDiagnostic?.previousConversationID, Self.oldThreadID)
        XCTAssertNil(notice.recoveryDiagnostic?.replacementConversationID)

        var transcript = AgentTranscriptIO.importLegacyItems(
            [.user("continue the current task"), notice],
            terminalState: .completed
        )
        transcript.turns[0].retentionTier = .summary
        let compacted = AgentTranscriptCompactor.compact(transcript)
        let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(compacted))
        let projection = AgentTranscriptProjectionBuilder.build(from: restored)
        let retainedNotices = (projection.workingRows + projection.archivedRows).filter { $0.id == notice.id }
        XCTAssertEqual(retainedNotices.count, 1)
        XCTAssertEqual(retainedNotices.first?.text, notice.text)
        XCTAssertEqual(retainedNotices.first?.kind, .error)
        XCTAssertEqual(retainedNotices.first?.recoveryDiagnostic?.outcome, AgentTranscriptRecoveryDiagnostic.resumeStoppedOutcome)
        XCTAssertEqual(AgentTranscriptIO.latestErrorText(from: restored, latestTurnOnly: true), notice.text)

        fixture.session.runState = .running
        fixture.session.beginRunAttempt(source: "repeat-oversized-send")
        fixture.session.appendItem(.user("continue again", sequenceIndex: fixture.session.nextSequenceIndex))
        guard case let .failed(repeatedText) = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "continue again", attachments: []
        ) else { return XCTFail("The blocked pair must reject repeat sends") }
        XCTAssertEqual(repeatedText, notice.text)
        XCTAssertEqual(fixture.factory.controllers.count, 1, "a known oversized pair must not launch another app-server")
        XCTAssertEqual(fixture.session.items.count(where: { $0.kind == .error }), 2)
        XCTAssertEqual(fixture.session.transcript.turns.last?.allActivities.count(where: { $0.itemKind == .error }), 1)
        XCTAssertEqual(AgentTranscriptIO.latestErrorText(from: fixture.session.transcript, latestTurnOnly: true), notice.text)
        XCTAssertEqual(notifications, [notice.text, notice.text])
        XCTAssertEqual(reasons, [.resumeHistoryTooLarge, .resumeHistoryTooLarge])
    }

    func testOversizedResumeCompactAndRecoveryStopWithoutAutomaticFallback() async {
        for recovering in [false, true] {
            let fixture = makeFixture([[.oversizedResume], [.success(Self.oldThreadID)]], shouldManageCodexTooling: false)
            if recovering {
                _ = AgentModeProcessRunIdentity.startFreshProcessRun(for: fixture.session)
                let failed = await fixture.coordinator.test_attemptCodexStreamRecovery(session: fixture.session)
                XCTAssertTrue(failed)
            } else {
                fixture.session.runState = .idle
                let result = await fixture.coordinator.executeNativeSlashCommand(.compact, argumentsText: "", session: fixture.session)
                guard case let .failed(message) = result else { return XCTFail("Oversized /compact must fail") }
                XCTAssertTrue(message.contains("Handoff to New Chat"))
            }
            assertOldTuple(fixture.session)
            XCTAssertEqual(fixture.factory.controllers.count, 1)
            XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
            XCTAssertEqual(fixture.factory.controllers[0].compactCount, 0)
            let errors = fixture.session.items.filter { $0.kind == .error }
            XCTAssertEqual(errors.count, 1)
            XCTAssertEqual(errors.first?.recoveryDiagnostic?.outcome, AgentTranscriptRecoveryDiagnostic.resumeStoppedOutcome)
            if recovering {
                let failed = await fixture.coordinator.test_attemptCodexStreamRecovery(session: fixture.session)
                XCTAssertTrue(failed)
            } else {
                _ = await fixture.coordinator.executeNativeSlashCommand(.compact, argumentsText: "", session: fixture.session)
            }
            XCTAssertEqual(fixture.factory.controllers.count, 1, "repeat control/recovery must skip the blocked pair")
            XCTAssertEqual(fixture.session.items.count(where: { $0.kind == .error }), 1)

            fixture.session.codexRolloutPath = "/tmp/changed-rollout.jsonl"
            await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
            XCTAssertEqual(fixture.factory.controllers.count, 2, "a changed rollout must not inherit the old pair's block")
            XCTAssertEqual(fixture.factory.controllers[1].receivedExistingIDs, [Self.oldThreadID])
            XCTAssertNil(fixture.session.codexOversizedResumeTarget)
        }
    }

    func testRecursiveControllerReplacementRetainsOriginatingLeaseAndStopFence() async throws {
        for stopDuringRetirement in [false, true] {
            let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil)
            let fixture = makeFixture(restored: true, [[.success("replacement-thread")]], windowID: route.identity.routeID)
            let session = fixture.session
            let runID = AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
            let lease = MCPBootstrapLease(
                spec: .agentMode(tabID: session.tabID, runID: runID, gateID: UUID(), windowID: route.identity.routeID, agent: .codexExec),
                routingOwner: route
            )
            let acquired = await lease.acquire()
            XCTAssertTrue(acquired)
            let receipts = await lease.originatingRoutingCleanupReceipts()
            let originalReceipt = try XCTUnwrap(receipts?.last)
            let old = WedgeFakeCodexController(runID: runID, responses: [.success("original-thread")])
            XCTAssertTrue(old.retainRoutingCleanup(originalReceipt))
            _ = try await old.startOrResume(existing: nil, baseInstructions: "", model: nil, reasoningEffort: nil, serviceTier: nil)
            let retirement = TestReleaseFence(name: "Codex recursive originating retirement")
            defer { retirement.release() }
            old.shutdownGate = retirement
            session.codexController = old
            let origin = CodexAgentModeCoordinator.StartupRouting(lease: lease, stopFence: .init(session: session))
            let start = Task {
                await fixture.coordinator.ensureCodexNativeSession(
                    session: session, policyAlreadyInstalled: true, deferPublicationUntilRouting: true,
                    startupRouting: origin
                )
            }
            await retirement.waitUntilEntered()
            if stopDuringRetirement { session.stopState.invalidateScheduledStarts() }
            retirement.release()
            await start.value
            XCTAssertEqual(session.runID, runID, "Recursive replacement must not adopt a different run's registration")
            XCTAssertTrue(originalReceipt.isConsumed)
            if stopDuringRetirement {
                XCTAssertTrue(fixture.factory.controllers.isEmpty, "Stop during the original retirement must prevent replacement construction")
            } else {
                let replacement = try XCTUnwrap(fixture.factory.controllers.last)
                let renewed = try XCTUnwrap(replacement.retainedRoutingCleanup)
                XCTAssertNotEqual(renewed.policyID, originalReceipt.policyID)
                XCTAssertEqual(renewed.runID, runID)
                XCTAssertEqual(replacement.policiesAtStart, [renewed.policyID])
                await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: originalReceipt)
                XCTAssertFalse(renewed.isConsumed)
                let survivingPolicy = await ServerNetworkManager.shared.debugRunPolicyState(for: runID)
                XCTAssertNotNil(survivingPolicy)
            }
            session.codexEventTask?.cancel()
            for controller in fixture.factory.controllers {
                await controller.shutdown()
            }
            await lease.finishOwnedProviderRouting()
            let finalPolicy = await ServerNetworkManager.shared.debugRunPolicyState(for: runID)
            XCTAssertNil(finalPolicy)
            await route.close()
        }
    }

    func testSettledOldLeaseCannotRevokeSameRunSuccessor() async {
        let runID = UUID()
        let tabID = UUID()
        let clearGate = TestReleaseFence(name: "old permit revocation")
        let oldLease = MCPBootstrapLease(
            spec: .agentMode(tabID: tabID, runID: runID, gateID: UUID(), windowID: 1, agent: .codexExec),
            policyClearer: { spec in
                await clearGate.enterAndWait()
                await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                    for: AgentProviderKind.codexMCPClientID,
                    windowID: spec.windowID,
                    runID: spec.runID
                )
            }
        )
        let acquired = await oldLease.acquire()
        XCTAssertTrue(acquired)
        let firstCleanup = Task { await oldLease.cancelAndCleanup() }
        defer { clearGate.release() }
        let entered = await clearGate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered)
        let secondCleanup = Task { await oldLease.cancelAndCleanup() }
        _ = await oldLease.debugWaitForPolicyClearJoiner()
        clearGate.release()
        await firstCleanup.value
        await secondCleanup.value

        let successor = MCPBootstrapLease(
            spec: .agentMode(tabID: tabID, runID: runID, gateID: UUID(), windowID: 1, agent: .codexExec)
        )
        let successorAcquired = await successor.acquire()
        XCTAssertTrue(successorAcquired)
        await MCPRoutingWaiter.shared.notifyRouted(runID: runID)
        await oldLease.cancelAndCleanup()
        let pending = await hasPendingPolicy(for: runID)
        XCTAssertTrue(pending, "settled predecessor must not clear the successor permit")
        let outcome = await MCPRoutingWaiter.shared.currentTerminalOutcome(runID: runID)
        XCTAssertEqual(outcome, .routed, "settled predecessor must not fail or remove the successor waiter")
        await successor.cancelAndCleanup()
    }

    func testMissingRolloutFreshStartTimeoutPreservesTupleWithoutStoppedResumeClaim() async {
        let fixture = makeFixture(restored: true, [[.missingRollout, .startTimeout]], shouldManageCodexTooling: false)
        var notifications: [String?] = []
        var reasons: [DomainAgentRunSnapshot.FailureReason?] = []
        fixture.session.appendItem(.user("continue the task"))
        let barrier = AgentRunTerminalCommitBarrier()
        let makeBinding: (AgentTabSession) -> AgentRunTerminalSessionBinding = { owned in
            AgentRunTerminalSessionBinding(
                tabID: owned.tabID, lifecycle: owned.runLifecycle,
                hooks: .init(
                    flushPendingAssistantDelta: {}, finalizeStreamingItems: {}, finalizePendingToolCalls: { _ in },
                    finalizeNonCodexTurnUsage: {}, cancelPendingInteractions: { _ in }, finalizeAttachments: { _, _ in },
                    setAgentRunInactive: {}, prepareTerminalPublication: {},
                    makeTerminalPublicationEnvelope: { _, _, _, _ in nil }, updateBindings: {},
                    notifyAgentTurnComplete: {}, notifyAgentTurnFailed: { notifications.append($0) }, scheduleSave: {},
                    publishTerminalCommit: { revision, _ in
                        reasons.append(revision.failureReason)
                        return .accepted(successorEpoch: nil)
                    }, startFollowUpRun: { _ in }
                ),
                validatesOwnership: { owned.isCurrentRunAttemptForCurrentBinding($0, expectedRunID: $1) },
                providerDrainGeneration: { owned.providerTerminalDrainGeneration },
                terminalTurnID: { owned.items.last(where: { $0.kind == .user })?.id },
                queuedFollowUp: { nil }, setFollowUpPending: { _ in }, removeFirstQueuedFollowUp: { nil },
                appendError: { owned.appendItem(.error($0, sequenceIndex: owned.nextSequenceIndex)) },
                finishActiveState: { ownership, state, source in
                    owned.runState = state
                    _ = owned.endRunAttempt(ifCurrent: ownership, source: source)
                }, retainProcessRunIdentity: { _, _ in }, sourceItemsRevision: { owned.sourceItemsRevision },
                assistantDeltaFlushGeneration: { owned.assistantDeltaFlushGeneration },
                latestFailureText: { AgentTranscriptIO.latestErrorText(from: owned.transcript, latestTurnOnly: true) }
            )
        }
        fixture.coordinator.installTerminalCommitBarrier(barrier, terminalSessionBinder: makeBinding)
        guard case let .failed(message) = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "continue the task", attachments: []
        ) else { return XCTFail("An unconfirmed fresh start must reject the send") }
        assertOldTuple(fixture.session)
        XCTAssertTrue(message.contains("thread/start: Request timed out after 120.0s"))
        XCTAssertTrue(message.contains("a new thread may have been created"))
        XCTAssertTrue(message.contains("original conversation was retained and no user turn was sent"))
        XCTAssertFalse(message.contains("No new thread was started"))
        XCTAssertFalse(message.contains("Codex native resume failed"))
        XCTAssertEqual(fixture.session.items.filter { $0.kind == .error }.map(\.text), [message])
        XCTAssertEqual(notifications, [message])
        XCTAssertEqual(reasons.count, 1)
        XCTAssertFalse(reasons.contains { $0 == .resumeTimedOut })
        XCTAssertNil(fixture.session.items.last?.recoveryDiagnostic)
        XCTAssertNil(fixture.session.codexNativeStartupDisposition)
        XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, 0)
        XCTAssertEqual(fixture.factory.controllers.count, 1)
        XCTAssertEqual(fixture.factory.controllers[0].receivedExistingIDs, [Self.oldThreadID, nil])
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
        XCTAssertTrue(fixture.session.codexNeedsReconnect)
        XCTAssertFalse(fixture.coordinator.test_hasPendingCodexStart(for: fixture.session))
    }

    func testRoutingSuccessCommitsFreshFallbackExactlyOnce() async throws {
        let fixture = makeFixture([[.missingRollout, .success("ready-fresh-thread")]])
        let startup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { startup.cancel() }
        try await waitForPendingStart(fixture)
        assertOldTuple(fixture.session)
        XCTAssertFalse(fixture.session.items.contains { $0.text.contains("Started a fresh thread") })
        try await MCPRoutingWaiter.shared.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
        await startup.value

        XCTAssertEqual(fixture.session.codexConversationID, "ready-fresh-thread")
        XCTAssertNil(fixture.session.codexRolloutPath, "a pre-turn fresh thread may not have a rollout yet")
        XCTAssertEqual(fixture.session.providerCleanupHandle?.conversationID, "ready-fresh-thread")
        XCTAssertFalse(fixture.session.codexNeedsReconnect)
        XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, 0)
        XCTAssertEqual(fixture.session.items.count(where: { $0.text.contains("Started a fresh thread") }), 1)
        XCTAssertFalse(fixture.coordinator.test_hasPendingCodexStart(for: fixture.session))

        fixture.session.runState = .idle
        await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
        XCTAssertEqual(fixture.factory.controllers.count, 1)
        XCTAssertEqual(fixture.factory.controllers[0].receivedExistingIDs, [Self.oldThreadID, nil])
        XCTAssertEqual(fixture.session.items.count(where: { $0.text.contains("Started a fresh thread") }), 1)
    }

    /// A resume follows the conversation's recorded instruction mode, not the session's current
    /// eligibility: a native thread keeps its note after gaining a parent, and a legacy thread does
    /// not get guidance its RepoPrompt base already carries.
    func testResumeDeveloperNoteFollowsRecordedInstructionMode() async throws {
        let note = AgentModePrompts.codexNativeDeveloperNote()
        let cases: [(mode: CodexThreadInstructionMode?, hasParent: Bool, expected: String?)] = [
            (.native, true, note),
            (.legacy, false, nil),
            (nil, false, note),
            (nil, true, nil)
        ]
        for testCase in cases {
            let fixture = makeFixture([[.success(Self.oldThreadID)]], shouldManageCodexTooling: false)
            fixture.session.codexInstructionMode = testCase.mode
            fixture.session.parentSessionID = testCase.hasParent ? UUID() : nil
            await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
            let controller = try XCTUnwrap(fixture.factory.controllers.first)
            XCTAssertEqual(controller.receivedExistingIDs, [Self.oldThreadID], "\(testCase)")
            XCTAssertEqual(controller.developerInstructionAttempts, [testCase.expected], "\(testCase)")
            XCTAssertEqual(fixture.session.codexInstructionMode, testCase.mode, "a resume must keep the recorded mode")
            await fixture.coordinator.shutdownCodexSession(fixture.session)
        }
    }

    /// A missing-rollout fallback starts a new conversation, so it is offered the new-thread note
    /// even when the lost conversation was legacy, and records the new conversation's mode.
    func testMissingRolloutFallbackRecordsNewConversationInstructionMode() async throws {
        let fixture = makeFixture([[.missingRollout, .success("ready-fresh-thread")]])
        fixture.session.codexInstructionMode = .legacy
        let startup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { startup.cancel() }
        try await waitForPendingStart(fixture)
        XCTAssertEqual(fixture.session.codexInstructionMode, .legacy, "staged startup must not publish the new mode early")
        try await MCPRoutingWaiter.shared.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
        await startup.value

        XCTAssertEqual(fixture.session.codexConversationID, "ready-fresh-thread")
        XCTAssertEqual(fixture.session.codexInstructionMode, .native)
        XCTAssertEqual(
            fixture.factory.controllers.first?.developerInstructionAttempts,
            [nil, AgentModePrompts.codexNativeDeveloperNote()]
        )
        var persisted = AgentSession(id: UUID(), name: "Instruction mode", savedAt: Date(), autoEditEnabled: false)
        AgentSessionPayloadBuilder.applyCodexPersistence(from: fixture.session, to: &persisted)
        XCTAssertEqual(persisted.codexInstructionMode, .native)
    }

    func testSecondCallerCannotBypassUnpublishedStartup() async throws {
        let gate = TestReleaseFence(name: "first Codex start response")
        let fixture = makeFixture(restored: true, [[.suspendedSuccess("claimed-thread", gate)]])
        let startup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer {
            gate.release()
            startup.cancel()
        }
        let entered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered)
        await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
        let secondSend = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "duplicate",
            attachments: []
        )
        if case .preDispatchRejected = secondSend {} else {
            XCTFail("a second send must be rejected before turn dispatch")
        }
        XCTAssertEqual(fixture.factory.controllers.count, 1)
        XCTAssertEqual(fixture.factory.controllers[0].receivedExistingIDs, [Self.oldThreadID])
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
        assertOldTuple(fixture.session)

        gate.release()
        try await waitForPendingStart(fixture)
        try await MCPRoutingWaiter.shared.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
        await startup.value
        XCTAssertEqual(fixture.session.codexConversationID, "claimed-thread")
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
    }

    func testCancellationAndSuccessorCannotPublishStagedThread() async throws {
        let cancelled = makeFixture([[.success("cancelled-fresh")]])
        let cancelledTask = Task { await cancelled.coordinator.ensureCodexNativeSession(session: cancelled.session) }
        try await waitForPendingStart(cancelled)
        cancelledTask.cancel()
        await cancelledTask.value
        assertOldTuple(cancelled.session)
        XCTAssertFalse(cancelled.coordinator.test_hasPendingCodexStart(for: cancelled.session))
        XCTAssertFalse(cancelled.session.items.contains { $0.text.contains("Started a fresh thread") })

        let successor = makeFixture([[.success("stale-fresh")]])
        let staleTask = Task { await successor.coordinator.ensureCodexNativeSession(session: successor.session) }
        defer { staleTask.cancel() }
        try await waitForPendingStart(successor)
        let staleRunID = try XCTUnwrap(successor.session.runID)
        successor.session.installRunID(UUID())
        await MCPRoutingWaiter.shared.notifyRouted(runID: staleRunID)
        await staleTask.value
        assertOldTuple(successor.session)
        XCTAssertFalse(successor.coordinator.test_hasPendingCodexStart(for: successor.session))
        XCTAssertFalse(successor.session.items.contains { $0.text.contains("Started a fresh thread") })
        XCTAssertEqual(successor.factory.controllers[0].startedTurnCount, 0)
    }

    func testInheritedRoutedOutcomeCannotCommitWithoutCurrentControllerRoute() async throws {
        let fixture = makeFixture(
            [[.success("unrouted-fresh-thread")]],
            routeOwnerValidator: { _, _, _, _ in false }
        )
        fixture.session.codexNativeStartupDisposition = .resumed
        let startup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { startup.cancel() }
        try await waitForPendingStart(fixture)
        let runID = try XCTUnwrap(fixture.session.runID)
        let policyWasInstalled = await hasPendingPolicy(for: runID)
        XCTAssertTrue(policyWasInstalled)
        await MCPRoutingWaiter.shared.notifyRouted(runID: runID)
        await startup.value

        assertOldTuple(fixture.session)
        let policyWasCleared = await hasPendingPolicy(for: runID)
        XCTAssertFalse(policyWasCleared)
        XCTAssertNil(fixture.session.codexNativeStartupDisposition)
        XCTAssertNil(fixture.session.codexController)
        XCTAssertFalse(fixture.session.codexNeedsReconnect)
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
        XCTAssertFalse(fixture.session.items.contains { $0.text.contains("Started a fresh thread") })
    }

    func testCancellationDuringRouteOwnerCheckCleansPolicyAndUncommittedController() async throws {
        let gate = TestReleaseFence(name: "Codex route owner check")
        let fixture = makeFixture(
            [[.success("cancelled-owner-thread")]],
            routeOwnerValidator: { _, _, _, _ in
                await gate.enterAndWait()
                return true
            }
        )
        let startup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer {
            gate.release()
            startup.cancel()
        }
        try await waitForPendingStart(fixture)
        let runID = try XCTUnwrap(fixture.session.runID)
        await MCPRoutingWaiter.shared.notifyRouted(runID: runID)
        let ownerCheckEntered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(ownerCheckEntered)
        startup.cancel()
        gate.release()
        await startup.value

        assertOldTuple(fixture.session)
        let policyWasCleared = await hasPendingPolicy(for: runID)
        XCTAssertFalse(policyWasCleared)
        XCTAssertNil(fixture.session.codexController)
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
    }

    private func hasPendingPolicy(for runID: UUID) async -> Bool {
        guard let clientName = AgentProviderKind.codexExec.mcpClientNameHint else { return false }
        let policies = await ServerNetworkManager.shared.debugPendingPolicySnapshot(for: clientName)
        return policies.contains { $0.runID == runID }
    }

    func testAlreadyInstalledPolicyRecoveryStillStagesUntilRouting() async throws {
        let fixture = makeFixture([[.success("event-recovery-thread")]])
        let startup = Task {
            await fixture.coordinator.ensureCodexNativeSession(
                session: fixture.session,
                policyAlreadyInstalled: true,
                preserveExistingRunID: true
            )
        }
        defer { startup.cancel() }
        try await waitForPendingStart(fixture)
        assertOldTuple(fixture.session)
        try await MCPRoutingWaiter.shared.notifyFailed(runID: XCTUnwrap(fixture.session.runID))
        await startup.value
        assertOldTuple(fixture.session)
        XCTAssertNil(fixture.session.codexController)
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
    }

    func testSameRunAttemptDriftRetiresOnlyUncommittedControllerBeforeLaterSend() async throws {
        let fixture = makeFixture(restored: true, [
            [.success("drifted-fresh-thread")],
            [.success("later-fresh-thread")]
        ])
        fixture.session.appendItem(.system("Earlier Codex history", sequenceIndex: fixture.session.nextSequenceIndex))
        let startup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { startup.cancel() }
        try await waitForPendingStart(fixture)
        let runID = try XCTUnwrap(fixture.session.runID)
        fixture.session.beginRunAttempt(source: "same-run-successor")
        XCTAssertEqual(fixture.session.runID, runID)
        await MCPRoutingWaiter.shared.notifyRouted(runID: runID)
        await startup.value

        assertOldTuple(fixture.session)
        XCTAssertNil(fixture.session.codexController)
        XCTAssertFalse(fixture.coordinator.test_hasPendingCodexStart(for: fixture.session))
        try await AsyncTestWait.waitUntil("uncommitted Codex controller retired", timeout: 4) {
            fixture.factory.controllers[0].shutdownCount == 1
        }
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)

        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "later-send")
        let later = Task {
            await fixture.coordinator.test_sendCodexNativeMessage(
                session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
                text: "continue",
                attachments: []
            )
        }
        defer { later.cancel() }
        try await waitForPendingStart(fixture)
        XCTAssertEqual(fixture.factory.controllers[1].receivedExistingIDs, [Self.oldThreadID])
        try await MCPRoutingWaiter.shared.notifyFailed(runID: XCTUnwrap(fixture.session.runID))
        _ = await later.value
        assertOldTuple(fixture.session)
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
        XCTAssertEqual(fixture.factory.controllers[1].startedTurnCount, 0)
    }

    func testAttemptDriftDoesNotRetireSuccessorController() async throws {
        let fixture = makeFixture([[.success("stale-fresh-thread")]])
        let startup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { startup.cancel() }
        try await waitForPendingStart(fixture)
        let runID = try XCTUnwrap(fixture.session.runID)
        fixture.session.beginRunAttempt(source: "successor-controller")
        let successor = WedgeFakeCodexController(runID: runID, responses: [])
        fixture.session.codexController = successor
        await MCPRoutingWaiter.shared.notifyRouted(runID: runID)
        await startup.value

        assertOldTuple(fixture.session)
        XCTAssertEqual(fixture.session.codexController.map(ObjectIdentifier.init), ObjectIdentifier(successor))
        XCTAssertEqual(successor.shutdownCount, 0)
        XCTAssertEqual(fixture.factory.controllers[0].startedTurnCount, 0)
    }

    func testResolveRolloutPathClassifierIsNarrow() {
        let ref = CodexNativeSessionController.SessionRef(
            conversationID: Self.oldThreadID,
            rolloutPath: Self.oldRolloutPath,
            model: nil,
            reasoningEffort: nil
        )
        let classifier: (CodexNativeSessionController.SessionRef?, String) -> Bool = { reference, message in
            CodexAgentModeCoordinator.test_shouldRetryCodexStartWithoutResume(
                existingRef: reference,
                errorDescription: message
            )
        }
        XCTAssertTrue(classifier(ref, Self.missingRolloutMessage))
        XCTAssertTrue(classifier(ref, "  FAILED TO RESOLVE ROLLOUT PATH /tmp/old-committed-rollout.jsonl: FILE DOES NOT EXIST.  "))
        XCTAssertFalse(classifier(ref, "failed to resolve rollout path /tmp/other-rollout.jsonl: file does not exist"))
        let mixedCaseRef = CodexNativeSessionController.SessionRef(
            conversationID: Self.oldThreadID,
            rolloutPath: "/tmp/CaseSensitive.jsonl",
            model: nil,
            reasoningEffort: nil
        )
        XCTAssertTrue(classifier(mixedCaseRef, "failed to resolve rollout path /tmp/CaseSensitive.jsonl: file does not exist"))
        XCTAssertFalse(classifier(mixedCaseRef, "failed to resolve rollout path /tmp/casesensitive.jsonl: file does not exist"))
        XCTAssertTrue(classifier(
            .init(conversationID: Self.oldThreadID, rolloutPath: nil, model: nil, reasoningEffort: nil),
            "failed to resolve rollout path /tmp/other-rollout.jsonl: file does not exist"
        ))
        XCTAssertTrue(classifier(ref, "no rollout found for thread id old-committed-thread"))
        XCTAssertFalse(classifier(nil, Self.missingRolloutMessage))
        XCTAssertFalse(classifier(ref, "failed to resolve workspace path /tmp/x: file does not exist"))
        XCTAssertFalse(classifier(ref, "failed to resolve rollout path /tmp/x: permission denied"))
        XCTAssertFalse(classifier(ref, "warning: failed to resolve rollout path /tmp/x: file does not exist"))
        XCTAssertFalse(classifier(ref, "failed to resolve rollout path /tmp/x: file does not exist; check permissions"))
        XCTAssertTrue(CodexAgentModeCoordinator.test_shouldRetryCodexStartWithoutResume(
            existingRef: ref,
            method: "thread/resume",
            code: -32600,
            message: Self.missingRolloutMessage
        ))
        XCTAssertFalse(CodexAgentModeCoordinator.test_shouldRetryCodexStartWithoutResume(
            existingRef: ref,
            method: "thread/resume",
            code: -32600,
            message: "failed to resolve rollout path /tmp/other-rollout.jsonl: file does not exist"
        ))
        XCTAssertFalse(CodexAgentModeCoordinator.test_shouldRetryCodexStartWithoutResume(
            existingRef: mixedCaseRef,
            method: "thread/resume",
            code: -32600,
            message: "failed to resolve rollout path /tmp/casesensitive.jsonl: file does not exist"
        ))
        XCTAssertFalse(CodexAgentModeCoordinator.test_shouldRetryCodexStartWithoutResume(
            existingRef: mixedCaseRef,
            method: "config/read",
            code: -32600,
            message: "failed to resolve rollout path /tmp/CaseSensitive.jsonl: file does not exist"
        ))
        XCTAssertFalse(CodexAgentModeCoordinator.test_shouldRetryCodexStartWithoutResume(
            existingRef: mixedCaseRef,
            method: "config/read",
            code: -32600,
            message: "failed to resolve rollout path /tmp/casesensitive.jsonl: file does not exist"
        ))
        XCTAssertFalse(CodexAgentModeCoordinator.test_shouldRetryCodexStartWithoutResume(
            existingRef: ref,
            method: "config/read",
            code: -32600,
            message: Self.missingRolloutMessage
        ))
        XCTAssertFalse(CodexAgentModeCoordinator.test_shouldRetryCodexStartWithoutResume(
            existingRef: ref,
            method: "thread/resume",
            code: -32602,
            message: Self.missingRolloutMessage
        ))
    }
}

private final class WedgeControllerFactory {
    private var plans: [[WedgeFakeCodexController.Response]]
    private(set) var controllers: [WedgeFakeCodexController] = []
    private(set) var computerUseEnabledFlags: [Bool] = []

    init(plans: [[WedgeFakeCodexController.Response]]) {
        self.plans = plans
    }

    func make(runID: UUID, computerUseEnabled: Bool = false) -> WedgeFakeCodexController {
        computerUseEnabledFlags.append(computerUseEnabled)
        let controller = WedgeFakeCodexController(
            runID: runID,
            responses: plans.isEmpty ? [] : plans.removeFirst()
        )
        controllers.append(controller)
        return controller
    }
}

final class WedgeFakeCodexController: CodexSessionControllerPassiveStubDefaults, @unchecked Sendable {
    enum Response {
        case timeout
        case initializationTimeout
        case startTimeout
        case discoveryFailure
        case suspendedDiscoveryFailure(TestReleaseFence)
        case startupAuthFailure
        case policyRequiredResume
        case routedThenResumeFailure(TestReleaseFence)
        case routedTimeout
        case missingRollout
        case oversizedResume
        case suspendedSuccess(String, TestReleaseFence)
        case suspendedMissingRollout(TestReleaseFence)
        case success(String)
    }

    let runID: UUID
    private let lock = NSLock()
    private var responses: [Response]
    private var existingIDs: [String?] = []
    private var developerNotes: [String?] = []

    var developerInstructionAttempts: [String?] {
        lock.withLock { developerNotes }
    }

    private var active = false
    private var turnCount = 0
    private var compactions = 0
    private var turnTexts: [String] = []
    private var goals: [String] = []
    private var steers: [String] = []
    private var interrupts: [String] = []
    private var shutdowns = 0
    private var projectHookTrust: CodexHookTrustStatus?
    private var routingCleanup: MCPRunRoutingCleanupReceipt?
    private var startupRoutingPolicies: [UUID?] = []

    var policiesAtStart: [UUID?] {
        lock.withLock { startupRoutingPolicies }
    }

    var retainedRoutingCleanup: MCPRunRoutingCleanupReceipt? {
        lock.withLock { routingCleanup }
    }

    func retainRoutingCleanup(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool {
        lock.withLock {
            guard shutdowns == 0, receipt.runID == runID, !receipt.isConsumed,
                  routingCleanup == nil || routingCleanup == receipt else { return false }
            routingCleanup = receipt
            return true
        }
    }

    private var qaResponses = 0
    private var recoverySnapshot: CodexNativeSessionController.ThreadSnapshot?
    private var recoverySnapshotGate: TestReleaseFence?
    private var recoverySnapshotFails = false

    func setRecoverySnapshotFailure() {
        lock.withLock {
            recoverySnapshotFails = true
            active = true
        }
    }

    func setRecoverySnapshot(_ snapshot: CodexNativeSessionController.ThreadSnapshot, gate: TestReleaseFence? = nil) {
        lock.withLock {
            recoverySnapshot = snapshot
            recoverySnapshotGate = gate
            active = true
        }
    }

    func readThreadSnapshot(includeTurns _: Bool, timeout _: TimeInterval?) async throws -> CodexNativeSessionController.ThreadSnapshot {
        let (snapshot, gate, fails) = lock.withLock { (recoverySnapshot, recoverySnapshotGate, recoverySnapshotFails) }
        if let gate { await gate.enterAndWait() }
        if fails { throw CodexAppServerClient.ClientError.invalidResponse }
        return snapshot ?? .init(
            conversationID: "fake", rolloutPath: nil, model: nil, reasoningEffort: nil,
            runtimeStatus: .idle, currentTurnID: nil, activeTurnIDs: [], latestTurnStatus: nil
        )
    }

    var qaResponseCount: Int {
        lock.withLock { qaResponses }
    }

    private var qaAnswers: [String: [String]] = [:]
    var qaUserInputAnswers: [String: [String]] {
        lock.withLock { qaAnswers }
    }

    func respondToServerRequest(receipt _: CodexServerRequestReceipt, result: [String: Any]) async -> CodexServerResponseDelivery {
        lock.withLock {
            qaResponses += 1
            if let answers = result["answers"] as? [String: [String: Any]] {
                qaAnswers = answers.compactMapValues { $0["answers"] as? [String] }
            }
        }
        return .written
    }

    var computerUseAutoApprovalRevoked = false
    var shutdownGate: TestReleaseFence?
    private let continuation: AsyncStream<CodexNativeSessionController.Event>.Continuation
    let events: AsyncStream<CodexNativeSessionController.Event>

    init(runID: UUID, responses: [Response]) {
        self.runID = runID
        self.responses = responses
        var storedContinuation: AsyncStream<CodexNativeSessionController.Event>.Continuation!
        events = AsyncStream { storedContinuation = $0 }
        continuation = storedContinuation
    }

    func finishEventsForTest() {
        continuation.finish()
    }

    var hasActiveThread: Bool {
        lock.withLock { active }
    }

    var receivedExistingIDs: [String?] {
        lock.withLock { existingIDs }
    }

    var startedTurnCount: Int {
        lock.withLock { turnCount }
    }

    var compactCount: Int {
        lock.withLock { compactions }
    }

    var startedTexts: [String] {
        lock.withLock { turnTexts }
    }

    var goalObjectives: [String] {
        lock.withLock { goals }
    }

    func setThreadGoalObjective(_ objective: String) async throws -> CodexNativeSessionController.ThreadGoal {
        lock.withLock { goals.append(objective) }
        return .init(
            threadID: "submission-thread", objective: objective, status: .active,
            tokenBudget: nil, tokensUsed: 0, timeUsedSeconds: 0, createdAt: 0, updatedAt: 0
        )
    }

    var steeredTexts: [String] {
        lock.withLock { steers }
    }

    var interruptedTurnIDs: [String] {
        lock.withLock { interrupts }
    }

    var shutdownCount: Int {
        lock.withLock { shutdowns }
    }

    func requireProjectHookReview() {
        lock.withLock { projectHookTrust = .untrusted }
    }

    func listHooksForCurrentWorkspace() async throws -> CodexHookInventory {
        let trust = lock.withLock { projectHookTrust }
        let hooks = try trust.map {
            try [CodexHookMetadata(
                eventName: "Stop", source: "project", sourcePath: "/tmp/.codex/config.toml",
                key: "fixture-hook", currentHash: "fixture-hash", enabled: true,
                handlerType: "command", trustStatus: $0, commandOrHandler: "fixture hook"
            )]
        } ?? []
        return try CodexHookInventory(executionCWD: "/tmp", hooks: hooks)
    }

    func trustHooksForCurrentWorkspace(
        expectedCandidates: [CodexHookTrustCandidate], expectedInventoryFingerprint: String
    ) async throws -> CodexHookInventory {
        let inventory = try await listHooksForCurrentWorkspace()
        XCTAssertEqual(expectedInventoryFingerprint, inventory.fingerprint)
        XCTAssertEqual(expectedCandidates, inventory.unresolvedProjectHooks.map {
            .init(key: $0.key, currentHash: $0.currentHash)
        })
        lock.withLock { projectHookTrust = .trusted }
        return try await listHooksForCurrentWorkspace()
    }

    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        try await startOrResume(
            existing: existing,
            baseInstructions: baseInstructions,
            developerInstructions: nil,
            model: model,
            reasoningEffort: reasoningEffort,
            serviceTier: serviceTier
        )
    }

    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions _: String,
        developerInstructions: String?,
        model: String?,
        reasoningEffort: String?,
        serviceTier _: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        let response = lock.withLock { () -> Response? in
            existingIDs.append(existing?.conversationID)
            developerNotes.append(developerInstructions)
            startupRoutingPolicies.append(routingCleanup?.policyID)
            return responses.isEmpty ? nil : responses.removeFirst()
        }
        switch response {
        case .routedTimeout:
            // Model a permit pruned during the slow resume, with readiness already cached
            // from the retired process. Neither may authorize the replacement process.
            await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                for: AgentProviderKind.codexMCPClientID,
                windowID: 1,
                runID: runID
            )
            await MCPRoutingWaiter.shared.notifyRouted(runID: runID)
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: "thread/resume",
                code: nil,
                message: "Request timed out after 120.0s",
                data: nil
            ))
        case .initializationTimeout:
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: "initialize", code: nil, message: "Request timed out after 30.0s", data: nil
            ))
        case .startTimeout:
            // Model the actual fresh binding request, not a resume failure with a nil input.
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: "thread/start", code: nil, message: "Request timed out after 120.0s", data: nil
            ))
        case .timeout:
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: "thread/resume",
                code: nil,
                message: "Request timed out after 120.0s",
                data: nil
            ))
        case .startupAuthFailure:
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: "thread/start", code: -32603, message: "account/chatgptAuthTokens/refresh failed", data: nil
            ))
        case .discoveryFailure, .suspendedDiscoveryFailure:
            if case let .suspendedDiscoveryFailure(gate) = response { await gate.enterAndWait() }
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: existing == nil ? "thread/start" : "thread/resume",
                code: -32603,
                message: "Failed to initialize session: required MCP servers failed to initialize: RepoPromptCE: Tool catalog not ready. Please retry.",
                data: nil
            ))
        case let .routedThenResumeFailure(gate):
            await MCPRoutingWaiter.shared.notifyRouted(runID: runID)
            await gate.enterAndWait()
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: "thread/resume",
                code: -32603,
                message: "Non-timeout resume failure after routing",
                data: nil
            ))
        case .policyRequiredResume:
            guard let clientName = AgentProviderKind.codexExec.mcpClientNameHint else {
                throw CodexAppServerClient.ClientError.invalidResponse
            }
            let policies = await ServerNetworkManager.shared.debugPendingPolicySnapshot(for: clientName)
            guard policies.contains(where: { $0.runID == runID && $0.purpose == .agentModeRun }),
                  let existing
            else { throw CodexAppServerClient.ClientError.invalidResponse }
            lock.withLock { active = true }
            return existing
        case .oversizedResume:
            throw CodexAppServerClient.ClientError.stdoutFrameBudgetExceeded(limitBytes: 64 * 1024 * 1024)
        case let .suspendedMissingRollout(gate):
            await gate.enterAndWait()
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: "thread/resume", code: -32600,
                message: "failed to resolve rollout path /tmp/old-committed-rollout.jsonl: file does not exist", data: nil
            ))
        case .missingRollout:
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: "thread/resume",
                code: -32600,
                message: "failed to resolve rollout path /tmp/old-committed-rollout.jsonl: file does not exist",
                data: nil
            ))
        case let .suspendedSuccess(threadID, gate):
            await gate.enterAndWait()
            lock.withLock { active = true }
            return CodexNativeSessionController.SessionRef(
                conversationID: threadID,
                rolloutPath: nil,
                model: model,
                reasoningEffort: reasoningEffort
            )
        case let .success(threadID):
            lock.withLock { active = true }
            // Mirrors the real controller on a supported runtime: a start records its mode, a
            // resume keeps the existing one.
            return CodexNativeSessionController.SessionRef(
                conversationID: threadID,
                rolloutPath: nil,
                model: model,
                reasoningEffort: reasoningEffort,
                instructionMode: existing == nil
                    ? (developerInstructions == nil ? .legacy : .native)
                    : existing?.instructionMode
            )
        case nil:
            throw CodexAppServerClient.ClientError.invalidResponse
        }
    }

    func startUserTurn(
        text: String,
        attachments _: [AgentFileAttachment],
        model _: String?,
        reasoningEffort _: String?,
        serviceTier _: String?
    ) async throws -> CodexTurnStartReceipt {
        let count = lock.withLock { () -> Int in
            turnTexts.append(text)
            turnCount += 1
            return turnCount
        }
        return CodexTurnStartReceipt(provisionalSubmissionID: "fake-turn-\(count)")
    }

    func compactThread() async throws {
        lock.withLock { compactions += 1 }
    }

    func steerUserTurn(text: String, attachments _: [AgentFileAttachment], expectedTurnID: String) async throws -> CodexTurnSteerReceipt {
        lock.withLock { steers.append(text) }
        return CodexTurnSteerReceipt(acceptedTurnID: expectedTurnID)
    }

    func interruptUserTurn(expectedTurnID: String) async throws -> CodexTurnInterruptReceipt {
        lock.withLock { interrupts.append(expectedTurnID) }
        return CodexTurnInterruptReceipt(interruptedTurnID: expectedTurnID)
    }

    func revokeComputerUseAutoApproval() {
        computerUseAutoApprovalRevoked = true
    }

    func shutdown() async {
        if let shutdownGate { await shutdownGate.enterAndWait() }
        let receipt = lock.withLock {
            active = false
            shutdowns += 1
            let receipt = routingCleanup
            routingCleanup = nil
            return receipt
        }
        if let receipt { await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt) }
        continuation.finish()
    }
}

extension CodexResumeWedgeCommitTests {
    func testAdmittedActiveReattachCannotQuietNormallyCompletedSilenceOrAckIncludingBufferedStartup() async throws {
        for buffered in [false, true] {
            for ack in [false, true] {
                let startup = TestReleaseFence(name: "quiet recovery startup")
                let f = makeFixture([[.suspendedSuccess(Self.oldThreadID, startup)]], freshSession: true, shouldManageCodexTooling: false)
                _ = try installRestoredBinding(f)
                f.viewModel.test_initializeRunService()
                let runID = UUID()
                f.session.installRunID(runID)
                f.session.codexConversationID = Self.oldThreadID
                f.session.codexRolloutPath = Self.oldRolloutPath
                let old = WedgeFakeCodexController(runID: runID, responses: [])
                let snapshot = CodexNativeSessionController.ThreadSnapshot(
                    conversationID: Self.oldThreadID, rolloutPath: Self.oldRolloutPath, model: nil, reasoningEffort: nil,
                    runtimeStatus: .active(activeFlags: []), currentTurnID: "quiet-recovery", activeTurnIDs: ["quiet-recovery"], latestTurnStatus: nil
                )
                old.setRecoverySnapshot(snapshot)
                f.session.codexController = old
                f.session.runState = .running
                f.session.beginRunAttempt(source: "quiet-active-recovery")
                await f.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "quiet-recovery"), session: f.session, sourceController: old)
                let owner = try XCTUnwrap(f.session.activeRunOwnership)
                f.session.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: UUID(), routineQuietCheckIn: true, alreadyAcquired: false)
                XCTAssertNotNil(f.session.quietLedger.candidateStartKey(owner: owner))
                if ack { await f.coordinator.test_handleCodexNativeEvent(.assistantDelta("[ack]"), session: f.session, sourceController: old) }
                let candidateBeforeProbe = f.session.quietLedger.candidateStartKey(owner: owner)
                XCTAssertEqual(candidateBeforeProbe == nil, ack, "Any nonempty pre-declaration text is ordinary")
                // First unchanged active probe is benign. Only the second admits reattachment.
                let firstFailed = await f.coordinator.test_attemptCodexStallRecovery(session: f.session)
                XCTAssertFalse(firstFailed)
                XCTAssertTrue(f.factory.controllers.isEmpty)
                XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: owner), candidateBeforeProbe, "a skipped probe cannot change the prior ingress verdict")
                let recovery = Task { await f.coordinator.test_attemptCodexStallRecovery(session: f.session) }
                addTeardownBlock { @MainActor in
                    startup.release()
                    recovery.cancel()
                    _ = await recovery.value
                    await f.coordinator.shutdownCodexSession(f.session)
                    f.session.saveDebounceTask?.cancel()
                }
                guard await startup.waitUntilEntered(timeout: 4) else { continue }
                let replacement = try XCTUnwrap(f.factory.controllers.last)
                replacement.setRecoverySnapshot(snapshot)
                XCTAssertEqual(f.factory.controllers.count, 1)
                XCTAssertEqual(old.shutdownCount, 1)
                XCTAssertEqual(f.session.activeRunOwnership, owner)
                XCTAssertEqual(f.session.runID, runID)
                XCTAssertTrue(f.coordinator.test_codexReattachReconciliationIsPending(session: f.session))
                if buffered {
                    await f.coordinator.test_handleCodexNativeEvent(.turnCompleted(turnID: "quiet-recovery", status: .completed), session: f.session, sourceController: replacement)
                    XCTAssertTrue(f.session.runState.isActive, "startup completion is buffered, not a fabricated terminal state")
                    XCTAssertEqual(f.session.quietLedger.facts, .zero)
                }
                startup.release()
                let failed = await recovery.value
                XCTAssertFalse(failed)
                if !buffered {
                    XCTAssertEqual(f.session.activeRunOwnership, owner)
                    XCTAssertEqual(f.session.runState, .running)
                    await f.coordinator.test_handleCodexNativeEvent(.turnCompleted(turnID: "quiet-recovery", status: .completed), session: f.session, sourceController: replacement)
                }
                XCTAssertEqual(f.session.runState, .completed)
                XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), "buffered=\(buffered) ack=\(ack): admitted recovery is ordinary even at normal completion")
                XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, "buffered=\(buffered) ack=\(ack): recovery cannot hide rows or its routine marker")
                XCTAssertFalse(f.coordinator.test_codexReattachReconciliationIsPending(session: f.session))
                await f.coordinator.shutdownCodexSession(f.session)
                f.session.saveDebounceTask?.cancel()
            }
        }
    }

    func testSkippedQuietRecoveryProbesDoNotLatchRetryOrTouchSuccessorOwnerBindingOrController() async throws {
        for variant in ["first", "changed", "waiting", "owner", "binding", "controller", "cancelled"] {
            let f = makeFixture([], freshSession: true, shouldManageCodexTooling: false)
            _ = try installRestoredBinding(f)
            f.viewModel.test_initializeRunService()
            let runID = UUID()
            f.session.installRunID(runID)
            f.session.codexConversationID = Self.oldThreadID
            let old = WedgeFakeCodexController(runID: runID, responses: [])
            func snapshot(_ turn: String = "quiet-negative", flags: [String] = []) -> CodexNativeSessionController.ThreadSnapshot {
                .init(
                    conversationID: Self.oldThreadID,
                    rolloutPath: nil,
                    model: nil,
                    reasoningEffort: nil,
                    runtimeStatus: .active(activeFlags: flags),
                    currentTurnID: turn,
                    activeTurnIDs: [turn],
                    latestTurnStatus: nil
                )
            }
            old.setRecoverySnapshot(snapshot())
            f.session.codexController = old
            f.session.runState = .running
            let owner = f.session.beginRunAttempt(source: "quiet-negative-recovery")
            await f.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "quiet-negative"), session: f.session, sourceController: old)
            f.session.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: UUID(), routineQuietCheckIn: true, alreadyAcquired: false)
            addTeardownBlock { @MainActor in
                await f.coordinator.shutdownCodexSession(f.session)
                f.session.saveDebounceTask?.cancel()
            }
            let first = await f.coordinator.test_attemptCodexStallRecovery(session: f.session)
            XCTAssertFalse(first)
            XCTAssertNotNil(f.session.quietLedger.candidateStartKey(owner: owner))
            if variant == "first" {
                XCTAssertTrue(f.factory.controllers.isEmpty)
                XCTAssertEqual(f.session.runLifecycle.liveness?.retryIntent, AgentRunRetryIntent.none)
                continue
            }
            let gate = TestReleaseFence(name: "quiet recovery probe \(variant)")
            let probe = variant == "changed" ? snapshot("progressed-turn")
                : variant == "waiting" ? snapshot(flags: ["waiting_on_approval"]) : snapshot()
            old.setRecoverySnapshot(probe, gate: gate)
            let recovery = Task { await f.coordinator.test_attemptCodexStallRecovery(session: f.session) }
            addTeardownBlock { @MainActor in gate.release()
                recovery.cancel()
                _ = await recovery.value
            }
            guard await gate.waitUntilEntered(timeout: 4) else { continue }
            var currentOwner = owner
            var currentController = old
            if variant == "owner" {
                currentOwner = f.session.beginRunAttempt(source: "quiet-recovery-successor")
                f.session.quietLedger.recordPhysicalDispatch(owner: currentOwner, wakeID: UUID(), routineQuietCheckIn: true, alreadyAcquired: false)
            } else if variant == "binding" {
                f.session.beginPersistentBindingTransition()
            } else if variant == "controller" {
                currentController = WedgeFakeCodexController(runID: runID, responses: [])
                currentController.setRecoverySnapshot(snapshot())
                f.session.codexController = currentController
            } else if variant == "cancelled" {
                recovery.cancel()
            }
            let factsBeforeRelease = f.session.quietLedger.facts
            gate.release()
            let failed = await recovery.value
            XCTAssertFalse(failed, variant)
            XCTAssertTrue(f.factory.controllers.isEmpty, "\(variant): no recovery startup admitted")
            XCTAssertEqual(old.shutdownCount, 0, "\(variant): skipped probe cannot retire a controller")
            XCTAssertTrue(f.session.codexController === currentController)
            XCTAssertEqual(f.session.activeRunOwnership, currentOwner)
            XCTAssertEqual(f.session.quietLedger.facts, factsBeforeRelease)
            XCTAssertEqual(f.session.runLifecycle.liveness?.retryIntent, AgentRunRetryIntent.none)
            if variant != "binding" {
                XCTAssertNotNil(f.session.quietLedger.candidateStartKey(owner: currentOwner), "\(variant): no retry occurrence may contaminate the surviving quiet owner")
            }
        }
    }

    func testQuietNormalNativeCompletionVersusMissedCompletionWatchdogAndHiddenTool() async throws {
        for variant in 0 ..< 5 {
            let f = try makeQuietEventFixture()
            f.viewModel.test_initializeRunService()
            let runID = UUID()
            f.session.runLifecycle.installRunID(runID)
            let controller = WedgeFakeCodexController(runID: runID, responses: [])
            f.session.codexController = controller
            f.session.codexConversationID = Self.oldThreadID
            await f.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "quiet-normal"), session: f.session, sourceController: controller)
            let owner = try XCTUnwrap(f.session.activeRunOwnership)
            f.session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
            if let activity = CodexNativeSessionController.test_parseLivenessActivity(
                method: "thread/status/changed", params: ["threadId": Self.oldThreadID, "status": ["type": "active"]]
            ) {
                await f.coordinator.test_handleCodexNativeEvent(.livenessActivity(activity), session: f.session, sourceController: controller)
            } else { XCTFail("Expected real neutral Codex lifecycle translation") }
            if variant == 3 {
                await f.coordinator.test_handleCodexNativeEvent(.assistantDelta("[ack]"), session: f.session, sourceController: controller)
            }
            if variant == 4, let activity = CodexNativeSessionController.test_parseLivenessActivity(method: "turn/plan/updated", params: ["threadId": Self.oldThreadID]) {
                await f.coordinator.test_handleCodexNativeEvent(.livenessActivity(activity), session: f.session, sourceController: controller)
            }
            if variant == 2 {
                await f.coordinator.test_handleCodexNativeEvent(.toolCall(name: "get_file_tree", invocationID: UUID(), argsJSON: "{}"), session: f.session, sourceController: controller)
                XCTAssertNil(f.session.quietLedger.candidateStartKey(owner: owner), "Accepted native tools latch before transcript hiding")
            }
            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: owner) == nil, [2, 3, 4].contains(variant), "Only accepted text/tool/plan ingress vetoes the open candidate before terminal recovery")
            if variant == 1 {
                await f.coordinator.test_settleQuietIdleRecovery(session: f.session, snapshot: .init(
                    conversationID: Self.oldThreadID, rolloutPath: nil, model: nil, reasoningEffort: nil,
                    runtimeStatus: .idle, currentTurnID: nil, activeTurnIDs: [], latestTurnStatus: .completed
                ))
                XCTAssertTrue(f.session.items.contains { $0.kind == .system && $0.text == "Repo Prompt reconnected after a quiet period and confirmed that Codex completed the turn." })
            } else {
                await f.coordinator.test_handleCodexNativeEvent(.turnCompleted(turnID: "quiet-normal", status: .completed), session: f.session, sourceController: controller)
            }
            XCTAssertEqual(f.session.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1), "Neither silence nor ack is a declaration")
            XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty)
            XCTAssertEqual(f.session.runState, .completed)
            let target = DomainAgentSessionLinkEndpointIdentity(
                windowID: 2, workspaceID: UUID(), tabID: f.session.tabID, sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            let reference = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
            var notices = AgentSessionLinkPassiveStatusNotices(observerEndpoint: target)
            func sample(_ facts: AgentRunQuietFacts?) -> AgentSessionLinkPassiveStatusNotices.Sample {
                .init(
                    reference: reference,
                    targetEndpoint: target,
                    targetSessionID: target.sessionID,
                    displayName: "Codex target",
                    status: .idle,
                    runFacts: facts
                )
            }
            notices.enable(samples: [sample(.zero)], linkSetRevision: 1)
            notices.reconcile(samples: [sample(f.session.quietLedger.facts)], linkSetRevision: 1, deliverable: true)
            XCTAssertEqual(
                notices.snapshot.entries.first?.isRoutineWakeEligible ?? false,
                true,
                "Undeclared normal and watchdog completions remain ordinary and downstream eligible even with every intermediate sample dropped"
            )
            await f.coordinator.shutdownCodexSession(f.session)
            f.session.saveDebounceTask?.cancel()
        }
    }
}

extension CodexResumeWedgeCommitTests {
    func testQuietRawNativeIngressCurrentForeignUnknownAndFinishedAck() async throws {
        for variant in 0 ..< 18 {
            let f = try makeQuietEventFixture()
            f.viewModel.test_initializeRunService()
            let runID = UUID()
            f.session.installRunID(runID)
            let controller = CodexNativeSessionController(
                client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID,
                windowID: -1, workspacePaths: .uniform(nil)
            )
            f.session.codexController = controller
            f.session.codexConversationID = Self.oldThreadID
            let owner = try XCTUnwrap(f.session.activeRunOwnership)
            f.session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
            await controller.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "raw-turn", routingTurnID: "raw-turn")
            let stream = controller.events
            let thread = variant == 2 ? "foreign-thread" : Self.oldThreadID
            if [1, 2, 3, 4, 6].contains(variant) {
                let method = variant == 3 ? "item/started" : variant == 4 ? "turn/plan/updated" : "future/activity"
                await controller.test_handleNotification(method: method, params: ["threadId": .string(thread), "turnId": .string(variant == 6 ? "foreign-turn" : "raw-turn")])
            }
            if variant == 0 {
                await controller.test_handleNotification(method: "item/agentMessage/delta", params: [
                    "threadId": .string(Self.oldThreadID), "turnId": .string("raw-turn"),
                    "itemId": .string("answer"), "delta": .string("discarded streaming prose")
                ])
            }
            if variant == 8 {
                await controller.test_handleNotification(method: "item/completed", params: [
                    "threadId": .string(Self.oldThreadID), "turnId": .string("raw-turn"),
                    "item": .object(["id": .string("earlier"), "type": .string("agentMessage"), "text": .string("separate completed prose")])
                ])
            }
            if variant >= 9 {
                var item: [String: CodexJSONValue] = [
                    "type": .string("agentMessage"), "text": .string("unrepresented completed prose")
                ]
                switch (variant - 9) % 3 {
                case 1: item["id"] = .string("")
                case 2: item["id"] = .string(" \t\n")
                default: break // Missing identity, not a separate valid completed message.
                }
                await controller.test_handleNotification(method: "item/completed", params: [
                    "threadId": .string((12 ... 14).contains(variant) ? "foreign-thread" : Self.oldThreadID),
                    "turnId": .string(variant >= 15 ? "foreign-turn" : "raw-turn"), "item": .object(item)
                ])
            }
            if variant != 7 { // Actual raw native silence has no assistant row at all.
                await controller.test_handleNotification(method: "item/completed", params: [
                    "threadId": .string(Self.oldThreadID), "turnId": .string("raw-turn"),
                    "item": .object(["id": .string("answer"), "type": .string("agentMessage"), "text": .string("[ack]")])
                ])
            }
            await controller.test_handleNotification(method: "turn/completed", params: [
                "threadId": .string(Self.oldThreadID), "turn": .object(variant == 5 ? ["id": .string("raw-turn")] : ["id": .string("raw-turn"), "status": .string("completed")])
            ])
            await controller.shutdown()
            // Route the actual translated stream through the production current-controller gate.
            // Start is coordinator-owned separately so the routine mark precedes all tested ingress.
            await f.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "raw-turn"), session: f.session, sourceController: controller)
            var ingressOrder: [String] = []
            for await event in stream {
                switch event {
                case let .livenessActivity(activity) where activity.method == "item/completed":
                    XCTAssertEqual(activity.turnID, variant >= 15 ? "foreign-turn" : "raw-turn")
                    if activity.turnID == "raw-turn" { ingressOrder.append("uncertainty") }
                case let .assistantCompleted(completion) where completion.scope.itemID == "answer":
                    XCTAssertEqual(
                        f.session.quietLedger.candidateStartKey(owner: owner) == nil,
                        [0, 1, 3, 4, 8, 9, 10, 11].contains(variant),
                        "variant \(variant): current uncertainty/text vetoes before ack; foreign ingress cannot poison the owner"
                    )
                    ingressOrder.append("ack")
                default: break
                }
                await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
            }
            XCTAssertEqual(f.session.quietLedger.facts?.ordinaryThrough, 1, "variant \(variant): an undeclared close is always ordinary")
            XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, "variant \(variant)")
            XCTAssertEqual(f.session.quietLedger.facts?.settledThrough, 1)
            if (9 ... 11).contains(variant) {
                XCTAssertEqual(ingressOrder, ["uncertainty", "ack"], "variant \(variant): uncertainty must precede the valid completion")
                XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, "variant \(variant): missing identity cannot hide the ACK")
            } else if variant >= 12 || variant == 0 {
                XCTAssertEqual(ingressOrder, ["ack"], "variant \(variant): foreign activity adds no current uncertainty; same-item replacement remains intact")
                XCTAssertTrue(f.session.items.contains { $0.text == "[ack]" }, "variant \(variant): ordinary ACK remains in canonical history")
            }
            f.session.saveDebounceTask?.cancel()
        }
    }
}

private actor QuietAutoapprovalResponseRecorder {
    private var frames: [Data] = []
    func record(_ frame: Data) {
        frames.append(frame)
    }

    func recorded() -> [Data] {
        frames
    }
}

extension CodexResumeWedgeCommitTests {
    func testQuietAutoapprovedNativeServerRequestsRemainOrdinaryAndScoped() async throws {
        for method in ["mcpServer/elicitation/request", "item/permissions/requestApproval"] {
            for ack in [false, true] {
                for scope in ["current", "absent-turn", "null-turn", "foreign-thread", "foreign-thread-no-turn", "foreign-turn", "stale-controller", "stale-controller-no-turn", "no-request"] {
                    let label = "\(method) ack=\(ack) scope=\(scope)"
                    let f = try makeQuietEventFixture()
                    f.viewModel.test_initializeRunService()
                    let runID = UUID()
                    f.session.installRunID(runID)
                    let responses = QuietAutoapprovalResponseRecorder()
                    var warningMethods: [String] = []
                    func verifyRequestEvent(_ event: CodexNativeSessionController.Event) {
                        switch event {
                        case let .livenessActivity(activity):
                            XCTAssertNotEqual(activity.kind, .serverRequestResolved, label)
                            if activity.method == method {
                                XCTAssertEqual(activity.kind, .warning, label)
                                XCTAssertEqual(activity.threadID, scope.hasPrefix("foreign-thread") ? "other-thread" : Self.oldThreadID, label)
                                let lacksTurn = scope == "absent-turn" || scope == "null-turn" || scope.hasSuffix("no-turn")
                                XCTAssertEqual(activity.turnID, lacksTurn ? nil : (scope == "foreign-turn" ? "other-turn" : "request-turn"), label)
                                warningMethods.append(activity.method)
                            }
                        case .error, .serverRequestIssue, .approvalRequest, .permissionsRequest, .mcpElicitationRequest, .toolCall, .toolResult:
                            XCTFail("No error, surfaced interaction or later tool may supply the missing evidence: \(label)")
                        default: break
                        }
                    }
                    func controller() -> CodexNativeSessionController {
                        CodexNativeSessionController(
                            client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID,
                            windowID: -1, workspacePaths: .uniform(nil),
                            serverRequestResponseExecutor: { receipt, result in
                                let frame = try JSONSerialization.data(withJSONObject: ["id": receipt.requestID.jsonValue, "result": result])
                                await responses.record(frame)
                            }
                        )
                    }
                    let current = controller()
                    let source = scope.hasPrefix("stale-controller") ? controller() : current
                    f.session.codexController = current
                    f.session.codexConversationID = Self.oldThreadID
                    let owner = try XCTUnwrap(f.session.activeRunOwnership)
                    f.session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
                    await current.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "request-turn", routingTurnID: "request-turn")
                    await source.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "request-turn", routingTurnID: "request-turn")
                    await f.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "request-turn"), session: f.session, sourceController: current)
                    if scope != "no-request" {
                        var params: [String: CodexJSONValue] = [
                            "serverName": .string("RepoPromptCE"), "toolName": .string("apply_edits"),
                            "threadId": .string(scope.hasPrefix("foreign-thread") ? "other-thread" : Self.oldThreadID),
                            "turnId": .string(scope == "foreign-turn" ? "other-turn" : "request-turn"),
                            "itemId": .string("permission-item"), "cwd": .string("/tmp"),
                            "message": .string("Approve app tool call?"),
                            "permissions": .object(["network": .object(["enabled": .bool(true)])]),
                            "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])
                        ]
                        if scope == "absent-turn" || scope == "null-turn" || scope.hasSuffix("no-turn") {
                            params["turnId"] = nil
                            // Actual optional snake-case wire field, absent or explicitly null.
                            params["turn_id"] = scope == "null-turn" ? .null : nil
                        }
                        await source.test_handleServerRequest(receipt: .fixture(.int(42)), method: method, params: params)
                    }
                    if source !== current {
                        await source.shutdown()
                        for await event in source.events {
                            verifyRequestEvent(event)
                            await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: source)
                        }
                    }
                    if ack {
                        await current.test_handleNotification(method: "item/completed", params: [
                            "threadId": .string(Self.oldThreadID), "turnId": .string("request-turn"),
                            "item": .object(["id": .string("answer"), "type": .string("agentMessage"), "text": .string("[ack]")])
                        ])
                    }
                    await current.test_handleNotification(method: "turn/completed", params: [
                        "threadId": .string(Self.oldThreadID), "turn": .object(["id": .string("request-turn"), "status": .string("completed")])
                    ])
                    await current.shutdown()
                    let acceptsRequest = ["current", "absent-turn", "null-turn"].contains(scope)
                    for await event in current.events {
                        verifyRequestEvent(event)
                        if case .turnCompleted = event {
                            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: owner) == nil, ack || acceptsRequest, label)
                        }
                        await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: current)
                    }
                    XCTAssertEqual(warningMethods, scope == "no-request" ? [] : [method], label)
                    let frames = await responses.recorded()
                    XCTAssertEqual(frames.count, scope == "no-request" ? 0 : 1, label)
                    for frame in frames {
                        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
                        XCTAssertEqual(response["id"] as? Int, 42, label)
                        XCTAssertEqual((response["result"] as? [String: Any])?["action"] as? String, "accept", label)
                    }
                    XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), label)
                    XCTAssertEqual(f.session.runState, .completed, label)
                    XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, label)
                    let target = DomainAgentSessionLinkEndpointIdentity(
                        windowID: 2, workspaceID: UUID(), tabID: f.session.tabID, sessionID: UUID(),
                        persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
                    )
                    let reference = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
                    var notices = AgentSessionLinkPassiveStatusNotices(observerEndpoint: target)
                    func sample(_ facts: AgentRunQuietFacts?) -> AgentSessionLinkPassiveStatusNotices.Sample {
                        .init(
                            reference: reference,
                            targetEndpoint: target,
                            targetSessionID: target.sessionID,
                            displayName: "Codex target",
                            status: .idle,
                            runFacts: facts
                        )
                    }
                    notices.enable(samples: [sample(.zero)], linkSetRevision: 1)
                    notices.reconcile(samples: [sample(f.session.quietLedger.facts)], linkSetRevision: 1, deliverable: true)
                    XCTAssertTrue(notices.snapshot.entries.first?.isRoutineWakeEligible ?? false, "Undeclared completion retains ordinary downstream debt: \(label)")
                    f.session.saveDebounceTask?.cancel()
                }
            }
        }
    }
}

/// Source-derived v0.160.1 wire shapes; this is static replay, not a live emission capture.
private func quietPlainCodexNotifications(reasoning: Bool, ack: Bool, replacement: Bool) -> [(String, [String: CodexJSONValue])] {
    let thread = CodexJSONValue.string("old-committed-thread")
    let turn = CodexJSONValue.string("plain-turn")
    func scoped(_ payload: [String: CodexJSONValue]) -> [String: CodexJSONValue] {
        payload.merging(["threadId": thread, "turnId": turn]) { _, scope in scope }
    }
    func lifecycle(_ method: String, _ item: [String: CodexJSONValue]) -> (String, [String: CodexJSONValue]) {
        (method, scoped(["item": .object(item)]))
    }
    let user: [String: CodexJSONValue] = [
        "id": .string("canonical-user-uuid"),
        "type": .string("userMessage"),
        "clientId": .null,
        "content": .array([.object(["type": .string("text"), "text": .string("Same text")])])
    ]
    var events: [(String, [String: CodexJSONValue])] = [
        ("turn/started", scoped(["turn": .object(["id": turn, "status": .string("inProgress"), "items": .array([])])])),
        ("thread/status/changed", ["threadId": thread, "status": .object(["type": .string("active"), "activeFlags": .array([])])]),
        ("rawResponseItem/completed", scoped(["item": .object([
            "id": .string("msg_raw_prompt"), "type": .string("message"), "role": .string("user"),
            "content": .array([.object(["type": .string("input_text"), "text": .string("Same text")])]),
            "internal_chat_message_metadata_passthrough": .object(["turn_id": turn, "content_item_kinds": .array([.string("user.text")])])
        ])])),
        lifecycle("item/started", user), lifecycle("item/completed", user)
    ]
    if reasoning {
        events += [
            lifecycle("item/started", ["id": .string("thought"), "type": .string("reasoning"), "summary": .array([]), "content": .array([])]),
            ("item/reasoning/summaryPartAdded", scoped(["itemId": .string("thought"), "summaryIndex": .number(0)])),
            ("item/reasoning/summaryTextDelta", scoped(["itemId": .string("thought"), "summaryIndex": .number(0), "delta": .string("Thinking")])),
            ("item/reasoning/textDelta", scoped(["itemId": .string("thought"), "contentIndex": .number(0), "delta": .string("Thinking")])),
            lifecycle("item/completed", ["id": .string("thought"), "type": .string("reasoning"), "summary": .array([.string("Thinking")]), "content": .array([.string("Thinking")])]),
            lifecycle("rawResponseItem/completed", [
                "id": .string("thought"),
                "type": .string("reasoning"),
                "summary": .array([.object(["type": .string("summary_text"), "text": .string("Thinking")])]),
                "content": .array([.object(["type": .string("reasoning_text"), "text": .string("Thinking")])]),
                "encrypted_content": .null
            ])
        ]
    }
    if ack {
        events += [
            lifecycle("item/started", ["id": .string("answer"), "type": .string("agentMessage"), "text": .string("")]),
            ("item/agentMessage/delta", scoped(["itemId": .string("answer"), "delta": .string(replacement ? "discarded streaming prose" : "[ack]")])),
            lifecycle("item/completed", ["id": .string("answer"), "type": .string("agentMessage"), "text": .string("[ack]")]),
            lifecycle("rawResponseItem/completed", [
                "id": .string("answer"),
                "type": .string("message"),
                "role": .string("assistant"),
                "content": .array([.object(["type": .string("output_text"), "text": .string("[ack]")])]),
                "phase": .string("final_answer")
            ])
        ]
    }
    let usage = CodexJSONValue.object([
        "totalTokens": .number(3),
        "inputTokens": .number(1),
        "cachedInputTokens": .number(0),
        "cacheWriteInputTokens": .number(0),
        "outputTokens": .number(2),
        "reasoningOutputTokens": .number(1)
    ])
    events += [
        ("rawResponse/completed", scoped(["responseId": .string("response-1"), "usage": usage, "usageMetadata": .null])),
        ("thread/tokenUsage/updated", scoped(["tokenUsage": .object(["total": usage, "last": usage, "modelContextWindow": .number(1000)])])),
        ("account/rateLimits/updated", ["rateLimits": .object([
            "limitId": .null,
            "limitName": .null,
            "normalModelSlug": .null,
            "primary": .null,
            "secondary": .null,
            "credits": .null,
            "individualLimit": .null,
            "spendControlReached": .null,
            "planType": .null,
            "rateLimitReachedType": .null
        ])]),
        ("account/updated", ["authMode": .null, "planType": .null]),
        ("turn/completed", scoped(["turn": .object(["id": turn, "status": .string("completed"), "items": .array([])])])),
        ("thread/status/changed", ["threadId": thread, "status": .object(["type": .string("idle")])])
    ]
    return events
}

extension CodexResumeWedgeCommitTests {
    func testQuietCompletionRejectsStaleOwnershipAtTheFirstSaveBoundary() async throws {
        for restored in [false, true] {
            let f = makeFixture(restored: restored, [])
            let debounceGate = TestReleaseFence(name: "explicit first-save boundary")
            f.viewModel.persistenceRuntime.debounce = {
                await debounceGate.enterAndWait()
                try Task.checkCancellation()
            }
            defer {
                f.session.saveDebounceTask?.cancel()
                debounceGate.release()
            }
            f.viewModel.test_setAgentSessionSaver { _, _, _ in
                FileManager.default.temporaryDirectory.appendingPathComponent("quiet-first-save-\(UUID()).json")
            }
            let runID = UUID()
            f.session.installRunID(runID)
            let controller = CodexNativeSessionController(
                client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID,
                windowID: -1, workspacePaths: .uniform(nil)
            )
            f.session.codexController = controller
            f.session.codexConversationID = Self.oldThreadID
            let owner = try XCTUnwrap(f.session.activeRunOwnership)
            let binding = f.session.persistentSessionBindingIdentity
            let wakeID = UUID()
            f.session.quietLedger.markRoutineWake(owner: owner, wakeID: wakeID)
            controller.test_installThreadState(
                threadID: Self.oldThreadID, authoritativeTurnID: "plain-turn", routingTurnID: "plain-turn"
            )
            for (method, params) in quietPlainCodexNotifications(reasoning: false, ack: true, replacement: false) {
                await controller.test_handleNotification(method: method, params: params)
            }
            await controller.shutdown()
            var completionCount = 0
            var stateBeforeCompletion = f.session.runState
            var factsBeforeCompletion = f.session.quietLedger.facts
            for await event in controller.events {
                if case .turnCompleted = event {
                    completionCount += 1
                    // Exercise the real first-save binding allocation at the exact competing
                    // boundary, without relying on the debounce's wall-clock scheduling.
                    XCTAssertNotNil(f.session.saveDebounceTask, "Provider events must actually schedule persistence")
                    f.session.saveDebounceTask?.cancel()
                    let result = await f.viewModel.persistenceRuntime.saveSession(for: f.session.tabID)
                    guard case .saved = result else {
                        XCTFail("Expected observable save completion: \(result)")
                        break
                    }
                    XCTAssertNotNil(f.session.persistentSessionBindingIdentity)
                    XCTAssertEqual(f.session.persistentSessionBindingIdentity == binding, restored)
                    XCTAssertEqual(f.session.isCurrentRunAttemptForCurrentBinding(owner), restored)
                    stateBeforeCompletion = f.session.runState
                    factsBeforeCompletion = f.session.quietLedger.facts
                }
                await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
            }
            XCTAssertEqual(completionCount, 1)
            if restored {
                XCTAssertEqual(f.session.runState, .completed)
                XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1))
            } else {
                // A stale completion cannot publish or reclassify through the new binding.
                XCTAssertEqual(f.session.runState, stateBeforeCompletion)
                XCTAssertEqual(f.session.quietLedger.facts, factsBeforeCompletion)
            }
            XCTAssertEqual(f.session.lastTerminalCommitRevision?.ownership, restored ? owner : nil)
            let pendingSave = f.session.saveDebounceTask
            pendingSave?.cancel()
            debounceGate.release()
            await pendingSave?.value
        }
    }

    func testQuietCodex01601PlainStreamsAndBoundedRawAnnotations() async throws {
        let scenarios = [
            "plain",
            "replacement",
            "image",
            "audio",
            "command",
            "raw-tool",
            "unknown",
            "malformed-raw",
            "context",
            "goal",
            "hook",
            "missing",
            "empty",
            "unknown-kind",
            "count-mismatch",
            "mixed-context",
            "mixed-plain",
            "unpinned-case",
            "echo-then-context",
            "unrepresented-assistant",
            "unrepresented-reasoning",
            "bad-raw-response",
            "missing-usage-metadata",
            "missing-usage-metadata-context",
            "missing-usage-metadata-goal",
            "missing-usage-metadata-hook",
            "missing-usage-metadata-mixed",
            "missing-usage-metadata-misaligned",
            "malformed-usage-metadata",
            "missing-user-id",
            "null-user-id",
            "missing-assistant-id",
            "missing-reasoning-id",
            "bad-summary-part",
            "foreign-thread",
            "foreign-turn",
            "stale-controller",
            "legacy-neutral",
            "legacy-abort",
            "legacy-no-id"
        ]
        for reasoning in [false, true] {
            for ack in [false, true] {
                for scenario in scenarios {
                    let label = "\(scenario) reasoning=\(reasoning) ack=\(ack)"
                    let f = try makeQuietEventFixture()
                    f.viewModel.test_initializeRunService()
                    let runID = UUID()
                    f.session.installRunID(runID)
                    let current = CodexNativeSessionController(client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil))
                    f.session.codexController = current
                    f.session.codexConversationID = Self.oldThreadID
                    let owner = try XCTUnwrap(f.session.activeRunOwnership)
                    let wakeID = UUID()
                    f.session.quietLedger.markRoutineWake(owner: owner, wakeID: wakeID)
                    await current.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "plain-turn", routingTurnID: "plain-turn")
                    var events = quietPlainCodexNotifications(reasoning: reasoning, ack: ack, replacement: scenario == "replacement")
                    guard case let .object(originalRaw)? = events[2].1["item"] else { return XCTFail("Missing raw input fixture") }
                    var raw = originalRaw
                    func annotate(_ kinds: [String]?) {
                        raw["internal_chat_message_metadata_passthrough"] = .object(kinds.map {
                            ["turn_id": .string("plain-turn"), "content_item_kinds": .array($0.map(CodexJSONValue.string))]
                        } ?? ["turn_id": .string("plain-turn")])
                    }
                    var extra: (String, [String: CodexJSONValue])?
                    switch scenario {
                    case "missing-user-id": raw["id"] = nil
                    case "null-user-id": raw["id"] = .null
                    case "missing-usage-metadata-context": annotate(["agents_md.instructions"])
                    case "missing-usage-metadata-goal": annotate(["user.goal"])
                    case "missing-usage-metadata-hook": annotate(["hooks.additional_context"])
                    case "missing-usage-metadata-mixed":
                        annotate(["user.text", "agents_md.instructions"])
                        raw["content"] = .array([
                            .object(["type": .string("input_text"), "text": .string("Same text")]),
                            .object(["type": .string("input_text"), "text": .string("Same text")])
                        ])
                    case "missing-usage-metadata-misaligned": annotate(["user.text", "user.text"])
                    case "missing-assistant-id", "missing-reasoning-id":
                        extra = ("rawResponseItem/completed", ["item": .object(scenario == "missing-assistant-id" ? [
                            "type": .string("message"), "role": .string("assistant"),
                            "content": .array([.object(["type": .string("output_text"), "text": .string("[ack]")])])
                        ] : ["type": .string("reasoning"), "summary": .array([]), "encrypted_content": .null])])
                    case "image":
                        annotate(["user.image"])
                        raw["content"] = .array([.object(["type": .string("input_image"), "image_url": .string("data:image/png;base64,AA==")])])
                    case "audio":
                        annotate(["user.audio"])
                        raw["content"] = .array([.object(["type": .string("input_audio"), "audio_url": .string("data:audio/wav;base64,AA==")])])
                    case "context": annotate(["agents_md.instructions"])
                    case "goal": annotate(["user.goal"])
                    case "hook": annotate(["hooks.additional_context"])
                    case "missing": annotate(nil)
                    case "empty": annotate([])
                    case "unknown-kind": annotate(["user.future"])
                    case "count-mismatch": annotate(["user.text", "user.text"])
                    case "mixed-context", "mixed-plain":
                        annotate(["user.text", scenario == "mixed-context" ? "agents_md.instructions" : "user.image"])
                        raw["content"] = .array([
                            .object(["type": .string("input_text"), "text": .string("Same text")]),
                            .object(["type": .string("input_text"), "text": .string("Same text")])
                        ])
                    case "unpinned-case": annotate(["User.Text"])
                    case "malformed-raw": raw["content"] = .string("Same text")
                    case "echo-then-context":
                        var context = raw
                        context["id"] = .string("msg_context")
                        context["internal_chat_message_metadata_passthrough"] = .object(["turn_id": .string("plain-turn"), "content_item_kinds": .array([.string("agents_md.instructions")])])
                        extra = ("rawResponseItem/completed", ["item": .object(context)])
                    case "command": extra = ("item/started", ["item": .object(["id": .string("command"), "type": .string("commandExecution"), "command": .string("echo test"), "cwd": .string("/tmp"), "processId": .string("1"), "status": .string("inProgress"), "commandActions": .array([]), "aggregatedOutput": .null, "exitCode": .null, "durationMs": .null])])
                    case "raw-tool": extra = ("rawResponseItem/completed", ["item": .object(["id": .string("fc_tool"), "type": .string("function_call"), "name": .string("shell"), "arguments": .string("{}"), "call_id": .string("call-1")])])
                    case "unrepresented-assistant": extra = ("rawResponseItem/completed", ["item": .object(["id": .string("unrepresented"), "type": .string("message"), "role": .string("assistant"), "content": .array([.object(["type": .string("output_text"), "text": .string("Same text")])])])])
                    case "unrepresented-reasoning": extra = ("rawResponseItem/completed", ["item": .object(["id": .string("unrepresented"), "type": .string("reasoning"), "summary": .array([]), "encrypted_content": .null])])
                    case "bad-raw-response": extra = ("rawResponse/completed", ["responseId": .string("response-bad"), "usage": .string("invalid"), "usageMetadata": .null])
                    case "bad-summary-part": extra = ("item/reasoning/summaryPartAdded", ["summaryIndex": .number(0)])
                    case "legacy-neutral": extra = ("codex/event/task_complete", [:])
                    case "legacy-abort": extra = ("codex/event/turn_aborted", [:])
                    case "legacy-no-id": extra = ("codex/event/agent_message", ["msg": .object(["type": .string("agent_message"), "message": .string("[ack]")])])
                    case "unknown", "foreign-thread", "foreign-turn", "stale-controller": extra = ("future/activity", [:])
                    default: break
                    }
                    events[2].1["item"] = .object(raw)
                    if scenario.hasPrefix("missing-usage-metadata") || scenario == "malformed-usage-metadata" {
                        let responseIndex = try XCTUnwrap(events.firstIndex { $0.0 == "rawResponse/completed" })
                        events[responseIndex].1["usageMetadata"] = scenario == "malformed-usage-metadata" ? .string("invalid") : nil
                    }
                    if var extra {
                        extra.1["threadId"] = .string(scenario == "foreign-thread" ? "other-thread" : Self.oldThreadID)
                        extra.1["turnId"] = .string(scenario == "foreign-turn" ? "other-turn" : "plain-turn")
                        if scenario == "stale-controller" {
                            let stale = CodexNativeSessionController(client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil))
                            await stale.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "plain-turn", routingTurnID: "plain-turn")
                            await stale.test_handleNotification(method: extra.0, params: extra.1)
                            await stale.shutdown()
                            for await event in stale.events {
                                await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: stale)
                            }
                        } else { events.insert(extra, at: events.count - 2) }
                    }
                    for (method, params) in events {
                        await current.test_handleNotification(method: method, params: params)
                    }
                    await current.shutdown()
                    let neutralIngress = ["plain", "replacement", "image", "audio", "missing-usage-metadata", "foreign-thread", "foreign-turn", "stale-controller", "legacy-neutral"].contains(scenario)
                    var warnings: [String] = []
                    for await event in current.events {
                        if case let .livenessActivity(activity) = event, activity.kind == .warning { warnings.append(activity.method) }
                        if case .turnCompleted = event {
                            XCTAssertTrue(f.session.isCurrentRunAttemptForCurrentBinding(owner), label)
                            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: owner) == nil, ack || !neutralIngress, label)
                        }
                        await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: current)
                    }
                    XCTAssertEqual(f.session.runState, .completed, label)
                    XCTAssertEqual(f.session.lastTerminalCommitRevision?.ownership, owner, label)
                    XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), label)
                    XCTAssertFalse(f.session.quietLedger.hiddenSourceIDs.contains(wakeID), "\(label): neither ack nor silence supplies a declaration")
                    XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, label)
                    if scenario == "plain" || scenario == "replacement" { XCTAssertTrue(warnings.isEmpty, "\(label): \(warnings)") }
                    f.session.saveDebounceTask?.cancel()
                }
            }
        }
    }
}

extension CodexResumeWedgeCommitTests {
    func testMalformedNativeAssistantAndReasoningDeltasRemainOrdinary() async throws {
        let cases: [(String, [String: CodexJSONValue], Bool)] = [
            ("missing-turn", ["itemId": .string("probe"), "delta": .string("")], true),
            ("missing-delta", ["itemId": .string("probe")], true),
            ("null-delta", ["itemId": .string("probe"), "delta": .null], true),
            ("number-delta", ["itemId": .string("probe"), "delta": .number(42)], true),
            ("object-delta", ["itemId": .string("probe"), "delta": .object([:])], true),
            ("missing-item", ["delta": .string("")], true),
            ("null-item", ["itemId": .null, "delta": .string("")], true),
            ("object-item", ["itemId": .object([:]), "delta": .string("")], true),
            ("number-item", ["itemId": .number(42), "delta": .string("")], true),
            ("array-item", ["itemId": .array([.string("probe")]), "delta": .string("")], true),
            ("bool-item", ["itemId": .bool(true), "delta": .string("")], true),
            ("completed-malformed", ["itemId": .string("thought"), "delta": .number(42)], true),
            ("completed-valid", ["itemId": .string("thought"), "delta": .string("")], false),
            ("fallback-item", ["item_id": .string("probe"), "delta": .string("")], false),
            ("nested-item", ["item": .object(["id": .string("probe")]), "delta": .string("")], false),
            ("empty-delta", ["itemId": .string("probe"), "delta": .string("")], false)
        ]
        for method in ["item/agentMessage/delta", "item/reasoning/summaryTextDelta", "item/reasoning/textDelta"] {
            for ack in [false, true] {
                for (name, payload, malformed) in cases {
                    let label = "\(method) \(name) ack=\(ack)"
                    let f = makeFixture([])
                    // This synthetic unbound attempt tests event decoding, not first-save rebinding.
                    f.viewModel.test_setSuppressesAgentSessionPersistence(true)
                    f.session.saveDebounceTask?.cancel()
                    defer {
                        f.session.saveDebounceTask?.cancel()
                        f.viewModel.test_setSuppressesAgentSessionPersistence(nil)
                    }
                    f.viewModel.test_initializeRunService()
                    let runID = UUID()
                    f.session.installRunID(runID)
                    let controller = CodexNativeSessionController(client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil))
                    f.session.codexController = controller
                    f.session.codexConversationID = Self.oldThreadID
                    let owner = try XCTUnwrap(f.session.activeRunOwnership)
                    let wakeID = UUID()
                    f.session.quietLedger.markRoutineWake(owner: owner, wakeID: wakeID)
                    await controller.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "plain-turn", routingTurnID: "plain-turn")
                    var events = quietPlainCodexNotifications(reasoning: true, ack: ack, replacement: false)
                    var params = payload
                    params["threadId"] = .string(Self.oldThreadID)
                    params["turnId"] = name == "missing-turn" ? nil : .string("plain-turn")
                    params["summaryIndex"] = .number(0)
                    params["contentIndex"] = .number(0)
                    events.insert((method, params), at: name.hasPrefix("completed-") ? events.count - 2 : 5)
                    for (method, params) in events {
                        await controller.test_handleNotification(method: method, params: params)
                    }
                    await controller.shutdown()
                    var warnings: [String] = []
                    var deltas = 0
                    for await event in controller.events {
                        if case let .livenessActivity(activity) = event, activity.kind == .warning { warnings.append(activity.method) }
                        switch event {
                        case .canonicalAssistantDelta, .reasoningDelta: deltas += 1
                        case .turnCompleted:
                            XCTAssertNil(f.session.activeAgentSessionID, "\(label): fixture must remain unbound")
                            XCTAssertTrue(f.session.isCurrentRunAttemptForCurrentBinding(owner), "\(label): fixture owner must remain current")
                            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: owner) == nil, ack || malformed, label)
                        default: break
                        }
                        await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
                    }
                    XCTAssertEqual(warnings, malformed ? [method] : [], label)
                    let expectedProbeDeltas = malformed || name == "completed-valid" ? 0 : 1
                    XCTAssertEqual(deltas, 2 + (ack ? 1 : 0) + expectedProbeDeltas, "\(label): no duplicate typed delta on uncertainty or completed-item dedup")
                    XCTAssertEqual(f.session.runState, .completed, label)
                    XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), label)
                    XCTAssertFalse(f.session.quietLedger.hiddenSourceIDs.contains(wakeID), label)
                    XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, label)
                    f.session.saveDebounceTask?.cancel()
                }
            }
        }
    }

    func testMalformedNativeCompletionsRemainOrdinaryBeforeDeduplication() async throws {
        let cases: [(String, [String: CodexJSONValue], Bool)] = [
            ("missing-text", [:], true),
            ("null-text", ["text": .null], true),
            ("number-text", ["text": .number(7)], true),
            ("object-text", ["text": .object([:])], true),
            ("array-text", ["text": .array([])], true),
            ("message-fallback", ["message": .string("[ack]")], true),
            ("empty-text", ["text": .string("")], false),
            ("ack-text", ["text": .string("[ack]")], false),
            ("empty-text-fallback", ["text": .string(""), "message": .string("[ack]")], false),
            ("reasoning-defaults", ["type": .string("reasoning")], false),
            ("reasoning-empty", ["type": .string("reasoning"), "summary": .array([]), "content": .array([])], false),
            ("reasoning-strings", ["type": .string("reasoning"), "summary": .array([.string("Thinking")]), "content": .array([.string("Thinking")])], false)
        ] + ["summary", "content"].flatMap { field in
            [
                ("null-\(field)", ["type": .string("reasoning"), field: .null], true),
                ("number-\(field)", ["type": .string("reasoning"), field: .number(7)], true),
                ("object-\(field)", ["type": .string("reasoning"), field: .object([:])], true),
                ("mixed-\(field)", ["type": .string("reasoning"), field: .array([.string(""), .number(7)])], true)
            ]
        }
        for (name, payload, malformed) in cases {
            for scope in ["current", "completed-item", "foreign-thread", "foreign-turn", "stale-controller"] {
                let label = "\(name) scope=\(scope)"
                let f = try makeQuietEventFixture()
                f.viewModel.test_initializeRunService()
                let runID = UUID()
                f.session.installRunID(runID)
                let current = CodexNativeSessionController(client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil))
                f.session.codexController = current
                f.session.codexConversationID = Self.oldThreadID
                let owner = try XCTUnwrap(f.session.activeRunOwnership)
                let wakeID = UUID()
                f.session.quietLedger.markRoutineWake(owner: owner, wakeID: wakeID)
                await current.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "completion-turn", routingTurnID: "completion-turn")
                let controller = scope == "stale-controller"
                    ? CodexNativeSessionController(client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil)) : current
                if scope == "stale-controller" {
                    await controller.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "completion-turn", routingTurnID: "completion-turn")
                }
                var item = payload
                item["id"] = .string("answer")
                item["type"] = item["type"] ?? .string("agentMessage")
                let thread = scope == "foreign-thread" ? "foreign-thread" : Self.oldThreadID
                let turn = scope == "foreign-turn" ? "foreign-turn" : "completion-turn"
                if scope == "completed-item" {
                    var valid = item
                    valid["text"] = .string("[ack]")
                    valid["summary"] = .array([])
                    valid["content"] = .array([])
                    await controller.test_handleNotification(method: "item/completed", params: [
                        "threadId": .string(thread), "turnId": .string(turn), "item": .object(valid)
                    ])
                } else if !malformed, item["type"] == .string("agentMessage"),
                          item["text"] == .string("[ack]") || item["message"] == .string("[ack]")
                {
                    // Valid final replacement may discard prior streaming prose without uncertainty.
                    await controller.test_handleNotification(method: "item/agentMessage/delta", params: [
                        "threadId": .string(thread), "turnId": .string(turn), "itemId": .string("answer"), "delta": .string("discarded streaming prose")
                    ])
                }
                await controller.test_handleNotification(method: "item/completed", params: [
                    "threadId": .string(thread), "turnId": .string(turn), "item": .object(item)
                ])
                let terminal: [String: CodexJSONValue] = [
                    "threadId": .string(Self.oldThreadID),
                    "turn": .object(["id": .string("completion-turn"), "status": .string("completed")])
                ]
                if scope != "stale-controller" {
                    await current.test_handleNotification(method: "turn/completed", params: terminal)
                }
                await controller.shutdown()
                await f.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "completion-turn"), session: f.session, sourceController: current)
                var warnings = 0
                var order: [String] = []
                let acceptedMalformed = malformed && ["current", "completed-item"].contains(scope)
                for await event in controller.events {
                    switch event {
                    case let .livenessActivity(activity) where activity.kind == .warning:
                        warnings += 1
                        XCTAssertEqual(activity.method, "item/completed", label)
                        XCTAssertEqual(activity.threadID, thread, label)
                        XCTAssertEqual(activity.turnID, turn, label)
                        order.append("uncertainty")
                    case .assistantCompleted, .reasoningCompleted: order.append("completed")
                    case .turnCompleted:
                        if acceptedMalformed {
                            XCTAssertNil(f.session.quietLedger.candidateStartKey(owner: owner), label)
                        } else if !["current", "completed-item"].contains(scope) {
                            XCTAssertNotNil(f.session.quietLedger.candidateStartKey(owner: owner), "Foreign/stale output cannot veto this owner: \(label)")
                        }
                    default: break
                    }
                    await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
                }
                if scope == "stale-controller" {
                    await current.test_handleNotification(method: "turn/completed", params: terminal)
                    await current.shutdown()
                    for await event in current.events {
                        if case .turnCompleted = event {
                            XCTAssertNotNil(f.session.quietLedger.candidateStartKey(owner: owner), "Stale-controller output cannot veto this owner: \(label)")
                        }
                        await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: current)
                    }
                }
                // Foreign envelopes may be dropped by routing; stale controllers still translate but cannot latch.
                let translated = scope != "foreign-thread"
                XCTAssertEqual(warnings, malformed && translated ? 1 : 0, label)
                if translated {
                    XCTAssertEqual(
                        order,
                        scope == "completed-item"
                            ? (malformed ? ["completed", "uncertainty"] : ["completed"])
                            : (malformed ? ["uncertainty", "completed"] : ["completed"]),
                        label
                    )
                }
                XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), label)
                XCTAssertFalse(f.session.quietLedger.hiddenSourceIDs.contains(wakeID), label)
                XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, label)
                f.session.saveDebounceTask?.cancel()
            }
        }
    }

    private func makeQuietToolProgressFixture() async throws -> (Fixture, CodexNativeSessionController, AgentRunOwnership) {
        let f = try makeQuietEventFixture()
        f.viewModel.test_initializeRunService()
        let runID = UUID()
        f.session.installRunID(runID)
        let controller = CodexNativeSessionController(client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil))
        f.session.codexController = controller
        f.session.codexConversationID = Self.oldThreadID
        await controller.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "progress-turn", routingTurnID: "progress-turn")
        await f.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "progress-turn"), session: f.session, sourceController: controller)
        let owner = try XCTUnwrap(f.session.activeRunOwnership)
        f.session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
        return (f, controller, owner)
    }

    func testFailedMCPCompletionAfterSuccessfulMirrorPreservesOrdinaryEvidence() async throws {
        let (f, controller, owner) = try await makeQuietToolProgressFixture()
        defer { f.session.saveDebounceTask?.cancel() }
        let itemID = "mcp-conflicting-completion"
        let scope: [String: CodexJSONValue] = ["threadId": .string(Self.oldThreadID), "turnId": .string("progress-turn")]
        let successful: [String: CodexJSONValue] = [
            "id": .string(itemID), "type": .string("mcpToolCall"), "server": .string("RepoPromptCE"),
            "tool": .string("self_noop"), "arguments": .object([:]), "status": .string("completed"),
            "result": .object(["content": .array([])])
        ]
        await controller.test_handleNotification(method: "item/completed", params: scope.merging(["item": .object(successful)]) { _, value in value })
        var failed = successful
        failed["status"] = .string("failed")
        failed["error"] = .object(["message": .string("conflicting failure")])
        await controller.test_handleNotification(method: "item/completed", params: scope.merging(["item": .object(failed)]) { _, value in value })
        await controller.test_handleNotification(method: "codex/event/mcp_tool_call_end", params: scope.merging([
            "msg": .object([
                "call_id": .string(itemID),
                "invocation": .object(["server": .string("RepoPromptCE"), "tool": .string("self_noop"), "arguments": .object([:])]),
                "result": .object(["Err": .string("conflicting failure")])
            ])
        ]) { _, value in value })
        await controller.shutdown()
        var resultCount = 0
        var warnings: [String] = []
        // Observe typed results independently; deliver the negative channel to isolate evidence
        // lost by deduplication rather than an unrelated missing-host association veto.
        XCTAssertNotNil(f.session.quietLedger.candidateStartKey(owner: owner))
        for await event in controller.events {
            if case .toolResult = event { resultCount += 1 }
            if case let .livenessActivity(activity) = event, activity.kind == .warning {
                warnings.append(activity.method)
                await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
            }
        }
        XCTAssertEqual(resultCount, 1, "Keep the existing canonical tool-result deduplication")
        XCTAssertEqual(warnings, ["item/completed", "codex/event/mcp_tool_call_end"], "Conflicting failed mirrors must survive that deduplication")
        XCTAssertNil(f.session.quietLedger.candidateStartKey(owner: owner))
    }

    func testMalformedLegacyAssistantWithKnownItemPreservesOrdinaryEvidenceBeforeDeduplication() async throws {
        let (f, controller, owner) = try await makeQuietToolProgressFixture()
        defer { f.session.saveDebounceTask?.cancel() }
        let scope: [String: CodexJSONValue] = ["threadId": .string(Self.oldThreadID), "turnId": .string("progress-turn")]
        await controller.test_handleNotification(method: "item/completed", params: scope.merging([
            "item": .object(["id": .string("answer"), "type": .string("agentMessage"), "text": .string("")])
        ]) { _, value in value })
        await controller.test_handleNotification(method: "codex/event/agent_message", params: scope.merging([
            "itemId": .string("answer"), "msg": .object(["message": .null])
        ]) { _, value in value })
        await controller.shutdown()
        var warnings: [String] = []
        var assistantCompletions = 0
        for await event in controller.events {
            if case .assistantCompleted = event { assistantCompletions += 1 }
            if case let .livenessActivity(activity) = event, activity.kind == .warning {
                warnings.append(activity.method)
            }
            await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
        }
        XCTAssertEqual(assistantCompletions, 1, "Canonical output remains unchanged")
        XCTAssertEqual(warnings, ["codex/event/agent_message"])
        XCTAssertNil(f.session.quietLedger.candidateStartKey(owner: owner))
    }

    func testThousandNativeCommandOutputDeltasRecordExactlyOneAcceptedProgressEach() async throws {
        let (f, controller, owner) = try await makeQuietToolProgressFixture()
        defer { f.session.saveDebounceTask?.cancel() }
        let sequenceBefore = try XCTUnwrap(f.session.runLifecycle.liveness?.lastAcceptedSequence)
        let itemID = UUID().uuidString
        let expectedOutput = (0 ..< 1000).map { "ordinary output \($0)" }
        for output in expectedOutput {
            await controller.test_handleNotification(method: "item/commandExecution/outputDelta", params: [
                "threadId": .string(Self.oldThreadID), "turnId": .string("progress-turn"),
                "itemId": .string(itemID), "delta": .string(output)
            ])
        }
        await controller.shutdown()
        var output: [String] = []
        var warnings = 0
        var eventCount = 0
        for await event in controller.events {
            eventCount += 1
            if case let .commandExecutionRunning(update) = event { output.append(update.appendedOutput ?? "") }
            if case let .livenessActivity(activity) = event, activity.kind == .warning { warnings += 1 }
            await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
        }
        XCTAssertEqual(output, expectedOutput, "Every real notification retains exactly its typed output update")
        XCTAssertEqual(eventCount, 1000, "One typed semantic event, not an extra uncertainty event per chunk")
        XCTAssertEqual(warnings, 0)
        XCTAssertEqual(f.session.runLifecycle.liveness?.lastAcceptedSequence, sequenceBefore + 1000, "Exactly 1000 accepted recordRunProgress calls through the actual coordinator")
        XCTAssertNil(f.session.quietLedger.candidateStartKey(owner: owner))
        XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty)
    }

    func testNativeToolProgressSingleActivityPreservesMalformedUnknownAndSourceFences() async throws {
        let itemID = UUID().uuidString
        let cases: [(String, [String: CodexJSONValue], Bool)] = [
            ("item/commandExecution/outputDelta", ["itemId": .string(itemID), "delta": .string("output")], false),
            ("item/fileChange/outputDelta", ["itemId": .string("patch"), "delta": .string("+line")], false),
            ("item/mcpToolCall/progress", ["itemId": .string("mcp"), "message": .string("running")], false),
            ("item/plan/delta", ["itemId": .string("plan"), "delta": .string("step")], false),
            ("turn/diff/updated", ["diff": .string("+line")], false),
            ("item/commandExecution/outputDelta", ["delta": .number(42)], true),
            ("item/fileChange/outputDelta", ["delta": .number(42)], true),
            ("future/activity", [:], true)
        ]
        for (method, payload, uncertain) in cases {
            for scope in ["current", "foreign-thread", "foreign-turn", "stale-controller"] {
                let label = "\(method) uncertain=\(uncertain) \(scope)"
                let (f, controller, owner) = try await makeQuietToolProgressFixture()
                defer { f.session.saveDebounceTask?.cancel() }
                let source: CodexNativeSessionController
                if scope == "stale-controller" {
                    source = try CodexNativeSessionController(client: CodexAppServerClient(), runID: XCTUnwrap(f.session.runID), tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil))
                    await source.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "progress-turn", routingTurnID: "progress-turn")
                } else { source = controller }
                var params = payload
                params["threadId"] = .string(scope == "foreign-thread" ? "foreign" : Self.oldThreadID)
                params["turnId"] = .string(scope == "foreign-turn" ? "foreign" : "progress-turn")
                let sequenceBefore = try XCTUnwrap(f.session.runLifecycle.liveness?.lastAcceptedSequence)
                await source.test_handleNotification(method: method, params: params)
                await source.shutdown()
                var eventCount = 0
                var warnings = 0
                for await event in source.events {
                    eventCount += 1
                    if case let .livenessActivity(activity) = event, activity.kind == .warning { warnings += 1 }
                    await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: source)
                }
                if scope == "current" {
                    XCTAssertEqual(eventCount, 1, label)
                    XCTAssertEqual(warnings, uncertain ? 1 : 0, label)
                }
                // Existing typed output events carry no turn scope after parsing. Preserve
                // their established foreign-turn ordinary behavior; do not change routing policy.
                let accepted = scope == "current" || (
                    scope == "foreign-turn" && !uncertain
                        && ["item/commandExecution/outputDelta", "item/fileChange/outputDelta"].contains(method)
                )
                XCTAssertEqual(f.session.runLifecycle.liveness?.lastAcceptedSequence, sequenceBefore + (accepted ? 1 : 0), label)
                XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: owner) == nil, accepted, label)
                await f.coordinator.test_handleCodexNativeEvent(.turnCompleted(turnID: "progress-turn", status: .completed), session: f.session, sourceController: controller)
                XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), label)
                XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, label)
                if scope == "stale-controller" { await controller.shutdown() }
            }
        }
    }
}

private final class QuietAuthRefreshWireRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []

    func record(_ frame: Data) {
        lock.withLock { frames.append(frame) }
    }

    func recorded() -> [Data] {
        lock.withLock { frames }
    }
}

extension CodexResumeWedgeCommitTests {
    func testSuccessfulDormantAuthRefreshIsOrdinaryOnlyForCurrentScope() async throws {
        let method = "account/chatgptAuthTokens/refresh"
        for ack in [false, true] {
            for scope in ["current", "foreign-thread", "foreign-turn", "stale-controller", "no-request"] {
                let label = "auth refresh ack=\(ack) scope=\(scope)"
                let f = try makeQuietEventFixture()
                f.viewModel.test_initializeRunService()
                let runID = UUID()
                f.session.installRunID(runID)
                let responses = QuietAuthRefreshWireRecorder()
                let client = CodexAppServerClient(writeFrameHandler: { _, frame in responses.record(frame) })
                // In-memory transport only: no process launch and a successful real client write.
                await client.debugInstallTestTransport()
                var options = CodexNativeSessionController.Options.agentModeDefault()
                options.authTokensRefreshHandler = { _ in
                    .init(accessToken: "fixture-refreshed-token", chatgptAccountID: "fixture-account", chatgptPlanType: "fixture-plan")
                }
                func controller() -> CodexNativeSessionController {
                    CodexNativeSessionController(client: client, runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil), options: options)
                }
                let current = controller()
                let source = scope == "stale-controller" ? controller() : current
                f.session.codexController = current
                f.session.codexConversationID = Self.oldThreadID
                let owner = try XCTUnwrap(f.session.activeRunOwnership)
                let wakeID = UUID()
                f.session.quietLedger.markRoutineWake(owner: owner, wakeID: wakeID)
                await current.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "refresh-turn", routingTurnID: "refresh-turn")
                await source.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "refresh-turn", routingTurnID: "refresh-turn")
                await f.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "refresh-turn"), session: f.session, sourceController: current)
                if scope != "no-request" {
                    await source.test_handleServerRequest(receipt: .fixture(.int(42), generation: client.debugTransportGeneration(), clientID: client.instanceID), method: method, params: [
                        "reason": .string("unauthorized"), "previousAccountId": .string("fixture-account"),
                        "threadId": .string(scope == "foreign-thread" ? "other-thread" : Self.oldThreadID),
                        "turnId": .string(scope == "foreign-turn" ? "other-turn" : "refresh-turn")
                    ])
                }
                var warningCount = 0
                func consume(_ controller: CodexNativeSessionController) async {
                    for await event in controller.events {
                        switch event {
                        case let .livenessActivity(activity) where activity.method == method:
                            warningCount += 1
                            XCTAssertEqual(activity.kind, .warning, label)
                            XCTAssertEqual(activity.threadID, scope == "foreign-thread" ? "other-thread" : Self.oldThreadID, label)
                            XCTAssertEqual(activity.turnID, scope == "foreign-turn" ? "other-turn" : "refresh-turn", label)
                        case .error, .serverRequestIssue, .errorNotification, .approvalRequest, .permissionsRequest, .mcpElicitationRequest, .toolCall, .toolResult:
                            XCTFail("Refresh must succeed without substitute error or interaction evidence: \(label)")
                        default: break
                        }
                        if case .turnCompleted = event {
                            XCTAssertTrue(f.session.isCurrentRunAttemptForCurrentBinding(owner), label)
                            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: owner) == nil, ack || scope == "current", label)
                        }
                        await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
                    }
                }
                if source !== current {
                    await source.shutdown()
                    await consume(source)
                }
                if ack {
                    await current.test_handleNotification(method: "item/completed", params: [
                        "threadId": .string(Self.oldThreadID), "turnId": .string("refresh-turn"),
                        "item": .object(["id": .string("answer"), "type": .string("agentMessage"), "text": .string("[ack]")])
                    ])
                }
                await current.test_handleNotification(method: "turn/completed", params: [
                    "threadId": .string(Self.oldThreadID), "turn": .object(["id": .string("refresh-turn"), "status": .string("completed")])
                ])
                await current.shutdown()
                await consume(current)
                let frames = responses.recorded()
                XCTAssertEqual(frames.count, scope == "no-request" ? 0 : 1, label)
                for frame in frames {
                    let response = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
                    XCTAssertEqual(response["id"] as? Int, 42, label)
                    XCTAssertNil(response["error"], label)
                    let payload = try XCTUnwrap(response["result"] as? [String: String])
                    XCTAssertEqual(payload, ["accessToken": "fixture-refreshed-token", "chatgptAccountId": "fixture-account", "chatgptPlanType": "fixture-plan"], label)
                }
                XCTAssertEqual(warningCount, scope == "no-request" ? 0 : 1, label)
                XCTAssertEqual(f.session.runState, .completed, label)
                XCTAssertEqual(f.session.lastTerminalCommitRevision?.ownership, owner, label)
                XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), label)
                XCTAssertFalse(f.session.quietLedger.hiddenSourceIDs.contains(wakeID), label)
                XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, label)
                f.session.saveDebounceTask?.cancel()
                await client.stop()
            }
        }
    }
}

extension CodexResumeWedgeCommitTests {
    func testUnscopedUnknownNativeNotificationIsOrdinaryOnlyForCurrentController() async throws {
        for ack in [false, true] {
            for scope in ["unscoped", "foreign-thread-no-turn", "foreign-turn", "stale-unscoped"] {
                let label = "unknown notification ack=\(ack) scope=\(scope)"
                let f = try makeQuietEventFixture()
                f.viewModel.test_initializeRunService()
                let runID = UUID()
                f.session.installRunID(runID)
                func controller() -> CodexNativeSessionController {
                    CodexNativeSessionController(client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil))
                }
                let current = controller()
                let source = scope == "stale-unscoped" ? controller() : current
                f.session.codexController = current
                f.session.codexConversationID = Self.oldThreadID
                let owner = try XCTUnwrap(f.session.activeRunOwnership)
                let wakeID = UUID()
                f.session.quietLedger.markRoutineWake(owner: owner, wakeID: wakeID)
                await current.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "unknown-turn", routingTurnID: "unknown-turn")
                await source.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "unknown-turn", routingTurnID: "unknown-turn")
                await f.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "unknown-turn"), session: f.session, sourceController: current)
                let params: [String: CodexJSONValue] = switch scope {
                case "foreign-thread-no-turn": ["threadId": .string("other-thread")]
                case "foreign-turn": ["threadId": .string(Self.oldThreadID), "turnId": .string("other-turn")]
                default: [:]
                }
                await source.test_handleNotification(method: "future/activity", params: params)
                var warnings = 0
                func consume(_ controller: CodexNativeSessionController) async {
                    for await event in controller.events {
                        switch event {
                        case let .livenessActivity(activity) where activity.method == "future/activity":
                            warnings += 1
                            XCTAssertEqual(activity.kind, .warning, label)
                            XCTAssertEqual(activity.threadID, scope == "foreign-turn" ? Self.oldThreadID : nil, label)
                            XCTAssertEqual(activity.turnID, scope == "foreign-turn" ? "other-turn" : nil, label)
                            XCTAssertNil(activity.itemID, label)
                        case .error, .serverRequestIssue, .errorNotification, .toolCall, .toolResult:
                            XCTFail("No substitute error/tool activity: \(label)")
                        default: break
                        }
                        if case .turnCompleted = event {
                            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: owner) == nil, ack || scope == "unscoped", label)
                        }
                        await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
                    }
                }
                if source !== current {
                    await source.shutdown()
                    await consume(source)
                }
                if ack {
                    await current.test_handleNotification(method: "item/completed", params: [
                        "threadId": .string(Self.oldThreadID), "turnId": .string("unknown-turn"),
                        "item": .object(["id": .string("answer"), "type": .string("agentMessage"), "text": .string("[ack]")])
                    ])
                }
                await current.test_handleNotification(method: "turn/completed", params: [
                    "threadId": .string(Self.oldThreadID), "turn": .object(["id": .string("unknown-turn"), "status": .string("completed")])
                ])
                await current.shutdown()
                await consume(current)
                // Foreign thread is discarded by the controller; other scopes reach the coordinator.
                XCTAssertEqual(warnings, scope == "foreign-thread-no-turn" ? 0 : 1, label)
                XCTAssertEqual(f.session.runState, .completed, label)
                XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), label)
                XCTAssertFalse(f.session.quietLedger.hiddenSourceIDs.contains(wakeID), label)
                XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, label)
                f.session.saveDebounceTask?.cancel()
            }
        }
    }
}

extension CodexResumeWedgeCommitTests {
    func testQuietAckWithModerationMetadataBeforeCompletion() async throws {
        // v0.160.1 defines metadata as arbitrary JSON, including scalar and null values.
        for metadata: CodexJSONValue in [.object([:]), .array([]), .string("annotation"), .number(1), .bool(false), .null] {
            try await replayQuietAckModerationMetadata([
                "threadId": .string(Self.oldThreadID), "turnId": .string("plain-turn"), "metadata": metadata
            ], malformed: false)
        }
    }

    func testMalformedModerationMetadataKeepsAckOrdinary() async throws {
        // Missing required metadata is malformed; a null value itself is valid JSON.
        try await replayQuietAckModerationMetadata([
            "threadId": .string(Self.oldThreadID), "turnId": .string("plain-turn")
        ], malformed: true)
    }

    private func replayQuietAckModerationMetadata(_ payload: [String: CodexJSONValue], malformed: Bool) async throws {
        let f = try makeQuietEventFixture()
        defer { f.session.saveDebounceTask?.cancel() }
        f.viewModel.test_initializeRunService()
        let runID = UUID()
        f.session.installRunID(runID)
        let controller = CodexNativeSessionController(client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil))
        f.session.codexController = controller
        f.session.codexConversationID = Self.oldThreadID
        let owner = try XCTUnwrap(f.session.activeRunOwnership)
        let wakeID = UUID()
        f.session.quietLedger.markRoutineWake(owner: owner, wakeID: wakeID)
        await controller.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "plain-turn", routingTurnID: "plain-turn")
        var events = quietPlainCodexNotifications(reasoning: false, ack: true, replacement: false)
        // Replay the live ordering: routine wake, [ack] agent message, moderation, completion.
        let completionIndex = try XCTUnwrap(events.firstIndex { $0.0 == "turn/completed" })
        events.insert(("turn/moderationMetadata", payload), at: completionIndex)
        for (method, params) in events {
            await controller.test_handleNotification(method: method, params: params)
        }
        await controller.shutdown()
        var warnings: [String] = []
        for await event in controller.events {
            if case let .livenessActivity(activity) = event, activity.kind == .warning { warnings.append(activity.method) }
            if case .canonicalAssistantDelta = event {
                XCTAssertNotNil(f.session.quietLedger.candidateStartKey(owner: owner), "Metadata follows the ack in this incident schedule")
            }
            let ordinaryBefore = f.session.quietLedger.hasOrdinaryOccurrence(owner: owner)
            await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
            if case let .livenessActivity(activity) = event, activity.kind == .protocolMetadata {
                XCTAssertEqual(f.session.quietLedger.hasOrdinaryOccurrence(owner: owner), ordinaryBefore, "Protocol metadata cannot add or clear ordinary evidence")
            }
        }
        XCTAssertEqual(warnings, malformed ? ["turn/moderationMetadata"] : [])
        XCTAssertEqual(f.session.runState, .completed)
        XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), "An undeclared ack remains ordinary, independently of metadata")
        XCTAssertFalse(f.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty)
    }
}

extension CodexResumeWedgeCommitTests {
    func testThreadNameMetadataDoesNotVetoPristineRoutineCandidate() async throws {
        for malformed in [false, true] {
            let (f, controller, owner) = try await makeQuietToolProgressFixture()
            defer { f.session.saveDebounceTask?.cancel() }
            XCTAssertFalse(f.session.quietLedger.hasOrdinaryOccurrence(owner: owner))
            await controller.test_handleNotification(method: "thread/name/updated", params: [
                "threadId": .string(Self.oldThreadID), "threadName": malformed ? .number(42) : .string("Provider-generated title")
            ])
            await controller.test_handleNotification(method: "turn/completed", params: [
                "threadId": .string(Self.oldThreadID),
                "turn": .object(["id": .string("progress-turn"), "status": .string("completed"), "items": .array([])])
            ])
            await controller.shutdown()
            var sawIngress = false
            for await event in controller.events {
                if case .turnCompleted = event {
                    XCTAssertTrue(sawIngress)
                    XCTAssertEqual(f.session.quietLedger.hasOrdinaryOccurrence(owner: owner), malformed)
                    XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: owner) == nil, malformed)
                }
                await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
                if case let .livenessActivity(activity) = event {
                    sawIngress = true
                    XCTAssertEqual(activity.kind, malformed ? .warning : .protocolMetadata)
                    XCTAssertEqual(f.session.quietLedger.hasOrdinaryOccurrence(owner: owner), malformed)
                }
            }
            XCTAssertTrue(sawIngress)
        }
    }

    func testProtocolMetadataIsNotOutputAndUnknownOrMalformedIngressRemainsOrdinary() async throws {
        let thread = CodexJSONValue.string(Self.oldThreadID)
        let turn = CodexJSONValue.string("w0e-turn")
        let settings = CodexProtocolMetadataTestFixtures.settings(threadID: Self.oldThreadID)
        let cases: [(String, String, [String: CodexJSONValue], Bool)] = [
            ("moderation", "turn/moderationMetadata", ["metadata": .object([
                // Arbitrary JSON inside metadata is not a ResponseItem, even if it resembles one.
                "item": .object(["type": .string("function_call"), "arguments": .string("{}")])
            ])], false),
            ("settings-before-close", "thread/settings/updated", settings, false),
            ("thread-name", "thread/name/updated", ["threadName": .string("Untrusted thread title")], false),
            ("null-thread-name", "thread/name/updated", ["threadName": .null], false),
            ("absent-thread-name", "thread/name/updated", [:], false),
            ("malformed-thread-name", "thread/name/updated", ["threadName": .number(42)], true),
            ("object-thread-name", "thread/name/updated", ["threadName": .object([:])], true),
            ("malformed-settings", "thread/settings/updated", ["threadSettings": .array([])], true),
            ("partial-settings", "thread/settings/updated", ["threadSettings": .object([:])], true),
            ("missing-moderation-metadata", "turn/moderationMetadata", [:], true),
            ("metadata-field-is-not-output-proof", "rawResponseItem/completed", ["metadata": .object([:])], true),
            ("future-metadata-method", "thread/futureMetadata/updated", ["metadata": .object([:])], true),
            ("unknown-raw-output", "rawResponseItem/completed", ["item": .object([
                "id": .string("opaque-output"), "type": .string("other")
            ])], true),
            ("unrepresented-real-function-call", "rawResponseItem/completed", ["item": .object([
                "id": .string("function-output"), "type": .string("function_call"),
                "call_id": .string("call-output"), "name": .string("ordinary_tool"), "arguments": .string("{}")
            ])], true),
            ("unknown-canonical-output", "item/completed", ["item": .object([
                "id": .string("opaque-item"), "type": .string("futureOutput")
            ])], true),
            ("malformed-raw-output", "rawResponseItem/completed", ["item": .object([
                "id": .string("bad-output"), "type": .string("message"),
                "role": .string("assistant"), "content": .number(17)
            ])], true),
            ("partial-started-message", "item/started", ["item": .object(["id": .string("partial"), "type": .string("agentMessage")])], true),
            ("malformed-started-reasoning", "item/started", ["item": .object(["id": .string("partial"), "type": .string("reasoning"), "summary": .number(17)])], true),
            ("malformed-item-envelope", "item/completed", [:], true)
        ]
        for (label, method, payload, ordinary) in cases {
            let f = try makeQuietEventFixture()
            defer { f.session.saveDebounceTask?.cancel() }
            f.viewModel.test_initializeRunService()
            let runID = UUID()
            f.session.installRunID(runID)
            let controller = CodexNativeSessionController(client: CodexAppServerClient(), runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil))
            f.session.codexController = controller
            f.session.codexConversationID = Self.oldThreadID
            let owner = try XCTUnwrap(f.session.activeRunOwnership)
            f.session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
            await controller.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "w0e-turn", routingTurnID: "w0e-turn")
            await controller.test_handleNotification(method: "turn/started", params: [
                "threadId": thread, "turn": .object(["id": turn, "status": .string("inProgress"), "items": .array([])])
            ])
            // Preserve the incident ordering: wake -> final ack -> metadata/output -> completion.
            // The undeclared ack is ordinary; warning and typed-metadata evidence discriminate ingress.
            await controller.test_handleNotification(method: "item/completed", params: [
                "threadId": thread, "turnId": turn, "completedAtMs": .number(0),
                "item": .object(["id": .string("w0e-answer"), "type": .string("agentMessage"), "text": .string("[ack]")])
            ])
            // Settings has no turnId in the pinned schema. It is still received during this turn.
            let scope: [String: CodexJSONValue] = method == "thread/settings/updated" ? ["threadId": thread] : ["threadId": thread, "turnId": turn]
            await controller.test_handleNotification(method: method, params: payload.merging(scope) { _, value in value })
            await controller.test_handleNotification(method: "turn/completed", params: [
                "threadId": thread, "turn": .object(["id": turn, "status": .string("completed"), "items": .array([])])
            ])
            await controller.shutdown()
            var warnings: [String] = []
            var metadataMethods: [String] = []
            var reachedTerminal = false
            for await event in controller.events {
                if case let .livenessActivity(activity) = event, activity.kind == .warning { warnings.append(activity.method) }
                if case .turnCompleted = event {
                    reachedTerminal = true
                    XCTAssertNil(f.session.quietLedger.candidateStartKey(owner: owner), "The preceding undeclared ack is ordinary: \(label)")
                }
                if case .canonicalAssistantDelta = event {
                    XCTAssertNotNil(f.session.quietLedger.candidateStartKey(owner: owner), "Probe follows the ack; no uncertainty may arrive earlier: \(label)")
                }
                let ordinaryBefore = f.session.quietLedger.hasOrdinaryOccurrence(owner: owner)
                let previousSequence = f.session.runLifecycle.liveness?.lastAcceptedSequence ?? 0
                await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
                if case let .livenessActivity(activity) = event, activity.kind == .protocolMetadata {
                    metadataMethods.append(activity.method)
                    XCTAssertNil(activity.itemID, label)
                    XCTAssertNil(activity.message, label)
                    XCTAssertTrue(activity.activeFlags.isEmpty, label)
                    XCTAssertGreaterThan(f.session.runLifecycle.liveness?.lastAcceptedSequence ?? 0, previousSequence, "Ordinary metadata still records normal liveness: \(label)")
                    XCTAssertEqual(f.session.quietLedger.hasOrdinaryOccurrence(owner: owner), ordinaryBefore, "Protocol metadata cannot add or clear ordinary evidence: \(label)")
                }
            }
            XCTAssertEqual(metadataMethods, ordinary ? [] : [method], "The ordinary adapter positively represents metadata: \(label)")
            XCTAssertTrue(reachedTerminal, label)
            XCTAssertEqual(warnings, ordinary ? [method] : [], label)
            XCTAssertEqual(f.session.runState, .completed, label)
            XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), "Undeclared closes remain ordinary: \(label)")
            XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty, label)
            print("W0E_REPAIRED_CODEX \(label) warning=\(warnings) ordinary=\(ordinary)")
        }
    }
}

/// Static replay of the pinned 0.159.0 ThreadSettings construction example.
/// This is protocol metadata, not declaration/capability or model-output evidence.
enum CodexProtocolMetadataTestFixtures {
    static func settings(threadID: String) -> [String: CodexJSONValue] {
        ["threadId": .string(threadID), "threadSettings": .object([
            "disabledPluginIds": .array([]), "cwd": .string("/tmp/repo"),
            "approvalPolicy": .string("never"), "approvalsReviewer": .string("user"),
            "sandboxPolicy": .object(["type": .string("danger-full-access")]),
            "activePermissionProfile": .null, "model": .string("gpt-5.4"),
            "modelProvider": .string("openai"), "serviceTier": .null, "effort": .null,
            "summary": .null, "multiAgentMode": .string("explicitRequestOnly"), "personality": .null,
            "collaborationMode": .object([
                "mode": .string("default"), "settings": .object([
                    "model": .string("gpt-5.4"), "reasoning_effort": .null, "developer_instructions": .null
                ])
            ])
        ])]
    }
}

/// Characterizes an approved pre-existing upstream transport-decoder limitation, not desired loss handling.
/// Frames dropped before dispatch cannot reach classification; decoded unknown/malformed output is
/// protected independently. This legacy [ack] control is not an eventual self_noop declaration.
extension CodexResumeWedgeCommitTests {
    func testPreExistingUpstreamDecoderLimitationDropsUndecodableFramesBeforeClassification() async throws {
        for badLine in ["unparseable provider bytes", "{}"] {
            let f = try makeQuietEventFixture()
            defer { f.session.saveDebounceTask?.cancel() }
            f.viewModel.test_initializeRunService()
            let runID = UUID()
            f.session.installRunID(runID)
            let client = CodexAppServerClient()
            let notifications = await client.subscribeNotifications()
            let controller = CodexNativeSessionController(client: client, runID: runID, tabID: f.session.tabID, windowID: -1, workspacePaths: .uniform(nil))
            f.session.codexController = controller
            f.session.codexConversationID = Self.oldThreadID
            let owner = try XCTUnwrap(f.session.activeRunOwnership)
            f.session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
            await controller.test_installThreadState(threadID: Self.oldThreadID, authoritativeTurnID: "wire-turn", routingTurnID: "wire-turn")
            for wire in [
                #"{"method":"turn/started","params":{"threadId":"old-committed-thread","turn":{"id":"wire-turn","status":"inProgress","items":[]}}}"#,
                #"{"method":"item/completed","params":{"threadId":"old-committed-thread","turnId":"wire-turn","item":{"id":"wire-answer","type":"agentMessage","text":"[ack]"}}}"#,
                badLine,
                #"{"method":"turn/completed","params":{"threadId":"old-committed-thread","turn":{"id":"wire-turn","status":"completed","items":[]}}}"#
            ] {
                await client.debugIngestRawStdoutLine(Data(wire.utf8))
            }
            var methods: [String] = []
            for await packet in notifications {
                methods.append(packet.method)
                await controller.test_handleNotification(method: packet.method, params: packet.params)
                if packet.method == "turn/completed" { break }
            }
            await controller.shutdown()
            for await event in controller.events {
                await f.coordinator.test_handleCodexNativeEvent(event, session: f.session, sourceController: controller)
            }
            XCTAssertEqual(f.session.runState, .completed)
            XCTAssertEqual(methods, ["turn/started", "item/completed", "turn/completed"], "Pre-existing transport drop: \(badLine)")
            XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1), "The dropped frame adds no evidence, but the undeclared ack is ordinary: \(badLine)")
            XCTAssertTrue(f.session.quietLedger.hiddenSourceIDs.isEmpty)
            await client.stop()
        }
    }
}

// MARK: - Active-turn grace (silent extension and provider capacity retries)

extension CodexResumeWedgeCommitTests {
    private static let graceTurnID = "grace-turn"
    private static let capacityDetails = "Selected model is at capacity. Please try a different model."

    private static func graceSnapshot(active: Bool = true) -> CodexNativeSessionController.ThreadSnapshot {
        .init(
            conversationID: oldThreadID, rolloutPath: oldRolloutPath, model: nil, reasoningEffort: nil,
            runtimeStatus: active ? .active(activeFlags: []) : .idle,
            currentTurnID: active ? graceTurnID : nil,
            activeTurnIDs: active ? [graceTurnID] : [],
            latestTurnStatus: nil
        )
    }

    private static func retryNotice(
        _ message: String,
        details: String? = capacityDetails,
        info: String? = nil
    ) -> CodexNativeSessionController.Event {
        .errorNotification(.init(
            message: message, willRetry: true, threadID: oldThreadID, turnID: graceTurnID,
            additionalDetails: details, codexErrorInfo: info
        ))
    }

    /// Probe 10 s, recovery 100 s, so the grace interval is 200 s.
    private func makeGraceFixture(
        _ plans: [[WedgeFakeCodexController.Response]] = []
    ) async throws -> (Fixture, WedgeFakeCodexController) {
        let f = makeFixture(
            plans, freshSession: true, shouldManageCodexTooling: false,
            watchdogProbeThreshold: 10, watchdogRecoveryThreshold: 100
        )
        _ = try installRestoredBinding(f)
        f.viewModel.test_initializeRunService()
        let runID = UUID()
        f.session.installRunID(runID)
        f.session.codexConversationID = Self.oldThreadID
        f.session.codexRolloutPath = Self.oldRolloutPath
        let old = WedgeFakeCodexController(runID: runID, responses: [])
        old.setRecoverySnapshot(Self.graceSnapshot())
        f.session.codexController = old
        f.session.runState = .running
        f.session.beginRunAttempt(source: "active-turn-grace")
        await f.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: Self.graceTurnID), session: f.session, sourceController: old
        )
        addTeardownBlock { @MainActor in
            await f.coordinator.shutdownCodexSession(f.session)
            f.session.saveDebounceTask?.cancel()
        }
        return (f, old)
    }

    /// Moves the watchdog reference back so the turn has been silent for `seconds`.
    private func silence(_ f: Fixture, for seconds: TimeInterval) {
        f.session.codexWatchdogState.lastProgressAt = Date().addingTimeInterval(-seconds)
    }

    private func probe(_ f: Fixture) async -> Bool {
        await f.coordinator.test_attemptCodexStallRecovery(session: f.session)
    }

    private func capacityNoticeCount(_ f: Fixture) -> Int {
        f.session.items.count {
            $0.kind == .system && $0.text == CodexAgentModeCoordinator.codexCapacityRetryNoticeText
        }
    }

    func testSilentActiveTurnSurvivesRecoveryThresholdAndReattachesWhenGraceExpires() async throws {
        let startup = TestReleaseFence(name: "silent grace reattach startup")
        let (f, old) = try await makeGraceFixture([[.suspendedSuccess(Self.oldThreadID, startup)]])
        silence(f, for: 150)

        var failed = await probe(f)
        XCTAssertFalse(failed)
        XCTAssertNil(f.session.codexWatchdogState.activeTurnGrace, "a late first sample only records the comparison")

        let generation = f.session.codexWatchdogState.progressGeneration
        let beforeGrant = Date()
        failed = await probe(f)
        let afterGrant = Date()
        XCTAssertFalse(failed)
        let grace = try XCTUnwrap(f.session.codexWatchdogState.activeTurnGrace)
        let reference = try XCTUnwrap(f.session.codexWatchdogState.lastProgressAt)
        XCTAssertEqual(grace.reason, .stillInProgress)
        XCTAssertEqual(grace.until.timeIntervalSince(reference), 200, accuracy: 0.001)
        XCTAssertEqual(f.session.codexWatchdogState.progressGeneration, generation, "granting is not progress")
        XCTAssertEqual(f.session.codexWatchdogState.stillInProgressGraceGeneration, generation)
        XCTAssertEqual(f.session.runningStatusText, "Still working — no updates from Codex for 5 min.")
        XCTAssertEqual(f.session.runningStatusSource, .transport)
        let nextProbe = try XCTUnwrap(f.session.codexWatchdogState.suppressUntil)
        XCTAssertGreaterThanOrEqual(nextProbe, beforeGrant.addingTimeInterval(10), "the next probe is one probe window away")
        XCTAssertLessThanOrEqual(nextProbe, afterGrant.addingTimeInterval(10))
        XCTAssertTrue(f.factory.controllers.isEmpty)
        XCTAssertEqual(old.shutdownCount, 0)

        failed = await probe(f)
        XCTAssertFalse(failed)
        XCTAssertEqual(f.session.codexWatchdogState.activeTurnGrace, grace, "probes inside the grace keep its deadline")
        XCTAssertTrue(f.factory.controllers.isEmpty)
        XCTAssertEqual(old.shutdownCount, 0)

        let nearDeadline = Date().addingTimeInterval(5)
        f.session.codexWatchdogState.activeTurnGrace?.until = nearDeadline
        failed = await probe(f)
        XCTAssertFalse(failed)
        XCTAssertEqual(f.session.codexWatchdogState.suppressUntil, nearDeadline, "the last in-grace probe is clamped to the deadline")
        XCTAssertEqual(old.shutdownCount, 0)

        f.session.codexWatchdogState.activeTurnGrace?.until = Date().addingTimeInterval(-1)
        let recovery = Task { await probe(f) }
        addTeardownBlock { @MainActor in
            startup.release()
            recovery.cancel()
            _ = await recovery.value
        }
        let entered = await startup.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered, "an expired grace admits the existing reattach")
        XCTAssertEqual(f.factory.controllers.count, 1)
        XCTAssertEqual(old.shutdownCount, 1)
        XCTAssertNotEqual(f.session.runningStatusText, CodexAgentModeCoordinator.codexStillInProgressStatusText)
        startup.release()
        _ = await recovery.value
    }

    func testSilentGraceIsGrantedOncePerSilenceAndClearsWithProgress() async throws {
        let (f, old) = try await makeGraceFixture()
        silence(f, for: 150)
        _ = await probe(f)
        _ = await probe(f)
        XCTAssertEqual(f.session.codexWatchdogState.activeTurnGrace?.reason, .stillInProgress)
        XCTAssertEqual(f.session.runningStatusText, CodexAgentModeCoordinator.codexStillInProgressStatusText)

        await f.coordinator.test_handleCodexNativeEvent(.assistantDelta("progress"), session: f.session, sourceController: old)
        XCTAssertNil(f.session.codexWatchdogState.activeTurnGrace)
        XCTAssertNil(f.session.codexWatchdogState.ownedStatusText)
        XCTAssertNotEqual(f.session.runningStatusText, CodexAgentModeCoordinator.codexStillInProgressStatusText)

        let nextGeneration = f.session.codexWatchdogState.progressGeneration
        silence(f, for: 150)
        _ = await probe(f)
        _ = await probe(f)
        XCTAssertEqual(f.session.codexWatchdogState.activeTurnGrace?.reason, .stillInProgress, "a new silent stretch earns its own extension")
        XCTAssertEqual(f.session.codexWatchdogState.stillInProgressGraceGeneration, nextGeneration)
        XCTAssertTrue(f.factory.controllers.isEmpty)
        XCTAssertEqual(old.shutdownCount, 0)
    }

    func testCapacityRetryGrantsAndRenewsGraceWithOnePillAndOneNotice() async throws {
        let startup = TestReleaseFence(name: "capacity grace reattach startup")
        let (f, old) = try await makeGraceFixture([[.suspendedSuccess(Self.oldThreadID, startup)]])

        let before = Date()
        await f.coordinator.test_handleCodexNativeEvent(Self.retryNotice("Reconnecting... 2/5"), session: f.session, sourceController: old)
        let after = Date()
        let grace = try XCTUnwrap(f.session.codexWatchdogState.activeTurnGrace)
        XCTAssertEqual(grace.reason, .capacityRetry)
        XCTAssertGreaterThanOrEqual(grace.until, before.addingTimeInterval(200))
        XCTAssertLessThanOrEqual(grace.until, after.addingTimeInterval(200))
        XCTAssertEqual(f.session.runningStatusText, "Model at capacity. Codex retries automatically (2/5).")
        XCTAssertEqual(f.session.runningStatusSource, .reconnect)
        XCTAssertEqual(capacityNoticeCount(f), 1)
        XCTAssertEqual(
            f.session.items.last { $0.kind == .system }?.text,
            "Model at capacity. Codex is retrying automatically; this can take several minutes."
        )

        silence(f, for: 150)
        _ = await probe(f)
        _ = await probe(f)
        XCTAssertTrue(f.factory.controllers.isEmpty, "a live capacity grace defers reattach past the recovery threshold")
        XCTAssertEqual(old.shutdownCount, 0)
        XCTAssertEqual(f.session.codexWatchdogState.activeTurnGrace?.reason, .capacityRetry)
        XCTAssertEqual(f.session.runningStatusText, "Model at capacity. Codex retries automatically (2/5).")

        let renewedAt = Date()
        await f.coordinator.test_handleCodexNativeEvent(Self.retryNotice("Reconnecting... 3/5"), session: f.session, sourceController: old)
        let renewed = try XCTUnwrap(f.session.codexWatchdogState.activeTurnGrace)
        XCTAssertEqual(renewed.reason, .capacityRetry)
        XCTAssertGreaterThanOrEqual(renewed.until, renewedAt.addingTimeInterval(200))
        XCTAssertEqual(f.session.runningStatusText, "Model at capacity. Codex retries automatically (3/5).")
        XCTAssertEqual(capacityNoticeCount(f), 1, "one notice per turn")

        silence(f, for: 150)
        _ = await probe(f)
        f.session.codexWatchdogState.activeTurnGrace?.until = Date().addingTimeInterval(-1)
        let recovery = Task { await probe(f) }
        addTeardownBlock { @MainActor in
            startup.release()
            recovery.cancel()
            _ = await recovery.value
        }
        let entered = await startup.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered, "an expired capacity grace reattaches without a further silent extension")
        XCTAssertEqual(old.shutdownCount, 1)
        let replacement = try XCTUnwrap(f.factory.controllers.last)
        replacement.setRecoverySnapshot(Self.graceSnapshot())
        startup.release()
        _ = await recovery.value
        XCTAssertTrue(f.session.runState.isActive, "the replacement still reports the same active turn")

        await f.coordinator.test_handleCodexNativeEvent(Self.retryNotice("Reconnecting... 4/5"), session: f.session, sourceController: replacement)
        XCTAssertEqual(f.session.codexWatchdogState.activeTurnGrace?.reason, .capacityRetry)
        XCTAssertEqual(f.session.runningStatusText, "Model at capacity. Codex retries automatically (4/5).")
        XCTAssertEqual(capacityNoticeCount(f), 1, "controller replacement keeps the same turn's single notice")
    }

    func testNoActiveTurnAndFailedProbeStillRecoverAtRecoveryThresholdDespiteGrace() async throws {
        for variant in ["no-active-turn", "probe-failed"] {
            let startup = TestReleaseFence(name: "ambiguous recovery startup \(variant)")
            let (f, old) = try await makeGraceFixture([[.suspendedSuccess(Self.oldThreadID, startup)]])
            await f.coordinator.test_handleCodexNativeEvent(Self.retryNotice("Reconnecting... 2/5"), session: f.session, sourceController: old)
            XCTAssertEqual(f.session.codexWatchdogState.activeTurnGrace?.reason, .capacityRetry, variant)
            if variant == "no-active-turn" {
                old.setRecoverySnapshot(Self.graceSnapshot(active: false))
            } else {
                old.setRecoverySnapshotFailure()
            }
            silence(f, for: 150)

            let firstFailed = await probe(f)
            XCTAssertFalse(firstFailed, variant)
            XCTAssertTrue(f.factory.controllers.isEmpty, "\(variant): first sample is only a comparison")
            XCTAssertNotNil(f.session.codexWatchdogState.activeTurnGrace, variant)

            let recovery = Task { await probe(f) }
            addTeardownBlock { @MainActor in
                startup.release()
                recovery.cancel()
                _ = await recovery.value
            }
            let entered = await startup.waitUntilEntered(timeout: 4)
            XCTAssertTrue(entered, "\(variant): the grace never delays this path")
            XCTAssertEqual(old.shutdownCount, 1, variant)
            startup.release()
            _ = await recovery.value
        }
    }

    func testCapacityPillClearsOnProgressAndNoticeStaysOncePerTurn() async throws {
        let (f, old) = try await makeGraceFixture()
        await f.coordinator.test_handleCodexNativeEvent(Self.retryNotice("Reconnecting... 2/5"), session: f.session, sourceController: old)
        XCTAssertEqual(f.session.runningStatusText, "Model at capacity. Codex retries automatically (2/5).")

        await f.coordinator.test_handleCodexNativeEvent(.assistantDelta("resumed"), session: f.session, sourceController: old)
        XCTAssertNil(f.session.codexWatchdogState.activeTurnGrace)
        XCTAssertNil(f.session.codexWatchdogState.ownedStatusText)
        XCTAssertNotEqual(f.session.runningStatusText, "Model at capacity. Codex retries automatically (2/5).")

        await f.coordinator.test_handleCodexNativeEvent(Self.retryNotice("Reconnecting... 3/5"), session: f.session, sourceController: old)
        XCTAssertEqual(f.session.runningStatusText, "Model at capacity. Codex retries automatically (3/5).")
        XCTAssertEqual(capacityNoticeCount(f), 1, "progress inside the same turn does not repeat the notice")

        await f.coordinator.test_handleCodexNativeEvent(
            .turnCompleted(turnID: Self.graceTurnID, status: .completed), session: f.session, sourceController: old
        )
        XCTAssertEqual(f.session.runState, .completed)
        XCTAssertNotEqual(f.session.runningStatusText, "Model at capacity. Codex retries automatically (3/5).")
        XCTAssertEqual(capacityNoticeCount(f), 1)
    }

    func testNonCapacityAndUncountedRetryNoticesKeepExistingPresentation() async throws {
        let (f, old) = try await makeGraceFixture()
        await f.coordinator.test_handleCodexNativeEvent(
            Self.retryNotice("Reconnecting... 2/5", details: "stream disconnected before completion"),
            session: f.session, sourceController: old
        )
        XCTAssertEqual(f.session.runningStatusText, "Reconnecting... 2/5")
        XCTAssertNil(f.session.codexWatchdogState.activeTurnGrace)
        XCTAssertEqual(capacityNoticeCount(f), 0)

        await f.coordinator.test_handleCodexNativeEvent(
            Self.retryNotice("Reconnecting...", details: nil, info: "serverOverloaded"),
            session: f.session, sourceController: old
        )
        XCTAssertEqual(f.session.runningStatusText, "Reconnecting...", "without a retry count the raw notice stays")
        XCTAssertEqual(f.session.codexWatchdogState.activeTurnGrace?.reason, .capacityRetry)
        XCTAssertEqual(capacityNoticeCount(f), 1)
    }

    func testCapacityClassificationAndRetryCountParsing() {
        func notice(details: String? = nil, info: String? = nil) -> CodexNativeSessionController.ErrorNotification {
            .init(message: "Reconnecting... 2/5", willRetry: true, threadID: nil, turnID: nil, additionalDetails: details, codexErrorInfo: info)
        }
        typealias Coordinator = CodexAgentModeCoordinator
        XCTAssertTrue(Coordinator.isCodexCapacityRetryNotification(notice(details: Self.capacityDetails)))
        XCTAssertTrue(Coordinator.isCodexCapacityRetryNotification(notice(info: "serverOverloaded")))
        XCTAssertTrue(Coordinator.isCodexCapacityRetryNotification(notice(info: #"{"serverOverloaded":null}"#)))
        XCTAssertTrue(Coordinator.isCodexCapacityRetryNotification(notice(info: "server_overloaded")))
        XCTAssertFalse(Coordinator.isCodexCapacityRetryNotification(notice(
            details: "stream disconnected", info: #"{"responseStreamDisconnected":{"httpStatusCode":null}}"#
        )))
        XCTAssertFalse(Coordinator.isCodexCapacityRetryNotification(notice()))

        XCTAssertEqual(Coordinator.codexRetryAttempt(fromReconnectMessage: "Reconnecting... 2/5")?.attempt, 2)
        XCTAssertEqual(Coordinator.codexRetryAttempt(fromReconnectMessage: "Reconnecting... 5/5")?.maxAttempts, 5)
        XCTAssertNil(Coordinator.codexRetryAttempt(fromReconnectMessage: "Reconnecting... 6/5"))
        XCTAssertNil(Coordinator.codexRetryAttempt(fromReconnectMessage: "Reconnecting... 0/5"))
        XCTAssertNil(Coordinator.codexRetryAttempt(fromReconnectMessage: "Reconnecting..."))
        XCTAssertNil(Coordinator.codexRetryAttempt(fromReconnectMessage: "Stream failed 2/5"))
        XCTAssertEqual(
            Coordinator.codexCapacityRetryStatusText(attempt: 4, maxAttempts: 5),
            "Model at capacity. Codex retries automatically (4/5)."
        )
    }

    func testParseErrorNotificationKeepsAdditionalDetailsAndCodexErrorInfo() throws {
        let nested = try XCTUnwrap(CodexNativeSessionController.test_parseErrorNotification(from: [
            "error": [
                "message": "Reconnecting... 2/5",
                "codexErrorInfo": ["responseStreamDisconnected": ["httpStatusCode": NSNull()]],
                "additionalDetails": Self.capacityDetails
            ],
            "willRetry": true,
            "threadId": "thread-1",
            "turnId": "turn-1"
        ]))
        XCTAssertEqual(nested.message, "Reconnecting... 2/5")
        XCTAssertEqual(nested.willRetry, true)
        XCTAssertEqual(nested.turnID, "turn-1")
        XCTAssertEqual(nested.additionalDetails, Self.capacityDetails)
        XCTAssertEqual(nested.codexErrorInfo, #"{"responseStreamDisconnected":{"httpStatusCode":null}}"#)

        let snake = try XCTUnwrap(CodexNativeSessionController.test_parseErrorNotification(from: [
            "error": ["message": "m", "additional_details": "details", "codex_error_info": "serverOverloaded"]
        ]))
        XCTAssertEqual(snake.additionalDetails, "details")
        XCTAssertEqual(snake.codexErrorInfo, "serverOverloaded")

        let nullFallsBack = try XCTUnwrap(CodexNativeSessionController.test_parseErrorNotification(from: [
            "error": ["message": "m", "additionalDetails": NSNull(), "additional_details": "fallback"]
        ]))
        XCTAssertEqual(nullFallsBack.additionalDetails, "fallback")

        let absent = try XCTUnwrap(CodexNativeSessionController.test_parseErrorNotification(from: [
            "error": ["message": "m"]
        ]))
        XCTAssertNil(absent.additionalDetails)
        XCTAssertNil(absent.codexErrorInfo)
    }
}

// MARK: - In-flight RepoPrompt MCP calls (Codex-started, not yet tracked by the app)

extension CodexResumeWedgeCommitTests {
    private static let repoPromptApplyEditsEventName = "mcp__\(MCPIntegrationHelper.repoPromptMCPServerName)__apply_edits"

    /// A `thread/read` snapshot parsed by the real parser: MCP items keep the bare `tool` name.
    private static func repoPromptCallSnapshot(
        itemID: UUID,
        itemStatus: String
    ) -> CodexNativeSessionController.ThreadSnapshot {
        CodexNativeSessionController.test_parseThreadSnapshot([
            "thread": [
                "id": oldThreadID,
                "status": ["type": "active"],
                "turns": [[
                    "id": graceTurnID,
                    "status": "inProgress",
                    "itemsView": "full",
                    "items": [[
                        "type": "mcpToolCall",
                        "id": itemID.uuidString,
                        "server": MCPIntegrationHelper.repoPromptMCPServerName,
                        "tool": "apply_edits",
                        "status": itemStatus
                    ]]
                ]]
            ]
        ], fallbackEffort: nil)
    }

    private func startRepoPromptCall(
        _ f: Fixture,
        controller: WedgeFakeCodexController,
        invocationID: UUID
    ) async {
        await f.coordinator.test_handleCodexNativeEvent(
            .toolCall(name: Self.repoPromptApplyEditsEventName, invocationID: invocationID, argsJSON: #"{"path":"a.swift"}"#),
            session: f.session, sourceController: controller
        )
    }

    func testInFlightRepoPromptMCPCallIsNotRecoveredDuringLongSilence() async throws {
        let (f, old) = try await makeGraceFixture()
        let invocationID = UUID()
        await startRepoPromptCall(f, controller: old, invocationID: invocationID)
        XCTAssertEqual(f.session.codexNativeToolLiveness.inFlight.count, 1, "a Codex-started RepoPrompt call opens a liveness span")
        XCTAssertFalse(f.session.items.contains { $0.toolInvocationID == invocationID }, "the native transcript still skips it")

        let snapshot = Self.repoPromptCallSnapshot(itemID: invocationID, itemStatus: "inProgress")
        XCTAssertTrue(snapshot.hasAuthoritativeActiveTurnItems)
        XCTAssertEqual(snapshot.activeToolItems.map(\.toolName), ["apply_edits"], "snapshots carry the bare MCP tool name")
        XCTAssertEqual(snapshot.activeToolItems.map(\.invocationID), [invocationID])
        old.setRecoverySnapshot(snapshot)

        // Recovery is 100 s and grace 200 s in this fixture; stay silent far past both.
        for seconds: TimeInterval in [150, 1000, 5000] {
            silence(f, for: seconds)
            _ = await probe(f)
            _ = await probe(f)
            XCTAssertTrue(f.factory.controllers.isEmpty, "silence \(seconds)s: an in-flight call is not a stall")
            XCTAssertEqual(old.shutdownCount, 0, "silence \(seconds)s")
            XCTAssertTrue(f.session.runState.isActive, "silence \(seconds)s")
            XCTAssertEqual(f.session.codexNativeToolLiveness.inFlight.count, 1, "silence \(seconds)s")
            XCTAssertNil(f.session.codexWatchdogState.activeTurnGrace, "silence \(seconds)s: corroboration is progress")
        }

        f.session.codexWatchdogState.activeTurnGrace = .init(until: Date().addingTimeInterval(-1), reason: .stillInProgress)
        silence(f, for: 5000)
        _ = await probe(f)
        XCTAssertTrue(f.factory.controllers.isEmpty, "an expired grace does not override a corroborated call")
        XCTAssertEqual(old.shutdownCount, 0)
        XCTAssertFalse(f.session.items.contains {
            $0.kind == .system && $0.text == "Codex became idle before the run resolved. Send a message to continue."
        })
    }

    func testOverlappingIdenticalRepoPromptCallsKeepSeparateWatchdogLiveness() async throws {
        let (f, old) = try await makeGraceFixture()
        let firstID = UUID()
        let secondID = UUID()
        await startRepoPromptCall(f, controller: old, invocationID: firstID)
        await startRepoPromptCall(f, controller: old, invocationID: secondID)

        await f.coordinator.test_handleCodexNativeEvent(
            .toolResult(
                name: Self.repoPromptApplyEditsEventName, invocationID: firstID,
                argsJSON: #"{"path":"a.swift"}"#, resultJSON: #"{"status":"completed"}"#, isError: false
            ),
            session: f.session, sourceController: old
        )
        XCTAssertEqual(Set(f.session.codexNativeToolLiveness.inFlight.keys.compactMap(\.invocationID)), [secondID])

        old.setRecoverySnapshot(Self.repoPromptCallSnapshot(itemID: secondID, itemStatus: "inProgress"))
        silence(f, for: 150)
        _ = await probe(f)
        _ = await probe(f)
        XCTAssertNil(f.session.codexWatchdogState.activeTurnGrace, "the remaining call counts as progress")
    }

    func testRepoPromptMCPResultClosesSpanWithoutNativeTranscriptRow() async throws {
        let (f, old) = try await makeGraceFixture()
        for isError in [false, true] {
            let invocationID = UUID()
            await startRepoPromptCall(f, controller: old, invocationID: invocationID)
            XCTAssertEqual(f.session.codexNativeToolLiveness.inFlight.count, 1)
            for _ in 0 ..< 2 {
                await f.coordinator.test_handleCodexNativeEvent(
                    .toolResult(
                        name: Self.repoPromptApplyEditsEventName, invocationID: invocationID,
                        argsJSON: #"{"path":"a.swift"}"#, resultJSON: #"{"status":"completed"}"#, isError: isError
                    ),
                    session: f.session, sourceController: old
                )
                XCTAssertTrue(f.session.codexNativeToolLiveness.inFlight.isEmpty, "isError=\(isError): the result closes the span")
            }
            XCTAssertFalse(f.session.items.contains { $0.toolInvocationID == invocationID }, "isError=\(isError)")
        }
    }

    func testRepoPromptSpanWithLostCompletionDoesNotProtectSilentTurn() async throws {
        let startup = TestReleaseFence(name: "terminal repoprompt span reattach startup")
        let (f, old) = try await makeGraceFixture([[.suspendedSuccess(Self.oldThreadID, startup)]])
        let invocationID = UUID()
        await startRepoPromptCall(f, controller: old, invocationID: invocationID)
        old.setRecoverySnapshot(Self.repoPromptCallSnapshot(itemID: invocationID, itemStatus: "completed"))
        silence(f, for: 150)

        _ = await probe(f)
        XCTAssertTrue(f.session.codexNativeToolLiveness.inFlight.isEmpty, "a terminal item reconciles the lost completion")
        XCTAssertTrue(f.factory.controllers.isEmpty, "a late first sample only records the comparison")
        _ = await probe(f)
        XCTAssertEqual(f.session.codexWatchdogState.activeTurnGrace?.reason, .stillInProgress, "the silent turn earns the usual grace")
        XCTAssertTrue(f.factory.controllers.isEmpty)

        f.session.codexWatchdogState.activeTurnGrace?.until = Date().addingTimeInterval(-1)
        let recovery = Task { await probe(f) }
        addTeardownBlock { @MainActor in
            startup.release()
            recovery.cancel()
            _ = await recovery.value
        }
        let entered = await startup.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered, "a genuinely silent turn still reattaches when the grace expires")
        XCTAssertEqual(old.shutdownCount, 1)
        startup.release()
        _ = await recovery.value
    }

    func testOpenRepoPromptSpanDoesNotDelayNoActiveTurnOrFailedProbeRecovery() async throws {
        for variant in ["no-active-turn", "probe-failed", "active-without-item", "active-other-item"] {
            let startup = TestReleaseFence(name: "open repoprompt span recovery startup \(variant)")
            let (f, old) = try await makeGraceFixture([[.suspendedSuccess(Self.oldThreadID, startup)]])
            await startRepoPromptCall(f, controller: old, invocationID: UUID())
            switch variant {
            case "no-active-turn":
                old.setRecoverySnapshot(Self.graceSnapshot(active: false))
            case "probe-failed":
                old.setRecoverySnapshotFailure()
            case "active-other-item":
                // Same bare tool name, different item: identity, not the name, corroborates.
                old.setRecoverySnapshot(Self.repoPromptCallSnapshot(itemID: UUID(), itemStatus: "inProgress"))
            default:
                // E.g. an app-server restarted mid-call: Codex reports the turn without the item.
                old.setRecoverySnapshot(Self.graceSnapshot())
            }
            silence(f, for: 150)
            _ = await probe(f)
            XCTAssertTrue(f.factory.controllers.isEmpty, "\(variant): first sample is only a comparison")
            if variant.hasPrefix("active-") {
                _ = await probe(f)
                XCTAssertEqual(f.session.codexWatchdogState.activeTurnGrace?.reason, .stillInProgress, variant)
                f.session.codexWatchdogState.activeTurnGrace?.until = Date().addingTimeInterval(-1)
            }

            let recovery = Task { await probe(f) }
            addTeardownBlock { @MainActor in
                startup.release()
                recovery.cancel()
                _ = await recovery.value
            }
            let entered = await startup.waitUntilEntered(timeout: 4)
            XCTAssertTrue(entered, "\(variant): an uncorroborated local span never vetoes recovery")
            XCTAssertEqual(old.shutdownCount, 1, variant)
            startup.release()
            _ = await recovery.value
        }
    }

    func testCodexCompactionCompletionMarksReconnectAndNextTurnResumesExactThreadWithFreshController() async throws {
        let fixture = makeFixture([[.success(Self.oldThreadID)], [.success(Self.oldThreadID)]])
        fixture.session.codexInstructionMode = .native

        let initialStartup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { initialStartup.cancel() }
        try await waitForPendingStart(fixture)
        let firstRunID = try XCTUnwrap(fixture.session.runID)
        await MCPRoutingWaiter.shared.notifyRouted(runID: firstRunID)
        await initialStartup.value

        let controller0 = try XCTUnwrap(fixture.factory.controllers.first)
        XCTAssertFalse(fixture.session.codexNeedsReconnect)
        XCTAssertEqual(controller0.receivedExistingIDs, [Self.oldThreadID])

        // Simulate native thread compaction completing on the live controller.
        fixture.session.codexPendingTurnKind = .compact
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: "compact-1"),
            session: fixture.session,
            sourceController: controller0
        )
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnCompleted(turnID: "compact-1", status: .completed),
            session: fixture.session,
            sourceController: controller0
        )

        XCTAssertEqual(fixture.session.codexTurnState.compactionReconnect?.threadID, Self.oldThreadID)
        XCTAssertNotNil(fixture.session.contextCompactedAt)
        XCTAssertEqual(fixture.session.runState, .completed)

        // Starting the next turn must retire the pre-compaction controller and resume the exact same thread.
        fixture.session.runState = .running
        _ = fixture.session.beginRunAttempt(source: "post-compaction-next-turn")
        let reconnectStartup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { reconnectStartup.cancel() }
        let controller1 = try await routePendingReplacement(fixture, replacing: firstRunID)
        await reconnectStartup.value

        XCTAssertEqual(controller0.shutdownCount, 1)
        XCTAssertTrue(fixture.session.codexController === controller1)
        XCTAssertTrue(controller1.hasActiveThread)
        XCTAssertEqual(controller1.receivedExistingIDs, [Self.oldThreadID])
        XCTAssertEqual(fixture.session.codexNativeStartupDisposition, .resumed)
        XCTAssertFalse(fixture.session.codexNeedsReconnect)
        XCTAssertNil(fixture.session.codexTurnState.compactionReconnect)
        XCTAssertEqual(fixture.session.codexConversationID, Self.oldThreadID)
        XCTAssertEqual(fixture.session.codexInstructionMode, .native)
        await fixture.coordinator.shutdownCodexSession(fixture.session)
    }

    func testPostCompactionReconnectKeepsOriginalThreadWhenRolloutIsMissing() async throws {
        let fixture = makeFixture([
            [.success(Self.oldThreadID)],
            [.missingRollout, .success("unexpected-fresh-thread")]
        ])
        let initialStartup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { initialStartup.cancel() }
        try await waitForPendingStart(fixture)
        let originalRun = try XCTUnwrap(fixture.session.runID)
        await MCPRoutingWaiter.shared.notifyRouted(runID: originalRun)
        await initialStartup.value
        // The fixture returns only the thread ID. Preserve the known rollout path so its typed
        // missing-rollout response is eligible for the ordinary fresh-thread recovery.
        fixture.session.codexRolloutPath = Self.oldRolloutPath
        let originalController = try XCTUnwrap(fixture.factory.controllers.first)
        fixture.session.codexPendingTurnKind = .compact
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: "compact-1"), session: fixture.session, sourceController: originalController
        )
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnCompleted(turnID: "compact-1", status: .completed), session: fixture.session, sourceController: originalController
        )

        fixture.session.runState = .running
        _ = fixture.session.beginRunAttempt(source: "post-compaction-missing-rollout")
        await fixture.coordinator.ensureCodexNativeSession(
            session: fixture.session,
            allowMissingRolloutFallback: true,
            skipResumeWhenNoPriorCodexHistory: true
        )

        XCTAssertEqual(fixture.factory.controllers.count, 2)
        let replacement = try XCTUnwrap(fixture.factory.controllers.last)
        XCTAssertEqual(replacement.receivedExistingIDs, [Self.oldThreadID])
        XCTAssertEqual(replacement.startedTurnCount, 0)
        XCTAssertEqual(fixture.session.codexConversationID, Self.oldThreadID)
        XCTAssertEqual(fixture.session.codexTurnState.compactionReconnect?.threadID, Self.oldThreadID)
        await fixture.coordinator.shutdownCodexSession(fixture.session)
    }

    func testMidTurnContextCompactedDefersReconnectUntilActiveTurnFinishes() async throws {
        let fixture = makeFixture([[.success(Self.oldThreadID)], [.success(Self.oldThreadID)]])

        let initialStartup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { initialStartup.cancel() }
        try await waitForPendingStart(fixture)
        let firstRunID = try XCTUnwrap(fixture.session.runID)
        await MCPRoutingWaiter.shared.notifyRouted(runID: firstRunID)
        await initialStartup.value

        let controller0 = try XCTUnwrap(fixture.factory.controllers.first)
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: "active-turn-1"),
            session: fixture.session,
            sourceController: controller0
        )
        await fixture.coordinator.test_handleCodexNativeEvent(
            .contextCompacted(turnID: "active-turn-1"),
            session: fixture.session,
            sourceController: controller0
        )
        XCTAssertFalse(fixture.session.codexNeedsReconnect, "Compaction is not a transport failure")
        XCTAssertEqual(fixture.session.codexTurnState.compactionReconnect?.attemptID, fixture.session.activeRunAttemptID)

        // Tab re-adoption and pending-interaction stream recovery both use ordinary readiness.
        fixture.session.codexEventTask?.cancel()
        fixture.session.codexEventTask = nil
        fixture.session.codexEventTaskRunID = nil
        await fixture.coordinator.ensureCodexNativeSession(session: fixture.session)
        XCTAssertEqual(controller0.shutdownCount, 0)
        XCTAssertEqual(fixture.factory.controllers.count, 1)
        XCTAssertEqual(fixture.session.codexEventTaskRunID, firstRunID)
        XCTAssertEqual(fixture.session.codexAuthoritativeActiveTurn?.turnID, "active-turn-1")
        XCTAssertEqual(fixture.session.codexTurnState.compactionReconnect?.threadID, Self.oldThreadID)

        // Once the active turn completes, the next turn reconnects cleanly.
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnCompleted(turnID: "active-turn-1", status: .completed),
            session: fixture.session,
            sourceController: controller0
        )
        fixture.session.runState = .running
        _ = fixture.session.beginRunAttempt(source: "after-mid-turn-compaction")
        let reconnectStartup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { reconnectStartup.cancel() }
        let controller1 = try await routePendingReplacement(fixture, replacing: firstRunID)
        await reconnectStartup.value

        XCTAssertEqual(controller0.shutdownCount, 1)
        XCTAssertTrue(fixture.session.codexController === controller1)
        XCTAssertEqual(controller1.receivedExistingIDs, [Self.oldThreadID])
        XCTAssertFalse(fixture.session.codexNeedsReconnect)
        await fixture.coordinator.shutdownCodexSession(fixture.session)
    }

    func testWarmIdleNativeCompactWithMissingLiveRouteForcesReconnect() async throws {
        let fixture = makeFixture([[.success(Self.oldThreadID)], [.success(Self.oldThreadID)]])

        let initialStartup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { initialStartup.cancel() }
        try await waitForPendingStart(fixture)
        let firstRunID = try XCTUnwrap(fixture.session.runID)
        await MCPRoutingWaiter.shared.notifyRouted(runID: firstRunID)
        await initialStartup.value

        let controller0 = try XCTUnwrap(fixture.factory.controllers.first)
        XCTAssertFalse(fixture.session.codexNeedsReconnect)
        fixture.session.runState = .idle

        // No live MCP route is registered in ServerNetworkManager for `firstRunID`; warm idle native
        // compact must force a reconnect rather than bypassing `shouldForceReconnectForMissingLiveRoute`.
        let compactStartup = Task {
            await fixture.coordinator.ensureCodexNativeSession(
                session: fixture.session,
                allowMissingRolloutFallback: false,
                forIdleNativeCompact: true
            )
        }
        defer { compactStartup.cancel() }
        let controller1 = try await routePendingReplacement(fixture, replacing: firstRunID)
        await compactStartup.value

        XCTAssertEqual(controller0.shutdownCount, 1)
        XCTAssertTrue(fixture.session.codexController === controller1)
        XCTAssertEqual(controller1.receivedExistingIDs, [Self.oldThreadID])
        XCTAssertFalse(fixture.session.codexNeedsReconnect)
        await fixture.coordinator.shutdownCodexSession(fixture.session)
    }

    func testQueuedFallbackFollowUpAfterCompactionReconnectsBeforeStartingTurn() async throws {
        let fixture = makeFixture(restored: true, [[.success(Self.oldThreadID)], [.success(Self.oldThreadID)]])
        let initialStartup = Task { await fixture.coordinator.ensureCodexNativeSession(session: fixture.session) }
        defer { initialStartup.cancel() }
        try await waitForPendingStart(fixture)
        let firstRunID = try XCTUnwrap(fixture.session.runID)
        await MCPRoutingWaiter.shared.notifyRouted(runID: firstRunID)
        await initialStartup.value

        let controller0 = try XCTUnwrap(fixture.factory.controllers.first)
        let compactAttemptID = try XCTUnwrap(fixture.session.activeRunAttemptID)
        fixture.session.codexPendingTurnKind = .compact
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: "compact-1"),
            session: fixture.session,
            sourceController: controller0
        )

        let firstQueued = AgentTabSession.CodexFallbackQueueEntry(
            id: UUID(),
            providerText: "Follow up after compaction",
            attachments: [],
            taggedFileAttachments: [],
            model: nil,
            reasoningEffort: nil,
            serviceTier: nil,
            attachmentReservationID: nil,
            optimisticUserItemID: nil,
            draftText: "Follow up after compaction",
            origin: .manual,
            fallbackReason: .staleAuthoritativeIdentity,
            originThreadID: Self.oldThreadID,
            originControllerInstanceID: ObjectIdentifier(controller0),
            originControllerGeneration: fixture.session.codexControllerGeneration,
            originRunID: firstRunID,
            originRunAttemptID: compactAttemptID,
            blockingTurn: nil,
            state: .queued
        )
        let secondQueued = AgentTabSession.CodexFallbackQueueEntry(
            id: UUID(),
            providerText: "Second queued message",
            attachments: [],
            taggedFileAttachments: [],
            model: nil,
            reasoningEffort: nil,
            serviceTier: nil,
            attachmentReservationID: nil,
            optimisticUserItemID: nil,
            draftText: "Second queued message",
            origin: .manual,
            fallbackReason: .staleAuthoritativeIdentity,
            originThreadID: Self.oldThreadID,
            originControllerInstanceID: ObjectIdentifier(controller0),
            originControllerGeneration: fixture.session.codexControllerGeneration,
            originRunID: firstRunID,
            originRunAttemptID: compactAttemptID,
            blockingTurn: nil,
            state: .queued
        )
        fixture.session.codexFallbackQueue = [firstQueued, secondQueued]

        // Completing the compact turn marks reconnect needed; dispatching the queued fallback
        // successor must reconnect before starting the user turn so RepoPrompt MCP tools return.
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnCompleted(turnID: "compact-1", status: .completed),
            session: fixture.session,
            sourceController: controller0
        )
        XCTAssertEqual(fixture.session.codexTurnState.compactionReconnect?.threadID, Self.oldThreadID)
        XCTAssertEqual(fixture.session.runState, .completed)

        let dispatchTask = Task { @MainActor in
            await fixture.coordinator.test_dispatchCodexFallbackHead(
                session: fixture.session,
                expectedQueueID: firstQueued.id,
                beginsSuccessorAttempt: true
            )
        }
        defer { dispatchTask.cancel() }

        let controller1 = try await routePendingReplacement(fixture, replacing: firstRunID) {
            $0.requireProjectHookReview()
        }
        try await AsyncTestWait.waitUntil("replacement controller requires project hook review", timeout: 5) {
            fixture.session.pendingCodexHookReview != nil
        }
        XCTAssertEqual(controller0.startedTurnCount, 0)
        XCTAssertEqual(controller1.startedTurnCount, 0)
        XCTAssertEqual(fixture.session.codexFallbackDispatchInFlight?.id, firstQueued.id)
        let review = try XCTUnwrap(fixture.session.pendingCodexHookReview)
        let sessionID = try XCTUnwrap(fixture.session.activeAgentSessionID)
        let command = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: sessionID))
        try await fixture.viewModel.interactionRuntime.submitCodexHookReviewDecision(
            command: command, requestID: review.id, decision: .approveAll
        )
        let dispatched = await dispatchTask.value
        XCTAssertTrue(dispatched)

        XCTAssertEqual(controller0.startedTurnCount, 0, "Queued follow-up must never start on the pre-compaction controller")
        XCTAssertEqual(controller0.shutdownCount, 1)
        XCTAssertEqual(controller1.receivedExistingIDs, [Self.oldThreadID])
        XCTAssertEqual(controller1.startedTurnCount, 1)
        XCTAssertNil(fixture.session.codexHookGateDispatchOwnerToken)
        XCTAssertFalse(fixture.session.codexNeedsReconnect)
        XCTAssertEqual(fixture.session.codexFallbackQueue.count, 1)
        XCTAssertEqual(fixture.session.codexFallbackQueue.first?.id, secondQueued.id)
        XCTAssertEqual(fixture.session.codexFallbackQueue.first?.originControllerInstanceID, ObjectIdentifier(controller1))
        XCTAssertEqual(fixture.session.codexFallbackQueue.first?.originRunID, controller1.runID)
        await fixture.coordinator.shutdownCodexSession(fixture.session)
    }

    func testCodexPresentationSinkDetachmentAndSelectionNormalizationWithoutPresentationOwner() {
        let fixture = makeFixture([])
        addTeardownBlock { @MainActor in
            await fixture.coordinator.shutdownCodexSession(fixture.session)
        }
        fixture.viewModel.synchronizeRunPresentationAttachments(previous: [:])
        XCTAssertEqual(fixture.viewModel.currentTabID, fixture.session.tabID)
        XCTAssertTrue(fixture.coordinator.canMaterializeRunningBashOutput(for: fixture.session))

        fixture.session.selectedAgent = AgentProviderKind.codexExec
        fixture.session.selectedModelRaw = "gpt-5.4"
        fixture.session.selectedReasoningEffortRaw = CodexReasoningEffort.high.rawValue
        fixture.coordinator.normalizeCodexSelectionForSession(fixture.session, preservingExplicitEffort: true)
        XCTAssertEqual(fixture.viewModel.selectedModelRaw, fixture.session.selectedModelRaw)
        XCTAssertEqual(fixture.viewModel.selectedReasoningEffortRaw, fixture.session.selectedReasoningEffortRaw)

        fixture.viewModel.detachRunPresentation()
        XCTAssertTrue(fixture.coordinator.canMaterializeRunningBashOutput(for: fixture.session))

        let previousVMModel = fixture.viewModel.selectedModelRaw
        fixture.session.selectedModelRaw = "gpt-5.3-codex"
        fixture.session.selectedReasoningEffortRaw = CodexReasoningEffort.low.rawValue
        fixture.coordinator.normalizeCodexSelectionForSession(fixture.session, preservingExplicitEffort: true)
        XCTAssertEqual(fixture.session.selectedModelRaw, "gpt-5.3-codex")
        XCTAssertEqual(fixture.viewModel.selectedModelRaw, previousVMModel, "Detached presentation must not receive Codex binding pushes")
    }
}
