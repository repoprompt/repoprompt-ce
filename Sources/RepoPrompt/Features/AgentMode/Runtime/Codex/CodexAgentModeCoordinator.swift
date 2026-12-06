import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
#if canImport(Darwin)
    import Darwin
#endif

@MainActor
final class CodexAgentModeCoordinator: AgentRunInteractionStateObserving {
    typealias CodexControllerFactory = (
        _ runID: UUID,
        _ tabID: UUID,
        _ windowID: Int,
        _ workspacePaths: CodexRuntimeWorkspacePaths,
        _ permissionProfile: AgentModeViewModel.AgentPermissionProfile,
        _ taskLabelKind: AgentModelCatalog.TaskLabelKind?,
        _ computerUseEnabled: Bool,
        _ capabilities: CodexCapabilitySettings,
        _ contextWindowSelection: CodexContextWindowPreferences.Selection
    ) -> any CodexSessionControlling

    typealias ConnectionPolicyInstaller = AgentRunExecutionContracts.ConnectionPolicyInstaller
    typealias CodexRouteOwnerValidator = @MainActor (
        _ controller: any CodexSessionControlling,
        _ runID: UUID,
        _ windowID: Int,
        _ tabID: UUID
    ) async -> Bool
    typealias ActiveToolQuery = AgentModeViewModel.CodexActiveToolQuery
    typealias ActiveAgentRunWaitQuery = AgentModeViewModel.CodexAgentRunWaitQuery
    typealias ActiveAgentRunWaitDrain = AgentModeViewModel.CodexAgentRunWaitDrain
    typealias NativeToolLivenessState = AgentModeViewModel.CodexNativeToolLivenessState

    typealias NativeSlashCommand = CodexNativeSlashCommand
    typealias NativeSlashCommandBehavior = CodexNativeSlashCommandBehavior
    typealias NativeSlashCommandExecutionResult = CodexNativeSlashCommandExecutionResult
    typealias GoalSlashAction = CodexGoalSlashAction
    typealias GoalObjectiveComposition = CodexGoalObjectiveComposition
    typealias GoalObjectiveCompositionResult = CodexGoalObjectiveCompositionResult
    typealias OversightCompactionStart = CodexOversightCompactionStart

    static let maxThreadGoalObjectiveCharacters = CodexGoalSlashPolicy.maxThreadGoalObjectiveCharacters

    static func goalSlashAction(from argumentsText: String) -> GoalSlashAction {
        CodexGoalSlashPolicy.goalSlashAction(from: argumentsText)
    }

    static func goalObjectiveValidationMessage(_ objective: String) -> String? {
        CodexGoalSlashPolicy.goalObjectiveValidationMessage(objective)
    }

    static func composeGoalObjective(
        rawObjective: String,
        selectedWorkflow: AgentWorkflowDefinition?,
        housekeeping: RepoPromptWorkflowPrompts.Housekeeping
    ) -> GoalObjectiveCompositionResult {
        let rawObjective = rawObjective.trimmingCharacters(in: .whitespacesAndNewlines)
        if let message = goalObjectiveValidationMessage(rawObjective) {
            return .failure(message)
        }
        guard let selectedWorkflow else {
            return .success(GoalObjectiveComposition(objective: rawObjective))
        }

        let description = selectedWorkflow.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tooltip = selectedWorkflow.tooltipText?.trimmingCharacters(in: .whitespacesAndNewlines)
        var contextLines = [
            "User goal:",
            rawObjective,
            "",
            "RepoPrompt workflow context:",
            "Workflow: \(selectedWorkflow.displayName)"
        ]
        if let description, !description.isEmpty {
            contextLines.append("Description: \(description)")
        } else if let tooltip, !tooltip.isEmpty {
            contextLines.append("Description: \(tooltip)")
        }
        contextLines.append("Apply this workflow's intent while pursuing the Codex goal. This is goal context, not a separate user turn.")
        let contextBlock = contextLines.joined(separator: "\n")

        let instructionSourceCandidates = [
            selectedWorkflow.wrapUserText(
                rawObjective,
                housekeeping: housekeeping
            ),
            description,
            tooltip,
            selectedWorkflow.displayName
        ]
        let instructionSource = instructionSourceCandidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? selectedWorkflow.displayName
        let instructionsPrefix = "\n\nWorkflow instructions:\n"
        let fixedCount = contextBlock.count + instructionsPrefix.count
        guard fixedCount < maxThreadGoalObjectiveCharacters else {
            return .failure("Goal objective is too long to include the selected workflow context. Shorten the objective or clear the selected workflow before using /goal.")
        }
        let budget = maxThreadGoalObjectiveCharacters - fixedCount
        let instructionExcerpt: String
        if instructionSource.count <= budget {
            instructionExcerpt = instructionSource
        } else {
            let prefixLength = max(0, budget - 1)
            let prefix = instructionSource.prefix(prefixLength)
            instructionExcerpt = "\(prefix)…"
        }
        return .success(GoalObjectiveComposition(
            objective: contextBlock + instructionsPrefix + instructionExcerpt
        ))
    }

    typealias CodexTurnFallbackDecision = AgentTabSession.CodexFallbackReason

    enum NativeSendOutcome: Equatable {
        case sent
        case queuedFallback(queueID: UUID, reason: CodexTurnFallbackDecision)
        case preDispatchRejected(message: String)
        case stale(reason: String)
        case cancelled
        case failed(message: String)

        var didSend: Bool {
            switch self {
            case .sent, .queuedFallback:
                true
            case .preDispatchRejected, .stale, .cancelled, .failed:
                false
            }
        }
    }

    func isCodexCompactionInFlight(session: AgentTabSession) -> Bool {
        session.codexPendingTurnKind == .compact
            || session.codexAuthoritativeActiveTurn?.turnKind == .compact
            || session.codexAnonymousActiveTurn?.turnKind == .compact
    }

    struct CodexRecoveryAttemptKey: Hashable {
        let runID: UUID
        let runAttemptID: UUID
    }

    enum CodexStallRecoveryReason: Equatable {
        case activeReattach
        case idle
        case probeFailure
    }

    struct BufferedCodexTurnCompletion {
        let turnID: String
        let status: CodexNativeSessionController.TurnStatus
        let failure: CodexNativeSessionController.TurnFailure?
    }

    /// Holds one exact terminal event while a replacement controller restores the
    /// authoritative identity for the same run attempt from its thread snapshot.
    struct CodexReattachReconciliation {
        let token: UUID
        let runID: UUID
        let runAttemptID: UUID
        let expectedTurnID: String
        let expectedTurnKind: AgentTabSession.CodexTurnKind
        var bufferedCompletion: BufferedCodexTurnCompletion?
    }

    /// Positive completion of one originating controller's shutdown, not fresh
    /// command admission, terminal publication, or domain-registration cleanup.
    struct CodexControllerRetirementReceipt {
        let controller: any CodexSessionControlling
        let tabID: UUID
        let generation: UUID
        fileprivate let task: Task<Void, Never>

        func waitForCompletion() async {
            // Cancelling a waiter must neither cancel nor abandon the producer.
            await task.value
        }
    }

    final class CodexControllerRetirementClaim {
        weak var controller: (any CodexSessionControlling)?
        let tabID: UUID
        let generation: UUID
        let task: Task<Void, Never>

        init(controller: any CodexSessionControlling, tabID: UUID, generation: UUID, task: Task<Void, Never>) {
            self.controller = controller
            self.tabID = tabID
            self.generation = generation
            self.task = task
        }

        func receipt(for controller: any CodexSessionControlling) -> CodexControllerRetirementReceipt {
            .init(controller: controller, tabID: tabID, generation: generation, task: task)
        }
    }

    // Optional UI attachment only. Execution services are retained independently below.
    private(set) weak var presentationOwner: AgentModeViewModel?
    private(set) var draftRecovery: AgentModeRunService.QueuedWorkRecoveryHooks?
    private(set) var mcpServerEnabler: AgentRunExecutionContracts.MCPServerEnabler = { false }
    private(set) var modelRouterSettingsStore: GlobalSettingsStore = .shared
    private(set) var usageRuntime = AgentSessionUsageRuntime()
    private(set) var presentationRuntime = AgentSessionPresentationRuntime()
    private(set) var persistenceRuntime: AgentSessionPersistenceRuntime?
    private(set) weak var interactions: AgentSessionInteractionRuntime?
    private(set) var attachmentRuntime: AgentSessionAttachmentRuntime?
    private(set) var mcpRuntime: AgentSessionMCPRuntime?
    private(set) var terminalCommitBarrier: AgentRunTerminalCommitBarrier?
    private(set) var terminalSessionBinder: (@MainActor (AgentTabSession) -> AgentRunTerminalSessionBinding)?
    #if DEBUG
        var testWorkspaceResolutionFailurePublicationGate: (@Sendable () async -> Void)?
    #endif
    var toolTrackingByTabID: [UUID: AgentToolTrackingController] = [:]
    let windowID: Int
    let routingOwner: MCPHostRouteResources?
    private(set) var originatingContextSource: MCPHostRouteResources.ProviderContextSource?

    func installOriginatingContextSource(_ source: @escaping MCPHostRouteResources.ProviderContextSource) {
        precondition(originatingContextSource == nil)
        originatingContextSource = source
    }

    let runtimeWorkspacePathsProvider: (AgentTabSession) throws -> CodexRuntimeWorkspacePaths
    let codexControllerFactory: CodexControllerFactory
    let codexCapabilitiesForLaunch: (_ isMCPRelated: Bool) -> CodexCapabilitySettings
    private let computerUseRuntimeUnavailableMessage: () -> String?
    private let computerUseRuntimePreflight: () async -> String?
    private let computerUseCompanionReady: () -> Bool
    private let computerUseReservedEntryExists: () -> Bool
    let connectionPolicyInstaller: ConnectionPolicyInstaller
    let routeOwnerValidator: CodexRouteOwnerValidator
    let shouldManageCodexTooling: Bool
    let activeToolQuery: ActiveToolQuery
    let activeAgentRunWaitQuery: ActiveAgentRunWaitQuery
    private(set) var activeAgentRunWaitDrain: ActiveAgentRunWaitDrain
    #if DEBUG
        var testCodexSendObserverWaitEntered: (() -> Void)?
    #endif
    let authRecovery: any CodexManagedAuthRecovering
    let codexHookApprovalSettings: any CodexHookApprovalSettingsProviding
    private var codexModelsSubscriptionTask: Task<Void, Never>?
    let commandRunningStatusCoalesceDelayNanos: UInt64 = 75_000_000
    let commandRunningLiveOutputCoalesceDelayNanos: UInt64 = 225_000_000
    let assistantDeltaFlushDelayNanos: UInt64 = 75_000_000
    let codexLeaseRoutingTimeoutMs: Int
    let codexIdleShutdownDelayNanos: UInt64
    let codexStallWatchdogPollIntervalNanos: UInt64
    let codexStallWatchdogProbeThreshold: TimeInterval
    let codexStallWatchdogRecoveryThreshold: TimeInterval
    let codexTransportClosedRecoveryGraceInterval: TimeInterval
    static let maxMergedCommandRunningOutputCharacters: Int = 24000
    let codexIdleShutdownTasksByTabID = PerKeyTaskStore<UUID>()
    let codexStallWatchdogTasksByTabID = PerKeyTaskStore<UUID>()
    let codexTransportClosedFallbackTasksByTabID = PerKeyTaskStore<UUID>()
    let codexRecoveryProbeTimeout: TimeInterval
    var codexRecoveryAttemptKeys: Set<CodexRecoveryAttemptKey> = []
    var codexActiveReattachAttemptKeys: Set<CodexRecoveryAttemptKey> = []
    var codexReattachReconciliationsByTabID: [UUID: CodexReattachReconciliation] = [:]
    var codexAuthRecoveryAttemptedRunIDs: Set<UUID> = []
    var pendingCodexThreadNameSyncByTabID: [UUID: PendingCodexThreadNameSync] = [:]
    var codexThreadNameSyncTaskByTabID: [UUID: (generation: UUID, task: Task<Void, Never>)] = [:]
    var codexControllerRetirementTaskByTabID: [UUID: (generation: UUID, task: Task<Void, Never>, includesComputerUse: Bool)] = [:]
    var codexControllerRetirementClaims: [ObjectIdentifier: CodexControllerRetirementClaim] = [:]
    var pendingCodexStartsByTabID: [UUID: PendingCodexStart] = [:]
    var codexStartupClaimsByTabID: [UUID: (sessionID: ObjectIdentifier, token: UUID)] = [:]

    enum CodexRecoveryTrigger: Equatable {
        case unexpectedStreamEnd
        case stallWatchdog

        var reconnectSource: String {
            switch self {
            case .unexpectedStreamEnd:
                "unexpected-stream-end-recovery"
            case .stallWatchdog:
                "stall-watchdog-recovery"
            }
        }
    }

    enum CodexRecoveryOutcome {
        case recovered
        case skipped
        case unrecoverable(String?)
    }

    /// Raw values are persisted in `AgentTranscriptRecoveryDiagnostic.reason`; a case
    /// rename would change stored tokens, so treat case names as a stable wire contract.
    enum CodexNativeSessionFallbackReason: String {
        case missingRollout
    }

    enum LiveBashRunningApplyResult {
        case noChange
        case liveStateOnly
        case materializedTranscript

        var didChange: Bool {
            switch self {
            case .noChange:
                false
            case .liveStateOnly, .materializedTranscript:
                true
            }
        }

        mutating func merge(_ other: LiveBashRunningApplyResult) {
            switch (self, other) {
            case (.materializedTranscript, _), (_, .materializedTranscript):
                self = .materializedTranscript
            case (.liveStateOnly, _), (_, .liveStateOnly):
                self = .liveStateOnly
            case (.noChange, .noChange):
                self = .noChange
            }
        }
    }

    struct CodexNativeSessionStartResult {
        let sessionRef: CodexNativeSessionController.SessionRef?
        let fallbackReason: CodexNativeSessionFallbackReason?
        let disposition: AgentModeViewModel.CodexNativeStartupDisposition?
    }

    /// A provider response is not a published session identity until this exact run's
    /// MCP route is ready. This record is process-local and never enters persistence.
    struct PendingCodexStart {
        let result: CodexNativeSessionStartResult
        let preferenceGeneration: Int
        let sessionID: ObjectIdentifier
        let runID: UUID
        let runAttemptID: UUID?
        let controllerID: ObjectIdentifier
        let controllerGeneration: UUID
    }

    struct PendingCodexThreadNameSync {
        let tabID: UUID
        let name: String
        let explicitThreadID: String?
        let source: String
        let controller: any CodexSessionControlling
    }

    struct RunningBashProcessScanEntry {
        let index: Int
        let processID: String
    }

    struct RunningBashProcessScan {
        let entries: [RunningBashProcessScanEntry]
        let processIDs: Set<String>
    }

    let preferenceDefaults: UserDefaults
    let catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink
    let perfRecorder: any AgentModePerfRecording

    init(
        windowID: Int,
        routingOwner: MCPHostRouteResources? = nil,
        runtimeWorkspacePathsProvider: @escaping (AgentTabSession) throws -> CodexRuntimeWorkspacePaths,
        codexControllerFactory: @escaping CodexControllerFactory,
        connectionPolicyInstaller: @escaping ConnectionPolicyInstaller,
        routeOwnerValidator: @escaping CodexRouteOwnerValidator = { controller, runID, windowID, tabID in
            guard let processID = await controller.routingProcessID() else { return false }
            return await ServerNetworkManager.shared.isRunRouteAuthoritativelyCommitted(
                runID: runID,
                windowID: windowID,
                tabID: tabID,
                expectedAgentPID: processID
            )
        },
        shouldManageCodexTooling: Bool,
        codexCapabilitiesForLaunch: @escaping (_ isMCPRelated: Bool) -> CodexCapabilitySettings = { _ in .disabled },
        computerUseRuntimeUnavailableMessage: (() -> String?)? = nil,
        computerUseRuntimePreflight: (() async -> String?)? = nil,
        computerUseCompanionReady: @escaping () -> Bool = { CodexNativeSessionController.computerUseClientPath() != nil },
        computerUseReservedEntryExists: @escaping () -> Bool = { CodexNativeSessionController.hasReservedComputerUseEntry(MCPIntegrationHelper.codexMCPServerEntries()) },
        authRecovery: any CodexManagedAuthRecovering = CodexManagedAuthRecoveryService.shared,
        codexHookApprovalSettings: any CodexHookApprovalSettingsProviding,
        activeToolQuery: @escaping ActiveToolQuery = { _ in false },
        activeAgentRunWaitQuery: @escaping ActiveAgentRunWaitQuery = { _ in false },
        activeAgentRunWaitDrain: @escaping ActiveAgentRunWaitDrain = { _, _, _, _ in true },
        leaseRoutingTimeoutMs: Int = 10000,
        idleShutdownDelayNanos: UInt64 = 300_000_000_000,
        stallWatchdogPollIntervalNanos: UInt64 = 5_000_000_000,
        stallWatchdogProbeThreshold: TimeInterval = 0,
        stallWatchdogRecoveryThreshold: TimeInterval = 0,
        transportClosedRecoveryGraceInterval: TimeInterval = 1.5,
        recoveryProbeTimeout: TimeInterval = 2.0,
        preferenceDefaults: UserDefaults = .standard,
        catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink = NoopAgentSessionLinkCatalogEventSink(),
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        initialLastUsedReasoningEffort: CodexReasoningEffort? = nil,
        initialLastUsedReasoningEffortsByModelSlug: [String: CodexReasoningEffort] = [:]
    ) {
        precondition(routingOwner == nil || routingOwner?.identity.routeID == windowID, "Bootstrap must use its originating host route")
        self.windowID = windowID
        self.routingOwner = routingOwner
        self.runtimeWorkspacePathsProvider = runtimeWorkspacePathsProvider
        self.codexControllerFactory = codexControllerFactory
        self.codexCapabilitiesForLaunch = codexCapabilitiesForLaunch
        if let computerUseRuntimeUnavailableMessage {
            self.computerUseRuntimeUnavailableMessage = computerUseRuntimeUnavailableMessage
            self.computerUseRuntimePreflight = computerUseRuntimePreflight ?? { computerUseRuntimeUnavailableMessage() }
        } else {
            self.computerUseRuntimeUnavailableMessage = { CodexComputerUseWorkflow.configuredRuntimeUnavailableMessage }
            self.computerUseRuntimePreflight = computerUseRuntimePreflight ?? { await CodexComputerUseWorkflow.checkConfiguredRuntimeRequirement() }
        }
        self.computerUseCompanionReady = computerUseCompanionReady
        self.computerUseReservedEntryExists = computerUseReservedEntryExists
        self.connectionPolicyInstaller = connectionPolicyInstaller
        self.routeOwnerValidator = routeOwnerValidator
        self.shouldManageCodexTooling = shouldManageCodexTooling
        self.authRecovery = authRecovery
        self.codexHookApprovalSettings = codexHookApprovalSettings
        self.activeToolQuery = activeToolQuery
        self.activeAgentRunWaitQuery = activeAgentRunWaitQuery
        self.activeAgentRunWaitDrain = activeAgentRunWaitDrain
        codexLeaseRoutingTimeoutMs = max(500, leaseRoutingTimeoutMs)
        codexIdleShutdownDelayNanos = max(1_000_000, idleShutdownDelayNanos)
        codexStallWatchdogPollIntervalNanos = max(10_000_000, stallWatchdogPollIntervalNanos)
        let normalizedProbeThreshold = max(0, stallWatchdogProbeThreshold)
        let normalizedRecoveryThreshold = max(0, stallWatchdogRecoveryThreshold)
        if normalizedProbeThreshold == 0 || normalizedRecoveryThreshold == 0 {
            codexStallWatchdogProbeThreshold = 0
            codexStallWatchdogRecoveryThreshold = 0
        } else {
            codexStallWatchdogProbeThreshold = normalizedProbeThreshold
            codexStallWatchdogRecoveryThreshold = max(normalizedProbeThreshold, normalizedRecoveryThreshold)
        }
        codexTransportClosedRecoveryGraceInterval = max(0.1, transportClosedRecoveryGraceInterval)
        codexRecoveryProbeTimeout = max(0.1, recoveryProbeTimeout)
        self.preferenceDefaults = preferenceDefaults
        self.catalogDiagnosticsSink = catalogDiagnosticsSink
        self.perfRecorder = perfRecorder
        lastUsedReasoningEffort = initialLastUsedReasoningEffort
        lastUsedReasoningEffortByModelSlug = initialLastUsedReasoningEffortsByModelSlug.reduce(into: [:]) { result, entry in
            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { return }
            result[key] = entry.value
        }
    }

    func attachPresentation(_ viewModel: AgentModeViewModel?) {
        presentationOwner = viewModel
        if viewModel == nil { stopCodexModelsSubscription() }
    }

    func installExecutionServices(
        drafts: AgentSessionDraftRuntime,
        mcpServerEnabler: @escaping AgentRunExecutionContracts.MCPServerEnabler,
        modelRouterSettingsStore: GlobalSettingsStore
    ) {
        draftRecovery = drafts.makeRunHooks()
        self.mcpServerEnabler = mcpServerEnabler
        self.modelRouterSettingsStore = modelRouterSettingsStore
    }

    func installModelRouterSettingsStore(_ store: GlobalSettingsStore) {
        modelRouterSettingsStore = store
    }

    func installUsageRuntime(_ runtime: AgentSessionUsageRuntime) {
        usageRuntime = runtime
    }

    func installPresentationRuntime(_ runtime: AgentSessionPresentationRuntime) {
        presentationRuntime = runtime
    }

    func installInteractionRuntime(_ runtime: AgentSessionInteractionRuntime) {
        precondition(interactions == nil || interactions === runtime)
        interactions = runtime
        runtime.codexHookApprovalSettings = codexHookApprovalSettings
    }

    func installMCPRuntime(_ runtime: AgentSessionMCPRuntime) {
        mcpRuntime = runtime
    }

    func installAttachmentRuntime(_ runtime: AgentSessionAttachmentRuntime) {
        attachmentRuntime = runtime
    }

    private(set) var linkExecutionRuntime: AgentSessionLinkExecutionRuntime?

    func installLinkExecutionRuntime(_ runtime: AgentSessionLinkExecutionRuntime) {
        linkExecutionRuntime = runtime
    }

    func installPersistenceRuntime(_ runtime: AgentSessionPersistenceRuntime) {
        persistenceRuntime = runtime
    }

    func installTerminalCommitBarrier(
        _ barrier: AgentRunTerminalCommitBarrier,
        terminalSessionBinder: @escaping @MainActor (AgentTabSession) -> AgentRunTerminalSessionBinding
    ) {
        terminalCommitBarrier = barrier
        self.terminalSessionBinder = terminalSessionBinder
    }

    func setActiveAgentRunWaitDrain(_ drain: @escaping ActiveAgentRunWaitDrain) {
        activeAgentRunWaitDrain = drain
    }

    func stop() {
        stopCodexModelsSubscription()
        stopRuntimeTasksForManagedLogout()
    }

    func stopRuntimeTasksForManagedLogout() {
        stopAllCodexIdleShutdownTasks()
        stopAllCodexStallWatchdogTasks()
        stopAllCodexTransportClosedFallbackTasks()
        stopAllCodexThreadNameSyncTasks()
        codexRecoveryAttemptKeys.removeAll()
        codexActiveReattachAttemptKeys.removeAll()
        codexReattachReconciliationsByTabID.removeAll()
    }

    func updateCodexModelPolling() {
        guard let presentationOwner else { return }
        if presentationOwner.selectedAgent == .codexExec {
            startCodexModelsSubscriptionIfNeeded()
        } else {
            stopCodexModelsSubscription()
        }
    }

    private func startCodexModelsSubscriptionIfNeeded() {
        guard codexModelsSubscriptionTask == nil else { return }
        codexModelsSubscriptionTask = Task { [weak self] in
            guard let self else { return }
            let stream = await CodexModelPollingService.shared.subscribe()
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard snapshot.isAuthorizedForPublication,
                          let self,
                          let presentationOwner
                    else { return }
                    // Update UI state — registry updates are owned by the polling service
                    presentationOwner.updateCodexDynamicModels(snapshot.models)
                    // Preserve existing "normalize selection after refresh" behavior
                    if let session = presentationOwner.activeSession, session.selectedAgent == .codexExec {
                        normalizeCodexSelectionForSession(session, preservingExplicitEffort: true)
                    }
                }
            }
        }
    }

    private func stopCodexModelsSubscription() {
        codexModelsSubscriptionTask?.cancel()
        codexModelsSubscriptionTask = nil
    }

    func modelOptions(
        for agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        includeClaudeEffortVariants: Bool = true
    ) -> [AgentModelOption] {
        let options = AgentModelCatalog.options(
            for: agentKind,
            availability: availability,
            codexDynamicModels: codexDynamicModels,
            includeClaudeEffortVariants: includeClaudeEffortVariants
        )
        guard agentKind == .codexExec else { return options }
        return Self.collapseCodexModelOptions(options)
    }

    func selectedModelDisplayName(
        rawModel: String,
        agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> String {
        if agentKind == .codexExec,
           let option = modelOptions(
               for: .codexExec,
               availability: availability,
               codexDynamicModels: codexDynamicModels
           ).first(where: {
               $0.rawValue.caseInsensitiveCompare(rawModel) == .orderedSame
           })
        {
            return option.displayName
        }
        return AgentModelCatalog.displayName(
            for: rawModel,
            agentKind: agentKind,
            availability: availability,
            codexDynamicModels: codexDynamicModels
        )
    }

    /// Tracks the last reasoning effort the user explicitly selected, so older
    /// persisted/global fallback paths still behave sensibly.
    private(set) var lastUsedReasoningEffort: CodexReasoningEffort?
    private(set) var lastUsedReasoningEffortByModelSlug: [String: CodexReasoningEffort] = [:]

    func recordLastUsedReasoningEffort(_ effort: CodexReasoningEffort?) {
        guard let effort else { return }
        lastUsedReasoningEffort = effort
    }

    func recordLastUsedReasoningEffort(
        _ effort: CodexReasoningEffort?,
        forModelRaw modelRaw: String?
    ) {
        let slug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: modelRaw)
        guard let effort else {
            lastUsedReasoningEffortByModelSlug.removeValue(forKey: slug)
            return
        }
        lastUsedReasoningEffort = effort
        lastUsedReasoningEffortByModelSlug[slug] = effort
    }

    func selectedReasoningEffortDisplayName(raw: String?) -> String {
        guard let effort = CodexReasoningEffort.parse(raw) else {
            return CodexReasoningEffort.medium.displayName
        }
        return effort.displayName
    }

    func reasoningEffortOptions(
        forModelRaw rawModel: String,
        agentKind: AgentProviderKind,
        precomputedOptions: [AgentModelOption]? = nil
    ) -> [CodexReasoningEffort] {
        guard agentKind == .codexExec else { return [] }
        let options = precomputedOptions ?? modelOptions(for: .codexExec)
        let option = reasoningModelOption(for: rawModel, options: options)
        guard let option else {
            return []
        }
        return option.supportedReasoningEfforts
    }

    func defaultReasoningEffort(forModelRaw rawModel: String, agentKind: AgentProviderKind) -> CodexReasoningEffort? {
        guard agentKind == .codexExec else { return nil }
        let options = modelOptions(for: .codexExec)
        let option = reasoningModelOption(for: rawModel, options: options)
        guard let option else {
            return nil
        }
        if let explicit = option.defaultReasoningEffort {
            return explicit
        }
        return option.supportedReasoningEfforts.first
    }

    private func reasoningModelOption(for rawModel: String, options: [AgentModelOption]) -> AgentModelOption? {
        let normalizedRaw = Self.normalizedCodexSelectionModelRaw(from: rawModel)
        return options.first(where: {
            $0.rawValue.caseInsensitiveCompare(normalizedRaw) == .orderedSame
        }) ?? defaultCodexModelOption(from: options)
    }

    private func defaultCodexModelOption(
        from options: [AgentModelOption]
    ) -> AgentModelOption? {
        options.first(where: {
            $0.rawValue.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame &&
                $0.isProviderDefault
        }) ?? options.first(where: {
            $0.rawValue.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame
        })
    }

    func lastUsedReasoningEffort(
        forModelRaw modelRaw: String?,
        validOptions: [CodexReasoningEffort],
        includeGlobalFallback: Bool
    ) -> CodexReasoningEffort? {
        let slug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: modelRaw)
        var candidates: [CodexReasoningEffort?] = [
            lastUsedReasoningEffortByModelSlug[slug],
            CodexAgentToolPreferences.lastUsedReasoningEffortsByModelSlug(defaults: preferenceDefaults)[slug]
        ]
        if includeGlobalFallback {
            candidates.append(lastUsedReasoningEffort)
            candidates.append(CodexAgentToolPreferences.lastUsedReasoningEffort(defaults: preferenceDefaults))
        }
        return candidates.lazy.compactMap(\.self).first { validOptions.contains($0) }
    }

    static func collapseCodexModelOptions(_ options: [AgentModelOption]) -> [AgentModelOption] {
        struct Collapsed {
            var rawValue: String
            var displayName: String
            var description: String?
            var isPlaceholderDefault: Bool
            var isProviderDefault: Bool
            var supported: Set<CodexReasoningEffort>
            var defaultEffort: CodexReasoningEffort?
        }

        var byRaw: [String: Collapsed] = [:]
        var order: [String] = []

        for option in options {
            let specifier = CodexModelSpecifier(raw: option.rawValue)
            let normalizedRaw = option.isPlaceholderDefault
                ? AgentModel.defaultModel.rawValue
                : CodexServiceTierVariantCatalog.serviceTierAwareBaseID(for: option.rawValue)
            let key = normalizedRaw.lowercased()
            if byRaw[key] == nil {
                let isDefaultPlaceholder =
                    normalizedRaw.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
                order.append(key)
                byRaw[key] = Collapsed(
                    rawValue: normalizedRaw,
                    displayName: isDefaultPlaceholder
                        ? AgentModel.defaultModel.displayName
                        : Self.codexDisplayName(forBaseModel: normalizedRaw),
                    description: option.description,
                    isPlaceholderDefault: option.isPlaceholderDefault,
                    isProviderDefault: option.isProviderDefault,
                    supported: [],
                    defaultEffort: option.defaultReasoningEffort
                )
            }
            if option.isPlaceholderDefault {
                byRaw[key]?.isPlaceholderDefault = true
            }
            if option.isProviderDefault {
                byRaw[key]?.isProviderDefault = true
            }
            if byRaw[key]?.description?.isEmpty ?? true {
                byRaw[key]?.description = option.description
            }
            if let explicitDefault = option.defaultReasoningEffort {
                byRaw[key]?.defaultEffort = explicitDefault
            }
            if let parsedEffort = specifier.reasoningEffort {
                byRaw[key]?.supported.insert(parsedEffort)
                if option.isProviderDefault {
                    byRaw[key]?.defaultEffort = parsedEffort
                }
            }
            for supported in option.supportedReasoningEfforts {
                byRaw[key]?.supported.insert(supported)
            }
        }

        var collapsed: [AgentModelOption] = []
        for key in order {
            guard let record = byRaw[key] else { continue }
            let orderedEfforts = CodexReasoningEffort.displayOrder.filter { record.supported.contains($0) }
            collapsed.append(
                AgentModelOption(
                    rawValue: record.rawValue,
                    displayName: record.displayName,
                    description: record.description,
                    isPlaceholderDefault: record.isPlaceholderDefault,
                    isProviderDefault: record.isProviderDefault,
                    supportedReasoningEfforts: orderedEfforts,
                    defaultReasoningEffort: record.defaultEffort
                )
            )
        }
        // `collapsed` should already be deduplicated by raw value, but use a
        // duplicate-tolerant init (keep-first) so we never trap on a stray
        // collision — insertion order is the meaningful signal here.
        let insertionOrderByRaw = Dictionary(
            collapsed.enumerated().map { index, option in
                (option.rawValue.lowercased(), index)
            },
            uniquingKeysWith: { existing, _ in existing }
        )
        return collapsed.sorted { lhs, rhs in
            if lhs.isPlaceholderDefault != rhs.isPlaceholderDefault {
                return lhs.isPlaceholderDefault && !rhs.isPlaceholderDefault
            }

            if AIModel.codexBaseModelPrecedes(lhs.rawValue, rhs.rawValue) {
                return true
            }
            if AIModel.codexBaseModelPrecedes(rhs.rawValue, lhs.rawValue) {
                return false
            }

            let leftInsertionOrder = insertionOrderByRaw[lhs.rawValue.lowercased()] ?? Int.max
            let rightInsertionOrder = insertionOrderByRaw[rhs.rawValue.lowercased()] ?? Int.max
            if leftInsertionOrder != rightInsertionOrder {
                return leftInsertionOrder < rightInsertionOrder
            }

            return ModelPickerStringOrdering.precedes(lhs.displayName, rhs.displayName)
        }
    }

    /// Cache for `codexDisplayName(forBaseModel:)` — the function is pure so results
    /// can be reused across all renders without any invalidation logic.
    private static let _codexDisplayNameCacheLock = NSLock()
    private static var _codexDisplayNameCache: [String: String] = [:]

    private static func codexDisplayName(forBaseModel rawModel: String) -> String {
        _codexDisplayNameCacheLock.lock()
        if let cached = _codexDisplayNameCache[rawModel] {
            _codexDisplayNameCacheLock.unlock()
            return cached
        }
        _codexDisplayNameCacheLock.unlock()

        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawModel }
        let normalized = trimmed
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        let tokens = normalized.split(separator: " ").map { token -> String in
            let value = String(token)
            let lower = value.lowercased()
            switch lower {
            case "gpt": return "GPT"
            case "codex": return "Codex"
            case "openai": return "OpenAI"
            case "max": return "Max"
            default:
                if lower.range(of: "^[0-9]+(\\.[0-9]+)*$", options: .regularExpression) != nil {
                    return value
                }
                return lower.capitalized
            }
        }
        var output = tokens.joined(separator: " ")
        output = output.replacingOccurrences(
            of: "(?i)\\bGPT ([0-9]+(?:\\.[0-9]+)*)\\b",
            with: "GPT-$1",
            options: .regularExpression
        )

        _codexDisplayNameCacheLock.lock()
        _codexDisplayNameCache[rawModel] = output
        _codexDisplayNameCacheLock.unlock()

        return output
    }

    func selectionPolicy(forModelRaw modelRaw: String, includeGlobalFallback: Bool) -> AgentCodexSelectionPolicy {
        let options = reasoningEffortOptions(forModelRaw: modelRaw, agentKind: .codexExec)
        return .init(
            options: options,
            defaultEffort: defaultReasoningEffort(forModelRaw: modelRaw, agentKind: .codexExec),
            lastUsed: lastUsedReasoningEffort(
                forModelRaw: modelRaw, validOptions: options, includeGlobalFallback: includeGlobalFallback
            )
        )
    }

    func normalizeCodexSelectionForSession(
        _ session: AgentTabSession,
        preservingExplicitEffort: Bool
    ) {
        guard session.selectedAgent == .codexExec else {
            session.selectedReasoningEffortRaw = nil
            if session.tabID == presentationOwner?.currentTabID {
                presentationOwner?.applyCodexSelectionToBindings(
                    modelRaw: session.selectedModelRaw,
                    reasoningEffortRaw: nil
                )
            }
            return
        }

        let normalizedModel = Self.normalizedCodexSelectionModelRaw(from: session.selectedModelRaw)
        let chosenEffort = selectionPolicy(
            forModelRaw: normalizedModel, includeGlobalFallback: preservingExplicitEffort
        ).reasoningEffort(
            modelRaw: session.selectedModelRaw,
            explicitRaw: preservingExplicitEffort ? session.selectedReasoningEffortRaw : nil
        )

        session.selectedModelRaw = normalizedModel
        session.selectedReasoningEffortRaw = chosenEffort?.rawValue

        if session.tabID == presentationOwner?.currentTabID {
            presentationOwner?.applyCodexSelectionToBindings(
                modelRaw: normalizedModel,
                reasoningEffortRaw: chosenEffort?.rawValue
            )
        }
    }

    func restoreCodexSelection(
        from agentSession: AgentSession,
        session: AgentTabSession
    ) {
        guard session.selectedAgent == .codexExec else { return }
        guard let modelRaw = agentSession.agentModel,
              !modelRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return
        }
        let parsed = CodexModelSpecifier(raw: modelRaw)
        let normalizedModel = Self.normalizedCodexSelectionModelRaw(from: modelRaw)
        session.selectedModelRaw = normalizedModel
        session.selectedReasoningEffortRaw =
            CodexReasoningEffort.parse(agentSession.agentReasoningEffort)?.rawValue
                ?? parsed.reasoningEffort?.rawValue
    }

    func restoreCodexMetadata(
        from agentSession: AgentSession,
        session: AgentTabSession
    ) {
        AgentSessionHydrationRuntime.restoreCodexMetadata(from: agentSession, to: session)
        usageRuntime.refreshCodexContextUsageSnapshot(for: session)
        if session.selectedAgent == .codexExec {
            reconcilePersistedCodexCommandStatusIfNeeded(session: session)
        }
    }

    func applyCodexPersistence(
        from session: AgentTabSession,
        to agentSession: inout AgentSession
    ) {
        AgentSessionPayloadBuilder.applyCodexPersistence(from: session, to: &agentSession)
    }

    func nativeSlashCommand(named name: String, session: AgentTabSession) -> NativeSlashCommand? {
        guard session.selectedAgent == .codexExec else { return nil }
        return NativeSlashCommand(rawValue: name.lowercased())
    }

    func nativeSlashCommandSuggestions(
        for session: AgentTabSession,
        query: String,
        limit: Int
    ) -> [MentionSuggestion] {
        guard session.selectedAgent == .codexExec else { return [] }
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return NativeSlashCommand.allCases
            .filter { shouldShowNativeSlashCommand($0, session: session) }
            .filter { normalizedQuery.isEmpty || $0.rawValue.hasPrefix(normalizedQuery) }
            .prefix(limit)
            .map { command in
                MentionSuggestion(
                    displayName: "/\(command.rawValue)",
                    relativePath: command.rawValue,
                    kind: .skill,
                    subtitle: command.subtitle
                )
            }
    }

    func nativeSlashCommandAvailabilityMessage(
        _ command: NativeSlashCommand,
        session: AgentTabSession
    ) -> String? {
        nativeSlashCommandAvailabilityMessage(command, argumentsText: "", session: session)
    }

    #if DEBUG
        struct TestComputerUseProbes {
            let preflight: @MainActor () async -> String?
            let companionReady: Bool
            let reservedEntryExists: Bool
        }

        var test_computerUseProbes: TestComputerUseProbes?
    #endif

    func computerUseRuntimeRequirementMessage() async -> String? {
        #if DEBUG
            if let test_computerUseProbes { return await test_computerUseProbes.preflight() }
        #endif
        return await computerUseRuntimePreflight()
    }

    func computerUseAdmissionMessage(session: AgentTabSession, checkRuntime: Bool = true) -> String? {
        guard CodexComputerUseWorkflow.isEnabled else { return CodexComputerUseWorkflow.disabledMessage }
        guard session.selectedAgent == .codexExec, session.parentSessionID == nil,
              presentationRuntime.admissionAttachment(for: session) != nil,
              session.codexComputerUseOwnershipTransitionHolds.isEmpty,
              codexControllerRetirementTaskByTabID[session.tabID]?.includesComputerUse != true else { return CodexComputerUseWorkflow.ineligibleMessage }
        #if DEBUG
            if let test_computerUseProbes {
                if test_computerUseProbes.reservedEntryExists { return CodexComputerUseWorkflow.collisionMessage }
                return test_computerUseProbes.companionReady ? nil : CodexComputerUseWorkflow.unavailableMessage
            }
        #endif
        if checkRuntime, let message = computerUseRuntimeUnavailableMessage() { return message }
        guard !computerUseReservedEntryExists() else { return CodexComputerUseWorkflow.collisionMessage }
        guard computerUseCompanionReady() else { return CodexComputerUseWorkflow.unavailableMessage }
        return nil
    }

    /// Both local activation surfaces commit authority here, only after current eligibility.
    func armCodexComputerUse(
        session: AgentTabSession, requestID: UUID, requestIsCurrent: @MainActor () -> Bool
    ) async throws {
        let binding = session.persistentSessionBindingIdentity
        let generation = session.bindingTransitionGeneration
        let runtimeMessage = await computerUseRuntimeRequirementMessage()
        let admissionMessage = runtimeMessage ?? computerUseAdmissionMessage(session: session)
        guard admissionMessage == nil,
              requestIsCurrent(), !Task.isCancelled,
              session.codexComputerUseArmingRequestID == requestID,
              session.persistentSessionBindingIdentity == binding,
              session.bindingTransitionGeneration == generation,
              !session.runState.isActive || session.isCodexComputerUseArmed
        else {
            throw CodexAppServerClient.ClientError.executableUnavailable(admissionMessage ?? CodexComputerUseWorkflow.ineligibleMessage)
        }
        _ = stageCodexComputerUseActivationIfNeeded(session: session)
        cancelCodexIdleShutdown(for: session.tabID)
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
    }

    @discardableResult
    private func stageCodexComputerUseActivationIfNeeded(session: AgentTabSession) -> UUID? {
        guard session.pendingCodexComputerUseActivation == nil else { return nil }
        let activation = CodexComputerUseActivation(id: UUID(), createdAt: Date())
        session.pendingCodexComputerUseActivation = activation
        return activation.id
    }

    #if DEBUG
        func test_computerUseForNextTurn(session: AgentTabSession) async -> Bool {
            await (try? computerUseForNextTurn(session: session)) ?? false
        }
    #endif
}
