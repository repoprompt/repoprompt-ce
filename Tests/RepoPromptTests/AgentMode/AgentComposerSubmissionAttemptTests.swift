import Combine
import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptProviderQuota
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import XCTest

@MainActor
final class AgentComposerSubmissionAttemptTests: XCTestCase {
    func testComposerProductionEqualityRejectsLiveTabChangeBeforePropsCatchUp() {
        let sourceTabID = UUID()
        let destinationTabID = UUID()

        XCTAssertTrue(
            AgentComposerView.hasEquivalentRenderIdentity(
                lhsProps: .empty,
                lhsPlaceholderText: "Send a message...",
                lhsCurrentTabID: sourceTabID,
                rhsProps: .empty,
                rhsPlaceholderText: "Send a message...",
                rhsCurrentTabID: sourceTabID
            )
        )
        XCTAssertFalse(
            AgentComposerView.hasEquivalentRenderIdentity(
                lhsProps: .empty,
                lhsPlaceholderText: "Send a message...",
                lhsCurrentTabID: sourceTabID,
                rhsProps: .empty,
                rhsPlaceholderText: "Send a message...",
                rhsCurrentTabID: destinationTabID
            )
        )
    }

    func testLatchSuppressesRapidSameTabCallbacksButAllowsAnotherTab() throws {
        var latch = AgentComposerSubmissionLatch()
        let firstSession = AgentModeViewModel.TabSession(tabID: UUID())
        let secondSession = AgentModeViewModel.TabSession(tabID: UUID())
        let firstTarget = makeTarget(session: firstSession)
        let secondTarget = makeTarget(session: secondSession)

        let firstAttempt = try XCTUnwrap(latch.begin(target: firstTarget, rawDraftSnapshot: "first"))

        XCTAssertTrue(latch.isLatched(for: firstSession.tabID))
        XCTAssertEqual(latch.activeAttemptID(for: firstSession.tabID), firstAttempt.id)
        XCTAssertNil(latch.begin(target: firstTarget, rawDraftSnapshot: "duplicate"))
        XCTAssertNotNil(latch.begin(target: secondTarget, rawDraftSnapshot: "second"))
    }

    func testMatchingCompletionClearsOnlyUnchangedInput() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        latch.advanceInputRevision()
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "submitted draft")
        )

        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "submitted draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertTrue(effects.shouldClearInput)
        XCTAssertNil(effects.blockedMessage)
        XCTAssertFalse(latch.isLatched(for: session.tabID))
    }

    func testNewerTypingAndDraftRestorationSurviveCompletion() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        latch.advanceInputRevision()
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "submitted draft")
        )

        // A programmatic restoration must advance the same revision even when the
        // resulting text happens to match the submitted text.
        latch.advanceInputRevision()
        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "submitted draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertFalse(effects.shouldClearInput)
    }

    func testTabSwitchPreventsOldCompletionFromClearingCurrentDraft() throws {
        var latch = AgentComposerSubmissionLatch()
        let sourceSession = AgentModeViewModel.TabSession(tabID: UUID())
        let currentSession = AgentModeViewModel.TabSession(tabID: UUID())
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: sourceSession), rawDraftSnapshot: "same text")
        )

        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: currentSession.tabID,
            currentRawDraft: "same text"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertFalse(effects.shouldClearInput)
    }

    func testStaleCompletionCannotReleaseNewerAttempt() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        let target = makeTarget(session: session)
        let oldAttempt = try XCTUnwrap(
            latch.begin(target: target, rawDraftSnapshot: "old", attemptID: UUID())
        )
        XCTAssertTrue(latch.cancel(oldAttempt))
        let newAttempt = try XCTUnwrap(
            latch.begin(target: target, rawDraftSnapshot: "new", attemptID: UUID())
        )

        let staleEffects = latch.complete(
            oldAttempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "new"
        )

        XCTAssertEqual(staleEffects, .stale)
        XCTAssertEqual(latch.activeAttemptID(for: session.tabID), newAttempt.id)
    }

    func testBlockedSendNoticeStaysOnItsTabAndSurvivesAnOlderDismissal() throws {
        var latch = AgentComposerSubmissionLatch()
        let first = UUID()
        let second = UUID()
        latch.presentNotice("Busy", for: first)
        let old = try XCTUnwrap(latch.notice(for: first))
        latch.presentNotice("Busy", for: first, blockedSend: true)
        let replacement = try XCTUnwrap(latch.notice(for: first))
        XCTAssertGreaterThan(replacement.duration, old.duration)
        XCTAssertNil(latch.notice(for: second))
        latch.dismissNotice(revision: old.revision)
        XCTAssertEqual(latch.notice(for: first), replacement)
        latch.dismissNotice(revision: replacement.revision)
        XCTAssertNil(latch.notice(for: first))
    }

    func testDepartureInvalidatesLateBlockedNoticeEvenWithTheSameCapturedDraft() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        let attempt = try XCTUnwrap(latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "draft"))
        latch.retireNotices()
        let effects = latch.complete(
            attempt, result: .blocked(message: "old notice"), currentTabID: session.tabID, currentRawDraft: "draft"
        )
        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertNil(effects.blockedMessage)
    }

    func testBlockedCompletionCannotOverwriteNewerNotice() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "draft")
        )
        latch.presentNotice("newer notice", for: session.tabID)

        let effects = latch.complete(
            attempt,
            result: .blocked(message: "older notice"),
            currentTabID: session.tabID,
            currentRawDraft: "draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertNil(effects.blockedMessage)
    }

    private func makeTarget(session: AgentModeViewModel.TabSession) -> AgentComposerSubmitTarget {
        AgentComposerSubmitTarget(
            tabID: session.tabID,
            route: .createAgentSessionFromSourceTab,
            expectedSourceTabSessionIdentity: ObjectIdentifier(session),
            expectedSourceAgentSessionID: nil,
            expectedPersistentBindingIdentity: nil,
            expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
            expectedRunState: .idle,
            expectedRunID: nil,
            expectedRunAttemptID: nil,
            expectedSubmissionToken: session.composerSubmissionToken,
            expectedInitialStartLocation: .local
        )
    }
}

@MainActor
extension AgentComposerSubmissionAttemptTests {
    func testSavedScopeProvidersConstrainCandidatesAndSubmittedTarget() async throws {
        let backend = ComposerRoutingBackend(outcome: .preferClaude)
        let controller = ComposerRoutingCodexController()
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend, codexController: controller)
        store.setModelRouterProvider(.codexExec, scope: .primarySession)
        store.setModelRouterProvider(.claudeCode, scope: .subagent)
        await viewModel.modelRouterRuntime?.reconcileDemand()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        let text = "Implement parser and tests"
        try installRestoredRoutingWriter(viewModel: viewModel, session: session)
        let claim = try routingClaim(viewModel: viewModel, session: session, text: text)

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: text, claim: claim, session: session, destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(session.selectedAgent, .codexExec)
        let primaryRequests = await backend.requests
        let primaryModelRequest = try XCTUnwrap(primaryRequests.first { $0.question.name == "model_route" })
        XCTAssertTrue(primaryModelRequest.question.choices.allSatisfy { $0.description.hasPrefix("Provider: codexExec;") })
        XCTAssertEqual(session.automationTurnAudit.last?.acceptedProviderRaw, "codexExec")
        try await AsyncTestWait.waitUntil("routed Codex turn dispatched or rejected", timeout: 5) {
            !controller.submittedModels.isEmpty || session.items.contains { $0.kind == .error }
        }
        XCTAssertEqual(controller.submittedModels, [CodexModelSpecifier(raw: session.selectedModelRaw).baseModel], session.items.map(\.text).joined(separator: "\n"))

        let child = try await viewModel.routeSubagentTargetIfEnabled(task: text, surface: .headless)
        XCTAssertEqual(child?.agentRaw, "claudeCode")
        let childRequests = await backend.requests.dropFirst(primaryRequests.count)
        let childModelRequest = try XCTUnwrap(childRequests.first { $0.question.name == "model_route" })
        XCTAssertTrue(childModelRequest.question.choices.allSatisfy { $0.description.hasPrefix("Provider: claudeCode;") })
    }

    func testSavedScopeProviderFallsBackOnlyWhenUnavailable() async throws {
        let (viewModel, store) = try await makeRoutingViewModel(backend: ComposerRoutingBackend(outcome: .selectLast))
        store.setModelRouterProvider(.codexExec, scope: .primarySession)
        store.setModelRouterProvider(.claudeCode, scope: .subagent)
        let configuration = store.modelRouterConfiguration()
        for scope in [AgentTaskRoutingScope.primarySession, .subagent] {
            let preferred: AgentProviderKind = scope == .primarySession ? .codexExec : .claudeCode
            XCTAssertEqual(AgentTaskRoutingCandidateBuilder.providers(
                for: scope, configuration: configuration, availability: viewModel.modelRouterAvailabilityContext
            ), [preferred])
            let fallback: AgentProviderKind = preferred == .codexExec ? .claudeCode : .codexExec
            let availability = AgentModelCatalog.AvailabilityContext(
                claudeCodeAvailable: fallback == .claudeCode, codexAvailable: fallback == .codexExec, openCodeAvailable: false
            )
            XCTAssertEqual(AgentTaskRoutingCandidateBuilder.providers(
                for: scope, configuration: configuration, availability: availability, surface: .headless
            ), [fallback])
            XCTAssertTrue(AgentTaskRoutingCandidateBuilder.providers(
                for: scope, configuration: configuration, availability: .none, surface: .headless
            ).isEmpty)
        }
    }

    func testAutoEffortFallbackKeepsManualComposerControlsForBothProviders() async throws {
        let defaults = UserDefaults.standard
        let keys = ["claudeCodeEffortLevel", "claudeCodeEffortLevelsByModelSlug"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        for unavailable in [false, true] {
            let backend = ComposerRoutingBackend(
                outcome: .selectLast,
                readiness: unavailable ? .needsConfiguration(generation: 1, reason: "No key") : .ready(generation: 1, policyVersion: "fake-v1")
            )
            let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
            store.setModelRouterEnabled(unavailable)
            store.setAutoEffortBackend(backend.id)
            store.setAutoEffortEnabled(true)
            await viewModel.modelRouterRuntime?.reconcileDemand()
            for provider in [AgentProviderKind.codexExec, .claudeCode] {
                let tabID = UUID()
                viewModel.test_setCurrentTabIDOverride(tabID)
                let session = viewModel.session(for: tabID)
                session.selectedAgent = provider
                session.selectedModelRaw = provider == .codexExec ? "gpt-6.1-sol-high" : "claude-opus-5-5"
                if !unavailable {
                    session.selectedWorkflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Custom workflow", template: "$ARGUMENTS")
                } else {
                    session.hasSentFirstMessage = true
                }
                viewModel.updateBindingsFromSession(session)
                let props = viewModel.makeComposerProps(tabID: tabID)
                XCTAssertEqual(props.autoEffortServiceName, backend.displayName)
                XCTAssertFalse(props.areModelControlsDisabled)
                XCTAssertEqual(props.manualEffortControl, provider == .codexExec ? .codex : .claude)

                if provider == .codexExec { viewModel.selectReasoningEffort(.low) }
                else { viewModel.setClaudeEffortLevel(.low) }
                let updated = viewModel.makeComposerProps(tabID: tabID)
                if provider == .codexExec { XCTAssertEqual(updated.selectedReasoningEffortRaw, "low") }
                else { XCTAssertEqual(updated.providerControls?.claudeTools?.effortLevel, .low) }
                XCTAssertTrue(store.autoEffortEnabled(), "Choosing a fallback must not disable global Auto Effort")
                session.saveDebounceTask?.cancel()
            }
        }
    }

    func testGlobalRouterOwnsFreshTaskModelPresentationUntilDisabled() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, id: .jev, displayName: "Jev")
        let decisions = ComposerRoutingBackend(outcome: .selectLast, id: .openAIDecisions, displayName: "Decisions by OpenAI")
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend, otherBackends: [decisions])
        await viewModel.modelRouterRuntime?.reconcileDemand()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeHaiku.rawValue

        let routedProps = viewModel.makeComposerProps(tabID: tabID)
        XCTAssertTrue(routedProps.isGlobalModelRouterControllingFreshTask)
        XCTAssertTrue(routedProps.areModelControlsDisabled)
        XCTAssertEqual(routedProps.automaticRouterServiceName, "Jev")
        XCTAssertNil(routedProps.autoEffortServiceName)
        XCTAssertNil(routedProps.manualEffortControl, "Router still owns the initial model and effort")
        XCTAssertNil(viewModel.makeStatusPillsSnapshot().usagePill, "Usage pill must stay hidden while Model Router owns a fresh task")
        XCTAssertEqual(session.selectedAgent, .claudeCode)
        XCTAssertEqual(session.selectedModelRaw, AgentModel.claudeHaiku.rawValue)

        store.setModelRouterBackend(.openAIDecisions)
        await viewModel.modelRouterRuntime?.reconcileDemand()
        try await AsyncTestWait.waitUntil("composer publishes the new routing service", timeout: 5) {
            viewModel.ui.composer.props.automaticRouterServiceName == "Decisions by OpenAI"
        }
        let decisionsProps = viewModel.ui.composer.props
        XCTAssertTrue(decisionsProps.isGlobalModelRouterControllingFreshTask)
        XCTAssertEqual(decisionsProps.automaticRouterServiceName, "Decisions by OpenAI")

        store.setAutoEffortEnabled(true)
        XCTAssertEqual(viewModel.makeComposerProps(tabID: tabID).autoEffortServiceName, "Jev")
        store.setAutoEffortBackend(.openAIDecisions)
        XCTAssertEqual(viewModel.makeComposerProps(tabID: tabID).autoEffortServiceName, "Decisions by OpenAI")
        store.setAutoEffortEnabled(false)
        XCTAssertNil(viewModel.makeComposerProps(tabID: tabID).autoEffortServiceName)

        store.setModelRouterEnabled(false)

        let manualProps = viewModel.makeComposerProps(tabID: tabID)
        XCTAssertFalse(manualProps.isGlobalModelRouterControllingFreshTask)
        XCTAssertFalse(manualProps.areModelControlsDisabled)
        XCTAssertNil(manualProps.automaticRouterServiceName)
        XCTAssertEqual(session.selectedModelRaw, AgentModel.claudeHaiku.rawValue)
        XCTAssertEqual(
            viewModel.makeStatusPillsSnapshot().usagePill,
            AgentUsagePillInput(target: .claude, antigravityGroup: nil),
            "Usage pill reappears once Model Router is disabled and the manual selection applies"
        )
    }

    func testAntigravityUsagePillUsesOnlyUnambiguousNativeGroups() {
        func projectedGroup(_ raw: String) -> AntigravityUsageGroup? {
            AgentUsagePillInput.resolve(
                hasLoadedSession: true,
                hasAvailableAgentProviders: true,
                isGlobalModelRouterControllingFreshTask: false,
                selectedAgent: .antigravity,
                isSelectedAgentAvailable: true,
                selectedModelRaw: raw
            )?.antigravityGroup
        }
        XCTAssertEqual(projectedGroup("gemini-4-neon-high"), .gemini)
        XCTAssertEqual(projectedGroup("  GEMINI-PRO-ORCHESTRATOR "), .gemini)
        XCTAssertEqual(projectedGroup("claude-opus-5-5-high"), .thirdParty)
        XCTAssertEqual(projectedGroup("gpt-oss-120b"), .thirdParty)
        XCTAssertNil(projectedGroup("gemini-4-argon-high"), "Argon stays neutral")
        XCTAssertNil(projectedGroup("gemini-argon-wtu"))
        XCTAssertNil(projectedGroup(""))
        XCTAssertNil(projectedGroup("   "))
        XCTAssertNil(projectedGroup("default"))
        XCTAssertNil(projectedGroup("unknown-model"))
    }

    func testUsagePillRequiresLoadedSessionAvailableProviderAndSelectedModel() {
        XCTAssertNil(AgentStatusPillsSnapshot.empty.usagePill, "Empty snapshot must not default to a provider pill")
        XCTAssertNil(AgentUsagePillInput.resolve(
            hasLoadedSession: true,
            hasAvailableAgentProviders: false,
            isGlobalModelRouterControllingFreshTask: false,
            selectedAgent: .claudeCode,
            isSelectedAgentAvailable: true,
            selectedModelRaw: AgentModel.defaultModel.rawValue
        ), "No available providers hides the usage pill")
        XCTAssertNil(AgentUsagePillInput.resolve(
            hasLoadedSession: true,
            hasAvailableAgentProviders: true,
            isGlobalModelRouterControllingFreshTask: false,
            selectedAgent: .claudeCode,
            isSelectedAgentAvailable: false,
            selectedModelRaw: AgentModel.defaultModel.rawValue
        ), "Unavailable selected agent hides the usage pill")
        XCTAssertNil(AgentUsagePillInput.resolve(
            hasLoadedSession: true,
            hasAvailableAgentProviders: true,
            isGlobalModelRouterControllingFreshTask: false,
            selectedAgent: .antigravity,
            isSelectedAgentAvailable: true,
            selectedModelRaw: ""
        ), "Empty model raw hides the usage pill")
        XCTAssertNil(AgentUsagePillInput.resolve(
            hasLoadedSession: false,
            hasAvailableAgentProviders: true,
            isGlobalModelRouterControllingFreshTask: false,
            selectedAgent: .claudeCode,
            isSelectedAgentAvailable: true,
            selectedModelRaw: AgentModel.defaultModel.rawValue
        ), "Unloaded session hides the usage pill")

        XCTAssertEqual(
            AgentUsagePillInput.resolve(
                hasLoadedSession: true,
                hasAvailableAgentProviders: true,
                isGlobalModelRouterControllingFreshTask: false,
                selectedAgent: .claudeCode,
                isSelectedAgentAvailable: true,
                selectedModelRaw: AgentModel.defaultModel.rawValue
            ),
            AgentUsagePillInput(target: .claude, antigravityGroup: nil)
        )
        XCTAssertEqual(
            AgentUsagePillInput.resolve(
                hasLoadedSession: true,
                hasAvailableAgentProviders: true,
                isGlobalModelRouterControllingFreshTask: false,
                selectedAgent: .antigravity,
                isSelectedAgentAvailable: true,
                selectedModelRaw: "gemini-4-neon-high"
            ),
            AgentUsagePillInput(target: .antigravity, antigravityGroup: .gemini)
        )
        XCTAssertEqual(
            AgentUsagePillInput.resolve(
                hasLoadedSession: true,
                hasAvailableAgentProviders: true,
                isGlobalModelRouterControllingFreshTask: false,
                selectedAgent: .antigravity,
                isSelectedAgentAvailable: true,
                selectedModelRaw: "claude-opus-5-5-high"
            ),
            AgentUsagePillInput(target: .antigravity, antigravityGroup: .thirdParty)
        )
        XCTAssertEqual(
            AgentUsagePillInput.resolve(
                hasLoadedSession: true,
                hasAvailableAgentProviders: true,
                isGlobalModelRouterControllingFreshTask: false,
                selectedAgent: .antigravity,
                isSelectedAgentAvailable: true,
                selectedModelRaw: "gemini-4-argon-high"
            ),
            AgentUsagePillInput(target: .antigravity, antigravityGroup: nil)
        )

        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Projection must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "projection only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        let (prompt, api) = makeDeterministicUsagePillPromptManager(claudeConnected: true, antigravityInstalled: false)
        vm.promptManager = prompt
        vm.refreshAvailableAgents()
        withExtendedLifetime((prompt, api)) {
            let tabID = UUID()
            vm.test_setCurrentTabIDOverride(tabID)
            let session = vm.session(for: tabID)
            defer {
                session.saveDebounceTask?.cancel()
                session.persistedLoadTask?.cancel()
            }
            session.selectedAgent = .claudeCode
            session.selectedModelRaw = AgentModel.defaultModel.rawValue
            session.hasLoadedPersistedState = true
            vm.syncAllActiveUIState()
            XCTAssertEqual(
                vm.ui.statusPills.snapshot.usagePill,
                AgentUsagePillInput(target: .claude, antigravityGroup: nil),
                "Loaded session with an available provider must publish its usage pill"
            )

            session.hasLoadedPersistedState = false
            vm.syncComposerUIState()
            XCTAssertNil(
                vm.ui.statusPills.snapshot.usagePill,
                "Persisted tab that has not finished loading must hide the usage pill"
            )

            session.hasLoadedPersistedState = true
            vm.syncComposerUIState()
            XCTAssertNotNil(vm.ui.statusPills.snapshot.usagePill)
            vm.activeSessionLoadInProgressTabID = tabID
            XCTAssertNil(
                vm.ui.statusPills.snapshot.usagePill,
                "Active loading tab must hide the usage pill"
            )

            vm.activeSessionLoadInProgressTabID = nil
            XCTAssertEqual(
                vm.ui.statusPills.snapshot.usagePill,
                AgentUsagePillInput(target: .claude, antigravityGroup: nil),
                "Published status pills must restore the usage pill once tab loading finishes"
            )

            let nextTabID = UUID()
            vm.syncUsagePillIfChanged(for: nextTabID)
            XCTAssertNotNil(vm.ui.statusPills.snapshot.usagePill, "Background changes do not hide the current reading")
            vm.test_setCurrentTabIDOverride(nextTabID)
            vm.activeSessionLoadInProgressTabID = nextTabID
            vm.syncComposerUIState(tabID: nextTabID)
            XCTAssertEqual(vm.ui.statusPills.snapshot.currentTabID, tabID)
            XCTAssertNil(vm.ui.statusPills.snapshot.usagePill, "Do not retain the old quota while the next tab loads")
            vm.test_setCurrentTabIDOverride(tabID)
            vm.activeSessionLoadInProgressTabID = nil
            XCTAssertNotNil(vm.ui.statusPills.snapshot.usagePill, "Returning before the rebind restores the original reading")
        }
    }

    func testCommandCenterDraftRouterNeedsAReadyDestinationAndNoAttachments() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, id: .jev, displayName: "Jev")
        let (vm, store) = try await makeRoutingViewModel(backend: backend)
        var draft = AgentComposerDraftState()
        func routed(destination: Bool) -> Bool {
            AgentComposerProjection.props(
                vm: vm, subject: .draft(draft.id), draft: draft, hasWorkspaceDestination: destination
            ).isGlobalModelRouterControllingFreshTask
        }
        store.setModelRouterEnabled(true)
        XCTAssertFalse(routed(destination: false))
        XCTAssertTrue(routed(destination: true))
        draft.attachments = [.init(source: .localFile(path: "/tmp/draft.txt"), title: "draft.txt", fileName: "draft.txt")]
        XCTAssertFalse(routed(destination: true))
        draft.attachments = []
        store.setModelRouterEnabled(false)
        XCTAssertFalse(routed(destination: true))
    }

    func testUsagePillPublishesUpdatesAcrossModelDiscoveryBindingsAndRouterAttachments() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, id: .jev, displayName: "Jev")
        let (vm, store) = try await makeRoutingViewModel(backend: backend)
        let (prompt, api) = makeDeterministicUsagePillPromptManager(claudeConnected: true, antigravityInstalled: true)
        vm.promptManager = prompt
        vm.refreshAvailableAgents()
        defer { withExtendedLifetime((prompt, api)) {} }
        let tabID = UUID()
        vm.test_setCurrentTabIDOverride(tabID)
        let session = vm.session(for: tabID)
        defer {
            session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        }

        // 1. Model discovery: empty Antigravity model -> discovered Gemini model updates published pill.
        store.setModelRouterEnabled(false)
        session.selectedAgent = .antigravity
        session.selectedModelRaw = ""
        vm.syncAllActiveUIState()
        XCTAssertNil(vm.ui.statusPills.snapshot.usagePill)

        session.selectedModelRaw = "gemini-4-neon-high"
        vm.syncComposerUIState()
        XCTAssertEqual(
            vm.ui.statusPills.snapshot.usagePill,
            AgentUsagePillInput(target: .antigravity, antigravityGroup: .gemini)
        )

        // 2. Same-provider model switch via updateBindingsFromSession updates published Antigravity group.
        session.selectedModelRaw = "claude-opus-5-5-high"
        vm.updateBindingsFromSession(session)
        XCTAssertEqual(
            vm.ui.statusPills.snapshot.usagePill,
            AgentUsagePillInput(target: .antigravity, antigravityGroup: .thirdParty)
        )

        // Direct overseer model projection updates just the group on the existing snapshot.
        #if DEBUG
            let builds = vm.test_statusPillsSnapshotBuildCount
        #endif
        session.selectedModelRaw = "gemini-4-neon-high"
        vm.publishSessionLinkModelConfiguration(
            session,
            selection: .init(
                id: .init(agentRaw: AgentProviderKind.antigravity.rawValue, modelRaw: "gemini-4-neon-high"),
                agent: .antigravity,
                option: AgentModelOption(rawValue: "gemini-4-neon-high", displayName: "Gemini Neon (High)", description: "", isDefault: false),
                reasoningEffortRaw: nil
            )
        )
        XCTAssertEqual(
            vm.ui.statusPills.snapshot.usagePill,
            AgentUsagePillInput(target: .antigravity, antigravityGroup: .gemini)
        )
        session.selectedModelRaw = "claude-opus-5-5-high"
        vm.publishSessionLinkModelConfiguration(
            session,
            selection: .init(
                id: .init(agentRaw: AgentProviderKind.antigravity.rawValue, modelRaw: "claude-opus-5-5-high"),
                agent: .antigravity,
                option: AgentModelOption(rawValue: "claude-opus-5-5-high", displayName: "Claude Opus 5.5 (High)", description: "", isDefault: false),
                reasoningEffortRaw: nil
            )
        )
        XCTAssertEqual(
            vm.ui.statusPills.snapshot.usagePill,
            AgentUsagePillInput(target: .antigravity, antigravityGroup: .thirdParty)
        )

        #if DEBUG
            XCTAssertEqual(vm.test_statusPillsSnapshotBuildCount, builds)
            vm.refreshAvailableAgents()
            XCTAssertEqual(vm.test_statusPillsSnapshotBuildCount, builds + 1)
        #endif

        // 3. Adding and removing attachments while Model Router is on toggles pill visibility on published state.
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeHaiku.rawValue
        store.setModelRouterEnabled(true)
        await vm.modelRouterRuntime?.reconcileDemand()
        try await AsyncTestWait.waitUntil("router ready after re-enable", timeout: 5) {
            vm.modelRouterRuntime?.isBackendReady(backend.id) == true
        }
        vm.syncAllActiveUIState()
        XCTAssertTrue(vm.makeComposerProps(tabID: tabID).isGlobalModelRouterControllingFreshTask)
        XCTAssertNil(vm.ui.statusPills.snapshot.usagePill)

        session.pendingFileAttachments = [
            .init(source: .localFile(path: "/tmp/attachment.txt"), title: "attachment.txt", fileName: "attachment.txt")
        ]
        vm.updateBindingsFromSession(session)
        XCTAssertFalse(vm.makeComposerProps(tabID: tabID).isGlobalModelRouterControllingFreshTask)
        XCTAssertEqual(
            vm.ui.statusPills.snapshot.usagePill,
            AgentUsagePillInput(target: .claude, antigravityGroup: nil)
        )

        session.pendingFileAttachments = []
        vm.updateBindingsFromSession(session)
        XCTAssertTrue(vm.makeComposerProps(tabID: tabID).isGlobalModelRouterControllingFreshTask)
        XCTAssertNil(vm.ui.statusPills.snapshot.usagePill)
    }

    private func makeDeterministicUsagePillPromptManager(
        claudeConnected: Bool,
        antigravityInstalled: Bool
    ) -> (PromptViewModel, APISettingsViewModel) {
        let workspaceFiles = WorkspaceFilesViewModel()
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { antigravityInstalled },
            antigravityCLIInstalledProvider: { antigravityInstalled },
            devinRuntimeInstalledProvider: { false }
        )
        api.isClaudeCodeConnected = claudeConnected
        api.setContextBuilderProviderVerified(.claudeCode, verified: claudeConnected)
        api.refreshDirectConnectedCLIProviders()
        api.refreshAgentAvailability()
        let prompt = PromptViewModel(
            fileManager: workspaceFiles,
            apiSettingsViewModel: api,
            windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1),
            refreshAvailableModelsOnInit: false
        )
        return (prompt, api)
    }

    func testGlobalRouterOwnsFreshTaskWithSelectedPromptWorkflow() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedWorkflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Worktree Orchestrate",
            template: "$ARGUMENTS"
        )

        let props = viewModel.makeComposerProps(tabID: tabID)

        XCTAssertTrue(props.isGlobalModelRouterControllingFreshTask)
        XCTAssertTrue(props.areModelControlsDisabled)
    }

    func testMissingRouterCredentialPreservesPersistedEnablementIntent() async throws {
        let backend = ComposerRoutingBackend(
            outcome: .selectLast,
            readiness: .needsConfiguration(generation: 1, reason: "Validate a TypeSafe API key.")
        )
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        XCTAssertTrue(store.modelRouterConfiguration().enabled)

        viewModel.handleModelRouterRuntimeChanged()

        XCTAssertTrue(store.modelRouterConfiguration().enabled)
        XCTAssertTrue(viewModel.modelRouterPillProps().isOn)
        XCTAssertTrue(viewModel.modelRouterPillProps().isAvailable)
        XCTAssertNotNil(viewModel.modelRouterPillProps().disabledReason)
    }

    func testMissingRouterCredentialUsesCurrentSelectionWithoutClearingIntent() async throws {
        let backend = ComposerRoutingBackend(
            outcome: .selectLast,
            readiness: .needsConfiguration(generation: 1, reason: "Validate a TypeSafe API key.")
        )
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Implement a parser")

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: "Implement a parser",
            claim: claim,
            session: session,
            destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        XCTAssertTrue(store.modelRouterConfiguration().enabled)
    }

    func testMissingRouterCredentialLeavesSubagentRoleDefaultInControl() async throws {
        let backend = ComposerRoutingBackend(
            outcome: .selectLast,
            readiness: .needsConfiguration(generation: 1, reason: "Validate a TypeSafe API key.")
        )
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)

        let routed = try await viewModel.routeSubagentTargetIfEnabled(task: "Explore the parser", surface: .general)
        XCTAssertNil(routed)
        XCTAssertTrue(store.modelRouterConfiguration().enabled)
    }

    func testFakeReadyRouterCommitsSelectedExecutableTargetAtSubmitBoundary() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast)
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeSonnet.rawValue
        let baseline = AgentRoutingExecutableTarget(
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedReasoningEffortRaw,
            modelParameters: session.acpModelParameterSelections
        )
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Implement a parser")
        XCTAssertNil(viewModel.modelRouterPillProps().routedModelDisplayName)

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: "Implement a parser",
            claim: claim,
            session: session,
            destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        let selected = AgentRoutingExecutableTarget(
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedReasoningEffortRaw,
            modelParameters: session.acpModelParameterSelections
        )
        XCTAssertNotEqual(selected, baseline)
        let audit = try XCTUnwrap(session.automationTurnAudit.last?.router)
        XCTAssertEqual(audit.decision, .selected)
        XCTAssertEqual(audit.chosenModelRaw, selected.modelRaw)
        XCTAssertTrue(store.modelRouterConfiguration().enabled)
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) \(ClaudeCodeEffortLevel.parse(session.selectedClaudeEffortRaw)?.displayName ?? String())"
        )

        // Claude keeps its manual effort separately from the Codex-oriented selection field.
        session.selectedReasoningEffortRaw = nil
        session.selectedClaudeEffortRaw = ClaudeCodeEffortLevel.high.rawValue
        viewModel.ui.statusPills.update(viewModel.makeStatusPillsSnapshot())
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) High"
        )

        viewModel.selectedModelRaw = baseline.modelRaw
        XCTAssertEqual(session.selectedModelRaw, baseline.modelRaw)
        XCTAssertNil(viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName)
        viewModel.selectedModelRaw = selected.modelRaw
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) \(ClaudeCodeEffortLevel.parse(session.selectedClaudeEffortRaw)?.displayName ?? String())"
        )
        session.appendAutomationAudit(AgentAutomationTurnAudit(
            turnID: UUID(),
            createdAt: Date(),
            router: .init(configured: true, eligible: true, judgmentRequested: true, decision: .fallback),
            autoEffort: .init(configured: false, eligible: false, judgmentRequested: false, decision: .disabled),
            acceptedProviderRaw: session.selectedAgent.rawValue,
            acceptedModelRaw: session.selectedModelRaw,
            acceptedEffortRaw: session.selectedReasoningEffortRaw
        ))
        viewModel.ui.statusPills.update(viewModel.makeStatusPillsSnapshot())
        XCTAssertNil(viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName)
    }

    func testCodexEffortSelectionRefreshesRoutedModelPillWithoutManualSync() async throws {
        let (viewModel, store) = try await makeRoutingViewModel(backend: ComposerRoutingBackend(outcome: .selectLast))
        store.setAutoEffortEnabled(false)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        viewModel.selectedAgent = .codexExec
        viewModel.selectedModelRaw = "gpt-6.1-sol"
        viewModel.selectReasoningEffort(.high)
        session.appendAutomationAudit(AgentAutomationTurnAudit(
            turnID: UUID(),
            createdAt: Date(),
            router: .init(
                configured: true, eligible: true, judgmentRequested: true, decision: .selected,
                chosenModelRaw: session.selectedModelRaw, chosenEffortRaw: "high"
            ),
            autoEffort: .init(configured: false, eligible: false, judgmentRequested: false, decision: .disabled),
            acceptedProviderRaw: session.selectedAgent.rawValue,
            acceptedModelRaw: session.selectedModelRaw,
            acceptedEffortRaw: "high"
        ))
        viewModel.ui.statusPills.update(viewModel.makeStatusPillsSnapshot())
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) High"
        )

        // Exercise the same action as the effort picker, without manually publishing status pills.
        viewModel.selectReasoningEffort(.low)
        XCTAssertEqual(session.selectedReasoningEffortRaw, "low")
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) Low"
        )

        store.setAutoEffortEnabled(true)
        viewModel.selectReasoningEffort(.high)
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            viewModel.selectedModelDisplayName,
            "Auto Effort hides the manual fallback effort"
        )
        store.setAutoEffortEnabled(false)
        viewModel.selectReasoningEffort(.low)
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) Low"
        )
    }

    func testFakeRouterAbstentionSubmitsWithCurrentSelection() async throws {
        let backend = ComposerRoutingBackend(outcome: .abstain)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeSonnet.rawValue
        let baseline = (session.selectedAgent, session.selectedModelRaw, session.selectedReasoningEffortRaw, session.acpModelParameterSelections)
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Investigate a race")

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: "Investigate a race",
            claim: claim,
            session: session,
            destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(session.selectedAgent, baseline.0)
        XCTAssertEqual(session.selectedModelRaw, baseline.1)
        XCTAssertEqual(session.selectedReasoningEffortRaw, baseline.2)
        XCTAssertEqual(session.acpModelParameterSelections, baseline.3)
        XCTAssertNil(viewModel.modelRouterPillProps().routedModelDisplayName)
    }

    func testLowConfidenceModelRouteKeepsCurrentSelection() async throws {
        let backend = ComposerRoutingBackend(outcome: .lowConfidenceLast)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeSonnet.rawValue
        let baseline = (session.selectedAgent, session.selectedModelRaw)
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Investigate a race")

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: "Investigate a race",
            claim: claim,
            session: session,
            destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(session.selectedAgent, baseline.0)
        XCTAssertEqual(session.selectedModelRaw, baseline.1)
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route"], "A low-confidence model pick must not proceed to effort routing")
        let offered = try XCTUnwrap(requests.first).question.choices.map(\.description)
        let weakModels = ["model: gpt-6-luna", "model: gpt-5.6-terra", "model: haiku", "model: sonnet"]
        let offersWeakModel = offered.contains { description in weakModels.contains { description.contains($0) } }
        XCTAssertFalse(offersWeakModel, "Primary sessions must not offer light or balanced models")
    }

    func testLongComposerTaskStillRoutesOnMaskedExcerpt() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        let text = "Implement a parser. password=private123 "
            + String(repeating: "background detail ", count: 300)
            + " Finally, add regression tests. token=lastsecret"
        let claim = try routingClaim(viewModel: viewModel, session: session, text: text)

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: text, claim: claim, session: session, destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route", "effort_route"])
        XCTAssertEqual(requests.first?.textContext, requests.last?.textContext)
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("Implement a parser") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("add regression tests") })
        XCTAssertTrue(requests.allSatisfy { !$0.textContext.contains("private123") && !$0.textContext.contains("lastsecret") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.count <= AgentTaskRoutingTaskExcerpt.maximumCharacters })
        XCTAssertEqual(session.transcript.turns.first?.request?.text, text)
    }

    func testLongSubagentTaskStillRoutesOnBoundedExcerpt() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let task = "Investigate a concurrency bug. "
            + String(repeating: "background context ", count: 300)
            + " Finally, review the cancellation path."

        let selected = try await viewModel.routeSubagentTargetIfEnabled(task: task, surface: .general)

        XCTAssertNotNil(selected)
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route", "effort_route"])
        XCTAssertTrue(requests.allSatisfy { $0.question.instructions.contains("delegated subagent session") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("concurrency bug") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("cancellation path") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext != task })
    }

    func testEffortAbstentionKeepsJevSelectedModelWithProviderDefaultEffort() async throws {
        let backend = ComposerRoutingBackend(outcome: .abstainEffort)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)

        let selected = try await viewModel.routeSubagentTargetIfEnabled(
            task: "Implement parser and tests", surface: .general
        )

        XCTAssertNotNil(selected)
        XCTAssertNil(selected?.reasoningEffortRaw)
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route", "effort_route"])
    }

    func testModelAbstentionLeavesSubagentRoleDefaultInControl() async throws {
        let backend = ComposerRoutingBackend(outcome: .abstain)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let selected = try await viewModel.routeSubagentTargetIfEnabled(
            task: "Implement parser and tests", surface: .general
        )
        XCTAssertNil(selected)
    }

    func testGlobalRouterRoutesSubagentRequestWithScopeGuidanceAndTargetIdentity() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast)
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        XCTAssertTrue(store.setModelRouterCustomInstructions("Prefer Claude Opus for execution."))

        let selected = try await viewModel.routeSubagentTargetIfEnabled(
            task: "Implement the parser and tests",
            surface: .general
        )

        XCTAssertNotNil(selected)
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route", "effort_route"])
        XCTAssertTrue(requests.allSatisfy { $0.question.instructions.contains("delegated subagent session") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("HIGHEST-PRIORITY USER ROUTING DIRECTIVE:\nPrefer Claude Opus for execution.") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("Implement the parser and tests") })
        XCTAssertTrue(requests.allSatisfy { $0.question.choices.allSatisfy { !$0.description.isEmpty } })
    }

    func testRoutingFixtureWaitsForDelayedInitialReadiness() async throws {
        let readinessGate = TestReleaseFence(name: "composer initial readiness")
        let backend = StagedCancellationRoutingBackend(readinessGate: readinessGate)
        var fixtureReady = false
        let setupTask = Task { @MainActor in
            _ = try await makeRoutingViewModel(backend: backend)
            fixtureReady = true
        }
        defer {
            readinessGate.release()
            setupTask.cancel()
        }
        guard await readinessGate.waitUntilEntered(timeout: 5) else { return }
        XCTAssertFalse(fixtureReady, "Fixture must not permit routing before readiness publication")
        readinessGate.release()
        try await AsyncTestWait.waitUntil("composer fixture ready after publication", timeout: 5) {
            fixtureReady
        }
        try await setupTask.value
        let requestCount = await backend.requestCount
        XCTAssertEqual(requestCount, 0)
    }

    func testCancellationAfterModelSelectionDoesNotStartEffortRouting() async throws {
        let backend = StagedCancellationRoutingBackend()
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        var routingResult: Result<AgentRoutingExecutableTarget?, Error>?
        let routingTask = Task { @MainActor in
            do {
                let target = try await viewModel.routeSubagentTargetIfEnabled(
                    task: "Review the concurrency boundary",
                    surface: .general
                )
                routingResult = .success(target)
            } catch {
                routingResult = .failure(error)
            }
        }
        defer {
            routingTask.cancel()
            Task { await backend.cancelPendingStage() }
        }
        try await AsyncTestWait.waitUntil("cancellation test model stage started", timeout: 5) {
            await backend.requestCount == 1
        }

        routingTask.cancel()
        await backend.completeFirstStageSelection()

        try await AsyncTestWait.waitUntil("cancelled routing task completed", timeout: 5) {
            routingResult != nil
        }
        do {
            _ = try XCTUnwrap(routingResult).get()
            XCTFail("Cancelled routing must not produce a target")
        } catch AgentModeViewModel.GlobalModelRoutingError.cancelled {
            // Expected.
        }
        let requestCount = await backend.requestCount
        XCTAssertEqual(requestCount, 1)
    }

    func testRouterToggleKeepsOwnedFirstSendButRejectsChangedDestination() async throws {
        for destinationChanged in [true, false] {
            let backend = SuspendedComposerRoutingBackend()
            let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
            addTeardownBlock { await backend.completeLateSelection() }
            let tabID = UUID()
            viewModel.test_setCurrentTabIDOverride(tabID)
            let session = viewModel.session(for: tabID)
            session.selectedAgent = .claudeCode
            session.selectedModelRaw = AgentModel.claudeSonnet.rawValue
            let text = "Investigate a race"
            let claim = try routingClaim(viewModel: viewModel, session: session, text: text)
            let send = Task { @MainActor in
                await viewModel.submitUserTurnAfterFreshTaskRouting(text: text, claim: claim, session: session, destinationTabID: tabID)
            }
            defer { send.cancel() }
            try await AsyncTestWait.waitUntil("first send entered the router") { await backend.hasStarted }
            if destinationChanged { session.providerSessionID = "existing-conversation" }
            viewModel.toggleGlobalModelRouter()
            await backend.completeLateSelection()
            let result = await send.value
            if destinationChanged {
                guard case .blocked = result else { return XCTFail("A resumed conversation cannot claim the first send") }
                XCTAssertFalse(session.items.contains { $0.kind == .user })
            } else {
                XCTAssertEqual(result, .submitted)
                XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), [text])
                let audit = try XCTUnwrap(session.automationTurnAudit.last?.router)
                XCTAssertEqual(audit.decision, .fallback)
                XCTAssertTrue(audit.fallbackApplied)
                XCTAssertNil(audit.chosenModelRaw)
                XCTAssertNil(audit.usageBalancingProviderRaw)
            }
            XCTAssertEqual(session.selectedAgent, .claudeCode)
            XCTAssertEqual(session.selectedModelRaw, AgentModel.claudeSonnet.rawValue)
        }
    }

    func testNewDestinationOwnsVisibleCancelAndRejectsSecondSubmit() async throws {
        let backend = SuspendedComposerRoutingBackend()
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        addTeardownBlock { await backend.completeLateSelection() }
        let sourceTabID = UUID()
        let destinationTabID = UUID()
        viewModel.test_setCurrentTabIDOverride(sourceTabID)
        let sourceSession = viewModel.session(for: sourceTabID)
        let claim = try routingClaim(viewModel: viewModel, session: sourceSession, text: "Route this task")
        // Production creation returns an already-bound destination. Keep this routing-only fake
        // on that contract rather than waiting forever for a request its unbound writer refuses.
        let destinationSession = viewModel.session(for: destinationTabID)
        try installRestoredRoutingWriter(viewModel: viewModel, session: destinationSession)
        let secondTarget = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: destinationTabID, session: destinationSession))

        let execution = Task { @MainActor in
            await viewModel.executeComposerSubmitAttempt(
                text: "Route this task",
                claim: claim,
                createAndActivateSessionTab: {
                    viewModel.test_setCurrentTabIDOverride(destinationTabID)
                    return destinationTabID
                }
            )
        }
        try await AsyncTestWait.waitUntil("bound destination routing started") { await backend.hasStarted }

        XCTAssertTrue(viewModel.makeComposerProps(tabID: destinationTabID).isRoutingFreshTask)
        XCTAssertNil(viewModel.makeComposerSubmitTarget(tabID: destinationTabID, session: destinationSession))
        // A render-time target captured before the alias must also fail at authoritative claim.
        let secondAttempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: secondTarget,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: "second"
        )
        guard case let .rejected(.activeAttemptExists(activeAttemptID)) = viewModel.claimComposerSubmitAttempt(
            secondAttempt,
            requireActiveTabOwnership: false
        ) else {
            return XCTFail("The visible destination must share exact route ownership")
        }
        XCTAssertEqual(activeAttemptID, claim.attempt.id)

        await viewModel.cancelFreshTaskRouting(tabID: destinationTabID)
        guard case .blocked = await execution.value else {
            return XCTFail("Visible destination cancellation must block the pending send")
        }
        XCTAssertFalse(viewModel.makeComposerProps(tabID: destinationTabID).isRoutingFreshTask)
        XCTAssertTrue(sourceSession.items.isEmpty)
        XCTAssertTrue(destinationSession.items.isEmpty)

        await backend.completeLateSelection()
        await Task.yield()
        XCTAssertTrue(sourceSession.items.isEmpty)
        XCTAssertTrue(destinationSession.items.isEmpty)
    }

    func testUsageBalancingRoutesFreshComposerAndSubagentWithoutJev() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, readiness: .needsConfiguration(generation: 1, reason: "No key"))
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        await viewModel.modelRouterRuntime?.reconcileDemand()
        store.setModelRouterEnabled(false)
        store.setModelRouterProvider(nil, scope: .primarySession)
        store.setUsageBalancingEnabled(true)
        XCTAssertTrue(store.setModelRouterCustomInstructions("Prefer Claude for execution"))
        let advisor = AgentUsageBalancer()
        viewModel.modelRouterRuntime?.usageBalancer = advisor
        let now = Date(), reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(18000))
        for (provider, used) in [(AgentProviderKind.codexExec, 95), (.claudeCode, 10)] {
            let value = try ClaudeAccountUsageMapper.snapshot(data: Data("{\"five_hour\":{\"utilization\":\(used),\"resets_at\":\"\(reset)\"}}".utf8), account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"), observedAt: now)
            advisor.update(value, provider: provider.rawValue)
        }
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        let baseline = viewModel.executableTarget(for: session)
        let peer = try XCTUnwrap(viewModel.localUsageDecision(basedOn: baseline, scope: .primarySession, surface: .general))
        XCTAssertEqual(peer.candidate.target.agentRaw, AgentProviderKind.claudeCode.rawValue)
        XCTAssertTrue(viewModel.makeStatusPillsSnapshot().modelRouter.usageBalancing)
        XCTAssertFalse(viewModel.makeComposerProps(tabID: tabID).areModelControlsDisabled)
        let subagent = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless, baseline: baseline)
        XCTAssertEqual(subagent?.agentRaw, AgentProviderKind.claudeCode.rawValue)
        let pinned = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless, baseline: baseline, allowUsageBalance: false)
        XCTAssertNil(pinned)
        store.setModelRouterEnabled(true) // Configured but unavailable Jev must remain visible in the audit.
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Implement parser")
        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(text: "Implement parser", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(session.selectedAgent, .claudeCode)
        let audit = try XCTUnwrap(session.automationTurnAudit.last?.router)
        XCTAssertTrue(audit.configured)
        XCTAssertEqual(audit.decision, .unavailable)
        XCTAssertFalse(audit.judgmentRequested)
        XCTAssertNotNil(audit.usageBalancingReason)
        XCTAssertEqual(audit.usageBalancingProviderRaw, AgentProviderKind.claudeCode.rawValue)
        XCTAssertFalse(AgentTaskRoutingCandidateBuilder.isPaidFast(viewModel.executableTarget(for: session)))
        XCTAssertFalse(viewModel.freshTaskRoutingEligibility(session: session, text: "Follow up"))
        store.setUsageBalancingEnabled(false)
        XCTAssertNil(viewModel.localUsageDecision(basedOn: baseline, scope: .primarySession, surface: .general), "Disabled balancing keeps the starting model")
        let requests = await backend.requests
        XCTAssertTrue(requests.isEmpty, "Independent balancing must not request Jev or require a credential")
    }

    func testUsageBalancingKeepsSavedProviderForPrimaryAndSubagent() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, readiness: .needsConfiguration(generation: 1, reason: "No key"))
        let controller = ComposerRoutingCodexController()
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend, codexController: controller)
        store.setModelRouterProvider(.codexExec, scope: .primarySession)
        store.setModelRouterProvider(.codexExec, scope: .subagent)
        store.setUsageBalancingEnabled(true)
        let advisor = AgentUsageBalancer()
        viewModel.modelRouterRuntime?.usageBalancer = advisor
        let now = Date(), reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(18000))
        for (provider, used) in [(AgentProviderKind.codexExec, 95), (.claudeCode, 10)] {
            let value = try ClaudeAccountUsageMapper.snapshot(data: Data("{\"five_hour\":{\"utilization\":\(used),\"resets_at\":\"\(reset)\"}}".utf8), account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"), observedAt: now)
            advisor.update(value, provider: provider.rawValue)
        }
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        try installRestoredRoutingWriter(viewModel: viewModel, session: session)
        let baseline = viewModel.executableTarget(for: session)
        XCTAssertNil(viewModel.localUsageDecision(basedOn: baseline, scope: .primarySession, surface: .general))
        let child = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless, baseline: baseline)
        XCTAssertNil(child)
        store.setModelRouterProvider(nil, scope: .subagent)
        let unrestrictedChild = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless, baseline: baseline)
        XCTAssertEqual(unrestrictedChild?.agentRaw, "claudeCode", "Clearing the child preference must not clear the primary preference")
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Implement parser")
        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(text: "Implement parser", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(session.selectedAgent, .codexExec)
        XCTAssertNil(session.automationTurnAudit.last?.router.usageBalancingReason)
        try await AsyncTestWait.waitUntil("manual Codex turn dispatched or rejected", timeout: 5) {
            !controller.submittedModels.isEmpty || session.items.contains { $0.kind == .error }
        }
        XCTAssertEqual(controller.submittedModels, ["gpt-6.1-sol"], session.items.map(\.text).joined(separator: "\n"))
        let requests = await backend.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testUsageBalancedAuditCannotDispatchAfterModelOrProviderChange() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, readiness: .needsConfiguration(generation: 1, reason: "No key"))
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        await viewModel.modelRouterRuntime?.reconcileDemand()
        store.setModelRouterEnabled(false)
        store.setModelRouterProvider(nil, scope: .primarySession)
        store.setUsageBalancingEnabled(true)
        store.setAutoEffortEnabled(true)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Implement parser")
        let staleAudit = AgentAutomationTurnAudit.Feature(
            configured: false,
            eligible: true,
            judgmentRequested: false,
            decision: .selected,
            chosenModelRaw: "claude-opus-5-5-high",
            usageBalancingReason: "usage_balance_evenPace",
            usageBalancingProviderRaw: "claudeCode"
        )
        let result = await viewModel.submitUserTurnAfterAutoEffort(text: "Implement parser", claim: claim, session: session, destinationTabID: tabID, routerAudit: staleAudit)
        guard case .blocked = result else { return XCTFail("A changed balancing target must never silently dispatch") }
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertTrue(session.automationTurnAudit.isEmpty)
        XCTAssertEqual(session.selectedAgent, .codexExec)
        let baseline = viewModel.executableTarget(for: session)
        session.selectedAgent = .claudeCode
        viewModel.restoreUsageStartingTarget(baseline, on: session)
        XCTAssertEqual(viewModel.executableTarget(for: session), baseline)
    }

    func testLocalInputOnlyComposerClaimGivesRetainedQueuedRowPositiveOrigin() async throws {
        let (viewModel, _) = try await makeRoutingViewModel(backend: ComposerRoutingBackend(outcome: .abstain))
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        try installRestoredRoutingWriter(viewModel: viewModel, session: session)
        session.installLocalInputSeed(.init())
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.runState = .running
        session.isMCPInstructionDispatchInProgress = true // fake retained interrupt owner, no transport
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Research only; do not edit.")
        defer { viewModel.releaseComposerSubmitClaim(claim) }
        let result = await viewModel.submitUserTurnAfterAutoEffort(text: "Research only; do not edit.", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)
        let composerRow = try XCTUnwrap(session.items.last(where: { $0.kind == .user }))
        XCTAssertEqual(composerRow.userInputOrigin, .localComposer)
        XCTAssertEqual(session.pendingClaudeSteeringInstructions.count, 1)
        XCTAssertEqual(session.test_unsettledLocalComposerCandidateCount, 0)
        // Legacy shared default is deliberately still true for unrelated admission policy. It is
        // not proof of authorship: MCP/API callers never supply the positive composer token.
        XCTAssertEqual(viewModel.submitUserTurn(text: "MCP-origin instruction", tabID: tabID), .submitted)
        XCTAssertNil(session.items.last(where: { $0.kind == .user })?.userInputOrigin)
        session.agentTask?.cancel()
        session.saveDebounceTask?.cancel()
        session.derivedTranscriptRefreshTask?.cancel()
    }

    /// The queued-interrupt settle must outlive reply finalization: when `endActiveAssistantSegment`
    /// runs its flag-only batch after the input settled, the retained record stays offerable.
    func testLocalComposerQueuedInterruptOriginSurvivesReplyFinalizationBatch() async throws {
        let (viewModel, _) = try await makeRoutingViewModel(backend: ComposerRoutingBackend(outcome: .abstain))
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        try installRestoredRoutingWriter(viewModel: viewModel, session: session)
        session.installLocalInputSeed(.init())
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.runState = .running
        session.isMCPInstructionDispatchInProgress = true // fake retained interrupt owner, no transport
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "W1")
        defer { viewModel.releaseComposerSubmitClaim(claim) }
        let result = await viewModel.submitUserTurnAfterAutoEffort(text: "W1", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)

        let composerRow = try XCTUnwrap(session.items.last(where: { $0.kind == .user }))
        XCTAssertEqual(composerRow.userInputOrigin, .localComposer)
        XCTAssertTrue(session.localInputIndex.records.contains { $0.itemID == composerRow.id })
        let epoch = session.localInputIndex.epoch
        let producedThrough = session.localInputIndex.producedThrough

        // The reply arrives and streams; its finalization touches no tracked membership or content.
        var reply = AgentChatItem.assistant("W1 sent", sequenceIndex: session.nextSequenceIndex)
        reply.isStreaming = true
        session.appendItem(reply)
        viewModel.streamRuntime.endActiveAssistantSegment(session)

        XCTAssertEqual(
            session.localInputIndex.epoch,
            epoch,
            "flag-only reply finalization must not rotate the local-input epoch"
        )
        XCTAssertEqual(session.localInputIndex.producedThrough, producedThrough)
        let snapshot = try XCTUnwrap(session.localInputIndex.snapshot)
        XCTAssertTrue(snapshot.records.contains { $0.itemID == composerRow.id && $0.content?.text != nil })

        session.agentTask?.cancel()
        session.saveDebounceTask?.cancel()
        session.derivedTranscriptRefreshTask?.cancel()
    }

    func testDecisionsAdapterStagesPrimaryAndSubagentThroughSameBackend() async throws {
        for primary in [false, true] {
            let client = ComposerDecisionsClient()
            let credentials = OpenAIDecisionsRouterCredentialService(secureKeys: SecureKeysService(secureStorage: TestSecureStorageBackend()), decide: { try await client.judge($0, key: $1) })
            let saved = await credentials.validateAndSave("synthetic-test-key", operationID: UUID())
            guard case .saved = saved else { return XCTFail("Synthetic validation failed") }
            let jev = ComposerRoutingBackend(outcome: .selectLast, id: .jev)
            let (viewModel, store) = try await makeRoutingViewModel(backend: OpenAIDecisionsDecisionService(credentialService: credentials), otherBackends: [jev])
            await viewModel.modelRouterRuntime?.reconcileDemand()
            store.setModelRouterCustomInstructions("Prefer reliable choices")
            // This test exercises the two-stage service transaction, not provider ordering.
            // Keep the primary send on the fixture's non-Codex execution path.
            store.setModelRouterProvider(.claudeCode, scope: .primarySession)
            store.setModelRouterProvider(.claudeCode, scope: .subagent)
            await viewModel.modelRouterRuntime?.reconcileDemand()
            let text = "Implement parser and tests"
            if primary {
                let tabID = UUID()
                viewModel.test_setCurrentTabIDOverride(tabID)
                let session = viewModel.session(for: tabID)
                let claim = try routingClaim(viewModel: viewModel, session: session, text: text)
                let result = await viewModel.submitUserTurnAfterFreshTaskRouting(text: text, claim: claim, session: session, destinationTabID: tabID)
                XCTAssertEqual(result, .submitted)
            } else {
                let selected = try await viewModel.routeSubagentTargetIfEnabled(task: text, surface: .general)
                XCTAssertNotNil(selected)
            }
            let requests = await client.requests.filter { $0.questions[0].name != "credential_access" }
            XCTAssertEqual(requests.map { $0.questions[0].name }, ["model_route", "effort_route"])
            XCTAssertEqual(requests.first?.input, requests.last?.input)
            XCTAssertTrue(requests.allSatisfy { $0.input == "HIGHEST-PRIORITY USER ROUTING DIRECTIVE:\nPrefer reliable choices\n\nTASK:\n\(text)" })
            let jevRequests = await jev.requests
            XCTAssertTrue(jevRequests.isEmpty)
            await viewModel.modelRouterRuntime?.teardown()
        }
    }

    func testDecisionsStageFallbacksDoNotUseOtherBackendOrInvalidateKey() async throws {
        for failureStage in ["model_route", "effort_route"] {
            let client = ComposerDecisionsClient(failureStage: failureStage)
            let credentials = OpenAIDecisionsRouterCredentialService(secureKeys: SecureKeysService(secureStorage: TestSecureStorageBackend()), decide: { try await client.judge($0, key: $1) })
            _ = await credentials.validateAndSave("synthetic-test-key", operationID: UUID())
            let before = await credentials.readinessSnapshot()
            let jev = ComposerRoutingBackend(outcome: .selectLast, id: .jev)
            let (viewModel, _) = try await makeRoutingViewModel(backend: OpenAIDecisionsDecisionService(credentialService: credentials), otherBackends: [jev])
            await viewModel.modelRouterRuntime?.reconcileDemand()
            let selected = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .general)
            if failureStage == "model_route" { XCTAssertNil(selected) }
            else { XCTAssertNotNil(selected)
                XCTAssertNil(selected?.reasoningEffortRaw)
            }
            let after = await credentials.readinessSnapshot()
            XCTAssertEqual(after, before)
            let jevRequests = await jev.requests
            XCTAssertTrue(jevRequests.isEmpty)
            await viewModel.modelRouterRuntime?.teardown()
        }
    }

    func testDecisionsRejectedSubmissionRestoresCompleteNormalizedTarget() async throws {
        let client = ComposerDecisionsClient(selectCodexModel: true)
        let credentials = OpenAIDecisionsRouterCredentialService(secureKeys: SecureKeysService(secureStorage: TestSecureStorageBackend()), decide: { try await client.judge($0, key: $1) })
        _ = await credentials.validateAndSave("synthetic-test-key", operationID: UUID())
        let (viewModel, store) = try await makeRoutingViewModel(backend: OpenAIDecisionsDecisionService(credentialService: credentials))
        store.setModelRouterProvider(.codexExec, scope: .primarySession)
        await viewModel.modelRouterRuntime?.reconcileDemand()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeSonnet.rawValue
        session.selectedReasoningEffortRaw = "high"
        session.acpModelParameterSelections = [
            .init(providerID: .openCode, baseModelRaw: "fixture", kind: .speed, configID: "tier", valueRaw: "fast"),
            .init(providerID: .openCode, baseModelRaw: "fixture", kind: .thinking, configID: "effort", valueRaw: "low")
        ]
        let baseline = AgentRoutingExecutableTarget(agentRaw: session.selectedAgent.rawValue, modelRaw: session.selectedModelRaw, reasoningEffortRaw: session.selectedReasoningEffortRaw, modelParameters: session.acpModelParameterSelections)
        let text = "Implement parser and tests"
        let claim = try routingClaim(viewModel: viewModel, session: session, text: text)
        // A local in-process provider-send fence rejects only after routing applies Codex.
        let token = CodexManagedSessionFence.shared.beginLogout()
        defer { CodexManagedSessionFence.shared.finishLogout(token: token, succeeded: false) }
        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(text: text, claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .blocked(message: CodexManagedSessionFence.blockedMessage))
        let restored = AgentRoutingExecutableTarget(agentRaw: session.selectedAgent.rawValue, modelRaw: session.selectedModelRaw, reasoningEffortRaw: session.selectedReasoningEffortRaw, modelParameters: session.acpModelParameterSelections)
        XCTAssertEqual(restored, baseline)
        XCTAssertTrue(session.transcript.turns.isEmpty)
        await viewModel.modelRouterRuntime?.teardown()
    }

    func testCancelledEffortAfterUsageBalancingDoesNotReturnFallbackTarget() async throws {
        let backend = ComposerRoutingBackend(outcome: .cancelEffort)
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        store.setUsageBalancingEnabled(true)
        let advisor = AgentUsageBalancer()
        viewModel.modelRouterRuntime?.usageBalancer = advisor
        let now = Date()
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(18000))
        for (provider, used) in [(AgentProviderKind.claudeCode, 95), (.codexExec, 10)] {
            let data = try JSONSerialization.data(withJSONObject: ["five_hour": ["utilization": used, "resets_at": reset]])
            let usage = try ClaudeAccountUsageMapper.snapshot(
                data: data,
                account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"),
                observedAt: now
            )
            advisor.update(usage, provider: provider.rawValue)
        }
        do {
            _ = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless)
            XCTFail("Cancellation must not return the usage-balanced model fallback")
        } catch AgentModeViewModel.GlobalModelRoutingError.cancelled {
            // Expected: a cancelled effort stage must not submit the substituted model.
        }
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route", "effort_route"])
        XCTAssertTrue(
            requests.last?.question.choices.allSatisfy { $0.description.hasPrefix("Provider: codexExec;") } == true,
            "The effort stage must have received the substituted Codex peer"
        )
    }

    func testCriticalUsageOverrideMovesFreshTaskToClaudeWithUnknownCodexAndNoJev() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, readiness: .needsConfiguration(generation: 1, reason: "No key"))
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        store.setModelRouterProvider(nil, scope: .primarySession)
        store.setUsageBalancingEnabled(true)
        store.setUsageBalancingOverride(true)
        let advisor = AgentUsageBalancer()
        viewModel.modelRouterRuntime?.usageBalancer = advisor
        let now = Date()
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(37 * 3600))
        let claude = try ClaudeAccountUsageMapper.snapshot(
            data: JSONSerialization.data(withJSONObject: ["seven_day": ["utilization": 32, "resets_at": reset]]),
            account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"),
            observedAt: now
        )
        advisor.update(claude, provider: AgentProviderKind.claudeCode.rawValue)
        advisor.update(nil, provider: AgentProviderKind.codexExec.rawValue)
        let session = viewModel.session(for: UUID())
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        let decision = try XCTUnwrap(viewModel.localUsageDecision(basedOn: viewModel.executableTarget(for: session), scope: .primarySession, surface: .general))
        XCTAssertEqual(decision.candidate.target.agentRaw, AgentProviderKind.claudeCode.rawValue)
        XCTAssertEqual(decision.reason, "usage_override_expiring")
        XCTAssertTrue(AgentUsageBalancer.mainSessionPeerClasses.contains(decision.candidate.usagePeerClass ?? ""), "The main session never drops to Haiku or Sonnet")
        let configuration = store.modelRouterConfiguration()
        let models = try AgentTaskRoutingCandidateBuilder().build(allowedProviders: [.claudeCode, .codexExec], availability: viewModel.modelRouterAvailabilityContext)
        let primary = try XCTUnwrap(advisor.routerOverride(candidates: models, configuration: configuration, scope: .primarySession))
        XCTAssertTrue(primary.candidates.allSatisfy {
            $0.target.agentRaw == AgentProviderKind.claudeCode.rawValue && AgentUsageBalancer.mainSessionPeerClasses.contains($0.usagePeerClass ?? "")
        })
        let subagent = try XCTUnwrap(advisor.routerOverride(candidates: models, configuration: configuration, scope: .subagent))
        XCTAssertGreaterThanOrEqual(subagent.candidates.count, primary.candidates.count, "Subagents keep every Claude tier")
        let unsupportedEffort = AgentRoutingExecutableTarget(
            agentRaw: AgentProviderKind.codexExec.rawValue,
            modelRaw: "gpt-6.1-sol",
            reasoningEffortRaw: "provider-specific",
            modelParameters: []
        )
        XCTAssertNil(viewModel.localUsageDecision(basedOn: unsupportedEffort, scope: .primarySession, surface: .general))
        XCTAssertTrue(viewModel.applyRoutingTarget(decision.candidate, to: session))
        let requests = await backend.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testCriticalUsageOverrideNeverOffersTheOtherProviderToJev() async throws {
        let backend = ComposerRoutingBackend(outcome: .cancelEffort)
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        store.setUsageBalancingEnabled(true)
        store.setUsageBalancingOverride(true)
        let advisor = AgentUsageBalancer()
        viewModel.modelRouterRuntime?.usageBalancer = advisor
        let now = Date()
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(18000))
        for (provider, used) in [(AgentProviderKind.codexExec, 95), (.claudeCode, 10)] {
            let data = try JSONSerialization.data(withJSONObject: ["five_hour": ["utilization": used, "resets_at": reset]])
            let usage = try ClaudeAccountUsageMapper.snapshot(
                data: data,
                account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"),
                observedAt: now
            )
            advisor.update(usage, provider: provider.rawValue)
        }
        _ = try? await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless)
        let requests = await backend.requests
        XCTAssertFalse(requests.isEmpty)
        XCTAssertTrue(
            requests.flatMap(\.question.choices).allSatisfy { $0.description.hasPrefix("Provider: claudeCode;") },
            "Critical usage must not let Jev pick the other provider"
        )
        store.setUsageBalancingOverride(false)
        XCTAssertFalse(store.modelRouterConfiguration().usageBalancing.overridesRouter)
    }

    func testStaleRouterAndUsagePeerCandidatesCannotMutateSelection() async throws {
        let (viewModel, _) = try await makeRoutingViewModel(backend: ComposerRoutingBackend(outcome: .selectLast))
        let builder = AgentTaskRoutingCandidateBuilder()
        let snapshot = builder.capture(allowedProviders: [.claudeCode, .codexExec], availability: viewModel.modelRouterAvailabilityContext)
        let candidate = try XCTUnwrap(try builder.build(snapshot: snapshot).first)
        XCTAssertTrue(snapshot.contains(candidate.target))
        let session = viewModel.session(for: UUID())
        let before = viewModel.executableTarget(for: session)
        let staleCatalog = RoutingExecutionMetadataSnapshot.Scope(
            surface: snapshot.scope.surface,
            availability: snapshot.scope.availability,
            allowedProviders: snapshot.scope.allowedProviders,
            catalogRevision: snapshot.scope.catalogRevision + "-stale"
        )
        let staleAvailability = RoutingExecutionMetadataSnapshot.Scope(
            surface: snapshot.scope.surface,
            availability: .init(claudeCodeAvailable: false, codexAvailable: false, openCodeAvailable: false),
            allowedProviders: snapshot.scope.allowedProviders,
            catalogRevision: snapshot.scope.catalogRevision
        )
        for (scope, profile) in [(staleCatalog, candidate.profileIdentity), (staleAvailability, candidate.profileIdentity), (snapshot.scope, "stale-profile")] {
            let stale = AgentTaskRoutingCandidateBuilder.Candidate(
                opaqueKey: candidate.opaqueKey,
                utilityTier: candidate.utilityTier,
                target: candidate.target,
                descriptor: candidate.descriptor,
                snapshotScope: scope,
                profileIdentity: profile,
                usagePeerClass: candidate.usagePeerClass,
                usageModelAliases: candidate.usageModelAliases
            )
            XCTAssertFalse(viewModel.applyRoutingTarget(stale, to: session))
            XCTAssertEqual(viewModel.executableTarget(for: session), before)
        }
    }

    private func makeRoutingViewModel(
        backend: any DecisionService,
        otherBackends: [any DecisionService] = [],
        codexController: (any CodexSessionControlling)? = nil
    ) async throws -> (AgentModeViewModel, GlobalSettingsStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "AgentComposer.router.\(UUID())"))
        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        )
        store.enableModelRouterWithCurrentPolicy(
            backendID: backend.id,
            roles: Set(AgentModelCatalog.TaskLabelKind.allCases),
            providers: [.claudeCode, .codexExec]
        )
        // Keep ordinary submissions on the fixture's non-Codex execution path;
        // tests covering a Codex preference supply a recording controller explicitly.
        store.setModelRouterProvider(.claudeCode, scope: .primarySession)
        let runtime = try AgentTaskRouterRuntime(registrations: [.init(service: backend)] + otherBackends.map { .init(service: $0) }, demandSource: store)
        addTeardownBlock { await runtime.teardown() }
        let viewModel = AgentModeViewModel(
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                if let codexController { return codexController }
                preconditionFailure("Routing transaction test must not start Codex")
            },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "test terminal") }
        )
        addTeardownBlock { @MainActor in
            for session in viewModel.sessions.values {
                await viewModel.test_codexCoordinator.shutdownCodexSession(session)
                session.saveDebounceTask?.cancel()
            }
        }
        viewModel.modelRouterSettingsStore = store
        viewModel.modelRouterRuntime = runtime
        await runtime.reconcileDemand()
        try await AsyncTestWait.waitUntil("composer fake router initial readiness", timeout: 5) {
            runtime.backendReadiness(backend.id) != nil
        }
        return (viewModel, store)
    }

    /// These isolated routing fixtures have no workspace manager. Give their restored payload
    /// a real workspace-qualified runtime binding rather than admitting an unscoped presenter.
    private func installRestoredRoutingWriter(
        viewModel: AgentModeViewModel,
        session: AgentModeViewModel.TabSession
    ) throws {
        let sessionID = UUID()
        XCTAssertNil(viewModel.runtimeSessionStore.bindingRejection(sessionID, on: session))
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: UUID()))
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let command = try XCTUnwrap(viewModel.runtimeCommand(sessionID: sessionID))
        XCTAssertTrue(command.writer.session === session)
        XCTAssertTrue(command.isCurrent)
    }

    private func routingClaim(
        viewModel: AgentModeViewModel,
        session: AgentModeViewModel.TabSession,
        text: String
    ) throws -> AgentModeViewModel.AgentComposerSubmitClaim {
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: session.tabID, session: session))
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: text
        )
        guard case let .claimed(claim) = viewModel.claimComposerSubmitAttempt(
            attempt,
            requireActiveTabOwnership: false
        ) else {
            throw NSError(domain: "AgentComposerSubmissionAttemptTests", code: 1)
        }
        return claim
    }
}

/// Synthetic typed fixtures follow contract record Response mapping and acceptance.
private actor ComposerDecisionsClient {
    private(set) var requests: [OpenAIDecisionsWireRequest] = []
    private let failureStage: String?
    private let selectCodexModel: Bool
    init(failureStage: String? = nil, selectCodexModel: Bool = false) {
        self.failureStage = failureStage
        self.selectCodexModel = selectCodexModel
    }

    func judge(_ request: OpenAIDecisionsWireRequest, key: String) throws -> OpenAIDecisionsWireResponse {
        requests.append(request)
        let question = request.questions[0]
        if question.name == failureStage { throw OpenAIDecisionsRoutingClientError.policyUnavailable }
        let selected = if selectCodexModel, question.name == "model_route" {
            try XCTUnwrap(
                question.choices.first { $0.description?.hasPrefix("Provider: \(AgentProviderKind.codexExec.rawValue);") == true },
                "Router must offer an executable Codex model"
            ).value
        } else {
            question.choices.last!.value
        }
        return .init(model: OpenAIDecisionsRouterCredentialService.pinnedModel, answers: [.choice(name: question.name, choice: selected, probabilities: question.choices.map { .init(value: $0.value, probability: $0.value == selected ? 1 : 0) }, confidence: 1)], usage: .init(inputTokens: 10, inputTokensDetails: .init(cachedTokens: 0, cacheWriteTokens: 0), outputTokens: 0, outputTokensDetails: .init(reasoningTokens: 0), totalTokens: 10))
    }
}

private actor ComposerRoutingBackend: DecisionService {
    enum Outcome { case selectLast, preferClaude, abstain, abstainEffort, cancelEffort, lowConfidenceLast }
    nonisolated let id: DecisionServiceID
    nonisolated let displayName: String
    nonisolated let capabilities = DecisionServiceCapabilities.routerTest
    let outcome: Outcome
    let readiness: DecisionReadiness
    private(set) var lastRequest: FiniteChoiceDecisionRequest?
    private(set) var requests: [FiniteChoiceDecisionRequest] = []

    init(
        outcome: Outcome,
        readiness: DecisionReadiness = .ready(generation: 1, policyVersion: "fake-v1"),
        id: DecisionServiceID = .init(rawValue: "composer-fake"),
        displayName: String = "Composer fake"
    ) {
        self.id = id
        self.displayName = displayName
        self.outcome = outcome
        self.readiness = readiness
    }

    func readinessSnapshot() -> DecisionReadiness {
        readiness
    }

    func decide(_ request: FiniteChoiceDecisionRequest) -> DecisionOutcome {
        lastRequest = request
        requests.append(request)
        return switch outcome {
        case .selectLast:
            .selected(opaqueKey: request.question.choices[request.question.choices.count - 1].opaqueKey, evidence: nil)
        case .preferClaude:
            .selected(opaqueKey: request.question.choices.first {
                $0.description.hasPrefix("Provider: claudeCode;")
            }?.opaqueKey ?? request.question.choices.last!.opaqueKey, evidence: nil)
        case .abstain:
            .abstained(reasonCode: "ambiguous", evidence: nil)
        case .lowConfidenceLast:
            .selected(
                opaqueKey: request.question.choices[request.question.choices.count - 1].opaqueKey,
                evidence: .init(
                    acceptancePolicyVersion: "fake-v1", confidence: 0.2, scores: nil, scoreSemantics: nil,
                    probabilities: nil, probabilitySemantics: nil, usage: nil
                )
            )
        case .cancelEffort:
            request.question.name == "effort_route"
                ? .cancelled
                : .selected(opaqueKey: request.question.choices.first {
                    $0.description.contains("model: claude-opus-")
                }?.opaqueKey ?? "missing-claude-opus-fixture", evidence: nil)
        case .abstainEffort:
            request.question.name == "effort_route"
                ? .abstained(reasonCode: "ambiguous effort", evidence: nil)
                : .selected(opaqueKey: request.question.choices[request.question.choices.count - 1].opaqueKey, evidence: nil)
        }
    }
}

private final class ComposerRoutingCodexController: CodexSessionControllerPassiveStubDefaults, @unchecked Sendable {
    struct Submission: Equatable {
        let text: String
        let attachments: [AgentFileAttachment]
        let expectedTurnID: String?
    }

    private let lock = NSLock()
    private var models: [String?] = []
    private var submissions: [Submission] = []
    private let rejectSteerWithSuccessor: Bool

    init(rejectSteerWithSuccessor: Bool = false) {
        self.rejectSteerWithSuccessor = rejectSteerWithSuccessor
    }

    private var active = false
    private let stream = AsyncStream<CodexNativeSessionController.Event>.makeStream()
    var hasActiveThread: Bool {
        lock.withLock { active }
    }

    var events: AsyncStream<CodexNativeSessionController.Event> {
        stream.stream
    }

    var submittedModels: [String?] {
        lock.withLock { models }
    }

    var submittedTurns: [Submission] {
        lock.withLock { submissions }
    }

    func steerUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        expectedTurnID: String
    ) async throws -> CodexTurnSteerReceipt {
        lock.withLock { submissions.append(.init(text: text, attachments: attachments, expectedTurnID: expectedTurnID)) }
        if rejectSteerWithSuccessor {
            throw CodexTurnSteerError.expectedTurnMismatch(
                expectedTurnID: expectedTurnID, actualTurnID: "new-turn",
                failure: .init(method: "turn/steer", code: nil, message: "expected turn mismatch", data: nil)
            )
        }
        return CodexTurnSteerReceipt(acceptedTurnID: expectedTurnID)
    }

    func startOrResume(
        existing _: CodexNativeSessionController.SessionRef?,
        baseInstructions _: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier _: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        lock.withLock { active = true }
        return .init(conversationID: "scope-preference-test", rolloutPath: nil, model: model, reasoningEffort: reasoningEffort)
    }

    func startUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort _: String?,
        serviceTier _: String?
    ) async throws -> CodexTurnStartReceipt {
        lock.withLock {
            models.append(model)
            submissions.append(.init(text: text, attachments: attachments, expectedTurnID: nil))
        }
        return CodexTurnStartReceipt(provisionalSubmissionID: "scope-preference-test")
    }

    func shutdown() async {
        lock.withLock { active = false }
        stream.continuation.finish()
    }
}

private actor SuspendedComposerRoutingBackend: DecisionService {
    nonisolated let id = DecisionServiceID(rawValue: "composer-suspended")
    nonisolated let displayName = "Composer suspended"
    nonisolated let capabilities = DecisionServiceCapabilities.routerTest
    private var request: FiniteChoiceDecisionRequest?
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var completion: CheckedContinuation<DecisionOutcome, Never>?
    var hasStarted: Bool {
        request != nil
    }

    func readinessSnapshot() -> DecisionReadiness {
        .ready(generation: 1, policyVersion: "fake-v1")
    }

    func decide(_ request: FiniteChoiceDecisionRequest) async -> DecisionOutcome {
        self.request = request
        startedWaiters.forEach { $0.resume() }
        startedWaiters.removeAll()
        return await withCheckedContinuation { completion = $0 }
    }

    func waitUntilStarted() async {
        if request != nil {
            return
        }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func completeLateSelection() {
        guard let key = request?.question.choices.first?.opaqueKey else { return }
        completion?.resume(returning: .selected(opaqueKey: key, evidence: nil))
        completion = nil
    }
}

private actor StagedCancellationRoutingBackend: DecisionService {
    nonisolated let id = DecisionServiceID(rawValue: "staged-cancellation")
    nonisolated let displayName = "Staged cancellation"
    nonisolated let capabilities = DecisionServiceCapabilities.routerTest
    private(set) var requestCount = 0
    private var firstRequest: FiniteChoiceDecisionRequest?
    private var firstStageCompletion: CheckedContinuation<DecisionOutcome, Never>?
    private var isClosed = false
    private let readinessGate: TestReleaseFence?

    init(readinessGate: TestReleaseFence? = nil) {
        self.readinessGate = readinessGate
    }

    func readinessSnapshot() async -> DecisionReadiness {
        await readinessGate?.enterAndWait()
        return .ready(generation: 1, policyVersion: "fake-v1")
    }

    func decide(_ request: FiniteChoiceDecisionRequest) async -> DecisionOutcome {
        requestCount += 1
        guard requestCount == 1, !isClosed else { return .cancelled }
        firstRequest = request
        return await withCheckedContinuation { firstStageCompletion = $0 }
    }

    func cancelPendingStage() {
        isClosed = true
        firstStageCompletion?.resume(returning: .cancelled)
        firstStageCompletion = nil
    }

    func completeFirstStageSelection() {
        guard let key = firstRequest?.question.choices.last?.opaqueKey else { return }
        firstStageCompletion?.resume(returning: .selected(opaqueKey: key, evidence: nil))
        firstStageCompletion = nil
    }
}

private extension DecisionServiceCapabilities {
    static let routerTest = Self(
        contextKinds: [.text],
        finiteChoice: .init(
            minimumChoices: 2, maximumChoices: 12, maximumContextBytes: 24 * 1024,
            maximumInstructionsBytes: 16 * 1024, maximumChoiceDescriptionBytes: 8 * 1024,
            maximumAggregateBytes: 128 * 1024
        ),
        evidence: .init(confidence: true, probabilityDistribution: true, usage: true)
    )
}

// MARK: - Slash-command composer suggestions

@MainActor
final class AgentSlashCommandSuggestionsTests: XCTestCase {
    func testClaudeCompactIsDiscoverableAndPrefixFiltered() async {
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        viewModel.selectedAgent = .claudeCode

        let fresh = await viewModel.slashSkillSuggestions(for: "")
        XCTAssertFalse(fresh.contains { $0.relativePath == "compact" })
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "   "
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)
        let emptyConversation = await viewModel.slashSkillSuggestions(for: "comp")
        XCTAssertTrue(emptyConversation.isEmpty)
        session.providerSessionID = "restored-conversation"
        let all = await viewModel.slashSkillSuggestions(for: "")
        XCTAssertEqual(all.first?.relativePath, "compact")
        let filtered = await viewModel.slashSkillSuggestions(for: "comp")
        XCTAssertEqual(filtered.first?.displayName, "/compact")
        let unrelated = await viewModel.slashSkillSuggestions(for: "zz-no-command")
        XCTAssertFalse(unrelated.contains { $0.relativePath == "compact" })
        let explicitSkill = await viewModel.slashSkillSuggestions(for: "skill:compact")
        XCTAssertFalse(explicitSkill.contains { $0.subtitle == "Compact Claude Code conversation context" })
    }

    func testClaudeBuiltinDoesNotLeakIntoOtherProviderMenus() async {
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        for provider: AgentProviderKind in [.codexExec, .claudeCodeGLM, .kimiCode, .customClaudeCompatible, .cursor, .openCode, .grokBuild, .devin, .antigravity] {
            viewModel.selectedAgent = provider
            let suggestions = await viewModel.slashSkillSuggestions(for: "comp")
            XCTAssertFalse(suggestions.contains { $0.subtitle == "Compact Claude Code conversation context" }, provider.rawValue)
        }
    }

    func testActiveClaudeRuntimeCommandsReachMenuButNotOtherProviders() async {
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "restored-conversation"
        session.claudeController = SlashSuggestionRuntime()
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let claude = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertEqual(claude.map(\.relativePath), ["context"])
        session.selectedAgent = .cursor
        let cursor = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertFalse(cursor.contains { $0.relativePath == "context" })
    }

    func testSuspendedRuntimeLookupCannotPublishAfterProviderSwitch() async {
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let started = expectation(description: "runtime command lookup started")
        let runtime = SlashSuggestionRuntime(holdLookup: true, onLookup: { started.fulfill() })
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.claudeController = runtime
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let pending = Task { await viewModel.slashSkillSuggestions(for: "context") }
        await fulfillment(of: [started], timeout: 2)
        session.selectedAgent = .cursor
        await runtime.releaseLookup()
        let stale = await pending.value
        XCTAssertTrue(stale.isEmpty)
    }

    func testAdvertisedCommandsAreMergedAndDeduplicatedWithCompactFallback() {
        let commands: [NativeAgentRuntimeSlashCommand] = [
            .init(name: "context", description: "Show context", argumentHint: "[detail]"),
            .init(name: "compact", description: "Provider compact", argumentHint: ""),
            .init(name: "CONTEXT", description: "Duplicate", argumentHint: "")
        ]
        let all = AgentModeViewModel.claudeSlashCommandSuggestions(for: "", runtimeCommands: commands, canCompact: true)
        XCTAssertEqual(all.map(\.relativePath), ["compact", "context"])
        XCTAssertEqual(all.last?.subtitle, "Show context — [detail]")
        let filtered = AgentModeViewModel.claudeSlashCommandSuggestions(for: " CON ", runtimeCommands: commands, canCompact: true)
        XCTAssertEqual(filtered.map(\.relativePath), ["context"])
    }

    func testExactAdvertisedCommandSurvivesSuggestionLimit() {
        var commands = (0 ..< 80).map {
            NativeAgentRuntimeSlashCommand(name: "context-\($0)", description: "Related command", argumentHint: "")
        }
        commands.append(.init(name: "context", description: "Exact command", argumentHint: ""))
        let native = AgentModeViewModel.claudeSlashCommandSuggestions(for: "context", runtimeCommands: commands, canCompact: true)
        let suggestions = AgentModeViewModel.mergeClaudeSlashSuggestions(native: native, skills: [], query: "context")
        XCTAssertEqual(suggestions.count, 6)
        XCTAssertEqual(suggestions.first?.relativePath, "context")
        XCTAssertEqual(suggestions.count(where: { $0.relativePath == "context" }), 1)
    }

    func testCompactSkillCollisionKeepsNativeCommandAndExplicitSkillSeparate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let commands = root.appendingPathComponent(".claude/commands", isDirectory: true)
        try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try "Local compact instructions".write(to: commands.appendingPathComponent("compact.md"), atomically: true, encoding: .utf8)
        try "---\ndescription: Local context skill\n---\nLocal context instructions".write(to: commands.appendingPathComponent("context.md"), atomically: true, encoding: .utf8)
        let catalog = AgentSkillCatalog(homeDirectoryURL: root.appendingPathComponent("home"))
        let viewModel = makeViewModel(root: root, catalog: catalog)
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        viewModel.selectedAgent = .claudeCode
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "restored-conversation"
        session.claudeController = SlashSuggestionRuntime()
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let suggestions = await viewModel.slashSkillSuggestions(for: "compact")
        XCTAssertEqual(suggestions.map(\.relativePath), ["compact", "skill:compact"])
        XCTAssertTrue(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .claudeCode).isEmpty)
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/skill:compact", agentKind: .claudeCode).first?.definition.name, "compact")
        let explicit = await viewModel.slashSkillSuggestions(for: "skill:compact")
        XCTAssertEqual(explicit.map(\.relativePath), ["skill:compact"])
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .cursor).first?.definition.name, "compact")
        // Deliberate compatibility policy: a local skill shadows even an advertised
        // non-compact built-in. The displayed local row must match actual expansion.
        let context = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertEqual(context.map(\.relativePath), ["context"])
        XCTAssertEqual(context.first?.subtitle, "Local context skill")
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/context", agentKind: .claudeCode).first?.definition.name, "context")
        XCTAssertFalse(context.first?.submitsOnExactEnter ?? true)
        session.selectedAgent = .cursor
        XCTAssertTrue(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .claudeCode).isEmpty)
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .cursor).first?.definition.name, "compact")
    }

    func testLargeRuntimeMenuRetainsLocalSkillAfterDeduplication() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let commands = root.appendingPathComponent(".claude/commands", isDirectory: true)
        try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try "---\ndescription: Local review skill\n---\nReview instructions".write(to: commands.appendingPathComponent("review-local.md"), atomically: true, encoding: .utf8)
        var runtimeCommands = (0 ..< 9).map {
            NativeAgentRuntimeSlashCommand(name: "review-\($0)", description: "Runtime review", argumentHint: "", builtin: true)
        }
        runtimeCommands.append(.init(name: "review-local", description: "Runtime duplicate", argumentHint: ""))
        let viewModel = makeViewModel(root: root, catalog: AgentSkillCatalog(homeDirectoryURL: root.appendingPathComponent("home")))
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "existing-conversation"
        session.claudeController = SlashSuggestionRuntime(commands: runtimeCommands)
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let suggestions = await viewModel.slashSkillSuggestions(for: "review")
        XCTAssertEqual(suggestions.count, 6)
        XCTAssertEqual(Set(suggestions.map(\.relativePath)).count, 6)
        XCTAssertEqual(suggestions.count(where: { $0.relativePath == "review-local" }), 1)
        XCTAssertEqual(suggestions.first { $0.relativePath == "review-local" }?.subtitle, "Local review skill")
    }

    func testRuntimeBuiltinMarkerAndArgumentHintsControlExactEnterPolicy() {
        let snapshot = ClaudeNativeProcessSessionController.parseInitializeResponseSnapshot(from: ["commands": [
            ["name": "context", "description": "Context", "argumentHint": "", "builtin": true],
            ["name": "review", "description": "Review", "argumentHint": "<file>", "builtin": true],
            ["name": "review-skill", "description": "Skill", "argumentHint": ""],
            ["name": "compact", "description": "Compact", "argumentHint": "", "builtin": true]
        ]])
        let suggestions = AgentModeViewModel.claudeSlashCommandSuggestions(for: "", runtimeCommands: snapshot.commands, canCompact: false)
        XCTAssertEqual(suggestions.first { $0.relativePath == "context" }?.submitsOnExactEnter, true)
        XCTAssertEqual(suggestions.first { $0.relativePath == "review" }?.submitsOnExactEnter, false)
        XCTAssertEqual(suggestions.first { $0.relativePath == "review-skill" }?.submitsOnExactEnter, false)
        XCTAssertFalse(suggestions.contains { $0.relativePath == "compact" })
        let compactWithHint = AgentModeViewModel.claudeSlashCommandSuggestions(for: "", runtimeCommands: [
            .init(name: "compact", description: "Compact", argumentHint: "[instructions]", builtin: true)
        ], canCompact: true)
        XCTAssertEqual(compactWithHint.first?.submitsOnExactEnter, false)
    }

    private func makeViewModel(root: URL? = nil, catalog: AgentSkillCatalog? = nil) -> AgentModeViewModel {
        AgentModeViewModel(
            testWorkspacePath: root?.path,
            skillCatalog: catalog,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Slash suggestions must not start Codex") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "slash suggestions test") }
        )
    }
}

/// Command discovery is a cached runtime read, not a provider launch or model turn.
private actor SlashSuggestionRuntime: NativeAgentRuntimeControlling {
    var hasActiveSession = true
    var hasTurnInFlight = false
    var events: AsyncStream<NativeAgentRuntimeEvent> {
        AsyncStream { $0.finish() }
    }

    private let commands: [NativeAgentRuntimeSlashCommand]
    private let holdLookup: Bool
    private let onLookup: (@Sendable () -> Void)?
    private var lookupContinuation: CheckedContinuation<Void, Never>?
    private var lookupReleased = false

    init(
        commands: [NativeAgentRuntimeSlashCommand] = [.init(name: "context", description: "Show runtime context", argumentHint: "", builtin: true)],
        holdLookup: Bool = false,
        onLookup: (@Sendable () -> Void)? = nil
    ) {
        self.commands = commands
        self.holdLookup = holdLookup
        self.onLookup = onLookup
    }

    func availableSlashCommands() async -> [NativeAgentRuntimeSlashCommand] {
        onLookup?()
        if holdLookup, !lookupReleased {
            await withCheckedContinuation { lookupContinuation = $0 }
        }
        return commands
    }

    func releaseLookup() {
        lookupReleased = true
        lookupContinuation?.resume()
        lookupContinuation = nil
    }

    func ensureEventsStreamReady() {}
    func resetEventsStreamForNewRun() {}
    func currentSessionRef() -> NativeAgentRuntimeSessionRef {
        .init(sessionID: "slash-test")
    }

    func applyModelAndEffort(model: String?, effortLevel: NativeAgentRuntimeEffortLevel?) {}
    func shutdown() {
        hasActiveSession = false
    }

    func respondToPermissionRequest(id: String, decision: AgentApprovalDecision) {}

    func startOrResume(existingSessionID: String?, model: String?, effortLevel: NativeAgentRuntimeEffortLevel?, systemPromptOverride: String?) -> NativeAgentRuntimeSessionRef {
        preconditionFailure("Slash suggestions must not start a provider")
    }

    func sendUserMessage(_ text: String) -> UUID {
        preconditionFailure("Slash suggestions must not send provider messages")
    }

    func interruptTurn(reason: String) -> NativeAgentRuntimeInterruptOutcome {
        .noTurnInFlight
    }
}

// MARK: - Auto Workflow regressions

@MainActor
final class AutoWorkflowSubmissionTests: XCTestCase {
    func testRealComposerNewDestinationPathJudgesExactlyOnce() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        // Use configured creation, not a restored empty transcript posing as a fresh destination.
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: vm, tabID: fixture.session.tabID, name: "Workflow creation")
        await manager.awaitInitialized()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WorkflowFirstSend-\(UUID())")
        let root = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var workspace = try XCTUnwrap(manager.activeWorkspace)
        workspace.ephemeralFlag = false
        workspace.customStoragePath = root
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        manager.promptViewModel.loadComposeTabsFromWorkspace(workspace)
        vm.promptManager = manager.promptViewModel
        let api = try XCTUnwrap(manager.promptViewModel.apiSettingsViewModel)
        api.isClaudeCodeConnected = true
        addTeardownBlock { @MainActor in
            await vm.test_retireAndCancelFixture()
            manager.prepareForWindowClose()
            try? FileManager.default.removeItem(at: directory)
        }
        var destination: AgentModeViewModel.TabSession?
        let result = await vm.executeComposerSubmitAttempt(text: Self.text, claim: fixture.claim) {
            guard let id = await vm.createAndActivateSessionTab() else { return nil }
            api.isClaudeCodeConnected = true
            XCTAssertTrue(vm.agentAvailabilityContext.claudeCodeAvailable)
            vm.test_setCurrentTabIDOverride(id)
            destination = vm.sessions[id]
            return id
        }
        XCTAssertEqual(result, .submitted)
        let requests = await fixture.backend.requests
        XCTAssertEqual(requests.count(where: { $0.consumerID == .autoWorkflow }), 1)
        let created = try XCTUnwrap(destination)
        XCTAssertNotNil(created.persistentSessionBindingIdentity)
        let item = try XCTUnwrap(created.items.first { $0.kind == .user })
        XCTAssertEqual(item.workflow?.builtInWorkflow, .review)
        XCTAssertNil(created.selectedWorkflow)
    }

    func testUnavailableWorkflowPreservesManualSelectionAndDraft() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        vm.test_autoWorkflowCatalog = nil
        fixture.session.selectedWorkflow = AgentWorkflow.review.definition
        let network = ServerNetworkManager.shared
        let previous = network.toolsGloballyEnabled
        let hidden = AgentWorkflowStore.shared.hiddenBuiltInIDs
        let featured = AgentWorkflowStore.shared.featuredWorkflowIDs
        await network.setEnabled(false)
        let result = vm.submitUserTurn(text: Self.text, tabID: fixture.session.tabID)
        XCTAssertEqual(result, .blocked(message: AgentWorkflowAvailability.Reason.mcpDisabled.message))
        XCTAssertEqual(fixture.session.selectedWorkflow, AgentWorkflow.review.definition)
        XCTAssertEqual(fixture.session.draftText, Self.text)
        XCTAssertTrue(vm.autoWorkflowCatalog().allSatisfy(\.isCustom))
        XCTAssertTrue(fixture.session.items.isEmpty)
        await network.setEnabled(previous)
        fixture.session.selectedWorkflow = nil
        XCTAssertEqual(vm.submitUserTurn(text: Self.text, tabID: fixture.session.tabID), .submitted)
        XCTAssertEqual(AgentWorkflowStore.shared.hiddenBuiltInIDs, hidden)
        XCTAssertEqual(AgentWorkflowStore.shared.featuredWorkflowIDs, featured)
    }

    func testWorkflowAvailabilityUsesTargetLineageAndRoleToolPolicy() {
        func availability(_ role: AgentModelCatalog.TaskLabelKind?, parented: Bool, controlled: Bool) -> AgentWorkflowAvailability {
            .evaluate(
                .refactor,
                routeToolSupport: .unrestricted,
                sessionPolicy: .init(taskLabelKind: role, isParented: parented, isMCPControlled: controlled),
                disabledToolNames: [],
                isMCPEnabled: true
            )
        }
        XCTAssertEqual(availability(nil, parented: true, controlled: true), .unavailable(.missingRouteCapabilities(["agent_run"])))
        for role in [AgentModelCatalog.TaskLabelKind.pair, .engineer, .design] {
            XCTAssertEqual(availability(role, parented: false, controlled: false), .unavailable(.missingRouteCapabilities(["agent_run"])))
            XCTAssertEqual(availability(role, parented: false, controlled: true), .available)
        }
        XCTAssertEqual(availability(nil, parented: false, controlled: false), .available)
        if case .available = availability(.explore, parented: false, controlled: true) { XCTFail("Explore has no external-control exception") }
    }

    func testIndependentWorkflowPromptsKeepFileHousekeepingWithoutSessionManagement() {
        let support = MCPIndependentHostCapabilities.independentRouteToolSupport
        for workflow in AgentWorkflow.allCases {
            let rendered = workflow.definition.wrapUserText("Task", housekeeping: support.workflowHousekeeping(enabled: true))
            XCTAssertFalse(rendered.contains("cleanup_sessions"), workflow.rawValue)
            XCTAssertFalse(rendered.contains("agent_manage list_sessions"), workflow.rawValue)
            if [.deepPlan, .orchestrate, .optimize].contains(workflow) {
                XCTAssertTrue(rendered.contains("file_actions.delete"), workflow.rawValue)
                XCTAssertTrue(workflow.definition.wrapUserText("Task").contains("cleanup_sessions"))
            }
            if workflow == .investigate {
                XCTAssertTrue(rendered.contains("if its route offers `agent_explore`. Otherwise it performs those checks itself."))
            }
            if workflow == .optimize {
                XCTAssertFalse(rendered.contains("Same session-cleanup hygiene as Phase 3."))
                XCTAssertTrue(workflow.definition.wrapUserText("Task").contains("Same session-cleanup hygiene as Phase 3."))
            }
        }
    }

    func testWorkflowAvailabilityUsesDeclaredCapabilities() {
        let expected: [AgentWorkflow: [AgentWorkflow.Requirement]] = [
            .deepPlan: [.contextBuilder([.plan], export: true), .fileActions(["create", "delete"]), .agentRun(["start", "wait"]), .askUser, .readFile],
            .investigate: [.contextBuilder([.question]), .askOracle, .agentRun(["start", "wait"]), .manageSelection(["add", "remove"])],
            .refactor: [.contextBuilder([.review, .plan], export: true), .agentRun(["start", "wait", "steer"]), .readFile],
            .review: [.contextBuilder([.review]), .git(["status", "log", "diff"])],
            .build: [.contextBuilder([.plan]), .fileTree, .applyEdits],
            .orchestrate: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .agentManage(["list_agents"]), .applyEdits],
            .optimize: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .manageSelection(["set"]), .askOracle],
            .oracleExport: [.contextBuilder([.clarify]), .prompt(["export"])]
        ]
        for (workflow, tools): (AgentWorkflow, [String]) in [
            (.build, ["apply_edits"]), (.orchestrate, ["apply_edits"]), (.investigate, ["manage_selection"]), (.refactor, ["read_file"]), (.optimize, ["manage_selection", "ask_oracle", "agent_run"])
        ] {
            for tool in tools {
                XCTAssertEqual(AgentWorkflowAvailability.evaluate(
                    workflow,
                    routeToolSupport: .unrestricted,
                    disabledToolNames: [tool],
                    isMCPEnabled: true
                ), .unavailable(.disabledTools([tool])))
            }
        }
        for (workflow, operation): (AgentWorkflow, String) in [(.investigate, "add"), (.investigate, "remove"), (.optimize, "set"), (.optimize, "steer")] {
            let tool = operation == "steer" ? "agent_run" : "manage_selection"
            let support = MCPRouteToolSupport.restricted(
                supportedToolNames: Set(workflow.requirements.map(\.toolName)),
                projections: [tool: .init(operations: Set(["start", "wait", "steer", "add", "remove", "set"]).subtracting([operation]))],
                contextBuilderCapabilities: .init(responseTypes: [.question, .plan], supportsExport: true)
            )
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(workflow, routeToolSupport: support, disabledToolNames: [], isMCPEnabled: true),
                .unavailable(.missingRouteCapabilities([tool]))
            )
        }
        let support = MCPIndependentHostCapabilities.independentRouteToolSupport
        for builtin in AgentWorkflow.allCases {
            XCTAssertEqual(builtin.requirements, expected[builtin])
            XCTAssertEqual(AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: .unrestricted, disabledToolNames: [], isMCPEnabled: true), .available)
            let missingPrompt = AgentWorkflowAvailability.unavailable(.missingRouteCapabilities(["prompt"]))
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: support, disabledToolNames: [], isMCPEnabled: true),
                builtin == .oracleExport ? missingPrompt : .available
            )
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: support, disabledToolNames: ["context_builder"], isMCPEnabled: true),
                builtin == .oracleExport ? missingPrompt : .unavailable(.disabledTools(["context_builder"]))
            )
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: .unrestricted, disabledToolNames: ["context_builder"], isMCPEnabled: true),
                .unavailable(.disabledTools(["context_builder"]))
            )
        }
        let custom = AgentWorkflowDefinition(customID: UUID(), displayName: "custom", template: "Use context_builder and ask_oracle")
        let list = AgentManageMCPToolService.listWorkflows([AgentWorkflow.oracleExport.definition, custom], routeToolSupport: support, disabledToolNames: [])
        XCTAssertEqual(list.objectValue?["workflows"]?.arrayValue, [.object([
            "id": .string(custom.id), "name": .string(custom.displayName), "source": .string("custom"),
            "icon": .string(custom.iconName), "description": .null, "tooltip": .null
        ])])
        XCTAssertEqual(AgentWorkflowAvailability.evaluate(custom.builtInWorkflow, routeToolSupport: .none, disabledToolNames: ["ask_oracle"], isMCPEnabled: false), .available)
    }

    func testWorkflowHousekeepingRespectsPreferenceAndIndividualCapabilities() {
        let support = MCPIndependentHostCapabilities.independentRouteToolSupport.workflowHousekeeping(enabled: true)
        let hosted = AgentWorkflow.orchestrate.definition.wrapUserText("Task", housekeeping: support)
        XCTAssertFalse(hosted.contains("agent_manage list_sessions"))
        XCTAssertFalse(hosted.contains("cleanup_sessions"))
        XCTAssertTrue(hosted.contains("file_actions.delete"))
        XCTAssertTrue(hosted.contains("do not replay the mutation"))

        for enabled in [false, true] {
            for sessions in [false, true] {
                for files in [false, true] {
                    for id: RepoPromptWorkflowID in [.orchestrate, .optimize] {
                        let text = RepoPromptWorkflowPrompts.render(
                            id: id,
                            variant: .agent,
                            housekeeping: .init(enabled: enabled, sessionCleanupAvailable: sessions, fileDeletionAvailable: files)
                        )
                        XCTAssertEqual(text.contains("Before a paid agent or Oracle call"), enabled)
                        XCTAssertEqual(text.contains("do not replay the mutation"), enabled)
                        XCTAssertEqual(text.contains("stop retrying"), enabled)
                        XCTAssertEqual(text.contains("agent_manage list_sessions"), enabled && sessions)
                        XCTAssertEqual(text.contains("cleanup_sessions"), enabled && sessions)
                        XCTAssertEqual(text.contains("file_actions.delete"), enabled && files)
                    }
                }
            }
        }
    }

    func testChosenWorkflowReachesSubmissionWithoutChangingManualSelection() async throws {
        let fixture = try await makeFixture()
        let selection = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        XCTAssertEqual(selection?.workflow, AgentWorkflow.review.definition)
        XCTAssertNil(fixture.session.selectedWorkflow)
        let result = await fixture.viewModel.submitUserTurnAfterFreshTaskRouting(
            text: Self.text, claim: fixture.claim, session: fixture.session,
            destinationTabID: fixture.session.tabID, autoWorkflow: selection
        )
        XCTAssertEqual(result, .submitted)
        let item = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(item.workflow?.builtInWorkflow, .review)
        XCTAssertEqual(item.text, Self.text)
        XCTAssertNil(fixture.session.selectedWorkflow)
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: "Follow up"))
        _ = await fixture.viewModel.chooseAutoWorkflow(text: "Follow up", claim: fixture.claim, session: fixture.session)
        let requests = await fixture.backend.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testAutomaticWorkflowUsesTheOriginalClaimWhenThePresenterShowsAnotherHost() async throws {
        let original = try await makeFixture()
        let replacement = try await makeFixture()
        let presenter = replacement.viewModel
        let session = original.session
        XCTAssertFalse(presenter.autoWorkflowIsEligible(session: session, text: Self.text))
        let choice = await presenter.chooseAutoWorkflow(text: Self.text, claim: original.claim, session: session)
        XCTAssertEqual(choice?.workflow, AgentWorkflow.review.definition)
        XCTAssertNil(presenter.effectiveWorkflow(session: session, autoWorkflow: choice))
        XCTAssertEqual(
            presenter.effectiveWorkflow(session: session, autoWorkflow: choice, scope: original.claim.scope),
            AgentWorkflow.review.definition
        )
        XCTAssertNil(replacement.session.selectedWorkflow)
        XCTAssertEqual(replacement.session.draftText, Self.text)
        XCTAssertTrue(replacement.session.items.isEmpty)
    }

    func testNoneAndFailureSendNormally() async throws {
        for outcome in [WorkflowTestBackend.Choice.none, .failure] {
            let fixture = try await makeFixture(choice: outcome)
            let selection = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
            XCTAssertNil(selection)
            let result = await fixture.viewModel.submitUserTurnAfterFreshTaskRouting(
                text: Self.text, claim: fixture.claim, session: fixture.session,
                destinationTabID: fixture.session.tabID, autoWorkflow: selection
            )
            XCTAssertEqual(result, .submitted)
            let item = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
            XCTAssertNil(item.workflow)
            XCTAssertEqual(item.text, Self.text)
        }
    }

    func testDisabledManualResumedSlashAndMCPInputsNeverJudge() async throws {
        let fixture = try await makeFixture()
        fixture.store.setAutoWorkflowEnabled(false)
        let disabled = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        XCTAssertNil(disabled)
        fixture.store.setAutoWorkflowEnabled(true)
        fixture.session.selectedWorkflow = AgentWorkflow.refactor.definition
        let manual = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        XCTAssertNil(manual)
        fixture.session.selectedWorkflow = nil
        for text in ["", "/compact"] {
            let ineligible = await fixture.viewModel.chooseAutoWorkflow(text: text, claim: fixture.claim, session: fixture.session)
            XCTAssertNil(ineligible)
        }
        fixture.session.providerSessionID = "restored-provider-conversation"
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: Self.text))
        fixture.session.providerSessionID = nil
        fixture.session.hasLoadedPersistedState = false
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: Self.text))
        fixture.session.hasLoadedPersistedState = true
        fixture.session.isMCPOriginated = true
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: Self.text))
        fixture.session.isMCPOriginated = false
        fixture.session.parentSessionID = UUID()
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: Self.text))
        let requests = await fixture.backend.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testSavedBindingAndUnknownProvenanceAreNotFreshEvenWithEmptyTranscript() async throws {
        let fixture = try await makeFixture()
        _ = fixture.viewModel.test_installPersistentSessionBinding(sessionID: UUID(), on: fixture.session)
        fixture.session.hasLoadedPersistedState = true
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: Self.text))
        let untracked = AgentModeViewModel.TabSession(tabID: UUID())
        fixture.viewModel.test_installLiveSession(untracked)
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: untracked, text: Self.text))
    }

    func testManualEditOrSettingChangeDuringJudgmentSupersedesAutomaticChoice() async throws {
        for edit in ["select", "select-clear", "disable", "service"] {
            let fixture = try await makeFixture(hold: true)
            let choosing = Task { await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session) }
            try await AsyncTestWait.waitUntil("workflow judgment started") { await fixture.backend.requestCount == 1 }
            if edit == "disable" {
                fixture.store.setAutoWorkflowEnabled(false)
            } else if edit == "service" {
                fixture.store.setModelRouterBackend(.jev)
            } else {
                fixture.viewModel.selectWorkflow(AgentWorkflow.refactor.definition)
                if edit == "select-clear" { fixture.viewModel.selectWorkflow(nil) }
            }
            await fixture.backend.release()
            let selection = await choosing.value
            XCTAssertNil(selection)
            XCTAssertEqual(fixture.session.selectedWorkflow?.builtInWorkflow, edit == "select" ? .refactor : nil)
        }
    }

    func testCatalogChangeInvalidatesSelectionAndLongTasksUseBoundedMaskedExcerpts() async throws {
        let fixture = try await makeFixture()
        let longText = String(repeating: "Review the parser in /Users/private/project for errors. ", count: 120)
        let selection = await fixture.viewModel.chooseAutoWorkflow(text: longText, claim: fixture.claim, session: fixture.session)
        XCTAssertNotNil(selection)
        let requests = await fixture.backend.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertLessThan(request.textContext.count, 1500)
        XCTAssertFalse(request.textContext.contains("/Users/private"))
        fixture.viewModel.test_autoWorkflowCatalog = [AgentWorkflow.refactor.definition]
        XCTAssertNil(fixture.viewModel.effectiveWorkflow(session: fixture.session, autoWorkflow: selection))
    }

    func testRouterEnablementDoesNotCancelWorkflowConsumer() async throws {
        let fixture = try await makeFixture(hold: true)
        let choosing = Task { await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session) }
        try await AsyncTestWait.waitUntil("workflow judgment started") { await fixture.backend.requestCount == 1 }
        fixture.store.setModelRouterEnabled(true)
        await fixture.viewModel.modelRouterRuntime?.reconcileDemand()
        await fixture.backend.release()
        let selection = await choosing.value
        XCTAssertEqual(selection?.workflow.builtInWorkflow, .review)
    }

    func testPresentedCancellationRestoresDraftAndPreventsLateDispatch() async throws {
        let fixture = try await makeFixture(hold: true, presented: true)
        let choosing = Task { await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session) }
        try await AsyncTestWait.waitUntil("workflow judgment started") { await fixture.backend.requestCount == 1 }
        XCTAssertTrue(fixture.viewModel.ui.composer.pendingSubmissions[fixture.claim.attempt.id]?.isChoosingWorkflow == true)
        await fixture.viewModel.cancelPresentedComposerSubmission(id: fixture.claim.attempt.id)
        let selection = await choosing.value
        XCTAssertNil(selection)
        XCTAssertFalse(fixture.viewModel.composerSubmitRuntime.isCurrent(fixture.claim))
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), Self.text)
        XCTAssertTrue(fixture.session.items.isEmpty)
        await fixture.backend.release()
        XCTAssertTrue(fixture.viewModel.autoWorkflowJudgments.isEmpty)
    }

    func testUnsubmittedDraftReturnsWhenComposerCloses() async throws {
        let fixture = try await makeFixture(presented: true)
        fixture.viewModel.withdrawUnpublishedComposerSubmissionsForPresentationLoss()
        XCTAssertTrue(fixture.claim.cancellation.isWithdrawn)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), Self.text)
    }

    func testLatePreparationRevalidationAndRejectedSendNeverInstallAutomaticPickerState() async throws {
        let fixture = try await makeFixture()
        let selection = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        XCTAssertNotNil(selection)
        fixture.session.userWorkflowSelectionMutationGeneration &+= 1
        XCTAssertNil(fixture.viewModel.effectiveWorkflow(session: fixture.session, autoWorkflow: selection))
        let rejected = fixture.viewModel.submitUserTurn(text: "", tabID: fixture.session.tabID, autoWorkflow: selection)
        XCTAssertEqual(rejected, .blocked(message: ""))
        XCTAssertNil(fixture.session.selectedWorkflow)
    }

    func testEffectiveBuiltInWorkflowIsIncludedInAutoEffortJudgment() async throws {
        let fixture = try await makeFixture()
        fixture.store.setAutoEffortBackend(fixture.backend.id)
        fixture.store.setAutoEffortEnabled(true)
        let selection = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        _ = await fixture.viewModel.submitUserTurnAfterAutoEffort(
            text: Self.text, claim: fixture.claim, session: fixture.session,
            destinationTabID: fixture.session.tabID, autoWorkflow: selection
        )
        let requests = await fixture.backend.requests
        let effort = try XCTUnwrap(requests.first { $0.consumerID == .autoEffort })
        XCTAssertTrue(effort.textContext.contains("BUILT_IN_WORKFLOW_CATEGORY:\nreview"))
        let custom = AgentWorkflowDefinition(customID: UUID(), displayName: "Private custom", template: "PRIVATE")
        XCTAssertFalse(AutoEffortModelPolicy.shouldJudgeWorkflow(custom))
    }

    func testWorkflowInvalidatedDuringEffortDropsStaleEffortSelection() async throws {
        let fixture = try await makeFixture(holdEffort: true)
        fixture.store.setAutoEffortBackend(fixture.backend.id)
        fixture.store.setAutoEffortEnabled(true)
        let selection = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        let sending = Task {
            await fixture.viewModel.submitUserTurnAfterAutoEffort(
                text: Self.text, claim: fixture.claim, session: fixture.session,
                destinationTabID: fixture.session.tabID, autoWorkflow: selection
            )
        }
        try await AsyncTestWait.waitUntil("effort judgment started") { await fixture.backend.requestCount == 2 }
        fixture.store.setAutoWorkflowEnabled(false)
        await fixture.backend.release()
        let result = await sending.value
        XCTAssertEqual(result, .submitted)
        XCTAssertNil(fixture.session.items.first { $0.kind == .user }?.workflow)
        XCTAssertEqual(fixture.session.automationTurnAudit.last?.autoEffort.decision, .fallback)
        XCTAssertTrue(fixture.session.automationTurnAudit.last?.autoEffort.fallbackApplied == true)
    }

    private static let text = "Review the parser for correctness and edge cases"

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let store: GlobalSettingsStore
        let backend: WorkflowTestBackend
        let session: AgentModeViewModel.TabSession
        let claim: AgentModeViewModel.AgentComposerSubmitClaim
    }

    private func makeFixture(choice: WorkflowTestBackend.Choice = .review, hold: Bool = false, presented: Bool = false, holdEffort: Bool = false) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "AutoWorkflowSubmission.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("settings.json")))
        let backend = WorkflowTestBackend(choice: choice, hold: hold || holdEffort, heldConsumer: holdEffort ? .autoEffort : .autoWorkflow)
        store.setModelRouterBackend(backend.id)
        store.setModelRouterEnabled(false)
        store.setAutoWorkflowEnabled(true)
        let runtime = try AgentTaskRouterRuntime(registrations: [.init(service: backend)], demandSource: store)
        await runtime.reconcileDemand()
        let viewModel = AgentModeViewModel(
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Auto Workflow test must not launch Codex") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "test terminal") },
            testModelRouterSettingsStore: store
        )
        viewModel.modelRouterRuntime = runtime
        viewModel.test_autoWorkflowCatalog = [AgentWorkflow.review.definition, AgentWorkflow.refactor.definition]
        let workspace = WorkspaceModel(id: UUID(), dateModified: Date(), name: "Auto Workflow", repoPaths: [root.path], lastUsed: Date(), composeTabs: [])
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = "claude-opus-5-5"
        session.selectedClaudeEffortRaw = "high"
        XCTAssertTrue(viewModel.autoWorkflowIsEligible(session: session, text: Self.text))
        viewModel.storeDraftText(for: tabID, Self.text)
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: tabID, session: session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: Self.text)
        let result = presented ? viewModel.claimComposerSubmitForImmediatePresentation(attempt) : viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
        guard case let .claimed(claim) = result else { throw NSError(domain: "AutoWorkflowTests", code: 1) }
        addTeardownBlock { @MainActor in
            await backend.release()
            viewModel.releaseComposerSubmitClaim(claim)
            await viewModel.test_retireAndCancelFixture()
            await runtime.teardown()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        return Fixture(viewModel: viewModel, store: store, backend: backend, session: session, claim: claim)
    }
}

private actor WorkflowTestBackend: DecisionService {
    enum Choice { case review, none, failure }
    nonisolated let id = DecisionServiceID(rawValue: "workflow-test")
    nonisolated let displayName = "Workflow Test"
    nonisolated let capabilities = AutoWorkflowPolicyTests.capabilities
    private let choice: Choice
    private var hold: Bool
    private let heldConsumer: DecisionConsumerID
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var requests: [FiniteChoiceDecisionRequest] = []
    var requestCount: Int {
        requests.count
    }

    init(choice: Choice, hold: Bool, heldConsumer: DecisionConsumerID) {
        self.choice = choice
        self.hold = hold
        self.heldConsumer = heldConsumer
    }

    func readinessSnapshot() -> DecisionReadiness {
        .ready(generation: 1, policyVersion: "test-v1")
    }

    func decide(_ request: FiniteChoiceDecisionRequest) async -> DecisionOutcome {
        requests.append(request)
        if hold, request.consumerID == heldConsumer { await withCheckedContinuation { gate = $0 } }
        if choice == .failure { return .failed(category: .transport, retryable: false, evidence: nil) }
        let key = request.consumerID == .autoWorkflow
            ? (choice == .none ? "workflow-none" : request.question.choices.first { $0.description.contains("Built-in category: review.") }?.opaqueKey)
            : request.question.choices.first?.opaqueKey
        return key.map { .selected(opaqueKey: $0, evidence: nil) } ?? .unavailable
    }

    func release() {
        hold = false
        gate?.resume()
        gate = nil
    }
}

/// Frozen current-main projection, retained only as the equivalence oracle for this refactor.
@MainActor
private extension AgentModeViewModel {
    func referenceCurrentComposerProps(tabID explicitTabID: UUID? = nil) -> AgentComposerProps {
        let tabID = explicitTabID ?? currentTabID
        let session = tabID.flatMap { sessions[$0] }
        let isMCPControlled = isMCPControlled(tabID: tabID)
        let isCodexRunActive: Bool = {
            guard selectedAgent == .codexExec, let tabID else { return false }
            return isTabRunning(tabID)
        }()
        let cancelTarget = composerRunCancelTarget(tabID: tabID)
        let submitTarget = makeComposerSubmitTarget(tabID: tabID, session: session)
        let acpControls = acpModelParameterControls(session: session)
        // Cursor's catalog can refresh while a run is active. Metadata disappearing must
        // not unlock a model/configuration already captured by that run.
        let acpRunLocksModelControls = session?.runState.isActive == true
            && (selectedAgent == .cursor || !acpControls.isEmpty)
        let routerControlsFreshTask = session.map(isGlobalModelRouterControllingFreshTask) ?? false
        let selectedRouterServiceID = routerControlsFreshTask
            ? modelRouterSettingsStore.modelRouterConfiguration().selectedBackendID : nil
        let automaticRouterServiceName = selectedRouterServiceID.flatMap { modelRouterRuntime?.serviceDisplayNamesByID[$0] }
        let autoEffortConfiguration = modelRouterSettingsStore.autoEffortConfiguration()
        let autoEffortServiceName = autoEffortConfiguration.enabled
            ? autoEffortConfiguration.selectedBackendID.flatMap { modelRouterRuntime?.serviceDisplayNamesByID[$0] } ?? "Unavailable service"
            : nil
        return AgentComposerProps(
            computerUse: computerUseComposerProps(session: session),
            imageAttachmentNotice: session?.imageAttachmentNotice,
            submitDisabledReason: composerSubmitDisabledReason(tabID: tabID, session: session),
            currentTabID: tabID,
            submitTarget: submitTarget,
            attachments: AgentAttachmentStripSnapshot(
                scopeTabID: tabID,
                attachments: pendingFileAttachments,
                taggedFileAttachments: pendingTaggedFileAttachments
            ),
            runState: runState,
            cancelTarget: cancelTarget,
            backgroundCancelTarget: composerOracleBackgroundCancelTarget(tabID: tabID),
            isAgentBusy: isAgentBusy,
            isWaitingForInstruction: isWaitingForInstruction,
            canUseLinkedAgentSession: hasLinkedAgentSession(for: tabID),
            isCurrentTabMCPControlled: isMCPControlled,
            areModelControlsDisabled: isMCPControlled || acpRunLocksModelControls || routerControlsFreshTask,
            providerControls: activeProviderControlsBinding,
            isCodexRunActive: isCodexRunActive,
            hasAvailableAgentProviders: hasAvailableAgentProviders,
            canSendWithCurrentProvider: canSendWithCurrentProvider,
            isRoutingFreshTask: tabID.map { freshTaskRoutingByTabID[$0] != nil } ?? false,
            isGlobalModelRouterControllingFreshTask: routerControlsFreshTask,
            automaticRouterServiceName: automaticRouterServiceName,
            autoEffortServiceName: autoEffortServiceName,
            unavailableSelectedAgentMessage: unavailableSelectedAgentMessage,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            selectedModelDisplayName: selectedModelDisplayName,
            selectedReasoningEffortRaw: selectedReasoningEffortRaw,
            selectedReasoningEffortDisplayName: selectedReasoningEffortDisplayName,
            acpModelParameterControls: acpControls,
            availableAgents: availableAgents,
            isProviderPickerLockedForCurrentTab: isProviderPickerLocked(tabID: tabID),
            lockedAgentSelectionMessage: lockedAgentSelectionMessage(tabID: tabID),
            autoEditEnabled: autoEditEnabled,
            stagedSlashCommand: stagedSlashCommandProps(tabID: tabID),
            draftRestorationEvent: draftRestorationEvent.map(AgentDraftRestorationProps.init),
            fileTagLookupContextIdentity: agentWorkspaceLookupContextIdentity(tabID: tabID, session: session)
        )
    }
}

@MainActor
final class AgentComposerProjectionEquivalenceTests: XCTestCase {
    func testCurrentWorkspaceProjectionMatchesFrozenMainAcrossProviderRunAndAutomationMatrix() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "CC-equivalence-\(UUID().uuidString)"))
        let settings = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("settings.json")))
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Projection must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "projection only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        vm.modelRouterSettingsStore = settings
        XCTAssertEqual(vm.makeComposerProps(), vm.referenceCurrentComposerProps())
        let freshID = UUID()
        vm.test_setCurrentTabIDOverride(freshID)
        XCTAssertEqual(vm.makeComposerProps(), vm.referenceCurrentComposerProps())
        let tabID = UUID()
        vm.test_setCurrentTabIDOverride(tabID)
        let session = vm.session(for: tabID)
        session.hasLoadedPersistedState = true
        defer { session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        }
        for agent in [AgentProviderKind.claudeCode, .codexExec, .cursor] {
            for state in [AgentSessionRunState.idle, .running, .waitingForUser] {
                for managed in [false, true] {
                    session.selectedAgent = agent
                    session.selectedModelRaw = AgentModelCatalog.defaultModelRaw(for: agent)
                    session.runState = state
                    session.isMCPOriginated = managed
                    session.pendingFileAttachments = [.init(source: .localFile(path: "/tmp/explicit.txt"), title: "explicit.txt", fileName: "explicit.txt")]
                    vm.updateBindingsFromSession(session)
                    settings.setAutoEffortEnabled(managed, commit: false)
                    settings.setModelRouterEnabled(managed, commit: false)
                    var expected = vm.referenceCurrentComposerProps()
                    // The pre-queue projection has no queue capability. This fixture
                    // has no ACP controller and no Codex Computer Use or compaction.
                    expected.canQueueWhileRunning = state == .running && (agent == .claudeCode || agent == .codexExec)
                    XCTAssertEqual(vm.makeComposerProps(), expected, "\(agent) / \(state) / managed \(managed)")
                    var expectedStatus = vm.referenceCurrentStatusSnapshot()
                    if agent == .codexExec {
                        let window = try XCTUnwrap(AgentCodexWindowProps(session))
                        XCTAssertEqual(window.isBusy, state.isActive)
                        expectedStatus.codexWindow = window
                    }
                    XCTAssertEqual(vm.makeStatusPillsSnapshot(), expectedStatus, "Status \(agent) / \(state) / managed \(managed)")
                }
            }
        }
    }

    func testRestoredSubmissionShowsItsFailureOnlyInTheOriginatingComposer() throws {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Editor must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "editor only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        let tabID = UUID(), other = UUID()
        vm.test_setCurrentTabIDOverride(tabID)
        let session = vm.session(for: tabID)
        defer {
            session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        }
        vm.storeDraftText(for: tabID, "newer typing")
        let message = try XCTUnwrap(FirstSendWorkspaceFailure.readOnly.errorDescription)
        vm.restoreComposerDraft(tabID: tabID, text: "failed send", message: message, strategy: .prependAlways)
        let event = try XCTUnwrap(AgentComposerProjection.props(vm: vm, subject: .currentTab).draftRestorationEvent)
        XCTAssertEqual(event.text, "failed send\nnewer typing")

        var latch = AgentComposerSubmissionLatch()
        latch.presentNotice("Other tab", for: other)
        let original = try XCTUnwrap(latch.notice(for: other))
        latch.presentRestorationNotice(event, for: other)
        XCTAssertEqual(latch.notice(for: other), original)
        latch.presentRestorationNotice(event, for: tabID)
        let notice = try XCTUnwrap(latch.notice(for: tabID))
        XCTAssertEqual(notice.message, message)
        XCTAssertGreaterThan(notice.duration, original.duration)
    }

    func testExplicitEditorSubjectAndCanonicalRestorationDoNotFollowForegroundTab() {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Editor must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "editor only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        let foregroundID = UUID(), targetID = UUID()
        vm.test_setCurrentTabIDOverride(foregroundID)
        let foreground = vm.session(for: foregroundID), target = vm.session(for: targetID)
        defer { for session in [foreground, target] {
            session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        } }
        let subject = AgentComposerSubject.tab(targetID)
        XCTAssertTrue(subject.ownsEditor(tabID: targetID, ownerCurrentTabID: foregroundID))
        XCTAssertFalse(subject.ownsEditor(tabID: foregroundID, ownerCurrentTabID: foregroundID))
        XCTAssertFalse(AgentComposerSubject.currentTab.ownsEditor(tabID: targetID, ownerCurrentTabID: foregroundID))
        XCTAssertTrue(AgentComposerSubject.currentTab.ownsEditor(tabID: foregroundID, ownerCurrentTabID: foregroundID))
        let actions = AgentComposerActions.make(vm: vm, subject: subject, composerUI: AgentComposerUIStore(), windowID: 0)
        vm.storeDraftText(for: foregroundID, "foreground untouched")
        actions.storeDraft(targetID, "newer typing", 0)
        vm.restoreComposerDraft(tabID: targetID, text: "rejected message\nnewer typing", message: "attachment refused", strategy: .replaceAlways)
        target.runState = .running
        vm.reportAttachmentFailures(tabID: targetID, [.init(fileName: "image.png", reason: "Unreadable")])
        let props = AgentComposerProjection.props(vm: vm, subject: subject)
        XCTAssertEqual(props.imageAttachmentNotice?.tabID, targetID)
        if let notice = props.imageAttachmentNotice {
            actions.acknowledgeAttachmentNotice(notice)
            XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: subject).imageAttachmentNotice)
        }
        XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: .tab(foregroundID)).imageAttachmentNotice)
        XCTAssertEqual(props.draftRestorationEvent?.tabID, targetID)
        XCTAssertEqual(props.draftRestorationEvent?.text, "rejected message\nnewer typing")
        XCTAssertEqual(vm.draftRuntime.text(for: foregroundID), "foreground untouched")
        XCTAssertEqual(vm.currentTabID, foregroundID)
        XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: .tab(foregroundID)).draftRestorationEvent)
        actions.storeDraft(targetID, "rejected message\nnewer typing\nmore typing", 0)
        vm.restoreComposerDraft(tabID: foregroundID, text: "foreground rejection", message: "other tab", strategy: .replaceAlways)
        let coalesced = AgentComposerProjection.props(vm: vm, subject: subject)
        XCTAssertNil(coalesced.draftRestorationEvent, "Another tab may supersede the window-global signal")
        XCTAssertEqual(coalesced.draftText, "rejected message\nnewer typing\nmore typing", "Exact editor must still observe all canonical restoration and newer text")
    }

    func testFreshComposerDefaultsReadSavedPreferenceRatherThanHistoricalTab() throws {
        let name = "CC-fresh-defaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(AgentProviderKind.cursor.rawValue, forKey: "agentMode.lastUsedAgent")
        defaults.set([AgentProviderKind.cursor.rawValue: AgentModel.cursorAuto.rawValue], forKey: "agentMode.lastUsedModelsByAgent")
        let fresh = AgentModeViewModel.freshComposerSelection(defaults: defaults)
        XCTAssertEqual(fresh.agent, .cursor)
        XCTAssertEqual(fresh.modelRaw, AgentModel.cursorAuto.rawValue)
    }

    func testExplicitSlashSuggestionsUseSubjectProviderWithoutActivatingIt() async {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Suggestions must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "suggestions only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        let foregroundID = UUID(), targetID = UUID()
        vm.test_setCurrentTabIDOverride(foregroundID)
        let foreground = vm.session(for: foregroundID), target = vm.session(for: targetID)
        defer { for session in [foreground, target] {
            session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        } }
        foreground.selectedAgent = .claudeCode
        target.selectedAgent = .codexExec
        target.codexConversationID = "fixture-thread"
        let expected = vm.codexCoordinator.nativeSlashCommandSuggestions(for: target, query: "compact", limit: 1)
        let actual = await vm.slashSkillSuggestions(for: "compact", tabID: targetID)
        XCTAssertFalse(expected.isEmpty)
        for suggestion in expected {
            XCTAssertTrue(actual.contains { $0.relativePath == suggestion.relativePath })
        }
        XCTAssertEqual(vm.currentTabID, foregroundID)
        let before = Set(vm.sessions.keys)
        let missing = await vm.slashSkillSuggestions(for: "", tabID: UUID())
        XCTAssertTrue(missing.isEmpty)
        XCTAssertEqual(Set(vm.sessions.keys), before)
    }

    func testUnhostedDraftUsesSameProjectionWithLiveLocalOptionsAndNoSubmitTarget() {
        let draft = AgentComposerDraftState(text: "message", agent: .codexExec, model: AgentModelCatalog.defaultModelRaw(for: .codexExec), effort: "low")
        let props = AgentComposerProjection.props(vm: nil, subject: .draft(draft.id), draft: draft)
        XCTAssertEqual(props.currentTabID, draft.id)
        XCTAssertEqual(props.draftText, "message")
        XCTAssertEqual(props.selectedModelRaw, draft.model)
        XCTAssertEqual(props.selectedReasoningEffortRaw, "low")
        XCTAssertNil(props.submitTarget, "Typing must never allocate a session/writer")
        XCTAssertNil(props.submitDisabledReason)
        XCTAssertFalse(props.areModelControlsDisabled)
        XCTAssertNotNil(props.providerControls)
        XCTAssertFalse(props.availableAgents.isEmpty)
        XCTAssertEqual(props.autoEditEnabled, draft.autoEdit)
    }

    func testWorkspaceActivationAdoptingAndRefusedGateSubmitTargetWithoutThrowawaySessions() async {
        struct StubPreparationFailure: Error {}

        let freshTab = ComposeTabState(id: UUID(), name: "Fresh")
        let workspace = WorkspaceModel(
            id: UUID(),
            dateModified: Date(),
            name: "Activation Composer Gate Fixture",
            repoPaths: [],
            lastUsed: Date(),
            composeTabs: [freshTab],
            activeComposeTabID: freshTab.id
        )
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Composer gate test must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "composer gate test") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        vm.test_setCurrentTabIDOverride(freshTab.id)

        let enteredPreparation = expectation(description: "entered canonicalWorkspaceHostPreparation")
        var releasePreparation: CheckedContinuation<Void, Never>?
        vm.canonicalWorkspaceHostPreparation = { _, _, _ in
            await withCheckedContinuation { continuation in
                releasePreparation = continuation
                enteredPreparation.fulfill()
            }
            throw StubPreparationFailure()
        }
        defer { releasePreparation?.resume() }

        let owner = vm.test_receiveWorkspaceSwitchNotification(workspace)
        let adoptionTask = Task { @MainActor in
            await vm.test_handleWorkspaceSwitch(workspace, owner: owner)
        }
        await fulfillment(of: [enteredPreparation], timeout: 2)

        // 1. Transient adopting: nil submitTarget, zero throwaway session churn, loading reason.
        XCTAssertTrue(vm.isAwaitingWorkspaceAdoption)
        XCTAssertNil(vm.refusedWorkspaceActivationOwner)
        XCTAssertNil(vm.makeComposerSubmitTarget(tabID: freshTab.id, session: nil))
        XCTAssertTrue(vm.sessions.isEmpty)
        XCTAssertNil(vm.ui.composer.props.submitTarget)
        XCTAssertEqual(vm.ui.composer.props.submitDisabledReason, "Wait for this workspace to finish loading.")

        let adoptingPropsFirst = vm.makeComposerProps(tabID: freshTab.id)
        let adoptingPropsSecond = vm.makeComposerProps(tabID: freshTab.id)
        XCTAssertEqual(
            adoptingPropsFirst,
            adoptingPropsSecond,
            "Repeated composer syncs during adoption must not churn throwaway session identities"
        )
        XCTAssertNil(adoptingPropsFirst.submitTarget)
        XCTAssertEqual(adoptingPropsFirst.submitDisabledReason, "Wait for this workspace to finish loading.")

        // Command Center unbound drafts borrowing this VM as a catalog donor must not inherit its adoption gate.
        let donorDraft = AgentComposerDraftState(text: "draft")
        XCTAssertNil(
            AgentComposerProjection.props(vm: vm, subject: .draft(donorDraft.id), draft: donorDraft).submitDisabledReason
        )

        // 2. Refused activation (#1866): nil submitTarget, distinct failure reason published to UI store.
        releasePreparation?.resume()
        releasePreparation = nil
        await adoptionTask.value

        XCTAssertEqual(vm.refusedWorkspaceActivationOwner, owner)
        XCTAssertTrue(vm.isAwaitingWorkspaceAdoption)
        XCTAssertNil(vm.makeComposerSubmitTarget(tabID: freshTab.id, session: nil))
        XCTAssertTrue(vm.sessions.isEmpty)

        let refusedPropsFirst = vm.makeComposerProps(tabID: freshTab.id)
        let refusedPropsSecond = vm.makeComposerProps(tabID: freshTab.id)
        XCTAssertEqual(refusedPropsFirst, refusedPropsSecond)
        XCTAssertNil(refusedPropsFirst.submitTarget)
        XCTAssertEqual(
            refusedPropsFirst.submitDisabledReason,
            AgentModeViewModel.workspaceActivationFailureMessage
        )
        XCTAssertEqual(
            vm.ui.composer.props.submitDisabledReason,
            AgentModeViewModel.workspaceActivationFailureMessage
        )
        XCTAssertNotEqual(refusedPropsFirst.submitDisabledReason, adoptingPropsFirst.submitDisabledReason)

        // 3. Retry re-entering preparation immediately replaces the stale refusal reason with loading state.
        let retryEnteredPreparation = expectation(description: "re-entered canonicalWorkspaceHostPreparation on Retry")
        var releaseRetryPreparation: CheckedContinuation<Void, Never>?
        vm.canonicalWorkspaceHostPreparation = { _, _, _ in
            await withCheckedContinuation { continuation in
                releaseRetryPreparation = continuation
                retryEnteredPreparation.fulfill()
            }
            throw StubPreparationFailure()
        }
        defer { releaseRetryPreparation?.resume() }

        let retryOwner = vm.test_receiveWorkspaceSwitchNotification(workspace)
        let retryTask = Task { @MainActor in
            await vm.test_handleWorkspaceSwitch(workspace, owner: retryOwner)
        }
        await fulfillment(of: [retryEnteredPreparation], timeout: 2)

        XCTAssertTrue(vm.isAwaitingWorkspaceAdoption)
        XCTAssertNil(vm.refusedWorkspaceActivationOwner)
        XCTAssertTrue(vm.sessions.isEmpty)
        XCTAssertNil(vm.ui.composer.props.submitTarget)
        XCTAssertEqual(vm.ui.composer.props.submitDisabledReason, "Wait for this workspace to finish loading.")

        releaseRetryPreparation?.resume()
        releaseRetryPreparation = nil
        await retryTask.value

        await vm.test_retireAndCancelFixture()
    }

    func testCanonicalWindowPreAdoptionBootstrapRefusesLegacyStartAndPostAdoptionSubmitsThroughIndependentHost() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonicalComposerSubmit-\(UUID().uuidString)", isDirectory: true)
        let repoURL = directory.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-composer-\(UUID().uuidString)", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let reply = "Canonical composer reply."
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .openCode,
            commandPath: script.path,
            environment: ["ACP_ASSISTANT_TEXT_ON_PROMPT": reply]
        )
        provider.usesDefaultNormalizer = true
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("Canonical composer test only launches ACP") },
            acp: { _, _ in provider },
            controller: { try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true) }
        )

        let window = WindowState(
            domainRuntime: runtime,
            visibleAgentProviderResources: providerResources,
            mcpTransport: transport
        )
        window.apiSettingsViewModel.isOpenCodeConnected = true
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let activeHost = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
            }
        }
        let agent = window.agentModeViewModel
        let bootstrapHost = agent.runtimeHost

        // 1. Pre-adoption canonical window refuses legacy startAgentRun without spawning a provider.
        XCTAssertNotNil(agent.canonicalWorkspaceHostPreparation)
        XCTAssertNil(bootstrapHost.workspaceActivation)
        XCTAssertNil(bootstrapHost.scope.execution)
        let preAdoptionTabID = UUID()
        let preAdoptionOutcome = AgentRunStartOutcomeRecorder()
        let preAdoptionResult = await agent.startAgentRun(
            tabID: preAdoptionTabID,
            initialMessage: "Should refuse pre-adoption",
            startOutcome: preAdoptionOutcome
        )
        XCTAssertEqual(preAdoptionResult, .preDispatchRejected(message: AgentModeViewModel.staleComposerSubmitTargetMessage))
        XCTAssertFalse(preAdoptionOutcome.outcome.didStart)
        XCTAssertNil(bootstrapHost.scope.sessions[preAdoptionTabID])
        XCTAssertEqual(provider.supportCallCount, 0)
        XCTAssertTrue(provider.promptedMessages.isEmpty)

        // 2. Adopt canonical workspace via DomainWorkspaceAuthorityClient -> independent AgentSessionRuntimeHost.
        let sourceTab = ComposeTabState(name: "Canonical Composer")
        var workspace = WorkspaceModel(
            name: "Canonical Composer Workspace",
            repoPaths: [repoURL.path],
            customStoragePath: directory.appendingPathComponent("sessions", isDirectory: true)
        )
        workspace.composeTabs = [sourceTab]
        workspace.activeComposeTabID = sourceTab.id
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let created = try await authority.create(
            workspace,
            fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        XCTAssertEqual(created.disposition, .applied)

        try await AsyncTestWait.waitUntil("project canonical composer workspace") {
            window.workspaceManager.workspace(withID: workspace.id) != nil
        }
        let switched = await window.workspaceManager.requestWorkspaceSwitch(
            to: workspace, reason: "canonicalComposerWitness", silent: true
        )
        XCTAssertTrue(switched.didSwitch)
        let adopted = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        XCTAssertTrue(adopted)

        let host = agent.runtimeHost
        addTeardownBlock { @MainActor in
            if !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }
        XCTAssertFalse(host === bootstrapHost)
        XCTAssertEqual(host.route.identity.kind, .independent)
        XCTAssertEqual(host.workspaceActivation?.key.owner.workspaceID, workspace.id)
        XCTAssertTrue(host.workspaceActivation?.isCurrent == true)

        // 3. Submit through real composer projection + claim + executePresentedComposerSubmitAttempt on the canonical host.
        let navigation = AgentModeNavigationController()
        navigation.onAppear(isEmptyWorkspace: false, windowState: window, agentModeVM: agent)
        let editorTabID = try XCTUnwrap(agent.currentTabID)
        let editorSession = await agent.ensureSessionReady(tabID: editorTabID)
        editorSession.selectedAgent = .openCode
        var presentedTarget: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("canonical composer publishes submit target") {
            presentedTarget = AgentComposerProjection.props(vm: agent, subject: .currentTab).submitTarget
            return presentedTarget != nil
        }
        let target = try XCTUnwrap(presentedTarget)
        let prompt = "Submit through canonical independent runtime host"
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: prompt
        )
        guard case let .claimed(claim) = agent.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Canonical composer failed to claim input")
        }
        let sendTask = Task { @MainActor in
            await agent.executePresentedComposerSubmitAttempt(text: prompt, claim: claim)
        }
        var activeSession: AgentTabSession?
        try await AsyncTestWait.waitUntil("canonical composer launches scripted ACP provider") {
            guard let destinationTabID = agent.currentTabID,
                  let candidate = host.scope.sessions[destinationTabID],
                  candidate.acpController != nil, candidate.runID != nil else { return false }
            activeSession = candidate
            return true
        }
        let session = try XCTUnwrap(activeSession)
        let runID = try XCTUnwrap(session.runID)
        let controller = try XCTUnwrap(session.acpController)
        let controllerHost = await controller.hostForRoutingHandoff(expectedRunID: runID)
        let appHost = try XCTUnwrap(controllerHost as? ACPAgentSessionAppHost)
        var captured: MCPRunRoutingCleanupReceipt?
        try await AsyncTestWait.waitUntil("canonical composer routing receipt") {
            captured = appHost.test_originatingRoutingCleanupReceipt()
            return captured != nil
        }
        let receipt = try XCTUnwrap(captured)
        let generation = try XCTUnwrap(receipt.routingWaitGeneration)
        await MCPRoutingWaiter.notifyRouted(runID: runID, generation: generation)
        let submission = await sendTask.value
        XCTAssertEqual(submission, .submitted)
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        guard case let .unique(writer) = host.scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspace.id),
              writer.scope === host.scope, writer.session === session, writer.isCurrent
        else {
            return XCTFail("The submitted turn must retain its exact canonical writer")
        }
        if let producer = session.agentTask { await producer.value }

        var loaded: AgentSession?
        try await AsyncTestWait.waitUntil("canonical composer turn settles and automatically saves") {
            guard writer.isCurrent, !session.runState.isActive,
                  session.lastTerminalCommitRevision?.terminalState == .completed,
                  !session.isDirty, !host.scope.saveQueue.hasPendingSave(sessionID: sessionID)
            else { return false }
            loaded = try? await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            return writer.isCurrent && loaded != nil
        }
        XCTAssertEqual(provider.promptedMessages.count, 1)
        let stored = try XCTUnwrap(loaded)
        XCTAssertEqual(stored.transcript?.turns.compactMap { $0.request?.text }, [prompt])
        XCTAssertTrue(stored.toLiveItems().contains { $0.kind == .assistant && $0.text == reply })
    }

    /// Defect #1 (#1877): Mid-turn Codex input submitted through `executePresentedComposerSubmitAttempt`
    /// whose rollback becomes impossible because active-run streaming advances `sourceItemsRevision`
    /// before a pre-dispatch refusal must record an explicit `.notDispatched` diagnostic rather than
    /// failing silently.
    func testCanonicalMidTurnCodexComposerInputStreamingRefusalRecordsNotDispatchedDiagnostic() async throws {
        try await assertStreamingRefusal(files: [])
    }

    func testCanonicalMidTurnCodexStopRestoresUnsentFileAboveNewerDraftAfterStreaming() async throws {
        try await assertStreamingRefusal(files: [.init(source: .url("https://example.invalid/unsent.png"))])
    }

    private func assertStreamingRefusal(files: [AgentFileAttachment]) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonicalMidTurnCodexRefusal-\(UUID().uuidString)", isDirectory: true)
        let repoURL = directory.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-codex-midturn-\(UUID().uuidString)", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("Codex mid-turn test must not launch headless provider") },
            acp: { _, _ in preconditionFailure("Codex mid-turn test must not launch ACP provider") },
            controller: { _, _ in preconditionFailure("Codex mid-turn test must not launch ACP controller") }
        )
        let window = WindowState(domainRuntime: runtime, visibleAgentProviderResources: providerResources, mcpTransport: transport)
        window.apiSettingsViewModel.isCodexConnected = true
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let activeHost = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
            }
        }
        let agent = window.agentModeViewModel
        let sessionID = UUID()
        let sourceTab = ComposeTabState(name: "Codex Mid-Turn", activeAgentSessionID: sessionID)
        var workspace = WorkspaceModel(
            name: "Canonical Codex Workspace",
            repoPaths: [repoURL.path],
            customStoragePath: directory.appendingPathComponent("sessions", isDirectory: true)
        )
        workspace.composeTabs = [sourceTab]
        workspace.activeComposeTabID = sourceTab.id
        let persisted = AgentSession(
            id: sessionID, workspaceID: workspace.id, composeTabID: sourceTab.id,
            name: sourceTab.name,
            items: [AgentChatItemPersist(from: .user("Active turn prompt", sequenceIndex: 0))],
            agentKind: AgentProviderKind.codexExec.rawValue
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let created = try await authority.create(
            workspace,
            fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        XCTAssertEqual(created.disposition, .applied)
        try await AsyncTestWait.waitUntil("project codex workspace") {
            window.workspaceManager.workspace(withID: workspace.id) != nil
        }
        let switched = await window.workspaceManager.requestWorkspaceSwitch(
            to: workspace, reason: "canonicalCodexMidTurn", silent: true
        )
        XCTAssertTrue(switched.didSwitch)
        let adopted = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        XCTAssertTrue(adopted)
        let host = agent.runtimeHost
        addTeardownBlock { @MainActor in
            if !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }
        agent.setAgentModeActive(true)
        try await AsyncTestWait.waitUntil("select codex canonical tab") { agent.currentTabID == sourceTab.id }
        let session = await agent.ensureSessionReady(tabID: sourceTab.id, expectedWorkspaceID: workspace.id)
        session.selectedAgent = .codexExec
        let activeRunID = UUID()
        session.installRunID(activeRunID)
        let ownership = session.beginRunAttempt(source: "codex-midturn-streaming-test")
        session.runState = .running
        defer {
            session.runState = .idle
            _ = session.endRunAttempt(ifCurrent: ownership, source: "codex-midturn-streaming-test")
        }

        // Hold Codex's serial dispatch gate so the mid-turn submission queues behind the active turn.
        let predecessorTicket = session.codexDispatchSerialGate.issueTicket()
        defer { session.codexDispatchSerialGate.finish(predecessorTicket) }
        session.pendingFileAttachments = files
        let prompt = "Mid-turn Codex follow-up"
        var presentedTarget: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("canonical Codex composer publishes submit target") {
            presentedTarget = agent.makeComposerSubmitTarget(tabID: sourceTab.id, session: session)
            return presentedTarget != nil
        }
        let target = try XCTUnwrap(presentedTarget)
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: prompt
        )
        guard case let .claimed(claim) = agent.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Canonical Codex composer failed to claim mid-turn input")
        }
        let submission = await agent.executePresentedComposerSubmitAttempt(text: prompt, claim: claim)
        XCTAssertEqual(submission, .submitted)
        XCTAssertTrue(session.items.contains { $0.kind == .user && $0.text == prompt })

        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        // Simulate active-run streaming advancing `sourceItemsRevision` while the mid-turn input
        // is queued on the serial gate, then invalidate scheduled starts to force pre-dispatch refusal.
        let revisionBeforeStreaming = session.sourceItemsRevision
        session.appendItem(.assistant("Streaming assistant delta", sequenceIndex: session.nextSequenceIndex))
        XCTAssertGreaterThan(session.sourceItemsRevision, revisionBeforeStreaming)
        agent.storeDraftText(for: sourceTab.id, "Later unsent draft typing")
        session.stopState.invalidateScheduledStarts()

        session.codexDispatchSerialGate.finish(predecessorTicket)
        try await AsyncTestWait.waitUntil("mid-turn pre-dispatch refusal records notDispatched diagnostic") {
            session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" }
        }
        XCTAssertTrue(
            session.items.contains { $0.kind == .user && $0.text == prompt },
            "User row must stay retained when streaming advanced sourceItemsRevision"
        )
        XCTAssertTrue(
            session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" },
            "Refused mid-turn input must surface an explicit notDispatched diagnostic"
        )
        XCTAssertEqual(session.pendingFileAttachments, files)
        XCTAssertEqual(
            agent.draftRuntime.text(for: sourceTab.id),
            files.isEmpty ? "Later unsent draft typing" : prompt + "\nLater unsent draft typing",
            "Failed rollback must never clobber later user draft typing"
        )
        let compactedTranscript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .idle)
        XCTAssertTrue(
            compactedTranscript.turns.flatMap(\.allActivities).contains { $0.recoveryDiagnostic?.outcome == "notDispatched" },
            "notDispatched diagnostic must be preserved in canonical transcript projection"
        )
    }

    /// Matrix Row 1 (#1877): Active canonical Codex turn + queued second input + released composer
    /// must dispatch the second input physically exactly once (no fictitious owner-change refusal)
    /// while keeping the composer claim free for subsequent user input.
    func testCanonicalMidTurnCodexQueuedInputReleasesComposerAndDispatchesExactlyOnce() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: false)
    }

    func testCanonicalMidTurnCodexComposerSteersNewFileOnceAndPreservesOriginalReservation() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: true)
    }

    func testCodexBootstrapRefusalRestoresUnwrittenFileWithoutReplacingActiveReservation() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: true, bootstrapReady: false)
    }

    func testCodexCancelledDuringBootstrapRestoresUnattemptedSerialFiles() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: true, bootstrapReady: false, cancelDuringSetup: true)
    }

    func testCodexCancelledInsideCoordinatorBeforeWriteRestoresSerialFiles() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: true, cancelBeforeWrite: true)
    }

    func testExplicitSteerRestoresDraftIfApprovalArrivesBehindTheCodexDispatchGate() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: false, steer: .approval)
    }

    func testExplicitSteerDoesNotQueueAfterCodexLosesItsTurnIdentity() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: false, steer: .lostTurn)
    }

    func testExplicitSteerDoesNotRetryOrQueueAfterCodexReportsASuccessorTurn() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: false, steer: .successor)
    }

    func testExplicitSteerReachesTheIntendedCodexTurnOnce() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: false, steer: .accepted)
    }

    private enum ExplicitSteerCase {
        case accepted, approval, lostTurn, successor
    }

    private func assertCanonicalMidTurnCodexDispatch(
        withAttachment: Bool, bootstrapReady: Bool = true, cancelDuringSetup: Bool = false, cancelBeforeWrite: Bool = false,
        steer: ExplicitSteerCase? = nil
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonicalMidTurnCodexPositive-\(UUID().uuidString)", isDirectory: true)
        let repoURL = directory.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-codex-row1-\(UUID().uuidString)", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("Codex Row 1 test must not launch headless provider") },
            acp: { _, _ in preconditionFailure("Codex Row 1 test must not launch ACP provider") },
            controller: { _, _ in preconditionFailure("Codex Row 1 test must not launch ACP controller") }
        )
        let window = WindowState(domainRuntime: runtime, visibleAgentProviderResources: providerResources, mcpTransport: transport)
        window.apiSettingsViewModel.isCodexConnected = true
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let activeHost = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
            }
        }
        let agent = window.agentModeViewModel
        let sessionID = UUID()
        let sourceTab = ComposeTabState(name: "Codex Row 1", activeAgentSessionID: sessionID)
        var workspace = WorkspaceModel(
            name: "Canonical Codex Row 1 Workspace",
            repoPaths: [repoURL.path],
            customStoragePath: directory.appendingPathComponent("sessions", isDirectory: true)
        )
        workspace.composeTabs = [sourceTab]
        workspace.activeComposeTabID = sourceTab.id
        let persisted = AgentSession(
            id: sessionID, workspaceID: workspace.id, composeTabID: sourceTab.id,
            name: sourceTab.name,
            items: [AgentChatItemPersist(from: .user("First active turn", sequenceIndex: 0))],
            agentKind: AgentProviderKind.codexExec.rawValue
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let created = try await authority.create(
            workspace,
            fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        XCTAssertEqual(created.disposition, .applied)
        try await AsyncTestWait.waitUntil("project codex row 1 workspace") {
            window.workspaceManager.workspace(withID: workspace.id) != nil
        }
        let switched = await window.workspaceManager.requestWorkspaceSwitch(
            to: workspace, reason: "canonicalCodexRow1", silent: true
        )
        XCTAssertTrue(switched.didSwitch)
        let adopted = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        XCTAssertTrue(adopted)
        let host = agent.runtimeHost
        addTeardownBlock { @MainActor in
            if !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }
        agent.setAgentModeActive(true)
        try await AsyncTestWait.waitUntil("select codex row 1 tab") { agent.currentTabID == sourceTab.id }
        let session = await agent.ensureSessionReady(tabID: sourceTab.id, expectedWorkspaceID: workspace.id)
        session.selectedAgent = .codexExec

        var observerCancellations = 0
        if cancelBeforeWrite {
            host.codexCoordinator.testCodexSendObserverWaitEntered = {
                observerCancellations += 1
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        defer { host.codexCoordinator.testCodexSendObserverWaitEntered = nil }
        var bootstrapAttempts = 0
        if !bootstrapReady {
            agent.test_initializeRunService(mcpServerEnabler: {
                bootstrapAttempts += 1
                if cancelDuringSetup {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                }
                return false
            })
        }
        let controller = ComposerRoutingCodexController(rejectSteerWithSuccessor: steer == .successor)
        _ = try await controller.startOrResume(existing: nil, baseInstructions: "", model: "gpt-5.4", reasoningEffort: nil, serviceTier: nil)
        session.codexController = controller
        session.codexConversationID = "row1-thread-1"
        // Active Codex turns defer reconnect until idle, preserving the live controller across mid-turn steer.
        session.codexNeedsReconnect = true
        session.codexControllerFeatureState = .init(
            computerUseEnabled: false,
            goalSupportEnabled: CodexGoalSupport.isEnabled,
            reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled,
            memoriesEnabled: CodexMemories.isEnabled,
            capabilities: host.codexCoordinator.codexCapabilitiesForLaunch(session.isMCPRelated)
        )
        session.codexControllerWorkspacePaths = try host.codexCoordinator.runtimeWorkspacePathsProvider(session)
        session.codexControllerPermissionProfile = session.permissionProfile
        session.codexControllerTaskLabelKind = session.mcpControlContext?.taskLabelKind
        let activeRunID = UUID()
        session.installRunID(activeRunID)
        let ownership = session.beginRunAttempt(source: "codex-row1-positive")
        session.codexAuthoritativeActiveTurn = .init(
            threadID: "row1-thread-1",
            turnID: "row1-active-turn",
            turnKind: .user,
            controllerInstanceID: ObjectIdentifier(controller),
            controllerGeneration: session.codexControllerGeneration,
            runID: activeRunID,
            runAttemptID: ownership.attemptID
        )
        session.runState = .running
        defer {
            session.codexController = nil
            session.runState = .idle
            _ = session.endRunAttempt(ifCurrent: ownership, source: "codex-row1-positive")
        }

        var files: [AgentFileAttachment] = []
        if withAttachment {
            let original = AgentFileAttachment(source: .url("https://example.invalid/first.png"))
            let reservation = try XCTUnwrap(agent.attachmentRuntime.reserveAttachmentsForTurn([original], session: session))
            agent.attachmentRuntime.markAttachmentsConsumed(for: session, reservationID: reservation)
            XCTAssertEqual(session.attachmentTurnState, .consumed(reservationID: reservation, attachments: [original]))

            // Import a real managed copy and remove the source before dispatch.
            let image = directory.appendingPathComponent("second.png")
            let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="))
            try png.write(to: image)
            await agent.attachFiles(tabID: session.tabID, urls: [image]).value
            files = session.pendingFileAttachments
            guard case let .localFile(path) = try XCTUnwrap(files.first).source else { return XCTFail("Expected managed image") }
            XCTAssertNotEqual(path, image.path)
            try FileManager.default.removeItem(at: image)
            addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        }
        let originalTurnState = session.attachmentTurnState

        // Hold Codex's serial dispatch gate while submitting the second input.
        let serialGate = session.codexDispatchSerialGate
        let predecessorTicket = serialGate.issueTicket()
        defer { serialGate.finish(predecessorTicket) }
        let secondPrompt = "Second mid-turn input"
        if steer != nil { agent.storeDraftText(for: sourceTab.id, secondPrompt) }
        var presentedTarget: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("canonical Codex Row 1 publishes submit target") {
            presentedTarget = agent.makeComposerSubmitTarget(tabID: sourceTab.id, session: session)
            return presentedTarget != nil
        }
        let target = try XCTUnwrap(presentedTarget)
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: secondPrompt,
            requiresActiveSteering: steer != nil
        )
        guard case let .claimed(claim) = agent.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Canonical Codex composer failed to claim Row 1 second input")
        }
        let submission = await agent.executePresentedComposerSubmitAttempt(text: secondPrompt, claim: claim)
        XCTAssertEqual(submission, .submitted)
        XCTAssertFalse(
            host.scope.linkExecution?.composerSubmitClaimIsCurrent(claim) ?? true,
            "Composer claim must be released immediately after handing the queued input to the active run"
        )
        XCTAssertTrue(controller.submittedTurns.isEmpty)
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertEqual(session.attachmentTurnState, originalTurnState)
        if !bootstrapReady || cancelBeforeWrite {
            // Force a changed transcript so the receipt must classify the retained row.
            session.appendItem(.assistant("Active turn is streaming", sequenceIndex: session.nextSequenceIndex))
        }

        if steer != nil { XCTAssertEqual(session.draftText, "") }
        if steer == .approval { session.runState = .waitingForApproval }
        if steer == .lostTurn { session.codexAuthoritativeActiveTurn = nil }
        // Join the queued producer before checking the complete set of physical dispatches.
        let drainTicket = serialGate.issueTicket()
        var drained = false
        let drain = Task { @MainActor in
            guard await serialGate.awaitTurn(drainTicket) else { return }
            serialGate.finish(drainTicket)
            drained = true
        }
        defer {
            if !drained { serialGate.cancel(drainTicket) }
        }
        serialGate.finish(predecessorTicket)
        try await AsyncTestWait.waitUntil("queued second input producer drains", timeout: 5) { drained }
        await drain.value
        if let steer, steer != .accepted {
            let attemptedTurnIDs = controller.submittedTurns.map(\.expectedTurnID)
            XCTAssertEqual(attemptedTurnIDs, steer == .successor ? ["row1-active-turn"] : [])
            XCTAssertTrue(session.codexFallbackQueue.isEmpty)
            XCTAssertEqual(session.draftText, secondPrompt)
            XCTAssertFalse(session.items.contains { $0.kind == .user && $0.text == secondPrompt })
            XCTAssertTrue(session.pendingInstructions.isEmpty)
            return
        }
        if !bootstrapReady || cancelBeforeWrite {
            XCTAssertEqual(observerCancellations, cancelBeforeWrite ? 1 : 0)
            XCTAssertEqual(bootstrapAttempts, bootstrapReady ? 0 : 1)
            XCTAssertTrue(controller.submittedTurns.isEmpty)
            XCTAssertEqual(session.activeRunOwnership, ownership)
            XCTAssertEqual(session.attachmentTurnState, originalTurnState)
            XCTAssertEqual(session.pendingFileAttachments, files)
            XCTAssertEqual(session.draftText, secondPrompt)
            XCTAssertEqual(session.items.compactMap { $0.recoveryDiagnostic?.outcome }, ["notDispatched"])
            XCTAssertEqual(session.items.filter { $0.kind == .user && $0.text == secondPrompt }.map(\.attachments), [files])
            guard case let .localFile(path) = try XCTUnwrap(files.first).source else { return XCTFail("Expected file") }
            XCTAssertFalse(try Data(contentsOf: URL(fileURLWithPath: path)).isEmpty)
            return
        }
        let expectedText = AgentUserTurnPreparationPolicy.renderProviderMessage(text: secondPrompt, attachments: files, agent: .codexExec)
        XCTAssertEqual(controller.submittedTurns, [.init(text: expectedText, attachments: files, expectedTurnID: "row1-active-turn")])
        XCTAssertEqual(session.items.filter { $0.kind == .user && $0.text == secondPrompt }.map(\.attachments), [files])
        XCTAssertEqual(session.activeRunOwnership, ownership)
        XCTAssertEqual(session.attachmentTurnState, originalTurnState)
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertFalse(
            session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" },
            "Valid mid-turn queued input must not suffer a fictitious owner-change refusal"
        )
    }

    func testCanonicalMCPAutoEffortDoesNotSubmitIntoReplacementPresenterHost() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonicalEffortScope-\(UUID().uuidString)", isDirectory: true)
        let repoA = directory.appendingPathComponent("repo-a", isDirectory: true)
        let repoB = directory.appendingPathComponent("repo-b", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-effort-scope-\(UUID().uuidString)", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("MCP effort scope test must not launch a provider") },
            acp: { _, _ in preconditionFailure("MCP effort scope test must not launch an ACP provider") },
            controller: { _, _ in preconditionFailure("MCP effort scope test must not launch an ACP controller") }
        )
        let window = WindowState(domainRuntime: runtime, visibleAgentProviderResources: providerResources, mcpTransport: transport)
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let activeHost = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
            }
        }

        let sessionID = UUID()
        let tabA = ComposeTabState(name: "MCP origin", activeAgentSessionID: sessionID)
        let tabB = ComposeTabState(name: "Replacement presenter")
        var workspaceA = WorkspaceModel(
            name: "MCP origin", repoPaths: [repoA.path],
            customStoragePath: directory.appendingPathComponent("sessions-a", isDirectory: true)
        )
        workspaceA.composeTabs = [tabA]
        workspaceA.activeComposeTabID = tabA.id
        var workspaceB = WorkspaceModel(
            name: "Replacement presenter", repoPaths: [repoB.path],
            customStoragePath: directory.appendingPathComponent("sessions-b", isDirectory: true)
        )
        workspaceB.composeTabs = [tabB]
        workspaceB.activeComposeTabID = tabB.id
        let model = "claude-opus-5-5"
        let savedA = AgentSession(
            id: sessionID, workspaceID: workspaceA.id, composeTabID: tabA.id,
            name: tabA.name,
            items: [AgentChatItemPersist(from: .user("Original turn", sequenceIndex: 0))],
            agentKind: AgentProviderKind.claudeCode.rawValue, agentModel: model
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(savedA, for: workspaceA)
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        for workspace in [workspaceA, workspaceB] {
            _ = try await authority.create(
                workspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
            )
        }
        try await AsyncTestWait.waitUntil("project MCP effort workspaces") {
            window.workspaceManager.workspace(withID: workspaceA.id) != nil
                && window.workspaceManager.workspace(withID: workspaceB.id) != nil
        }

        let agent = window.agentModeViewModel
        let switchedA = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceA, reason: "MCP effort origin", silent: true)
        XCTAssertTrue(switchedA.didSwitch)
        let adoptedA = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
        XCTAssertTrue(adoptedA)
        let hostA = agent.runtimeHost
        addTeardownBlock { @MainActor in
            if !hostA.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([hostA.beginFinalShutdown()])
            }
        }
        let sessionA = await agent.ensureSessionReady(tabID: tabA.id, expectedWorkspaceID: workspaceA.id)
        sessionA.selectedAgent = .claudeCode
        sessionA.selectedModelRaw = model
        sessionA.runState = .idle
        sessionA.isMCPOriginated = true
        let context = try await agent.mcpActivateControlContext(
            forTabID: tabA.id, sessionID: sessionID, originatingConnectionID: nil
        )
        let itemsA = sessionA.items

        let suite = "CanonicalMCPEffortScope-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = GlobalSettingsStore(
            defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: directory.appendingPathComponent("settings.json"))
        )
        let backend = AgentRepromptDecisionBackend()
        let gate = AgentRepromptStartGate()
        await backend.setGate(gate)
        settings.setAutoEffortBackendRaw(backend.id.rawValue)
        settings.setAutoEffortEnabled(true)
        let decisions = try AgentTaskRouterRuntime(registrations: [.init(service: backend)], demandSource: settings)
        agent.modelRouterSettingsStore = settings
        agent.modelRouterRuntime = decisions
        addTeardownBlock { @MainActor in
            await gate.release()
            await decisions.teardown()
            await AgentRunSessionStore.cleanup(registration: context.registration)
            defaults.removePersistentDomain(forName: suite)
        }
        await decisions.reconcileDemand()
        try await AsyncTestWait.waitUntil("MCP effort backend ready") { decisions.isBackendReady(backend.id) }

        let dispatch = Task { @MainActor in
            try await agent.mcpDispatchInstruction(sessionID: sessionID, text: "Review the parser behavior", allowStartingRun: true)
        }
        defer {
            dispatch.cancel()
            Task { await gate.release() }
        }
        try await AsyncTestWait.waitUntil("MCP effort choice suspended") { await backend.requests.count == 1 }

        let switchedB = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceB, reason: "MCP effort replacement", silent: true)
        XCTAssertTrue(switchedB.didSwitch)
        let adoptedB = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceB.id)
        XCTAssertTrue(adoptedB)
        let hostB = agent.runtimeHost
        XCTAssertFalse(hostB === hostA)
        XCTAssertTrue(hostA.scope.mcp.controlledWriter(sessionID: sessionID)?.session === sessionA)
        XCTAssertNil(hostB.scope.sessions[tabA.id])

        await gate.release()
        guard case let .failure(error) = await dispatch.result else {
            return XCTFail("A presenter-scoped MCP submission must be refused after the host changes")
        }
        XCTAssertTrue(String(describing: error).contains("session changed"), "\(error)")
        XCTAssertNil(hostB.scope.sessions[tabA.id], "The replacement scope must not create a tab for the old MCP instruction")
        XCTAssertEqual(sessionA.items, itemsA)
        XCTAssertNil(sessionA.autoEffortJudgmentID)
    }

    /// Defect #2 (#1877): A waiting-instruction reply queued on canonical Host A must complete on
    /// Host A after a presenter workspace switch A -> B, and a waiting-instruction rollback after
    /// switching A -> B must mutate only Host A without touching Workspace B.
    func testCanonicalHostWaitingInstructionReplyCompletesAndRollsBackAcrossWorkspaceSwitch() async throws {
        try await assertWaitingReplyRollback(.none)
    }

    func testDeniedWaitingReplyRestoresFileAlongsideNewerDraftOnOriginalHost() async throws {
        try await assertWaitingReplyRollback(.image)
    }

    func testDeniedWaitingReplyRestoresTaggedFileAlongsideNewerDraftOnOriginalHost() async throws {
        try await assertWaitingReplyRollback(.tagged)
    }

    private enum WaitingAttachment { case none, image, tagged }

    private func assertWaitingReplyRollback(_ attachment: WaitingAttachment) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonicalWaitingReplySwitch-\(UUID().uuidString)", isDirectory: true)
        let repoA = directory.appendingPathComponent("repo-a", isDirectory: true)
        let repoB = directory.appendingPathComponent("repo-b", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        let path = "WaitingNote.swift"
        let contents = "let waitingReplyMarker = 417"
        if attachment == .tagged { try Data(contents.utf8).write(to: repoA.appendingPathComponent(path)) }
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-waiting-\(UUID().uuidString)", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("Waiting reply test must not launch headless provider") },
            acp: { _, _ in preconditionFailure("Waiting reply test must not launch ACP provider") },
            controller: { _, _ in preconditionFailure("Waiting reply test must not launch ACP controller") }
        )
        let window = WindowState(domainRuntime: runtime, visibleAgentProviderResources: providerResources, mcpTransport: transport)
        window.apiSettingsViewModel.isOpenCodeConnected = true
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let activeHost = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
            }
        }
        let agent = window.agentModeViewModel
        let sessionAID = UUID()
        let tabA = ComposeTabState(name: "Waiting A", activeAgentSessionID: sessionAID)
        let tabB = ComposeTabState(name: "Target B")
        var workspaceA = WorkspaceModel(
            name: "Waiting Workspace A", repoPaths: [repoA.path],
            customStoragePath: directory.appendingPathComponent("sessions-a", isDirectory: true)
        )
        workspaceA.composeTabs = [tabA]
        workspaceA.activeComposeTabID = tabA.id
        let savedA = AgentSession(
            id: sessionAID, workspaceID: workspaceA.id, composeTabID: tabA.id,
            name: tabA.name,
            items: [AgentChatItemPersist(from: .user("Waiting origin", sequenceIndex: 0))],
            agentKind: AgentProviderKind.openCode.rawValue
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(savedA, for: workspaceA)
        var workspaceB = WorkspaceModel(
            name: "Waiting Workspace B", repoPaths: [repoB.path],
            customStoragePath: directory.appendingPathComponent("sessions-b", isDirectory: true)
        )
        workspaceB.composeTabs = [tabB]
        workspaceB.activeComposeTabID = tabB.id

        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        _ = try await authority.create(
            workspaceA, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceA)
        )
        _ = try await authority.create(
            workspaceB, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceB)
        )
        try await AsyncTestWait.waitUntil("project waiting workspaces A and B") {
            window.workspaceManager.workspace(withID: workspaceA.id) != nil
                && window.workspaceManager.workspace(withID: workspaceB.id) != nil
        }

        let switchedA = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceA, reason: "waitingA", silent: true)
        XCTAssertTrue(switchedA.didSwitch)
        let adoptedA = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
        XCTAssertTrue(adoptedA)
        let hostA = agent.runtimeHost
        addTeardownBlock { @MainActor in
            if !hostA.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([hostA.beginFinalShutdown()])
            }
        }
        agent.setAgentModeActive(true)
        try await AsyncTestWait.waitUntil("select waiting tab A") { agent.currentTabID == tabA.id }
        let sessionA = await agent.ensureSessionReady(tabID: tabA.id, expectedWorkspaceID: workspaceA.id)
        XCTAssertEqual(sessionA.activeAgentSessionID, sessionAID)
        sessionA.selectedAgent = .openCode
        let commandA = try hostA.scope.admit(session: sessionA, expectedWorkspaceID: workspaceA.id)
        let linksA = try XCTUnwrap(hostA.scope.linkExecution)

        // 1. Accepted waiting-instruction reply completes on Host A after presenter switches A -> B.
        sessionA.installRunID(UUID())
        let waitOwnership1 = sessionA.beginRunAttempt(source: "waiting-reply-1")
        let waitID1 = UUID()
        let gate1 = sessionA.codexDispatchSerialGate.issueTicket()
        let waitingTask1 = Task { @MainActor in
            try await linksA.waitForInstruction(command: commandA, waitID: waitID1, prompt: "Next?", timeoutSeconds: nil)
        }
        defer {
            AgentSessionInteractionRuntime.cancelPendingInstruction(for: sessionA)
            waitingTask1.cancel()
            _ = sessionA.endRunAttempt(ifCurrent: waitOwnership1, source: "waiting-reply-1")
        }
        try await AsyncTestWait.waitUntil("continuation 1 installed") {
            sessionA.instructionWaitID == waitID1 && sessionA.instructionContinuation != nil
        }

        if attachment == .tagged { agent.addPendingTaggedFile(tabID: tabA.id, relativePath: path) }
        var target1: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("submit target 1 ready") {
            target1 = agent.makeComposerSubmitTarget(tabID: tabA.id, session: sessionA)
            return target1 != nil
        }
        let attempt1 = try AgentComposerSubmitAttempt(
            id: UUID(), target: XCTUnwrap(target1), inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "reply for host A"
        )
        guard case let .claimed(claim1) = agent.claimComposerSubmitForImmediatePresentation(attempt1) else {
            sessionA.codexDispatchSerialGate.finish(gate1)
            return XCTFail("Failed to claim waiting reply 1")
        }
        let submit1 = await agent.executePresentedComposerSubmitAttempt(text: "reply for host A", claim: claim1)
        guard submit1 == .submitted else {
            sessionA.codexDispatchSerialGate.finish(gate1)
            return XCTFail("Waiting reply was not admitted: \(submit1)")
        }

        // Switch presenter A -> B while reply is queued on Host A's serial gate.
        let switchedB = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceB, reason: "waitingB", silent: true)
        XCTAssertTrue(switchedB.didSwitch)
        let adoptedB = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceB.id)
        XCTAssertTrue(adoptedB)
        let hostB = agent.runtimeHost
        XCTAssertFalse(hostB === hostA)
        let sessionB = await agent.ensureSessionReady(tabID: tabB.id, expectedWorkspaceID: workspaceB.id)
        sessionB.draftText = "Workspace B draft"

        // Release Host A's serial gate: reply delivers to Host A; Workspace B stays untouched.
        sessionA.codexDispatchSerialGate.finish(gate1)
        let response1 = try await waitingTask1.value
        _ = sessionA.endRunAttempt(ifCurrent: waitOwnership1, source: "waiting-reply-1")
        if attachment == .tagged {
            let delivered = try XCTUnwrap(response1.text)
            XCTAssertTrue(delivered.contains("reply for host A"))
            XCTAssertTrue(delivered.contains(contents))
            XCTAssertTrue(sessionA.pendingTaggedFileAttachments.isEmpty)
        } else {
            XCTAssertEqual(response1.text, "reply for host A")
        }
        XCTAssertEqual(sessionB.draftText, "Workspace B draft")
        XCTAssertTrue(sessionB.items.isEmpty)

        // 2. Rejected waiting-instruction rollback after A -> B switch mutates only Host A.
        let switchedBackA = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceA, reason: "waitingBackA", silent: true)
        XCTAssertTrue(switchedBackA.didSwitch)
        let adoptedBackA = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
        XCTAssertTrue(adoptedBackA)
        XCTAssertTrue(agent.runtimeHost === hostA)

        sessionA.installRunID(UUID())
        let waitOwnership2 = sessionA.beginRunAttempt(source: "waiting-reply-2")
        let waitID2 = UUID()
        let gate2 = sessionA.codexDispatchSerialGate.issueTicket()
        let waitingTask2 = Task { @MainActor in
            try await linksA.waitForInstruction(command: commandA, waitID: waitID2, prompt: "Next 2?", timeoutSeconds: nil)
        }
        defer {
            AgentSessionInteractionRuntime.cancelPendingInstruction(for: sessionA)
            waitingTask2.cancel()
            _ = sessionA.endRunAttempt(ifCurrent: waitOwnership2, source: "waiting-reply-2")
        }
        try await AsyncTestWait.waitUntil("continuation 2 installed") {
            sessionA.instructionWaitID == waitID2 && sessionA.instructionContinuation != nil
        }

        let files = attachment == .image ? [AgentFileAttachment(source: .url("https://example.invalid/reply.png"))] : []
        sessionA.pendingFileAttachments = files
        if attachment == .tagged { agent.addPendingTaggedFile(tabID: tabA.id, relativePath: path) }
        let tags = sessionA.pendingTaggedFileAttachments
        XCTAssertEqual(tags.map(\.relativePath), attachment == .tagged ? [path] : [])
        let target2 = try XCTUnwrap(agent.makeComposerSubmitTarget(tabID: tabA.id, session: sessionA))
        let attempt2 = AgentComposerSubmitAttempt(
            id: UUID(), target: target2, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "rolled back reply"
        )
        guard case let .claimed(claim2) = agent.claimComposerSubmitForImmediatePresentation(attempt2) else {
            sessionA.codexDispatchSerialGate.finish(gate2)
            return XCTFail("Failed to claim waiting reply 2")
        }
        let submit2 = await agent.executePresentedComposerSubmitAttempt(text: "rolled back reply", claim: claim2)
        guard submit2 == .submitted else {
            sessionA.codexDispatchSerialGate.finish(gate2)
            return XCTFail("Second waiting reply was not admitted: \(submit2)")
        }
        let row = try XCTUnwrap(sessionA.items.last { $0.kind == .user && $0.text == "rolled back reply" })
        XCTAssertEqual(row.attachments, files)
        XCTAssertEqual(row.taggedFileAttachments, tags)
        XCTAssertTrue(sessionA.pendingTaggedFileAttachments.isEmpty)

        // Switch presenter A -> B and invalidate continuation on Host A before releasing gate2.
        let switchedB2 = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceB, reason: "waitingB2", silent: true)
        XCTAssertTrue(switchedB2.didSwitch)
        let adoptedB2 = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceB.id)
        XCTAssertTrue(adoptedB2)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: sessionA)
        _ = try? await waitingTask2.value

        XCTAssertTrue(sessionA.pendingFileAttachments.isEmpty)
        if attachment != .none { sessionA.draftText = "newer typing" }
        sessionA.codexDispatchSerialGate.finish(gate2)
        try await AsyncTestWait.waitUntil("Host A settles rejected waiting reply") {
            !sessionA.items.contains { $0.kind == .user && $0.text == "rolled back reply" }
                || sessionA.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" }
        }
        XCTAssertEqual(hostA.scope.drafts.text(for: tabA.id), attachment != .none ? "rolled back reply\nnewer typing" : "rolled back reply")
        XCTAssertEqual(sessionA.pendingFileAttachments, files)
        XCTAssertEqual(sessionA.pendingTaggedFileAttachments, tags)
        XCTAssertTrue(sessionB.pendingFileAttachments.isEmpty)
        XCTAssertTrue(sessionB.pendingTaggedFileAttachments.isEmpty)
        if attachment == .none { XCTAssertFalse(sessionA.items.contains { $0.kind == .user && $0.text == "rolled back reply" }) }
        XCTAssertEqual(sessionB.draftText, "Workspace B draft", "Host A rollback must never overwrite Workspace B draft")
        XCTAssertTrue(sessionB.items.isEmpty)
        XCTAssertTrue(agent.repromptUIStore.recoveries.isEmpty, "Workspace B presenter must not receive Host A recovery UI")
    }
}

@MainActor
private extension AgentModeViewModel {
    func referenceCurrentStatusSnapshot() -> AgentStatusPillsSnapshot {
        #if DEBUG
            test_statusPillsSnapshotBuildCount += 1
        #endif
        return AgentStatusPillsSnapshot(
            currentTabID: currentTabID,
            selectedWorkflow: selectedWorkflow,
            stagedSlashCommand: stagedSlashCommandProps(tabID: currentTabID),
            selectedAgent: selectedAgent,
            autoEditPermissionGuidance: autoEditPermissionGuidance,
            runState: runState,
            autoEditEnabled: autoEditEnabled,
            interviewFirst: interviewFirst,
            modelRouter: modelRouterPillProps(),
            autoEffort: autoEffortPillProps(),
            executionLocation: executionLocationProps(tabID: currentTabID),
            activeAgentSessionID: activeSession?.activeAgentSessionID,
            activeRunID: activeSession?.runID,
            monitor: currentMonitorPillProps(),
            reprompt: repromptPillProps(),
            usageBalancing: usageBalancingPillProps(tabID: currentTabID),
            usagePill: usagePillInput(for: activeSession, currentTabID: currentTabID, isCurrentSubject: true)
        )
    }
}
