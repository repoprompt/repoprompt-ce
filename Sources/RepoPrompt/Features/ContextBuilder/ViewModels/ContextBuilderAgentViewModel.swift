import AppKit
import Combine
import MCP
import Observation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

// AgentLogEntry and AgentLogEntryType are defined in Models/Agent/AgentLogModels.swift

@MainActor
@Observable
final class ContextBuilderAgentViewModel {
    #if DEBUG
        private(set) static var constructionCountForTesting = 0
    #endif

    typealias ProviderFactory = (
        _ agent: AgentProviderKind,
        _ modelString: String?,
        _ workspacePath: String?,
        _ modelParameterSelections: [ACPModelParameterSelection]
    ) -> HeadlessAgentProvider

    func debugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
            if AgentRuntimeProviderService.enableDebugLogging {
                print("[DiscoverAgent] \(message())")
            }
        #endif
    }

    /// Owns active and terminal-cleanup Context Builder attempts.
    let runRegistry = ContextBuilderRunRegistry()

    /// Wired by the app window host to focus the window and reveal a pending clarifying question.
    @ObservationIgnored var onRevealPendingQuestion: (@MainActor (_ tabID: UUID) async -> Bool)?

    #if DEBUG
        // One clock domain for source observations, admissions and the grouped poller.
        @ObservationIgnored var oracleGroupClockForTesting: (@MainActor @Sendable () -> TimeInterval)?
        @ObservationIgnored var oracleGroupSleepForTesting: (@MainActor @Sendable (TimeInterval) async throws -> Void)?
    #endif

    #if DEBUG
        /// Opt-in, invocation-scoped counters for isolated tests and separately approved live diagnostics.
        /// No callbacks, provider substitution, path payloads, or routing/admission authority.
        @MainActor
        final class StartupObservationForTesting: CustomStringConvertible {
            let windowID: Int
            let workspaceID: UUID
            let tabID: UUID
            let invokingRunID: UUID
            private(set) var discoveryRunID: UUID?
            private(set) var streamStartCount = 0
            private(set) var runTerminalCount = 0
            private(set) var teardownCount = 0
            private(set) var requestTerminalCount = 0
            /// Semantic notification only; the actual tool's terminal defer owns the count.
            var requestTerminalDidFireForTesting: (() -> Void)?

            init(windowID: Int, workspaceID: UUID, tabID: UUID, invokingRunID: UUID) {
                self.windowID = windowID
                self.workspaceID = workspaceID
                self.tabID = tabID
                self.invokingRunID = invokingRunID
            }

            enum Boundary { case streamStart, runTerminal, teardown }

            func record(_ boundary: Boundary, runID: UUID) {
                discoveryRunID = runID
                switch boundary {
                case .streamStart: streamStartCount += 1
                case .runTerminal: runTerminalCount += 1
                case .teardown: teardownCount += 1
                }
            }

            func recordRequestTerminal() {
                requestTerminalCount += 1
                requestTerminalDidFireForTesting?()
            }

            var description: String {
                "window=\(windowID) workspace=\(workspaceID) tab=\(tabID) invocation=\(invokingRunID) "
                    + "discovery=\(discoveryRunID?.uuidString ?? "none") streams=\(streamStartCount) "
                    + "runTerminals=\(runTerminalCount) teardowns=\(teardownCount) requests=\(requestTerminalCount)"
            }
        }

        @ObservationIgnored var startupObservation: StartupObservationForTesting?

        func armStartupObservationForTesting(
            windowID: Int, workspaceID: UUID, tabID: UUID, invokingRunID: UUID
        ) -> StartupObservationForTesting? {
            guard windowID == mcpServer.windowID,
                  workspaceManager?.composeTab(for: .init(workspaceID: workspaceID, tabID: tabID)) != nil
            else { return nil }
            let observation = StartupObservationForTesting(
                windowID: windowID, workspaceID: workspaceID, tabID: tabID, invokingRunID: invokingRunID
            )
            startupObservation = observation
            return observation
        }

        func clearStartupObservationForTesting() {
            startupObservation = nil
        }

        func startupObservationForTesting(
            workspaceID: UUID?, tabID: UUID?, invokingRunID: UUID?
        ) -> StartupObservationForTesting? {
            guard let observation = startupObservation,
                  observation.workspaceID == workspaceID, observation.tabID == tabID,
                  observation.invokingRunID == invokingRunID else { return nil }
            return observation
        }

        func observeStartupBoundary(
            _ boundary: StartupObservationForTesting.Boundary, record: ContextBuilderRunRecord
        ) {
            guard let context = record.workspaceContext?.frozenTabContext,
                  context.windowID == mcpServer.windowID else { return }
            startupObservationForTesting(
                workspaceID: context.workspaceID, tabID: context.tabID, invokingRunID: context.runID
            )?.record(boundary, runID: record.runID)
        }

        struct RunTestHooks {
            typealias MCPFollowUpRunner = @MainActor @Sendable (
                _ mode: HeadlessMode,
                _ prompt: String,
                _ selection: StoredSelection
            ) async throws -> ChatSendReply

            let beforeProcessingProviderEvent: ((_ result: AIStreamResult, _ runID: UUID) async -> Void)?
            let providerEventDisposition: ((_ result: AIStreamResult, _ runID: UUID, _ accepted: Bool) -> Void)?
            let teardownCompleted: ((_ runID: UUID) -> Void)?
            let allowSyntheticRoutingWithoutFinalContext: Bool
            let isOracleModelAvailable: ((AIModel) -> Bool)?
            let runMCPFollowUp: MCPFollowUpRunner?
            let validateContextBuilderProviders: (@MainActor @Sendable () async -> Void)?
            /// Captures the exact committed tab snapshot at the commit seam so tests can assert the
            /// authoritative provider provenance instead of the racy live compose-tab UI projection.
            let committedTabSnapshotCaptured: (
                (_ runID: UUID, _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot) -> Void
            )?
            let afterCommittedTabSnapshotCaptured: (@MainActor @Sendable (
                _ runID: UUID,
                _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot
            ) async -> Void)?
            let afterOracleArtifactReservationReleased: (@MainActor @Sendable (_ generation: UInt64) async -> Void)?
            let beforeOracleGroupPackaging: (@MainActor @Sendable () async throws -> Void)?

            init(
                beforeProcessingProviderEvent: ((_ result: AIStreamResult, _ runID: UUID) async -> Void)?,
                providerEventDisposition: ((_ result: AIStreamResult, _ runID: UUID, _ accepted: Bool) -> Void)?,
                teardownCompleted: ((_ runID: UUID) -> Void)?,
                allowSyntheticRoutingWithoutFinalContext: Bool = false,
                isOracleModelAvailable: ((AIModel) -> Bool)? = nil,
                runMCPFollowUp: MCPFollowUpRunner? = nil,
                validateContextBuilderProviders: (@MainActor @Sendable () async -> Void)? = nil,
                committedTabSnapshotCaptured: (
                    (_ runID: UUID, _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot) -> Void
                )? = nil,
                afterCommittedTabSnapshotCaptured: (@MainActor @Sendable (
                    _ runID: UUID,
                    _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot
                ) async -> Void)? = nil,
                afterOracleArtifactReservationReleased: (@MainActor @Sendable (
                    _ generation: UInt64
                ) async -> Void)? = nil,
                beforeOracleGroupPackaging: (@MainActor @Sendable () async throws -> Void)? = nil
            ) {
                self.beforeProcessingProviderEvent = beforeProcessingProviderEvent
                self.providerEventDisposition = providerEventDisposition
                self.teardownCompleted = teardownCompleted
                self.allowSyntheticRoutingWithoutFinalContext = allowSyntheticRoutingWithoutFinalContext
                self.isOracleModelAvailable = isOracleModelAvailable
                self.runMCPFollowUp = runMCPFollowUp
                self.validateContextBuilderProviders = validateContextBuilderProviders
                self.committedTabSnapshotCaptured = committedTabSnapshotCaptured
                self.afterCommittedTabSnapshotCaptured = afterCommittedTabSnapshotCaptured
                self.afterOracleArtifactReservationReleased = afterOracleArtifactReservationReleased
                self.beforeOracleGroupPackaging = beforeOracleGroupPackaging
            }
        }

        @ObservationIgnored var runTestHooks: RunTestHooks?

        func installRunTestHooks(_ hooks: RunTestHooks?) {
            runTestHooks = hooks
        }

        func activeRunIDForTesting(tabID: UUID) -> UUID? {
            runRegistry.activeRecord(tabID: tabID)?.runID
        }

        func isRunTeardownPendingForTesting(runID: UUID) -> Bool {
            runRegistry.record(runID: runID)?.isTeardownPending == true
        }

        func replaceSessionForTesting(tabID: UUID) {
            sessions[tabID] = TabSession(tabID: tabID, perfRecorder: perfRecorder)
        }

        func hasFollowUpOracleGroupTaskForTesting(tabID: UUID) -> Bool {
            sessions[tabID]?.followUpOracleGroupTask != nil
        }

        func retireStaleRunRecordForTesting(
            _ record: ContextBuilderRunRecord,
            waiterResolution: ContextBuilderRunWaiterResolution = .snapshot,
            cancelExecution: Bool = true
        ) {
            retireContextBuilderRunRecordWithoutPublishing(
                record,
                waiterResolution: waiterResolution,
                cancelExecution: cancelExecution,
                source: "contextBuilder.testing.staleRetirement"
            )
        }

        @discardableResult
        func registerRunRecordForTesting(
            _ record: ContextBuilderRunRecord,
            makeCurrent: Bool,
            releaseActiveSlot: Bool = false
        ) -> Bool {
            if makeCurrent {
                sessions[record.tabID] = record.session
            }
            guard runRegistry.register(record) else { return false }
            if releaseActiveSlot {
                runRegistry.releaseActiveSlot(for: record)
            }
            return true
        }

        func cancelRunForTesting(
            _ record: ContextBuilderRunRecord,
            waiterResolution: ContextBuilderRunWaiterResolution = .snapshot
        ) {
            cancelRun(record, waiterResolution: waiterResolution, saveHistory: false)
        }

        @discardableResult
        func finalizeRunForTesting(
            _ record: ContextBuilderRunRecord,
            outcome: ContextBuilderRunTerminalOutcome,
            cancelExecution: Bool = false
        ) -> Bool {
            finalizeContextBuilderRun(
                record,
                outcome: outcome,
                waiterResolution: .snapshot,
                cancelExecution: cancelExecution,
                saveHistory: false,
                source: "contextBuilder.testing.finalize"
            )
        }

        @discardableResult
        func finishDeferredCancellationAtSafeBoundaryForTesting(
            _ record: ContextBuilderRunRecord
        ) -> Bool {
            guard let policy = record.consumeDeferredCancellationAtSafeBoundary() else { return false }
            return finalizeContextBuilderRun(
                record,
                outcome: .cancelled,
                waiterResolution: policy.waiterResolution,
                cancelExecution: false,
                saveHistory: policy.saveHistory,
                source: "contextBuilder.testing.safeBoundary"
            )
        }

        func scheduleRunTeardownForTesting(
            _ record: ContextBuilderRunRecord,
            cancelExecution: Bool = true
        ) {
            scheduleRunTeardown(record, cancelExecution: cancelExecution)
        }
    #endif

    // MARK: - Observed session-scoped proxies

    // AgentLogEntry equality is identity-only. A streamed preview reuses the row ID.
    @ObservationIgnored private var displayedLog: [AgentLogEntry] = []
    var agentLog: [AgentLogEntry] {
        get {
            access(keyPath: \.agentLog)
            return displayedLog
        }
        set {
            guard !displayedLog.elementsEqual(newValue, by: {
                $0.id == $1.id && $0.type == $1.type && $0.timestamp == $1.timestamp && $0.message == $1.message
            }) else { return }
            withMutation(keyPath: \.agentLog) { displayedLog = newValue }
        }
    }

    var agentRunState: AgentRunState = .idle
    private(set) var isAgentBusy: Bool = false
    private(set) var isCancelling: Bool = false
    var runHistory: [AgentRun] = []
    private(set) var toolCallCount: Int = 0
    private(set) var runAgentKind: AgentProviderKind?
    private(set) var runModelRaw: String?
    private(set) var codexDynamicModels: [CodexAppServerClient.RemoteModel] = []
    private(set) var acpDynamicModelRevision: Int = 0
    private(set) var availableAgents: [AgentProviderKind] = AgentModelCatalog.selectableAgents(availability: .none, surface: .contextBuilder)
    var selectedAgent: AgentProviderKind = .claudeCode {
        didSet {
            guard selectedAgent != oldValue else { return }
            guard !isRestoringState else { return }
            if !isModelRawValidForSelectedAgent(selectedModelRaw) {
                isRestoringState = true
                selectedModelRaw = defaultModelRaw(for: selectedAgent)
                selectedModel = AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel
                isRestoringState = false
            }
            updateDynamicModelPolling()
            persistAgentModelToEffectiveProfile()
            if let session = activeSession {
                persistSessionConfig(session)
            }
        }
    }

    var selectedModelRaw: String = AgentModel.defaultModel.rawValue {
        didSet {
            guard selectedModelRaw != oldValue else { return }
            guard !isRestoringState else { return }
            if !isModelRawValidForSelectedAgent(selectedModelRaw) {
                isRestoringState = true
                selectedModelRaw = defaultModelRaw(for: selectedAgent)
                selectedModel = AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel
                isRestoringState = false
                return
            }
            let resolvedKnownModel = AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel
            if selectedModel != resolvedKnownModel {
                isRestoringState = true
                selectedModel = resolvedKnownModel
                isRestoringState = false
            }
            persistAgentModelToEffectiveProfile()
            if let session = activeSession {
                persistSessionConfig(session)
            }
        }
    }

    var selectedModel: AgentModel = .defaultModel {
        didSet {
            guard selectedModel != oldValue else { return }
            guard !isRestoringState else { return }
            if !isModelRawValidForSelectedAgent(selectedModel.rawValue), selectedAgent != .codexExec {
                isRestoringState = true
                selectedModelRaw = defaultModelRaw(for: selectedAgent)
                selectedModel = AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel
                isRestoringState = false
                return
            }
            let raw = selectedModel.rawValue
            if selectedModelRaw != raw {
                isRestoringState = true
                selectedModelRaw = raw
                isRestoringState = false
            } else {
                persistAgentModelToEffectiveProfile()
                if let session = activeSession {
                    persistSessionConfig(session)
                }
            }
        }
    }

    var contextBuilderInstructions: String = "" {
        didSet {
            guard contextBuilderInstructions != oldValue else { return }
            guard !isRestoringState, let session = activeSession else { return }
            session.contextBuilderInstructions = contextBuilderInstructions
            persistSessionConfig(session)
        }
    }

    /// Selected context builder prompt IDs for the current tab
    var selectedContextBuilderPromptIDs: Set<UUID> = [] {
        didSet {
            guard selectedContextBuilderPromptIDs != oldValue else { return }
            guard !isRestoringState, let session = activeSession else { return }
            session.selectedContextBuilderPromptIDs = selectedContextBuilderPromptIDs
            persistSessionConfig(session)
        }
    }

    private var currentBehaviorSettings: ContextBuilderBehaviorSettings {
        settingsManager.contextBuilderBehaviorSettings()
    }

    var contextTokenBudget: Int {
        get { currentBehaviorSettings.contextTokenBudget }
        set { updateContextBuilderBehavior { $0.contextTokenBudget = newValue } }
    }

    var analysisTokenBudget: Int {
        get { currentBehaviorSettings.analysisTokenBudget }
        set { updateContextBuilderBehavior { $0.analysisTokenBudget = newValue } }
    }

    var enhancementMode: PromptEnhancementMode {
        get { currentBehaviorSettings.enhancementMode }
        set { updateContextBuilderBehavior { $0.enhancementMode = newValue } }
    }

    var followUpAnalysisEnabled: Bool {
        get { currentBehaviorSettings.followUpAnalysisEnabled }
        set { updateContextBuilderBehavior { $0.followUpAnalysisEnabled = newValue } }
    }

    /// Selected follow-up type for automatic analysis (plan/review/question)
    var selectedFollowUpType: ContextBuilderFollowUpType = .plan {
        didSet {
            guard selectedFollowUpType != oldValue else { return }
            guard !isRestoringState else { return }
            if let session = activeSession {
                session.selectedFollowUpType = selectedFollowUpType
                persistSessionConfig(session)
            }
        }
    }

    var allowUIClarifyingQuestions: Bool {
        get { currentBehaviorSettings.allowUIClarifyingQuestions }
        set {
            updateContextBuilderBehavior { settings in
                settings.allowUIClarifyingQuestions = newValue
                if !newValue {
                    settings.allowMCPClarifyingQuestions = false
                }
            }
        }
    }

    var allowMCPClarifyingQuestions: Bool {
        get { currentBehaviorSettings.allowMCPClarifyingQuestions }
        set { updateContextBuilderBehavior { $0.allowMCPClarifyingQuestions = newValue } }
    }

    var questionTimeoutSeconds: TimeInterval {
        get { currentBehaviorSettings.questionTimeoutSeconds }
        set { updateContextBuilderBehavior { $0.questionTimeoutSeconds = newValue } }
    }

    func resetContextBuilderBehaviorSettings() {
        settingsManager.setContextBuilderBehaviorSettings(ContextBuilderDefaults.behaviorSettings, commit: true)
    }

    func updateContextBuilderBehavior(
        _ mutation: (inout ContextBuilderBehaviorSettings) -> Void
    ) {
        var settings = settingsManager.contextBuilderBehaviorSettings()
        mutation(&settings)
        settingsManager.setContextBuilderBehaviorSettings(settings, commit: true)
    }

    private(set) var sessions: [UUID: TabSession] = [:]

    /// Current tab ID - derived from promptManager (single source of truth)
    var currentTabID: UUID? {
        // Bridge the Combine change even when the two tabs have identical visible state.
        _ = lastProcessedTabID
        return promptManager.activeComposeTabID
    }

    var lastProcessedTabID: UUID?
    /// Immutable generated-answer origin synced from the active tab session
    private(set) var generatedAnswerRoute: ContextBuilderGeneratedAnswerRoute?

    // MARK: - Background Plan Generation State

    /// Note: backgroundPlanTask is tracked per-tab in TabSession to allow concurrent plan generation across different tabs.
    /// The single global oracleViewModel is used for all tabs.
    /// True when a plan is being generated in the background (headless mode) - synced from active TabSession
    private(set) var isBackgroundPlanGenerating: Bool = false
    /// Error message if background plan generation failed - synced from active TabSession
    private(set) var backgroundPlanError: String?
    /// Preview-safe projection of the plan response, trimmed to avoid large SwiftUI renders
    private(set) var backgroundPlanResponsePreviewText: String?
    /// Preview-safe projection of the reasoning text, trimmed to avoid large SwiftUI renders
    private(set) var backgroundPlanReasoningPreviewText: String?

    // MARK: - MCP Control State

    /// When true, MCP is controlling the current run and UI auto-generate should be suppressed
    private(set) var isMCPControlledRun: Bool = false
    /// MCP response_type requested (plan/question/review/clarify) - synced from active TabSession
    private(set) var mcpResponseType: String?
    /// Model name that will be used for MCP plan generation - synced from active TabSession
    private(set) var mcpPlanModel: String?

    // MARK: - Clarifying Questions State

    /// Pending structured ask_user interaction from the agent awaiting user response (synced from active TabSession)
    private(set) var pendingAskUser: AgentAskUserPendingState?

    /// Set of tab IDs that currently have an active discovery run (UI or MCP-initiated)
    private(set) var tabsWithActiveContextBuilderRun: Set<UUID> = []

    static let backgroundPlanUIRefreshDelayNanos: UInt64 = 200_000_000
    @ObservationIgnored var pendingBackgroundPlanRefreshTabIDs: Set<UUID> = []
    @ObservationIgnored var backgroundPlanUIRefreshTask: Task<Void, Never>?

    /// Set of tab IDs that currently have an active plan generation running
    var tabsWithActivePlanGeneration: Set<UUID> {
        Set(sessions.filter(\.value.isBackgroundPlanGenerating).map(\.key))
    }

    // MARK: - Computed properties

    var activeSession: TabSession? {
        guard let id = currentTabID else { return nil }
        return sessions[id]
    }

    static let planPreviewCharacterLimit = 64000
    static let planPreviewLineLimit = 1200

    static func makePlanPreview(from text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }

        var preview = text
        var truncated = false

        if preview.count > planPreviewCharacterLimit {
            preview = String(preview.suffix(planPreviewCharacterLimit))
            truncated = true
        }

        let lines = preview.split(whereSeparator: \.isNewline)
        if lines.count > planPreviewLineLimit {
            preview = lines.suffix(planPreviewLineLimit).joined(separator: "\n")
            truncated = true
        }

        if truncated {
            preview = "[Truncated]\n" + preview.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return preview
    }

    func applyPlanPreview(to session: TabSession) {
        session.backgroundPlanResponsePreviewText = Self.makePlanPreview(from: session.backgroundPlanResponseText)
        session.backgroundPlanReasoningPreviewText = Self.makePlanPreview(from: session.backgroundPlanReasoningText)
    }

    func applyBackgroundPlanBindings(from session: TabSession) {
        isBackgroundPlanGenerating = session.isBackgroundPlanGenerating
        backgroundPlanError = session.backgroundPlanError
        backgroundPlanResponsePreviewText = session.backgroundPlanResponsePreviewText
        backgroundPlanReasoningPreviewText = session.backgroundPlanReasoningPreviewText
    }

    func requestBackgroundPlanUIRefresh(
        for tabID: UUID,
        urgent: Bool = false
    ) {
        pendingBackgroundPlanRefreshTabIDs.insert(tabID)
        if urgent {
            flushPendingBackgroundPlanUIRefresh(cancelScheduled: true)
            return
        }
        guard backgroundPlanUIRefreshTask == nil else { return }
        backgroundPlanUIRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.backgroundPlanUIRefreshDelayNanos)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.flushPendingBackgroundPlanUIRefresh()
            }
        }
    }

    func flushPendingBackgroundPlanUIRefresh(cancelScheduled: Bool = false) {
        if cancelScheduled {
            backgroundPlanUIRefreshTask?.cancel()
        }
        backgroundPlanUIRefreshTask = nil
        guard !pendingBackgroundPlanRefreshTabIDs.isEmpty else { return }
        let tabIDs = pendingBackgroundPlanRefreshTabIDs
        pendingBackgroundPlanRefreshTabIDs.removeAll()
        guard let currentTabID else { return }
        guard tabIDs.contains(currentTabID), let session = sessions[currentTabID] else { return }
        applyBackgroundPlanBindings(from: session)
    }

    func clearPendingBackgroundPlanUIRefresh(for tabID: UUID) {
        pendingBackgroundPlanRefreshTabIDs.remove(tabID)
        guard pendingBackgroundPlanRefreshTabIDs.isEmpty else { return }
        backgroundPlanUIRefreshTask?.cancel()
        backgroundPlanUIRefreshTask = nil
    }

    var selectedModelDisplayName: String {
        AgentModelCatalog.displayName(
            for: selectedModelRaw,
            agentKind: selectedAgent,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    var runModelDisplayName: String {
        let rawModel = runModelRaw ?? selectedModelRaw
        let agent = runAgentKind ?? selectedAgent
        return AgentModelCatalog.displayName(
            for: rawModel,
            agentKind: agent,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    func modelOptions(for agentKind: AgentProviderKind) -> [AgentModelOption] {
        AgentModelCatalog.options(
            for: agentKind, availability: agentAvailabilityContext, codexDynamicModels: codexDynamicModels, surface: .contextBuilder
        )
    }

    func selectModel(rawModel: String) {
        selectedModelRaw = rawModel
        AgentModelCatalog.updateLastUsedEffortIfEncoded(
            agentKind: selectedAgent,
            rawModel: selectedModelRaw
        )
    }

    // MARK: - Dependencies

    func cursorModelMenuItems() -> [StableMenuItem] {
        promptManager.cursorContextBuilderMenuItems(options: modelOptions(for: .cursor), canApply: { [weak self] in self?.agentRunState.isRunning == false })
    }

    let promptManager: PromptViewModel
    @ObservationIgnored weak var workspaceManager: WorkspaceManagerViewModel?
    let mcpServer: MCPServerViewModel
    let providerFactory: ProviderFactory?

    /// Chat VM used for headless plan generation from discovery.
    /// Weak to avoid accidental strong cycles with the view layer.
    @ObservationIgnored weak var oracleViewModel: OracleViewModel?
    let maxHistoryCount = 5
    @ObservationIgnored var isRestoringState = false
    let settingsManager: GlobalSettingsStore
    @ObservationIgnored var cancellables = Set<AnyCancellable>()

    var currentWorkspaceID: UUID? {
        workspaceManager?.activeWorkspaceID
    }

    func workspaceID(containing tabID: UUID) -> UUID? {
        workspaceManager?.workspaces.first { workspace in
            workspace.composeTabs.contains { $0.id == tabID }
        }?.id
    }

    var currentWorkspacePath: String? {
        workspaceManager?.activeWorkspace?.repoPaths.first
    }

    /// Execution root for the Context Builder effort chooser's demand-scoped probe.
    /// Worktree-aware only during a run; the chooser edits future configuration, so the active
    /// workspace root is the honest preview context (the composer's fallback tier).
    var chooserProbeWorkspacePath: String? {
        currentWorkspacePath
    }

    /// Track which agents are running (for cleanup)
    @ObservationIgnored var activeAgentRuns: Set<UUID> = []

    /// Token for tab-close listener (to remove on deinit if needed)
    @ObservationIgnored var tabCloseListenerToken: UUID?
    @ObservationIgnored var codexModelsSubscriptionTask: Task<Void, Never>?
    @ObservationIgnored var openCodeModelsSubscriptionTask: Task<Void, Never>?
    @ObservationIgnored var cursorModelsSubscriptionTask: Task<Void, Never>?
    @ObservationIgnored var grokBuildModelsSubscriptionTask: Task<Void, Never>?
    let codexModelPollingService: CodexModelPollingService
    let automaticModelPollingEnabled: Bool
    let perfRecorder: any AgentModePerfRecording
    @ObservationIgnored var hasPreparedForWindowClose = false

    // MARK: - Init / Deinit

    init(
        promptManager: PromptViewModel,
        workspaceManager: WorkspaceManagerViewModel,
        mcpServer: MCPServerViewModel,
        oracleViewModel: OracleViewModel,
        settingsManager: GlobalSettingsStore = .shared,
        providerFactory: ProviderFactory? = nil,
        codexModelPollingService: CodexModelPollingService = .shared,
        automaticModelPollingEnabled: Bool = true,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) {
        #if DEBUG
            Self.constructionCountForTesting += 1
        #endif
        self.promptManager = promptManager
        self.workspaceManager = workspaceManager
        self.mcpServer = mcpServer
        self.oracleViewModel = oracleViewModel
        self.settingsManager = settingsManager
        self.codexModelPollingService = codexModelPollingService
        self.automaticModelPollingEnabled = automaticModelPollingEnabled
        self.perfRecorder = perfRecorder
        self.providerFactory = providerFactory
        refreshAvailableAgents()

        handleWorkspaceSwitch(workspaceManager.activeWorkspace)

        workspaceManager.addWorkspaceDidSwitchListener(label: "discover") { [weak self] workspace in
            guard let self else { return }
            Task { @MainActor in
                self.handleWorkspaceSwitch(workspace)
            }
        }

        workspaceManager.$workspaces
            .sink { [weak self] workspaces in
                self?.cancelMCPRunsWhoseTargetWasRemoved(workspaces)
            }
            .store(in: &cancellables)

        workspaceManager.addBeforeSaveListener { [weak self] _ in
            guard let self else { return }
            persistCurrentSession()
        }

        // Reload agent/model when recommendations are applied
        NotificationCenter.default.publisher(for: .recommendationsDidApply)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                // If notification includes a workspaceID, only sync if it matches this VM's workspace
                if let targetWorkspaceID = notification.userInfo?["workspaceID"] as? UUID {
                    guard targetWorkspaceID == currentWorkspaceID else { return }
                    // Note: ContextBuilderAgentViewModel uses GlobalSettingsStore directly (no overlay),
                    // so no need to discard - just re-apply from workspace
                }
                applyEffectiveAgentModel()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .agentModelsSettingsDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleAgentModelsSettingsDidChange(notification)
            }
            .store(in: &cancellables)

        // Behavior getters track the store directly. Only reapply the persisted model here.
        let settingsObservation = settingsManager.observeChanges { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !hasPreparedForWindowClose, !isRestoringState else { return }
                applyEffectiveAgentModel()
            }
        }
        AnyCancellable { settingsObservation.cancel() }.store(in: &cancellables)

        if let apiSettingsViewModel = promptManager.apiSettingsViewModel {
            // Level-triggered: `agentAvailability` replays the current provider
            // availability on subscription, while the Context Builder validation publishers
            // cover startup verification state that is intentionally not part of that value.
            Publishers.MergeMany([
                apiSettingsViewModel.$agentAvailability.map { _ in () }.eraseToAnyPublisher(),
                apiSettingsViewModel.$isContextBuilderProviderValidationComplete.dropFirst().map { _ in () }.eraseToAnyPublisher(),
                apiSettingsViewModel.$contextBuilderVerifiedCLIProviders.dropFirst().map { _ in () }.eraseToAnyPublisher()
            ])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleAgentProviderAvailabilityChanged()
            }
            .store(in: &cancellables)
        }

        // Observe tab changes from promptManager (single source of truth)
        promptManager.activeComposeTabIDChanges
            .removeDuplicates()
            .sink { [weak self] tabID in
                self?.onTabChanged(tabID)
            }
            .store(in: &cancellables)

        // Projection-only removal leaves Context Builder state intact, so admit only idle tabs.
        promptManager.hasActiveContextBuilderWorkForTab = { [weak self] tabID in
            self?.hasActiveWork(forTabID: tabID) == true
        }

        // Register for tab-close events to cancel running tasks before tabs are removed
        tabCloseListenerToken = promptManager.addComposeTabsWillCloseListener { [weak self] tabIDs in
            guard let self else { return }
            await handleComposeTabsWillClose(tabIDs)
        }
        updateDynamicModelPolling(startCursorPolling: false)
    }

    func prepareForWindowClose() {
        guard !hasPreparedForWindowClose else { return }
        hasPreparedForWindowClose = true
        backgroundPlanUIRefreshTask?.cancel()
        backgroundPlanUIRefreshTask = nil
        pendingBackgroundPlanRefreshTabIDs.removeAll()
        stopCodexModelsSubscription()
        stopOpenCodeModelsSubscription()
        stopCursorModelsSubscription()
        stopGrokBuildModelsSubscription()
        if let tabCloseListenerToken {
            promptManager.removeComposeTabsWillCloseListener(tabCloseListenerToken)
            self.tabCloseListenerToken = nil
        }
        cancellables.removeAll()
    }

    func shutdownForAppTermination() async {
        prepareForWindowClose()
        let records = runRegistry.retainedRecordsSnapshot()
        for record in records where !record.isTerminal {
            cancelRun(
                record,
                waiterResolution: record.origin.isMCP ? .cancellationError : .snapshot,
                deferredWaiterResolution: .snapshot,
                saveHistory: true
            )
        }
        // Sweeps records that were already terminal with no teardown scheduled; such a record would
        // otherwise never settle and would hang the join below. Records settled by the cancellation
        // pass above are revisited harmlessly because starting teardown is idempotent.
        for record in records where record.isTerminal {
            scheduleRunTeardown(record, cancelExecution: true)
        }
        for record in records {
            await record.awaitTeardownSettlement()
        }
    }

    var agentAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        // Display names and options also depend on the non-observable ACP registry.
        _ = acpDynamicModelRevision
        return promptManager.apiSettingsViewModel?.agentModeAvailabilityContext ?? .current
    }

    func defaultModelRaw(for agent: AgentProviderKind) -> String {
        AgentModelCatalog.defaultModelRaw(
            for: agent, availability: agentAvailabilityContext, codexDynamicModels: codexDynamicModels, surface: .contextBuilder
        )
    }

    func normalizedSelection(agentRaw: String?, modelRaw: String?) -> AgentModelCatalog.NormalizedAgentSelection {
        AgentModelCatalog.normalizeSelection(
            agentRaw: agentRaw,
            modelRaw: modelRaw,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            surface: .contextBuilder
        )
    }

    func resolvedPersistedContextBuilderSelection(workspaceID: UUID? = nil) -> AgentModelCatalog.NormalizedAgentSelection? {
        guard let apiSettingsViewModel = promptManager.apiSettingsViewModel,
              apiSettingsViewModel.isContextBuilderProviderValidationComplete
        else {
            return nil
        }
        return ContextBuilderExecutionService.discoverySelection(availability: apiSettingsViewModel.contextBuilderRestorationAvailabilityContext, workspaceID: workspaceID ?? currentWorkspaceID, settingsManager: settingsManager)
    }

    func handleAgentModelsSettingsDidChange(_ notification: Foundation.Notification) {
        let scopeRaw = notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String
        let workspaceID = notification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey] as? UUID
        if scopeRaw == AgentModelsSettingsNotification.Scope.workspace.rawValue,
           workspaceID != currentWorkspaceID
        {
            return
        }
        applyEffectiveAgentModel()
    }

    func refreshAvailableAgents() {
        availableAgents = AgentModelCatalog.selectableAgents(availability: agentAvailabilityContext, surface: .contextBuilder)
    }

    func isModelRawValidForSelectedAgent(_ rawModel: String) -> Bool {
        AgentModelCatalog.isValid(
            rawModel: rawModel,
            for: selectedAgent,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            surface: .contextBuilder
        )
    }

    func handleAgentProviderAvailabilityChanged() {
        refreshAvailableAgents()
        guard let normalized = resolvedPersistedContextBuilderSelection() else { return }
        guard normalized.agent != selectedAgent || normalized.modelRaw.caseInsensitiveCompare(selectedModelRaw) != .orderedSame else {
            return
        }
        isRestoringState = true
        selectedAgent = normalized.agent
        selectedModelRaw = normalized.modelRaw
        selectedModel = AgentModel.resolvedModel(forRaw: normalized.modelRaw, agentKind: normalized.agent) ?? .defaultModel
        isRestoringState = false
        updateDynamicModelPolling()
    }

    func updateDynamicModelPolling(startCursorPolling: Bool = true) {
        guard automaticModelPollingEnabled, !hasPreparedForWindowClose else { return }
        updateCodexModelPolling()
        updateOpenCodeModelPolling()
        updateCursorModelPolling(startPolling: startCursorPolling)
        updateGrokBuildModelPolling(startPolling: startCursorPolling)
    }

    func updateCodexModelPolling() {
        if selectedAgent == .codexExec {
            startCodexModelsSubscriptionIfNeeded()
        } else {
            stopCodexModelsSubscription()
        }
    }

    func startCodexModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose else { return }
        guard codexModelsSubscriptionTask == nil else { return }
        let codexModelPollingService = codexModelPollingService
        codexModelsSubscriptionTask = Task { [weak self, codexModelPollingService] in
            guard let self else { return }
            let stream = await codexModelPollingService.subscribe()
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard snapshot.isAuthorizedForPublication else { return }
                    self?.codexDynamicModels = snapshot.models
                }
            }
        }
    }

    func stopCodexModelsSubscription() {
        codexModelsSubscriptionTask?.cancel()
        codexModelsSubscriptionTask = nil
    }

    #if DEBUG
        func test_startCodexModelsSubscriptionIfNeeded() {
            startCodexModelsSubscriptionIfNeeded()
        }

        var test_hasCodexModelsSubscriptionTask: Bool {
            codexModelsSubscriptionTask != nil
        }

        func test_cancelAndDrainCodexModelsSubscription() async {
            let task = codexModelsSubscriptionTask
            task?.cancel()
            codexModelsSubscriptionTask = nil
            await task?.value
        }
    #endif

    func updateOpenCodeModelPolling() {
        if selectedAgent == .openCode {
            startOpenCodeModelsSubscriptionIfNeeded()
        } else {
            stopOpenCodeModelsSubscription()
        }
    }

    func startOpenCodeModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose else { return }
        guard openCodeModelsSubscriptionTask == nil else { return }
        let workspacePath = currentWorkspacePath
        openCodeModelsSubscriptionTask = Task { [weak self, workspacePath] in
            let stream = await OpenCodeACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
            for await _ in stream {
                guard !Task.isCancelled, let self, !hasPreparedForWindowClose else { return }
                handleACPModelChange(for: .openCode)
            }
        }
    }

    func stopOpenCodeModelsSubscription() {
        openCodeModelsSubscriptionTask?.cancel()
        openCodeModelsSubscriptionTask = nil
    }

    func updateCursorModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .cursor else {
            stopCursorModelsSubscription()
            return
        }
        guard startPolling,
              AgentModelCatalog.isAgentAvailable(.cursor, availability: agentAvailabilityContext)
        else {
            return
        }
        startCursorModelsSubscriptionIfNeeded()
    }

    func startCursorModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose else { return }
        guard cursorModelsSubscriptionTask == nil else { return }
        let workspacePath = currentWorkspacePath
        cursorModelsSubscriptionTask = Task { [weak self, workspacePath] in
            let stream = await CursorACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
            for await _ in stream {
                guard !Task.isCancelled, let self, !hasPreparedForWindowClose else { return }
                handleACPModelChange(for: .cursor)
            }
        }
    }

    func stopCursorModelsSubscription() {
        cursorModelsSubscriptionTask?.cancel()
        cursorModelsSubscriptionTask = nil
    }

    func updateGrokBuildModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .grokBuild else {
            stopGrokBuildModelsSubscription()
            return
        }
        guard startPolling,
              AgentModelCatalog.isAgentAvailable(.grokBuild, availability: agentAvailabilityContext)
        else {
            return
        }
        startGrokBuildModelsSubscriptionIfNeeded()
    }

    func startGrokBuildModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose else { return }
        guard grokBuildModelsSubscriptionTask == nil else { return }
        let workspacePath = currentWorkspacePath
        grokBuildModelsSubscriptionTask = Task { [weak self, workspacePath] in
            let stream = await GrokBuildACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
            for await _ in stream {
                guard !Task.isCancelled, let self, !hasPreparedForWindowClose else { return }
                handleACPModelChange(for: .grokBuild)
            }
        }
    }

    func stopGrokBuildModelsSubscription() {
        grokBuildModelsSubscriptionTask?.cancel()
        grokBuildModelsSubscriptionTask = nil
    }

    func handleACPModelChange(for agent: AgentProviderKind) {
        acpDynamicModelRevision &+= 1
        handleAgentProviderAvailabilityChanged()
        syncSelectedACPModelFromRegistryIfNeeded(for: agent)
    }

    func syncSelectedACPModelFromRegistryIfNeeded(for agent: AgentProviderKind) {
        guard Self.shouldAdoptDiscoveredPreferredModel(for: agent) else { return }
        guard selectedAgent == agent,
              let providerID = agent.acpProviderID,
              let snapshot = AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: providerID),
              let preferredModelRaw = snapshot.preferredModelRaw
        else {
            return
        }

        let trimmedSelection = selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedIsDefault = trimmedSelection.isEmpty
            || trimmedSelection.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
        let selectedOption = snapshot.option(matching: selectedModelRaw)
        let selectedIsPlaceholder = selectedIsDefault || selectedOption?.isPlaceholderDefault == true
        guard selectedIsPlaceholder else { return }
        guard selectedModelRaw.caseInsensitiveCompare(preferredModelRaw) != .orderedSame else { return }

        isRestoringState = true
        selectedModelRaw = preferredModelRaw
        selectedModel = AgentModel.resolvedModel(forRaw: preferredModelRaw, agentKind: agent) ?? .defaultModel
        isRestoringState = false
        persistAgentModelToEffectiveProfile()
        if let session = activeSession {
            persistSessionConfig(session)
        }
    }

    nonisolated static func shouldAdoptDiscoveredPreferredModel(
        for agent: AgentProviderKind
    ) -> Bool {
        // Grok's default sends no model mutation. Cursor's release catalog is the
        // selection authority, while discovery only reconciles runtime capabilities.
        agent != .grokBuild && agent != .cursor
    }

    #if DEBUG
        @_spi(TestSupport)
        public nonisolated static func test_shouldAdoptDiscoveredPreferredModel(
            for agent: AgentProviderKind
        ) -> Bool {
            shouldAdoptDiscoveredPreferredModel(for: agent)
        }
    #endif

    // MARK: - Tab management

    /// Called when the active tab changes (observed from promptManager)
    func onTabChanged(_ id: UUID?) {
        guard lastProcessedTabID != id else { return }
        lastProcessedTabID = id
        guard let id else {
            clearBindings()
            applyEffectiveAgentModel()
            return
        }
        let session = session(for: id)
        loadConfigForSession(session)
        applySessionToBindings(session)
    }

    /// Force-refresh bindings for the active tab even if the tab ID has not changed.
    @MainActor
    func refreshActiveSessionBindings() {
        guard let tabID = currentTabID else {
            clearBindings()
            applyEffectiveAgentModel()
            return
        }
        // Reset guard to allow re-emit when view appears after being hidden.
        lastProcessedTabID = nil
        onTabChanged(tabID)
    }

    func session(for tabID: UUID) -> TabSession {
        if let existing = sessions[tabID] {
            return existing
        }
        let newSession = TabSession(tabID: tabID, perfRecorder: perfRecorder)
        sessions[tabID] = newSession
        return newSession
    }

    func loadConfigForSession(_ session: TabSession) {
        guard let manager = workspaceManager,
              let workspaceID = manager.activeWorkspaceID,
              let tabState = manager.modelRoutingTab(workspaceID: workspaceID, tabID: session.tabID) else { return }

        isRestoringState = true

        // Load tab-specific instructions
        session.contextBuilderInstructions = tabState.contextBuilder.instructions

        // Load tab-specific context builder prompt IDs
        session.selectedContextBuilderPromptIDs = Set(tabState.contextBuilder.selectedContextBuilderPromptIDs)

        // Agent/model selection comes from the effective Agent Models profile (global or workspace override).
        let normalizedAgentSelection = resolvedPersistedContextBuilderSelection(
            workspaceID: manager.activeWorkspace?.id ?? currentWorkspaceID
        )

        // Selected follow-up type: tab setting, defaults to .plan
        let tabFollowUpType: ContextBuilderFollowUpType = if let rawType = tabState.contextBuilder.followUpTypeRaw,
                                                             let parsedType = ContextBuilderFollowUpType(rawValue: rawType)
        {
            parsedType
        } else {
            .plan
        }
        session.selectedFollowUpType = tabFollowUpType
        selectedFollowUpType = tabFollowUpType

        // Apply agent/model from the effective Agent Models profile when a configured provider is currently available.
        if let normalizedAgentSelection {
            selectedAgent = normalizedAgentSelection.agent
            selectedModelRaw = normalizedAgentSelection.modelRaw
            selectedModel = AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel
        }

        isRestoringState = false
        updateDynamicModelPolling(startCursorPolling: false)
    }

    func applySessionToBindings(_ session: TabSession) {
        isRestoringState = true
        agentLog = session.agentLog
        toolCallCount = session.toolCallCount
        agentRunState = session.agentRunState
        isAgentBusy = session.isAgentBusy
        isCancelling = session.isCancelling
        runHistory = session.runHistory
        runAgentKind = session.lastRunAgentKind
        runModelRaw = session.lastRunModelRaw
        generatedAnswerRoute = session.generatedAnswerRoute
        applyBackgroundPlanBindings(from: session)
        // Per-tab MCP control flag
        isMCPControlledRun = session.isMCPControlledRun
        mcpResponseType = session.mcpResponseType
        mcpPlanModel = session.mcpPlanModel
        // Per-tab clarifying questions state
        pendingAskUser = session.pendingAskUser
        // Per-tab selected follow-up type
        selectedFollowUpType = session.selectedFollowUpType
        // Agent/model and behavior settings resolve outside tab state.
        contextBuilderInstructions = session.contextBuilderInstructions
        selectedContextBuilderPromptIDs = session.selectedContextBuilderPromptIDs
        isRestoringState = false
        updateDynamicModelPolling(startCursorPolling: false)
    }

    func clearBindings() {
        isRestoringState = true
        agentLog = []
        toolCallCount = 0
        agentRunState = .idle
        isAgentBusy = false
        isCancelling = false
        runHistory = []
        runAgentKind = nil
        runModelRaw = nil
        generatedAnswerRoute = nil
        // Per-tab plan UI state
        isBackgroundPlanGenerating = false
        backgroundPlanError = nil
        backgroundPlanResponsePreviewText = nil
        backgroundPlanReasoningPreviewText = nil
        // Per-tab MCP control flag
        isMCPControlledRun = false
        mcpResponseType = nil
        // Per-tab clarifying questions state
        pendingAskUser = nil
        if let normalized = resolvedPersistedContextBuilderSelection() {
            selectedAgent = normalized.agent
            selectedModelRaw = normalized.modelRaw
            selectedModel = AgentModel.resolvedModel(forRaw: normalized.modelRaw, agentKind: normalized.agent) ?? .defaultModel
        }
        contextBuilderInstructions = ""
        selectedContextBuilderPromptIDs = []
        selectedFollowUpType = .plan
        isRestoringState = false
        updateDynamicModelPolling(startCursorPolling: false)
    }

    func updateRuntimeBindings(from session: TabSession) {
        guard session.tabID == currentTabID,
              session.mcpWorkspaceID == nil || session.mcpWorkspaceID == workspaceManager?.activeWorkspaceID
        else { return }
        isRestoringState = true
        agentLog = session.agentLog
        toolCallCount = session.toolCallCount
        agentRunState = session.agentRunState
        isAgentBusy = session.isAgentBusy
        isCancelling = session.isCancelling
        runHistory = session.runHistory
        runAgentKind = session.lastRunAgentKind
        runModelRaw = session.lastRunModelRaw
        generatedAnswerRoute = session.generatedAnswerRoute
        applyBackgroundPlanBindings(from: session)
        // Per-tab MCP control flag
        isMCPControlledRun = session.isMCPControlledRun
        mcpResponseType = session.mcpResponseType
        mcpPlanModel = session.mcpPlanModel
        // Per-tab clarifying questions state
        pendingAskUser = session.pendingAskUser
        // Per-tab selected follow-up type
        selectedFollowUpType = session.selectedFollowUpType
        isRestoringState = false
        updateDynamicModelPolling()
    }

    /// Lightweight binding update for streaming hot path - only updates agentLog and toolCallCount.
    /// Use this instead of updateRuntimeBindings during streaming to avoid excessive SwiftUI updates.
    /// Note: pendingAskUser and other state changes have their own explicit updateRuntimeBindings calls.
    func updateAgentLogBinding(from session: TabSession) {
        guard session.tabID == currentTabID,
              session.mcpWorkspaceID == nil || session.mcpWorkspaceID == workspaceManager?.activeWorkspaceID
        else { return }
        agentLog = session.agentLog
        toolCallCount = session.toolCallCount
    }

    // MARK: - Encapsulated State Mutators (preserving private(set) boundaries)

    func setSessions(_ newSessions: [UUID: TabSession]) {
        sessions = newSessions
    }

    func removeSession(forTabID tabID: UUID) {
        sessions.removeValue(forKey: tabID)
    }

    func setGeneratedAnswerRoute(_ route: ContextBuilderGeneratedAnswerRoute?) {
        generatedAnswerRoute = route
    }

    func setIsBackgroundPlanGenerating(_ generating: Bool) {
        isBackgroundPlanGenerating = generating
    }

    func setBackgroundPlanError(_ error: String?) {
        backgroundPlanError = error
    }

    func setBackgroundPlanResponsePreviewText(_ text: String?) {
        backgroundPlanResponsePreviewText = text
    }

    func setBackgroundPlanReasoningPreviewText(_ text: String?) {
        backgroundPlanReasoningPreviewText = text
    }

    func setIsMCPControlledRun(_ controlled: Bool) {
        isMCPControlledRun = controlled
    }

    func setMCPResponseType(_ responseType: String?) {
        mcpResponseType = responseType
    }

    func setMCPPlanModel(_ model: String?) {
        mcpPlanModel = model
    }

    func setPendingAskUser(_ state: AgentAskUserPendingState?) {
        pendingAskUser = state
    }

    func insertActiveContextBuilderRunTab(_ tabID: UUID) {
        tabsWithActiveContextBuilderRun.insert(tabID)
    }

    func removeActiveContextBuilderRunTab(_ tabID: UUID) {
        tabsWithActiveContextBuilderRun.remove(tabID)
    }

    func intersectActiveContextBuilderRunTabs(_ tabIDs: Set<UUID>) {
        tabsWithActiveContextBuilderRun.formIntersection(tabIDs)
    }
}
