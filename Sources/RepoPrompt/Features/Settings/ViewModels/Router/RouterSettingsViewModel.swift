import Combine
import Foundation
import Observation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptProviderQuota
import RepoPromptSettingsCore

@MainActor
@Observable
final class RouterSettingsViewModel {
    enum BackendOperationFeedback: Equatable {
        case idle
        case running(String)
        case succeeded(String)
        case failed(String)

        var message: String? {
            switch self {
            case .idle: nil
            case let .running(message), let .succeeded(message), let .failed(message): message
            }
        }
    }

    struct BackendOption: Identifiable, Equatable {
        let id: DecisionServiceID
        let displayName: String
    }

    struct ServiceRow: Identifiable, Equatable {
        let id: DecisionServiceID
        let displayName: String
        let isModelRouterEligible: Bool
        let isAutoEffortEligible: Bool
        var isAutoWorkflowEligible = false
        let displayOrder: Int
        let presentation: DecisionServiceSettingsPresentation?
    }

    struct ServiceState: Equatable {
        var readiness: DecisionReadiness
        var operationToken: UUID?
        var feedback: BackendOperationFeedback
    }

    struct TargetPreview: Identifiable, Equatable {
        let utilityTier: String
        let provider: AgentProviderKind
        let displayName: String
        let familyDisplayName: String?
        let target: AgentRoutingExecutableTarget

        init(
            utilityTier: String,
            provider: AgentProviderKind,
            displayName: String,
            familyDisplayName: String? = nil,
            target: AgentRoutingExecutableTarget
        ) {
            self.utilityTier = utilityTier
            self.provider = provider
            self.displayName = displayName
            self.familyDisplayName = familyDisplayName
            self.target = target
        }

        var id: String {
            "\(provider.rawValue):\(target.modelRaw)"
        }
    }

    struct UnavailableTargetPreview: Identifiable, Equatable {
        let id: String
        let displayName: String
        let provider: AgentProviderKind
        let reason: String
    }

    struct UsageBalancingPoolRow: Identifiable, Equatable {
        let id: String
        let label: String
        let statusText: String
        let isHealthy: Bool
        let isKnown: Bool
    }

    private struct ActiveCredentialOperation {
        let token: UUID
        let backendID: DecisionServiceID
        let capturedSelectedBackendID: DecisionServiceID?
        let capturedRouterRevision: UInt64
        let actionKind: DecisionServiceSettingsCredentialActionKind
    }

    private(set) var serviceRows: [ServiceRow] = []
    private var credentialStatesByID: [DecisionServiceID: ServiceState] = [:]
    var serviceStatesByID: [DecisionServiceID: ServiceState] {
        _ = lastForwardedReadinessByID
        let readinessByID = runtime.decisionServiceReadinessByID
        return Dictionary(uniqueKeysWithValues: serviceRows.map { row in
            (
                row.id,
                Self.projectedServiceState(
                    for: row,
                    readiness: readinessByID[row.id],
                    credentialState: credentialStatesByID[row.id]
                )
            )
        })
    }

    private(set) var configuration: AgentTaskRouterConfiguration
    private(set) var autoEffortConfiguration: AutoEffortConfiguration
    private(set) var autoWorkflowConfiguration: AutoWorkflowConfiguration
    private(set) var targetPreviews: [TargetPreview] = []
    private(set) var unavailableTargetPreviews: [UnavailableTargetPreview] = []
    private(set) var policyCanBuildCandidates = false

    private let settingsStore: GlobalSettingsStore
    private let runtime: AgentTaskRouterRuntime
    private let apiSettingsViewModel: APISettingsViewModel
    private let availabilityProvider: @MainActor () -> AgentModelCatalog.AvailabilityContext
    private let targetPreviewBuilder: @MainActor (AgentModelCatalog.AvailabilityContext) throws -> [TargetPreview]
    private let unavailableTargetPreviewBuilder: @MainActor (AgentModelCatalog.AvailabilityContext) -> [UnavailableTargetPreview]
    private let refreshCompletionObserver: (@MainActor (AgentTaskRouterConfiguration) -> Void)?
    @ObservationIgnored private weak var workspaceManager: WorkspaceManagerViewModel?
    private struct VerifiedProviderValidationSnapshot: Equatable {
        let providers: Set<AgentProviderKind>
        let isValidationComplete: Bool
    }

    @ObservationIgnored private var lastObservedRouterConfiguration: AgentTaskRouterConfiguration
    @ObservationIgnored private var lastObservedAutoEffortConfiguration: AutoEffortConfiguration
    @ObservationIgnored private var lastObservedAutoWorkflowConfiguration: AutoWorkflowConfiguration
    @ObservationIgnored private var lastObservedQuotaConnectionState: QuotaConnectionState
    private struct QuotaConnectionState: Equatable {
        let codexQuota: Bool
        let claudeGrant: ClaudeCLIUsageGrant?
        let claudeRefreshGrant: ClaudeCLIUsageGrant?
        let agyQuota: Bool
        let agyRefresh: Bool
    }

    private var quotaSettingsRevision: UInt64 = 0
    private var lastForwardedReadinessByID: [DecisionServiceID: DecisionReadiness]
    @ObservationIgnored private var targetPreviewAvailability: AgentModelCatalog.AvailabilityContext?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshRequested = false
    private var activeCredentialOperation: ActiveCredentialOperation?
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()

    init(
        settingsStore: GlobalSettingsStore,
        runtime: AgentTaskRouterRuntime,
        apiSettingsViewModel: APISettingsViewModel,
        workspaceManager: WorkspaceManagerViewModel,
        availabilityProvider: (@MainActor () -> AgentModelCatalog.AvailabilityContext)? = nil,
        targetPreviewBuilder: (@MainActor (AgentModelCatalog.AvailabilityContext) throws -> [TargetPreview])? = nil,
        unavailableTargetPreviewBuilder: (@MainActor (AgentModelCatalog.AvailabilityContext) -> [UnavailableTargetPreview])? = nil,
        refreshCompletionObserver: (@MainActor (AgentTaskRouterConfiguration) -> Void)? = nil
    ) {
        self.settingsStore = settingsStore
        self.runtime = runtime
        self.apiSettingsViewModel = apiSettingsViewModel
        self.availabilityProvider = availabilityProvider ?? { apiSettingsViewModel.modelRouterAvailabilityContext }
        self.targetPreviewBuilder = targetPreviewBuilder ?? { availability in
            try Self.buildTargetPreviews(availability: availability)
        }
        self.unavailableTargetPreviewBuilder = unavailableTargetPreviewBuilder ?? { availability in
            Self.buildUnavailableTargetPreviews(availability: availability)
        }
        self.refreshCompletionObserver = refreshCompletionObserver
        self.workspaceManager = workspaceManager
        let initialRouterConfiguration = settingsStore.modelRouterConfiguration()
        let initialAutoEffortConfiguration = settingsStore.autoEffortConfiguration()
        configuration = initialRouterConfiguration
        autoEffortConfiguration = initialAutoEffortConfiguration
        autoWorkflowConfiguration = settingsStore.autoWorkflowConfiguration()
        lastObservedRouterConfiguration = initialRouterConfiguration
        lastObservedAutoEffortConfiguration = initialAutoEffortConfiguration
        lastObservedAutoWorkflowConfiguration = settingsStore.autoWorkflowConfiguration()
        lastObservedQuotaConnectionState = Self.quotaConnectionState(from: settingsStore)
        lastForwardedReadinessByID = runtime.decisionServiceReadinessByID
        let settingsObservation = settingsStore.observeChanges { [weak self] _ in
            RunLoop.main.perform { MainActor.assumeIsolated { self?.settingsStoreDidChange() } }
        }
        AnyCancellable { settingsObservation.cancel() }.store(in: &cancellables)
        runtime.readinessChanges
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.forwardReadinessChangeIfNeeded() }
            .store(in: &cancellables)
        apiSettingsViewModel.events.directConnectedCLIProvidersChanges
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        apiSettingsViewModel.events.agentAvailabilityChanges
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        apiSettingsViewModel.events.availableCodexModelsChanges
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in _ = self?.agentExecutionCatalogDidChange() }
            .store(in: &cancellables)
        apiSettingsViewModel.events.contextBuilderProviderValidationChanges
            .map { providers, isComplete in
                VerifiedProviderValidationSnapshot(providers: providers, isValidationComplete: isComplete)
            }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        workspaceManager.events.activeWorkspaceIDChanges
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        scheduleRefresh()
    }

    var backendOptions: [BackendOption] {
        serviceRows.compactMap { row in
            row.isModelRouterEligible ? BackendOption(id: row.id, displayName: row.displayName) : nil
        }
    }

    var selectedBackendID: DecisionServiceID? {
        configuration.selectedBackendID
    }

    var autoEffortBackendOptions: [BackendOption] {
        serviceRows.compactMap { row in
            row.isAutoEffortEligible ? BackendOption(id: row.id, displayName: row.displayName) : nil
        }
    }

    var selectedAutoEffortBackendID: DecisionServiceID? {
        autoEffortConfiguration.selectedBackendID
    }

    var autoEffortReadiness: DecisionReadiness {
        _ = lastForwardedReadinessByID
        if let id = selectedAutoEffortBackendID,
           autoEffortBackendOptions.contains(where: { $0.id == id }),
           let readiness = runtime.backendReadiness(id)
        { return readiness }
        if let raw = autoEffortConfiguration.selectedBackendRawValue {
            return .temporarilyUnavailable(generation: 0, reason: "Auto Effort service '\(raw)' is unavailable in this build.")
        }
        return .needsConfiguration(generation: 0, reason: "Configure an Auto Effort service.")
    }

    var readiness: DecisionReadiness {
        _ = lastForwardedReadinessByID
        if let selectedBackendID, let readiness = runtime.backendReadiness(selectedBackendID) {
            return readiness
        }
        if let raw = configuration.selectedBackendRawValue, !raw.isEmpty {
            return .temporarilyUnavailable(
                generation: 0,
                reason: "Router backend '\(raw)' is not available in this build."
            )
        }
        return .needsConfiguration(generation: 0, reason: "Choose a routing backend.")
    }

    var isPerformingBackendOperation: Bool {
        activeCredentialOperation != nil
    }

    var canEnable: Bool {
        readiness.isReady && policyCanBuildCandidates
    }

    var autoWorkflowReadiness: DecisionReadiness {
        _ = lastForwardedReadinessByID
        guard let id = autoWorkflowConfiguration.selectedBackendID,
              serviceRows.contains(where: { $0.id == id && $0.isAutoWorkflowEligible }),
              let readiness = runtime.backendReadiness(id)
        else {
            return .needsConfiguration(generation: 0, reason: "Configure a compatible Model Router decision service.")
        }
        return readiness
    }

    func setAutoWorkflowEnabled(_ enabled: Bool) {
        settingsStore.setAutoWorkflowEnabled(enabled)
        synchronizeConfiguration()
    }

    var autoEffortEnabled: Bool {
        autoEffortConfiguration.enabled
    }

    var canEnableAutoEffort: Bool {
        autoEffortReadiness.isReady
    }

    var availableProviders: Set<AgentProviderKind> {
        Set(targetPreviews.map(\.provider))
    }

    var distinctTargetCount: Int {
        Set(targetPreviews.map(\.target)).count
    }

    var modelTagPreviews: [TargetPreview] {
        targetPreviews
    }

    func serviceState(for backendID: DecisionServiceID) -> ServiceState? {
        _ = lastForwardedReadinessByID
        return Self.serviceState(
            for: backendID,
            in: serviceRows,
            readinessForID: runtime.backendReadiness,
            credentialStatesByID: credentialStatesByID
        )
    }

    static func serviceState(
        for backendID: DecisionServiceID,
        in serviceRows: [ServiceRow],
        readinessForID: (DecisionServiceID) -> DecisionReadiness?,
        credentialStatesByID: [DecisionServiceID: ServiceState]
    ) -> ServiceState? {
        guard let row = serviceRows.first(where: { $0.id == backendID }) else { return nil }
        return projectedServiceState(
            for: row,
            readiness: readinessForID(backendID),
            credentialState: credentialStatesByID[backendID]
        )
    }

    func backendOperationFeedback(for backendID: DecisionServiceID) -> BackendOperationFeedback {
        credentialStatesByID[backendID]?.feedback ?? .idle
    }

    func selectBackend(_ id: DecisionServiceID) {
        guard settingsStore.modelRouterConfiguration().selectedBackendID != id else { return }
        settingsStore.setModelRouterBackend(id)
        synchronizeConfiguration()
    }

    @discardableResult
    func setCustomInstructions(_ instructions: String) -> Bool {
        guard settingsStore.setModelRouterCustomInstructions(instructions) else { return false }
        synchronizeConfiguration()
        return true
    }

    func setEnabled(_ enabled: Bool) {
        synchronizeConfiguration()
        guard !enabled || canEnable else { return }
        settingsStore.setModelRouterEnabled(enabled)
        synchronizeConfiguration()
    }

    var claudeUsageConnected: Bool {
        let grant = settingsStore.claudeCLIUsageGrant()
        return grant?.isReady == true && grant?.applies(toProfileID: ClaudeUsageCredentialProfile.current().id) == true
    }

    var claudeBackgroundRefreshEnabled: Bool {
        claudeUsageConnected && settingsStore.scalarPreferences.agentMode?.claudeBalancingRefreshGrant?.applies(toProfileID: ClaudeUsageCredentialProfile.current().id) == true
    }

    var antigravityUsageConnected: Bool {
        settingsStore.antigravityUsageQuotaEnabled()
    }

    var antigravitySharesCLIRuntime: Bool {
        AntigravityCLIUsageSource.sharesRuntimeWithAgentMode()
    }

    var antigravityBackgroundRefreshEnabled: Bool {
        antigravityUsageConnected && antigravitySharesCLIRuntime && settingsStore.antigravityBalancingRefreshEnabled()
    }

    var legacyPinnedProvidersDescription: String? {
        var pins: [String] = []
        if let primary = configuration.primaryProvider {
            pins.append("primary sessions → \(primary.displayName)")
        }
        if let subagent = configuration.subagentProvider {
            pins.append("subagents → \(subagent.displayName)")
        }
        return pins.isEmpty ? nil : pins.joined(separator: ", ")
    }

    func clearLegacyProviderPins() {
        settingsStore.setModelRouterProvider(nil, scope: .primarySession)
        settingsStore.setModelRouterProvider(nil, scope: .subagent)
        synchronizeConfiguration()
    }

    var usageBalancingStatus: String {
        if !configuration.usageBalancing.enabled {
            return "Standalone local balancing across Codex, Claude, and Antigravity. No decision-service key required."
        }
        if !claudeUsageConnected, !settingsStore.codexUsageQuotaEnabled(), !antigravityUsageConnected {
            return "Connect plan usage in Models & Providers to supply fresh readings."
        }
        return "Works standalone or alongside Model Router. Stale or missing readings keep your starting choice."
    }

    var usageBalancingPoolRows: [UsageBalancingPoolRow] {
        _ = quotaSettingsRevision
        _ = runtime.usageBalancer?.revision
        let now = Date()
        let strategy = configuration.usageBalancing.preset.strategy
        let diagnostics = runtime.usageBalancer?.poolDiagnostics(strategy: strategy, now: now) ?? []
        let byPool = Dictionary(uniqueKeysWithValues: diagnostics.map { ($0.quotaPoolID, $0) })
        return AgentUsageBalancer.diagnosticPools.map { pool in
            let connected: Bool = switch pool.provider {
            case .codexExec: settingsStore.codexUsageQuotaEnabled()
            case .claudeCode: claudeUsageConnected
            case .antigravity: antigravityUsageConnected
            default: false
            }
            if !connected {
                return UsageBalancingPoolRow(
                    id: pool.quotaPoolID,
                    label: pool.label,
                    statusText: "Not connected",
                    isHealthy: false,
                    isKnown: false
                )
            }
            if pool.provider == .antigravity, !antigravitySharesCLIRuntime {
                return UsageBalancingPoolRow(
                    id: pool.quotaPoolID,
                    label: pool.label,
                    statusText: "Managed ACP runtime active — CLI quota excluded to avoid account mismatch",
                    isHealthy: false,
                    isKnown: false
                )
            }
            guard let diag = byPool[pool.quotaPoolID], diag.reading.known else {
                return UsageBalancingPoolRow(
                    id: pool.quotaPoolID,
                    label: pool.label,
                    statusText: "Connected · no fresh reading yet",
                    isHealthy: false,
                    isKnown: false
                )
            }
            var segments: [String] = []
            if diag.reading.blocked {
                segments.append("Limit reached")
            } else if diag.reading.nearLimit {
                segments.append("Near limit")
            }
            if let shortRem = diag.reading.shortRemaining {
                segments.append("5h: \(Int(((1 - shortRem) * 100).rounded()))% used")
            }
            if let weekHeadroom = diag.reading.weeklyHeadroom {
                segments.append("Weekly: \(Int((100 - weekHeadroom).rounded()))% used")
            } else if let worst = diag.reading.worstUsedPercent, segments.isEmpty {
                segments.append("\(Int(worst.rounded()))% used")
            }
            if let observedAt = diag.reading.observedAt {
                let minutes = max(0, Int(now.timeIntervalSince(observedAt) / 60))
                segments.append(minutes == 0 ? "just now" : "\(minutes)m ago")
            }
            return UsageBalancingPoolRow(
                id: pool.quotaPoolID,
                label: pool.label,
                statusText: segments.joined(separator: " · "),
                isHealthy: !diag.reading.blocked && !diag.reading.nearLimit,
                isKnown: true
            )
        }
    }

    var usageBalancingPreviewSummary: String {
        _ = quotaSettingsRevision
        _ = runtime.usageBalancer?.revision
        guard configuration.usageBalancing.enabled else {
            return "Turn on Usage Balancing to see live pool preference."
        }
        let strategy = configuration.usageBalancing.preset.strategy
        let diagnostics = runtime.usageBalancer?.poolDiagnostics(strategy: strategy) ?? []
        let healthy = diagnostics
            .filter { $0.reading.known && !$0.reading.blocked && !$0.reading.nearLimit }
            .sorted { ($0.score ?? -1) > ($1.score ?? -1) }
        guard let leader = healthy.first else {
            return "Waiting for at least one fresh quota reading; new tasks currently keep your starting model."
        }
        let leaderLabel = AgentUsageBalancer.diagnosticPools.first(where: { $0.quotaPoolID == leader.quotaPoolID })?.label ?? leader.quotaPoolID
        if strategy == .nearLimits {
            let limited = diagnostics.filter { $0.reading.blocked || ($0.reading.known && $0.reading.nearLimit) }
            if !limited.isEmpty {
                return "Limited pool detected — new tasks would shift toward \(leaderLabel)."
            }
            return "All reported pools are below 90% — new tasks keep your starting model."
        }
        if healthy.count >= 2, let runnerUp = healthy.dropFirst().first,
           let lScore = leader.score, let rScore = runnerUp.score,
           lScore - rScore < ProviderUsageBalancePolicy.switchScoreHysteresis
        {
            return "Connected pools are evenly balanced — new tasks keep your starting model."
        }
        return "Current favorite for comparable tiers: \(leaderLabel)."
    }

    func setUsageBalancingEnabled(_ enabled: Bool) {
        settingsStore.setUsageBalancingEnabled(enabled)
        synchronizeConfiguration()
    }

    func setUsageBalancingPreset(_ preset: AgentUsageBalancingPreset) {
        settingsStore.setUsageBalancingPreset(preset)
        synchronizeConfiguration()
    }

    func setUsageBalancingOverride(_ enabled: Bool) {
        settingsStore.setUsageBalancingOverride(enabled)
        synchronizeConfiguration()
    }

    func setAllowPaidFastRouting(_ enabled: Bool) {
        settingsStore.setAllowPaidFastRouting(enabled)
        synchronizeConfiguration()
    }

    /// This setter is only reachable from the explicit UI disclosure, never MCP settings.
    func setClaudeBackgroundRefreshEnabled(_ enabled: Bool) {
        guard !enabled || claudeUsageConnected else { return }
        settingsStore.setClaudeBalancingRefreshGrant(enabled ? ClaudeCLIUsageGrant(credentialProfileID: ClaudeUsageCredentialProfile.current().id, grantedAt: Date()) : nil)
        synchronizeConfiguration()
    }

    /// UI-only, separately disclosed background refresh consent for `agy usage --json`.
    func setAntigravityBackgroundRefreshEnabled(_ enabled: Bool) {
        guard !enabled || (antigravityUsageConnected && antigravitySharesCLIRuntime) else { return }
        settingsStore.setAntigravityBalancingRefreshEnabled(enabled)
        synchronizeConfiguration()
    }

    func setAutoEffortEnabled(_ enabled: Bool) {
        guard !enabled || canEnableAutoEffort else { return }
        settingsStore.setAutoEffortEnabled(enabled)
        synchronizeConfiguration()
    }

    func selectAutoEffortBackend(_ id: DecisionServiceID) {
        guard autoEffortConfiguration.selectedBackendRawValue != id.rawValue else { return }
        settingsStore.setAutoEffortBackend(id)
        synchronizeConfiguration()
    }

    @discardableResult
    func performBackendAction(
        _ action: DecisionServiceSettingsAction,
        backendID: DecisionServiceID
    ) async -> Bool {
        guard activeCredentialOperation == nil else { return false }

        let capturedConfiguration = settingsStore.modelRouterConfiguration()
        let token = UUID()
        let operation = ActiveCredentialOperation(
            token: token,
            backendID: backendID,
            capturedSelectedBackendID: capturedConfiguration.selectedBackendID,
            capturedRouterRevision: capturedConfiguration.revision,
            actionKind: action.kind
        )
        activeCredentialOperation = operation
        updateServiceState(backendID) { state in
            state.operationToken = token
            state.feedback = .running(Self.progressMessage(for: action.kind))
        }
        defer {
            if activeCredentialOperation?.token == token {
                activeCredentialOperation = nil
                updateServiceState(backendID) { state in
                    guard state.operationToken == token else { return }
                    state.operationToken = nil
                    if case .running = state.feedback {
                        state.feedback = .idle
                    }
                }
            }
        }

        guard ownsConfiguration(operation), !Task.isCancelled else { return false }
        guard let registration = await runtime.registry.registration(for: backendID),
              let settings = registration.configuration,
              settings.presentation.supportedCredentialActions.contains(action.kind),
              ownsConfiguration(operation),
              !Task.isCancelled
        else { return false }
        let result = await settings.controller.perform(action)
        guard ownsConfiguration(operation) else { return false }

        let succeeded: Bool
        if case .succeeded = result {
            succeeded = true
            if case .removeStoredSecret = action,
               backendID == operation.capturedSelectedBackendID,
               backendID == settingsStore.modelRouterConfiguration().selectedBackendID
            {
                settingsStore.setModelRouterEnabled(false)
                synchronizeConfiguration(preservingOperationToken: token)
            }
        } else {
            succeeded = false
        }

        updateServiceState(backendID) { state in
            guard state.operationToken == token else { return }
            state.feedback = switch result {
            case let .succeeded(message): .succeeded(message)
            case let .missingSecret(message), let .superseded(message), let .failed(message): .failed(message)
            }
        }
        // No await after the ownership check and optional durable disable: a newer
        // configuration cannot interleave with feedback publication or the return value.
        scheduleRefresh()
        return succeeded
    }

    func refresh() async {
        refreshRequested = true
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await runRefreshLoop()
        }
        refreshTask = task
        await task.value
    }

    private func runRefreshLoop() async {
        while refreshRequested {
            refreshRequested = false
            await performRefresh()
        }
        refreshTask = nil
    }

    private func performRefresh() async {
        defer { refreshCompletionObserver?(configuration) }
        synchronizeConfiguration()
        var capturedConfiguration = configuration
        await runtime.waitForReadinessObservation()
        let registrations = await runtime.registry.registrations()
        guard settingsStore.modelRouterConfiguration() == capturedConfiguration else { return }
        if configuration.selectedBackendRawValue == nil, let defaultID = runtime.defaultBackendID,
           registrations.contains(where: { $0.id == defaultID })
        {
            settingsStore.materializeModelRouterDefaultIfAbsent(defaultID)
            synchronizeConfiguration()
            capturedConfiguration = configuration
        } else if runtime.defaultBackendID == nil, configuration.selectedBackendRawValue == nil,
                  registrations.count == 1, let onlyBackend = registrations.first
        {
            settingsStore.setModelRouterBackend(onlyBackend.id)
            synchronizeConfiguration()
            capturedConfiguration = configuration
        }

        let orderedRegistrations = registrations.sorted {
            if $0.displayOrder != $1.displayOrder {
                return $0.displayOrder < $1.displayOrder
            }
            return $0.id < $1.id
        }
        let rows = orderedRegistrations.map {
            ServiceRow(
                id: $0.id,
                displayName: $0.displayName,
                isModelRouterEligible: ModelRouterDecisionPolicy.supports($0.capabilities),
                isAutoEffortEligible: AutoEffortDecisionPolicy.supports($0.capabilities),
                isAutoWorkflowEligible: AutoWorkflowDecisionPolicy.supports($0.capabilities),
                displayOrder: $0.displayOrder,
                presentation: $0.configuration?.presentation
            )
        }
        if serviceRows != rows {
            serviceRows = rows
        }
        let registeredIDs = Set(orderedRegistrations.map(\.id))
        let filteredCredentialStates = credentialStatesByID.filter { registeredIDs.contains($0.key) }
        if credentialStatesByID != filteredCredentialStates {
            credentialStatesByID = filteredCredentialStates
        }
        guard settingsStore.modelRouterConfiguration() == capturedConfiguration else { return }
        rebuildTargetPreviews()
    }

    private func synchronizeConfiguration(preservingOperationToken: UUID? = nil) {
        let current = settingsStore.modelRouterConfiguration()
        let configurationChanged = current.revision != configuration.revision
            || current.selectedBackendID != configuration.selectedBackendID
        if configurationChanged, let operation = activeCredentialOperation,
           operation.token != preservingOperationToken
        {
            updateServiceState(operation.backendID) { state in
                guard state.operationToken == operation.token else { return }
                state.operationToken = nil
                state.feedback = .idle
            }
        }
        if configuration != current {
            configuration = current
        }
        let currentAutoEffortConfiguration = settingsStore.autoEffortConfiguration()
        if autoEffortConfiguration != currentAutoEffortConfiguration {
            autoEffortConfiguration = currentAutoEffortConfiguration
        }
        let currentAutoWorkflow = settingsStore.autoWorkflowConfiguration()
        if autoWorkflowConfiguration != currentAutoWorkflow {
            autoWorkflowConfiguration = currentAutoWorkflow
        }
        rebuildTargetPreviews()
    }

    private func ownsConfiguration(_ operation: ActiveCredentialOperation) -> Bool {
        let current = settingsStore.modelRouterConfiguration()
        return activeCredentialOperation?.token == operation.token
            && current.selectedBackendID == operation.capturedSelectedBackendID
            && current.revision == operation.capturedRouterRevision
    }

    private func updateServiceState(
        _ backendID: DecisionServiceID,
        update: (inout ServiceState) -> Void
    ) {
        var state = credentialStatesByID[backendID] ?? ServiceState(
            readiness: .needsConfiguration(generation: 0, reason: "Checking the routing service…"),
            operationToken: nil,
            feedback: .idle
        )
        let previous = state
        update(&state)
        guard state != previous || credentialStatesByID[backendID] == nil else { return }
        credentialStatesByID[backendID] = state
    }

    private static func projectedServiceState(
        for row: ServiceRow,
        readiness: DecisionReadiness?,
        credentialState: ServiceState?
    ) -> ServiceState {
        ServiceState(
            readiness: readiness ?? .needsConfiguration(
                generation: 0, reason: "Checking \(row.displayName)…"
            ),
            operationToken: credentialState?.operationToken,
            feedback: credentialState?.feedback ?? .idle
        )
    }

    private static func progressMessage(
        for actionKind: DecisionServiceSettingsCredentialActionKind
    ) -> String {
        switch actionKind {
        case .validateAndSaveSecret: "Verifying and saving the key…"
        case .revalidateStoredSecret: "Checking the saved key…"
        case .removeStoredSecret: "Removing the saved key…"
        }
    }

    private static func quotaConnectionState(from store: GlobalSettingsStore) -> QuotaConnectionState {
        QuotaConnectionState(
            codexQuota: store.codexUsageQuotaEnabled(),
            claudeGrant: store.claudeCLIUsageGrant(),
            claudeRefreshGrant: store.scalarPreferences.agentMode?.claudeBalancingRefreshGrant,
            agyQuota: store.antigravityUsageQuotaEnabled(),
            agyRefresh: store.antigravityBalancingRefreshEnabled()
        )
    }

    private func settingsStoreDidChange() {
        let currentRouterConfiguration = settingsStore.modelRouterConfiguration()
        let currentAutoEffortConfiguration = settingsStore.autoEffortConfiguration()
        let currentAutoWorkflowConfiguration = settingsStore.autoWorkflowConfiguration()
        let currentQuotaState = Self.quotaConnectionState(from: settingsStore)
        let quotaChanged = currentQuotaState != lastObservedQuotaConnectionState
        let changed = currentAutoWorkflowConfiguration != lastObservedAutoWorkflowConfiguration
            || currentRouterConfiguration != lastObservedRouterConfiguration
            || currentAutoEffortConfiguration != lastObservedAutoEffortConfiguration
            || quotaChanged
        lastObservedRouterConfiguration = currentRouterConfiguration
        lastObservedAutoEffortConfiguration = currentAutoEffortConfiguration
        lastObservedAutoWorkflowConfiguration = currentAutoWorkflowConfiguration
        lastObservedQuotaConnectionState = currentQuotaState
        if quotaChanged {
            quotaSettingsRevision &+= 1
        }
        if changed {
            scheduleRefresh()
        }
    }

    private func forwardReadinessChangeIfNeeded() {
        let current = runtime.decisionServiceReadinessByID
        guard current != lastForwardedReadinessByID else { return }
        lastForwardedReadinessByID = current
    }

    @discardableResult
    private func scheduleRefresh() -> Task<Void, Never> {
        Task { [weak self] in
            await Task.yield()
            guard let self else { return }
            await refresh()
        }
    }

    func agentExecutionCatalogDidChange() -> Task<Void, Never> {
        targetPreviewAvailability = nil
        return scheduleRefresh()
    }

    private func rebuildTargetPreviews() {
        let availability = availabilityProvider()
        guard targetPreviewAvailability != availability else {
            updatePolicyCanBuildCandidates()
            return
        }
        let unavailablePreviews = unavailableTargetPreviewBuilder(availability)
        if unavailableTargetPreviews != unavailablePreviews {
            unavailableTargetPreviews = unavailablePreviews
        }
        let previews: [TargetPreview]
        do {
            previews = try targetPreviewBuilder(availability)
        } catch {
            targetPreviewAvailability = nil
            if !targetPreviews.isEmpty {
                targetPreviews = []
            }
            if policyCanBuildCandidates {
                policyCanBuildCandidates = false
            }
            return
        }

        targetPreviewAvailability = availability
        if targetPreviews != previews {
            targetPreviews = previews
        }
        updatePolicyCanBuildCandidates()
    }

    private func updatePolicyCanBuildCandidates() {
        let canBuildCandidates = !targetPreviews.isEmpty
        if policyCanBuildCandidates != canBuildCandidates {
            policyCanBuildCandidates = canBuildCandidates
        }
    }

    private static func buildTargetPreviews(
        availability: AgentModelCatalog.AvailabilityContext
    ) throws -> [TargetPreview] {
        var optionsByProvider: [AgentProviderKind: [AgentModelOption]] = [:]
        let modelOptions: @MainActor (AgentProviderKind, AgentModelCatalog.AvailabilityContext) -> [AgentModelOption] = { provider, context in
            if let options = optionsByProvider[provider] {
                return options
            }
            let options = AgentModelCatalog.options(for: provider, availability: context)
            optionsByProvider[provider] = options
            return options
        }
        let builder = AgentTaskRoutingCandidateBuilder(modelOptions: modelOptions)
        let families = builder.modelFamilyAvailability(availability: availability)
        let providers = AgentTaskRoutingCandidateBuilder.availableProviders(
            availability: availability,
            modelOptions: modelOptions
        )
        let candidates = try builder.build(
            allowedProviders: providers,
            availability: availability
        )
        return candidates.compactMap { candidate in
            guard let provider = AgentProviderKind(rawValue: candidate.target.agentRaw) else { return nil }
            let familyDisplayName = families.first {
                $0.provider == provider && $0.model?.baseTarget == candidate.target
            }?.displayName
            return TargetPreview(
                utilityTier: candidate.utilityTier,
                provider: provider,
                displayName: AgentModelCatalog.displayName(
                    for: candidate.target.modelRaw,
                    agentKind: provider,
                    availability: availability
                ),
                familyDisplayName: familyDisplayName,
                target: candidate.target
            )
        }
    }

    private static func buildUnavailableTargetPreviews(
        availability: AgentModelCatalog.AvailabilityContext
    ) -> [UnavailableTargetPreview] {
        AgentTaskRoutingCandidateBuilder().modelFamilyAvailability(availability: availability).compactMap { family in
            guard let reason = family.unavailableReason else { return nil }
            return .init(
                id: family.id,
                displayName: family.displayName,
                provider: family.provider,
                reason: reason
            )
        }
    }

    static func effectiveRoles(
        _ configuration: AgentTaskRouterConfiguration
    ) -> Set<AgentModelCatalog.TaskLabelKind> {
        configuration.candidateRolesMaterialized
            ? Set(configuration.candidateRoles)
            : Set(AgentModelCatalog.TaskLabelKind.allCases)
    }

    static func effectiveProviders(
        _ configuration: AgentTaskRouterConfiguration,
        available: Set<AgentProviderKind>
    ) -> Set<AgentProviderKind> {
        configuration.allowedProvidersMaterialized ? configuration.allowedProviders : available
    }
}
