import Combine
import Foundation
import Observation
import os
@testable import RepoPromptApp
import RepoPromptSettingsCore
import RepoPromptWorkspaceCore
import XCTest

@MainActor
final class ContextBuilderGlobalBehaviorSettingsTests: XCTestCase {
    func testAnalysisTokenBudgetNormalizationPreservesBoundsAndClampsOutsideValues() {
        let range = ContextBuilderDefaults.analysisTokenBudgetRange

        XCTAssertEqual(ContextBuilderDefaults.normalizedAnalysisTokenBudget(range.lowerBound - 1), range.lowerBound)
        XCTAssertEqual(ContextBuilderDefaults.normalizedAnalysisTokenBudget(range.lowerBound), range.lowerBound)
        XCTAssertEqual(ContextBuilderDefaults.normalizedAnalysisTokenBudget(range.upperBound), range.upperBound)
        XCTAssertEqual(ContextBuilderDefaults.normalizedAnalysisTokenBudget(range.upperBound + 1), range.upperBound)
    }

    func testUIBudgetUsesContextBudgetWhenFollowUpAnalysisDisabled() {
        var settings = ContextBuilderDefaults.behaviorSettings
        settings.contextTokenBudget = 43210
        settings.analysisTokenBudget = 54321
        settings.followUpAnalysisEnabled = false

        XCTAssertEqual(ContextBuilderBudgetResolver.resolveUIBudget(behaviorSettings: settings), 43210)
    }

    func testUIBudgetUsesAnalysisBudgetWhenFollowUpAnalysisEnabled() {
        var settings = ContextBuilderDefaults.behaviorSettings
        settings.contextTokenBudget = 43210
        settings.analysisTokenBudget = 54321
        settings.followUpAnalysisEnabled = true

        XCTAssertEqual(ContextBuilderBudgetResolver.resolveUIBudget(behaviorSettings: settings), 54321)
    }

    func testMCPBudgetUsesContextBudgetForOmittedAndClarify() {
        var settings = ContextBuilderDefaults.behaviorSettings
        settings.contextTokenBudget = 43210
        settings.analysisTokenBudget = 54321

        for wantsResponse in [false, ContextBuilderResponseType.clarify.wantsResponse] {
            XCTAssertEqual(
                ContextBuilderBudgetResolver.resolveMCPBudget(
                    wantsResponse: wantsResponse,
                    behaviorSettings: settings
                ),
                43210
            )
        }
    }

    func testMCPBudgetUsesAnalysisBudgetForPlanQuestionAndReviewRegardlessOfFollowUpAnalysis() {
        for followUpAnalysisEnabled in [false, true] {
            var settings = ContextBuilderDefaults.behaviorSettings
            settings.contextTokenBudget = 43210
            settings.analysisTokenBudget = 54321
            settings.followUpAnalysisEnabled = followUpAnalysisEnabled

            for responseType in [
                ContextBuilderResponseType.plan,
                .question,
                .review
            ] {
                XCTAssertEqual(
                    ContextBuilderBudgetResolver.resolveMCPBudget(
                        wantsResponse: responseType.wantsResponse,
                        behaviorSettings: settings
                    ),
                    54321,
                    responseType.rawValue
                )
            }
        }
    }

    func testUIRunKeepsBehaviorCapturedAtLaunch() {
        let settings = ContextBuilderBehaviorSettings(
            contextTokenBudget: 43210,
            analysisTokenBudget: 54321,
            enhancementMode: .augment,
            questionTimeoutSeconds: 91,
            allowUIClarifyingQuestions: false,
            allowMCPClarifyingQuestions: true,
            followUpAnalysisEnabled: true
        )

        let captured = ContextBuilderRunBehavior.ui(settings: settings, selectedFollowUp: .review)

        XCTAssertEqual(captured.tokenBudget, 54321)
        XCTAssertEqual(captured.enhancementMode, .augment)
        XCTAssertEqual(captured.questionTimeoutSeconds, 91)
        XCTAssertFalse(captured.allowClarifyingQuestions)
        XCTAssertEqual(captured.automaticFollowUp, .review)
    }

    func testMCPRunBehaviorAppliesInactiveTargetSafety() {
        var settings = ContextBuilderDefaults.behaviorSettings
        settings.contextTokenBudget = 43210
        settings.analysisTokenBudget = 54321
        settings.allowMCPClarifyingQuestions = true
        settings.followUpAnalysisEnabled = true

        let active = ContextBuilderRunBehavior.mcp(
            settings: settings,
            wantsResponse: true,
            targetIsActive: true
        )
        let inactive = ContextBuilderRunBehavior.mcp(
            settings: settings,
            wantsResponse: false,
            targetIsActive: false
        )

        XCTAssertEqual(active.tokenBudget, 54321)
        XCTAssertTrue(active.allowClarifyingQuestions)
        XCTAssertNil(active.automaticFollowUp)
        XCTAssertEqual(inactive.tokenBudget, 43210)
        XCTAssertFalse(inactive.allowClarifyingQuestions)
        XCTAssertNil(inactive.automaticFollowUp)
    }

    // MARK: - Presentation projection (#810)

    /// Desired settings that disagree with every captured decision below, so any live read
    /// in an active readout would produce a different label.
    private static let conflictingDesiredSettings = ContextBuilderBehaviorSettings(
        contextTokenBudget: 70000,
        analysisTokenBudget: 90000,
        enhancementMode: .fullRewrite,
        questionTimeoutSeconds: 300,
        allowUIClarifyingQuestions: true,
        allowMCPClarifyingQuestions: true,
        followUpAnalysisEnabled: true
    )

    func testIdlePresentationFollowsDesiredSettingsImmediately() {
        var desired = Self.conflictingDesiredSettings
        desired.followUpAnalysisEnabled = false

        let before = ContextBuilderBehaviorPresentation.resolve(
            isRunning: false,
            activeRunBehavior: nil,
            desiredSettings: desired,
            selectedFollowUp: .plan
        )
        XCTAssertFalse(before.isActive)
        XCTAssertFalse(before.isUnavailable)
        XCTAssertEqual(before.tokenBudgetLabel, "70k")
        XCTAssertEqual(before.headerTitle, "Task Description")
        XCTAssertTrue(before.instructionsPlaceholder.hasPrefix("Describe your task here..."))
        XCTAssertEqual(before.modeLabel, "Rewrite")
        XCTAssertEqual(before.allowsClarifyingQuestions, true)
        XCTAssertEqual(before.questionIndicatorSymbolName, "questionmark.circle.fill")
        XCTAssertNil(before.automaticFollowUp)
        XCTAssertFalse(before.isAutomaticFollowUpEnabled)
        XCTAssertEqual(before.automaticFollowUpPresentation, .off)
        XCTAssertEqual(before.automaticFollowUpIndicatorSymbolName, "bolt")
        XCTAssertEqual(
            before.summaryLines,
            [
                "Context Builder Settings",
                "Token budget: 70k",
                "Prompt mode: Rewrite",
                "Clarifying questions: On",
                "Question timeout: 5 min"
            ]
        )

        desired.followUpAnalysisEnabled = true
        desired.enhancementMode = .preserve
        desired.allowUIClarifyingQuestions = false
        let after = ContextBuilderBehaviorPresentation.resolve(
            isRunning: false,
            activeRunBehavior: nil,
            desiredSettings: desired,
            selectedFollowUp: .review
        )
        XCTAssertEqual(after.tokenBudgetLabel, "90k")
        XCTAssertEqual(after.headerTitle, "Build Context")
        XCTAssertEqual(after.instructionsPlaceholder, "Describe what files to look for (your instructions won't be modified)")
        XCTAssertEqual(after.modeLabel, "Preserve")
        XCTAssertEqual(after.automaticFollowUp, .review)
        XCTAssertEqual(after.automaticFollowUpPresentation, .enabled(.review))
        XCTAssertEqual(after.automaticFollowUpIndicatorSymbolName, "bolt.fill")
        XCTAssertEqual(after.allowsClarifyingQuestions, false)
        XCTAssertEqual(after.questionIndicatorSymbolName, "questionmark.circle")
        XCTAssertEqual(
            after.summaryLines,
            [
                "Context Builder Settings",
                "Token budget: 90k",
                "Prompt mode: Preserve",
                "Clarifying questions: Off"
            ]
        )
    }

    func testActiveUIPresentationUsesCapturedBehaviorDespiteConflictingDesiredSettings() {
        let captured = ContextBuilderRunBehavior(
            tokenBudget: 43000,
            enhancementMode: .augment,
            questionTimeoutSeconds: 91,
            allowClarifyingQuestions: false,
            automaticFollowUp: nil
        )

        let presentation = ContextBuilderBehaviorPresentation.resolve(
            isRunning: true,
            activeRunBehavior: captured,
            desiredSettings: Self.conflictingDesiredSettings,
            selectedFollowUp: .plan
        )

        XCTAssertEqual(presentation, .active(captured))
        XCTAssertTrue(presentation.isActive)
        XCTAssertFalse(presentation.isUnavailable)
        XCTAssertEqual(presentation.tokenBudgetLabel, "43k")
        XCTAssertEqual(presentation.headerTitle, "Additional Context (Optional)")
        XCTAssertEqual(presentation.instructionsPlaceholder, "Add extra details to help the agent find relevant files and enhance your prompt")
        XCTAssertEqual(presentation.modeLabel, "Augment")
        XCTAssertEqual(presentation.questionTimeoutSeconds, 91)
        XCTAssertEqual(presentation.allowsClarifyingQuestions, false)
        XCTAssertEqual(presentation.questionIndicatorSymbolName, "questionmark.circle")
        // Valid nil capture is Off for this run, not unavailable, even though the desired
        // follow-up preference is enabled.
        XCTAssertNil(presentation.automaticFollowUp)
        XCTAssertFalse(presentation.isAutomaticFollowUpEnabled)
        XCTAssertEqual(presentation.automaticFollowUpPresentation, .off)
        XCTAssertEqual(presentation.automaticFollowUpIndicatorSymbolName, "bolt")
        XCTAssertEqual(
            presentation.summaryLines,
            [
                "Current run settings",
                "Token budget: 43k",
                "Prompt mode: Augment",
                "Clarifying questions: Off"
            ]
        )
    }

    func testActiveMCPPresentationUsesCapturedPermissionWhileDesiredPermissionsAllowQuestions() {
        var settings = Self.conflictingDesiredSettings
        settings.questionTimeoutSeconds = 120
        // Inactive workspace target suppresses MCP questions even though both desired toggles are on.
        let captured = ContextBuilderRunBehavior.mcp(
            settings: settings,
            wantsResponse: true,
            targetIsActive: false
        )

        let presentation = ContextBuilderBehaviorPresentation.resolve(
            isRunning: true,
            activeRunBehavior: captured,
            desiredSettings: Self.conflictingDesiredSettings,
            selectedFollowUp: .plan
        )

        XCTAssertEqual(presentation.allowsClarifyingQuestions, false)
        XCTAssertEqual(presentation.questionIndicatorSymbolName, "questionmark.circle")
        XCTAssertEqual(presentation.tokenBudgetLabel, "90k")
        XCTAssertEqual(
            presentation.summaryLines,
            [
                "Current run settings",
                "Token budget: 90k",
                "Prompt mode: Rewrite",
                "Clarifying questions: Off"
            ]
        )
        // MCP response intent is separate authority; the projection carries no UI follow-up
        // for MCP runs and must not be read as "no response".
        XCTAssertNil(presentation.automaticFollowUp)
        XCTAssertFalse(presentation.isUnavailable)

        let activeTarget = ContextBuilderBehaviorPresentation.resolve(
            isRunning: true,
            activeRunBehavior: ContextBuilderRunBehavior.mcp(
                settings: settings,
                wantsResponse: false,
                targetIsActive: true
            ),
            desiredSettings: Self.conflictingDesiredSettings,
            selectedFollowUp: .plan
        )
        XCTAssertEqual(activeTarget.allowsClarifyingQuestions, true)
        XCTAssertEqual(activeTarget.tokenBudgetLabel, "70k")
        XCTAssertTrue(activeTarget.summaryLines.contains("Clarifying questions: On"))
        XCTAssertTrue(activeTarget.summaryLines.contains("Question timeout: 2 min"))
    }

    func testActiveWithoutCaptureIsUnavailableRatherThanLiveOrOff() {
        let presentation = ContextBuilderBehaviorPresentation.resolve(
            isRunning: true,
            activeRunBehavior: nil,
            desiredSettings: Self.conflictingDesiredSettings,
            selectedFollowUp: .plan
        )

        XCTAssertEqual(presentation, .unavailable)
        XCTAssertTrue(presentation.isActive)
        XCTAssertTrue(presentation.isUnavailable)
        XCTAssertNil(presentation.behavior)
        XCTAssertNil(presentation.enhancementMode)
        XCTAssertNil(presentation.allowsClarifyingQuestions)
        XCTAssertNil(presentation.questionTimeoutSeconds)
        XCTAssertEqual(presentation.tokenBudgetLabel, "Unavailable")
        XCTAssertEqual(presentation.modeLabel, "Unavailable")
        XCTAssertEqual(presentation.headerTitle, "Context Builder")
        XCTAssertEqual(presentation.headerTooltip, "Current run settings unavailable")
        XCTAssertEqual(presentation.instructionsPlaceholder, "Current run settings unavailable")
        XCTAssertEqual(presentation.questionIndicatorSymbolName, "questionmark.circle.dashed")
        XCTAssertEqual(presentation.summaryLines, ["Current run settings unavailable"])
        // Unknown follow-up is neither Off nor enabled.
        XCTAssertNil(presentation.automaticFollowUp)
        XCTAssertFalse(presentation.isAutomaticFollowUpEnabled)
        XCTAssertEqual(presentation.automaticFollowUpPresentation, .unavailable)
        XCTAssertEqual(presentation.automaticFollowUpIndicatorSymbolName, "bolt.trianglebadge.exclamationmark")
    }

    func testIdlePresentationNormalizesDesiredAnalysisBudgetWhileCapturedBudgetStaysVerbatim() {
        let range = ContextBuilderDefaults.analysisTokenBudgetRange
        var desired = Self.conflictingDesiredSettings
        desired.followUpAnalysisEnabled = true

        desired.analysisTokenBudget = range.lowerBound - 10000
        let low = ContextBuilderBehaviorPresentation.resolve(
            isRunning: false,
            activeRunBehavior: nil,
            desiredSettings: desired,
            selectedFollowUp: .plan
        )
        XCTAssertEqual(low.behavior?.tokenBudget, range.lowerBound)

        desired.analysisTokenBudget = range.upperBound + 50000
        let high = ContextBuilderBehaviorPresentation.resolve(
            isRunning: false,
            activeRunBehavior: nil,
            desiredSettings: desired,
            selectedFollowUp: .plan
        )
        XCTAssertEqual(high.behavior?.tokenBudget, range.upperBound)

        // A captured effective budget outside the preference range is displayed as captured.
        let captured = ContextBuilderRunBehavior(
            tokenBudget: range.lowerBound - 10000,
            enhancementMode: .augment,
            questionTimeoutSeconds: 60,
            allowClarifyingQuestions: true,
            automaticFollowUp: .plan
        )
        let active = ContextBuilderBehaviorPresentation.resolve(
            isRunning: true,
            activeRunBehavior: captured,
            desiredSettings: desired,
            selectedFollowUp: .plan
        )
        XCTAssertEqual(active.behavior?.tokenBudget, range.lowerBound - 10000)
        XCTAssertEqual(active.tokenBudgetLabel, "\((range.lowerBound - 10000) / 1000)k")
    }

    func testSettledRunReturnsToIdleAuthorityEvenIfStaleCaptureIsOffered() {
        let stale = ContextBuilderRunBehavior(
            tokenBudget: 43000,
            enhancementMode: .augment,
            questionTimeoutSeconds: 91,
            allowClarifyingQuestions: false,
            automaticFollowUp: nil
        )

        let presentation = ContextBuilderBehaviorPresentation.resolve(
            isRunning: false,
            activeRunBehavior: stale,
            desiredSettings: Self.conflictingDesiredSettings,
            selectedFollowUp: .question
        )

        XCTAssertEqual(
            presentation,
            .idle(ContextBuilderRunBehavior.ui(settings: Self.conflictingDesiredSettings, selectedFollowUp: .question))
        )
        XCTAssertEqual(presentation.tokenBudgetLabel, "90k")
        XCTAssertEqual(presentation.modeLabel, "Rewrite")
        XCTAssertEqual(presentation.automaticFollowUp, .question)
        XCTAssertEqual(presentation.allowsClarifyingQuestions, true)
    }

    func testAutomaticFollowUpTooltipDescribesDesiredOrCapturedIntent() {
        var desired = Self.conflictingDesiredSettings
        desired.followUpAnalysisEnabled = false
        let idleOff = ContextBuilderBehaviorPresentation.resolve(
            isRunning: false,
            activeRunBehavior: nil,
            desiredSettings: desired,
            selectedFollowUp: .review
        )
        XCTAssertEqual(
            idleOff.automaticFollowUpTooltip(planModelName: "Model A"),
            "Automatic follow-up: Off\n\nTurn on to run the selected analysis after Context Builder"
        )

        desired.followUpAnalysisEnabled = true
        desired.analysisTokenBudget = ContextBuilderDefaults.analysisTokenBudgetRange.lowerBound - 10000
        let idleOn = ContextBuilderBehaviorPresentation.resolve(
            isRunning: false,
            activeRunBehavior: nil,
            desiredSettings: desired,
            selectedFollowUp: .question
        )
        let normalizedBudget = ContextBuilderDefaults.analysisTokenBudgetRange.lowerBound / 1000
        XCTAssertEqual(
            idleOn.automaticFollowUpTooltip(planModelName: "Model A"),
            "Auto-run answer after Context Builder\n\nUses Model A with \(normalizedBudget)k tokens"
        )

        let capturedOff = ContextBuilderRunBehavior(
            tokenBudget: 43000,
            enhancementMode: .augment,
            questionTimeoutSeconds: 91,
            allowClarifyingQuestions: false,
            automaticFollowUp: nil
        )
        let activeOff = ContextBuilderBehaviorPresentation.resolve(
            isRunning: true,
            activeRunBehavior: capturedOff,
            desiredSettings: desired,
            selectedFollowUp: .question
        )
        XCTAssertEqual(activeOff.automaticFollowUpTooltip(planModelName: "Model A"), "Automatic follow-up: Off for this run")

        let capturedOn = ContextBuilderRunBehavior(
            tokenBudget: 43000,
            enhancementMode: .augment,
            questionTimeoutSeconds: 91,
            allowClarifyingQuestions: false,
            automaticFollowUp: .plan
        )
        let activeOn = ContextBuilderBehaviorPresentation.resolve(
            isRunning: true,
            activeRunBehavior: capturedOn,
            desiredSettings: desired,
            selectedFollowUp: .question
        )
        XCTAssertEqual(
            activeOn.automaticFollowUpTooltip(planModelName: "Model A"),
            "Auto-run plan after Context Builder\n\nUses Model A with 43k tokens"
        )

        XCTAssertEqual(
            ContextBuilderBehaviorPresentation.unavailable.automaticFollowUpTooltip(planModelName: "Model A"),
            "Current run settings unavailable"
        )
    }

    func testQuestionTimeoutLabelUsesWholeMinutesOnlyWhenExact() {
        XCTAssertEqual(ContextBuilderBehaviorPresentation.questionTimeoutLabel(30), "30 sec")
        XCTAssertEqual(ContextBuilderBehaviorPresentation.questionTimeoutLabel(60), "1 min")
        XCTAssertEqual(ContextBuilderBehaviorPresentation.questionTimeoutLabel(91), "91 sec")
        XCTAssertEqual(ContextBuilderBehaviorPresentation.questionTimeoutLabel(300), "5 min")
    }

    func testFollowUpAnalysisRemainsGlobalAcrossTabSwitches() async throws {
        let settingsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextBuilderGlobalTabSettings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: settingsRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: settingsRoot) }
        let suiteName = "ContextBuilderGlobalTabSettings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(
                fileURL: settingsRoot.appendingPathComponent("Settings/globalSettings.json")
            )
        )
        var globalBehavior = store.contextBuilderBehaviorSettings()
        globalBehavior.followUpAnalysisEnabled = true
        store.setContextBuilderBehaviorSettings(globalBehavior, commit: false)

        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let composition = WindowStateCompositionFactory.make(
            windowID: -602,
            sharedMCPService: MCPService(),
            settingsStore: store,
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        defer {
            composition.contextBuilderAgentViewModel.prepareForWindowClose()
            composition.mcpServer.stopServiceObservation()
            composition.workspaceManager.prepareForWindowClose()
        }
        await composition.workspaceManager.awaitInitialized()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextBuilderGlobalTabSettings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = composition.workspaceManager.createWorkspace(
            name: "Context Builder global tab settings",
            repoPaths: [root.path],
            ephemeral: true
        )
        await composition.workspaceManager.switchWorkspace(
            to: workspace,
            saveState: false,
            reason: #function
        )

        let firstPromptID = UUID()
        let secondPromptID = UUID()
        let firstTab = ComposeTabState(
            name: "First",
            contextBuilder: ContextBuilderTabConfig(
                instructions: "First instructions",
                followUpTypeRaw: ContextBuilderFollowUpType.plan.rawValue,
                selectedContextBuilderPromptIDs: [firstPromptID]
            )
        )
        let secondTab = ComposeTabState(
            name: "Second",
            contextBuilder: ContextBuilderTabConfig(
                instructions: "Second instructions",
                followUpTypeRaw: ContextBuilderFollowUpType.review.rawValue,
                selectedContextBuilderPromptIDs: [secondPromptID]
            )
        )
        let workspaceIndex = try XCTUnwrap(
            composition.workspaceManager.workspaces.firstIndex { $0.id == workspace.id }
        )
        composition.workspaceManager.workspaces[workspaceIndex].composeTabs = [firstTab, secondTab]
        composition.workspaceManager.workspaces[workspaceIndex].activeComposeTabID = firstTab.id
        composition.promptManager.loadComposeTabsFromWorkspace(
            composition.workspaceManager.workspaces[workspaceIndex],
            syncPromptText: true
        )

        let storeEmissions = OSAllocatedUnfairLock(initialState: 0)
        let subscription = store.observeChanges { _ in storeEmissions.withLock { $0 += 1 } }
        defer { subscription.cancel() }

        await composition.promptManager.switchComposeTab(firstTab.id)
        let viewModel = composition.contextBuilderAgentViewModel
        XCTAssertEqual(viewModel.contextBuilderInstructions, "First instructions")
        XCTAssertEqual(viewModel.selectedContextBuilderPromptIDs, [firstPromptID])
        XCTAssertEqual(viewModel.selectedFollowUpType, .plan)
        XCTAssertTrue(viewModel.followUpAnalysisEnabled)

        await composition.promptManager.switchComposeTab(secondTab.id)
        XCTAssertEqual(viewModel.contextBuilderInstructions, "Second instructions")
        XCTAssertEqual(viewModel.selectedContextBuilderPromptIDs, [secondPromptID])
        XCTAssertEqual(viewModel.selectedFollowUpType, .review)
        XCTAssertTrue(viewModel.followUpAnalysisEnabled)
        XCTAssertEqual(storeEmissions.withLock { $0 }, 0)
    }

    private func withObservationFixture(
        _ body: @MainActor (ContextBuilderAgentViewModel) throws -> Void
    ) async throws {
        let settingsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextBuilderObservationIsolation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: settingsRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: settingsRoot) }

        let suiteName = "ContextBuilderObservationIsolation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(
                fileURL: settingsRoot.appendingPathComponent("Settings/globalSettings.json")
            )
        )

        // MCPServerViewModel reads shared auto-start synchronously at construction.
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let composition = WindowStateCompositionFactory.make(
            windowID: -603,
            sharedMCPService: MCPService(),
            settingsStore: store,
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        defer {
            composition.contextBuilderAgentViewModel.prepareForWindowClose()
            composition.mcpServer.stopServiceObservation()
            composition.workspaceManager.prepareForWindowClose()
        }
        await composition.workspaceManager.awaitInitialized()

        try body(composition.contextBuilderAgentViewModel)
    }

    func testContextBuilderViewModelObservationIsolatesBehaviorSettingsFromAgentLog() async throws {
        try await withObservationFixture { viewModel in
            let store = viewModel.settingsManager
            let initialBudget = viewModel.contextTokenBudget
            let updatedBudget = initialBudget == 95000 ? 110_000 : 95000
            let budgetChanged = OSAllocatedUnfairLock(initialState: false)
            let logChanged = OSAllocatedUnfairLock(initialState: false)

            withObservationTracking {
                _ = viewModel.contextTokenBudget
            } onChange: {
                budgetChanged.withLock { $0 = true }
            }

            withObservationTracking {
                _ = viewModel.agentLog
            } onChange: {
                logChanged.withLock { $0 = true }
            }

            viewModel.agentLog = [AgentLogEntry(timestamp: Date(), type: .system, message: "Log update")]
            XCTAssertTrue(logChanged.withLock { $0 })
            store.setShowTooltips(!store.showTooltips(), commit: false)
            XCTAssertFalse(budgetChanged.withLock { $0 })

            logChanged.withLock { $0 = false }
            withObservationTracking {
                _ = viewModel.agentLog
            } onChange: {
                logChanged.withLock { $0 = true }
            }

            var nextSettings = store.contextBuilderBehaviorSettings()
            nextSettings.contextTokenBudget = updatedBudget
            store.setContextBuilderBehaviorSettings(nextSettings, commit: true)

            XCTAssertTrue(budgetChanged.withLock { $0 })
            XCTAssertEqual(viewModel.contextTokenBudget, updatedBudget)
            XCTAssertFalse(logChanged.withLock { $0 })
        }
    }

    func testActiveTabObservationMovesBetweenExistingIdleSessions() async throws {
        try await withObservationFixture { viewModel in
            let first = viewModel.session(for: UUID())
            let second = viewModel.session(for: UUID())
            viewModel.promptManager.setActiveComposeTabID(first.tabID)
            let changed = OSAllocatedUnfairLock(initialState: false)
            @MainActor func observePlan() {
                withObservationTracking {
                    _ = viewModel.planStatus(for: viewModel.currentTabID)
                } onChange: {
                    changed.withLock { $0 = true }
                }
            }

            observePlan()
            viewModel.promptManager.setActiveComposeTabID(second.tabID)
            XCTAssertTrue(changed.withLock { $0 })
            XCTAssertEqual(viewModel.currentTabID, second.tabID)
            changed.withLock { $0 = false }
            observePlan()
            first.isBackgroundPlanGenerating = true
            XCTAssertFalse(changed.withLock { $0 })
            second.isBackgroundPlanGenerating = true
            XCTAssertTrue(changed.withLock { $0 })
            XCTAssertEqual(viewModel.planStatus(for: viewModel.currentTabID), .generating)
        }
    }

    func testStreamedPreviewInvalidatesVisibleLogWithoutChangingRowIdentity() async throws {
        try await withObservationFixture { viewModel in
            let session = viewModel.session(for: UUID())
            viewModel.promptManager.setActiveComposeTabID(session.tabID)
            XCTAssertTrue(session.applyAssistantOutputPreview("First"))
            viewModel.updateAgentLogBinding(from: session)
            let entry = try XCTUnwrap(viewModel.agentLog.first)
            let changed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                _ = viewModel.agentLog.first?.message
            } onChange: {
                changed.withLock { $0 = true }
            }

            viewModel.updateAgentLogBinding(from: session)
            XCTAssertFalse(changed.withLock { $0 })
            XCTAssertTrue(session.applyAssistantOutputPreview("First and second"))
            viewModel.updateAgentLogBinding(from: session)
            XCTAssertTrue(changed.withLock { $0 })
            XCTAssertEqual(viewModel.agentLog.first?.id, entry.id)
            XCTAssertEqual(viewModel.agentLog.first?.message, "First and second")
            XCTAssertEqual(viewModel.toolCallCount, 0)
        }
    }

    func testDiscoveryRefreshesTheRunLabelWithoutChangingTheRawModel() async throws {
        try await withObservationFixture { viewModel in
            let session = viewModel.session(for: UUID())
            session.lastRunAgentKind = .openCode
            session.lastRunModelRaw = "test/unchanged-model"
            viewModel.applySessionToBindings(session)
            let changed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                _ = viewModel.runModelDisplayName
            } onChange: {
                changed.withLock { $0 = true }
            }

            viewModel.handleACPModelChange(for: .openCode)
            XCTAssertTrue(changed.withLock { $0 })
            XCTAssertEqual(viewModel.runAgentKind, .openCode)
            XCTAssertEqual(viewModel.runModelRaw, "test/unchanged-model")
        }
    }
}

@MainActor
final class ContextBuilderPromptStorageTests: XCTestCase {
    func testPromptStoragePublishesEditsInOrderAndPreservesAnIndependentPin() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("prompts.json")
        let suite = "ContextBuilderPromptStorage.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let storage = ContextBuilderPromptStorage(fileURL: fileURL, defaults: defaults)
        XCTAssertNil(storage.readOnlyReason)
        let first = ContextBuilderPrompt(title: "Original", content: "Before")
        let second = ContextBuilderPrompt(title: "Another", content: "Second")
        storage.addPrompt(first)
        storage.addPrompt(second)
        XCTAssertEqual(storage.prompts, [first, second])
        XCTAssertTrue(storage.togglePinned(first))
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = storage.promptText(for: [first.id])
        } onChange: {
            changed.withLock { $0 = true }
        }

        storage.editPrompt(id: first.id, title: "Edited", content: "After")
        XCTAssertTrue(changed.withLock { $0 })
        XCTAssertEqual(storage.pinnedPromptIDs, [first.id])
        XCTAssertFalse(storage.togglePinned(first), "A stale row should toggle the current pin without restoring old text")
        storage.setPinned(true, for: first.id)

        // Opening a second reader drains the same serial queue without a timing wait.
        let reopened = ContextBuilderPromptStorage(fileURL: fileURL, defaults: defaults)
        XCTAssertEqual(reopened.prompts, storage.prompts)
        XCTAssertEqual(reopened.pinnedPromptIDs, [first.id])
        XCTAssertEqual(reopened.promptText(for: [first.id]), "<meta prompt=\"Edited\">\nAfter\n</meta prompt>")
        XCTAssertEqual(reopened.prompts.last, second)
    }

    func testPromptStoragePreservesUnknownFieldsByRefusingToRewriteTheFile() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = Data(#"[{"title":"Known","content":"First"},{"title":"Future","content":"Keep","newSetting":42}]"#.utf8)
        try original.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let suite = "ContextBuilderPromptStorage.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let storage = ContextBuilderPromptStorage(fileURL: fileURL, defaults: defaults)
        XCTAssertNotNil(storage.readOnlyReason)
        let known = try XCTUnwrap(storage.prompts.first)
        XCTAssertEqual(storage.promptText(for: [known.id]), "<meta prompt=\"Known\">\nFirst\n</meta prompt>")
        XCTAssertEqual(storage.prompts.last?.content, "Keep")
        storage.addPrompt(ContextBuilderPrompt(title: "Ignored", content: "Text"))
        storage.editPrompt(id: known.id, title: "Overwrite", content: "Edit")
        storage.removePrompt(known)
        XCTAssertFalse(storage.togglePinned(known))
        XCTAssertEqual(storage.prompts.count, 2)
        XCTAssertEqual(storage.prompts.first, known)
        XCTAssertNotNil(ContextBuilderPromptStorage(fileURL: fileURL, defaults: defaults).readOnlyReason)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
    }

    func testPreviouslySavedPromptWithoutPinIsAvailableOnFirstRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = Data(#"[{"title":"Saved","content":"Original body"}]"#.utf8)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let suite = "ContextBuilderPromptStorage.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let storage = ContextBuilderPromptStorage(fileURL: url, defaults: defaults)
        XCTAssertNil(storage.readOnlyReason)
        let loaded = try XCTUnwrap(storage.prompts.first)
        XCTAssertEqual(loaded.title, "Saved")
        XCTAssertEqual(loaded.content, "Original body")
        XCTAssertFalse(loaded.isPinned)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}
