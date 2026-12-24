import Combine
import Observation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptHTTPProviders
import RepoPromptProcess
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import SwiftUI

@MainActor
@Observable
public final class APISettingsViewModel {
    @ObservationIgnored let events = APISettingsEventBus()
    private static let sharedModelPreferences = ProviderModelPreferences(defaults: .standard)
    private let modelPreferences: ProviderModelPreferences

    var openRouterConfig: OpenRouterConfiguration = ProviderConfigurationManager.shared.getOpenRouterConfiguration() {
        didSet {
            ProviderConfigurationManager.shared.saveOpenRouterConfiguration(openRouterConfig)
        }
    }

    var azureHTTPConsentEndpoint: String?
    var azureBaseURL: String = "" {
        didSet {
            if azureHTTPConsentEndpoint != ProviderEndpointConsent.endpointIdentity(azureConsentURL) {
                azureHTTPConsentEndpoint = nil
            }
        }
    }

    var azureApiKey: String = ""
    var azureApiVersion: String = "2025-04-01-preview"
    private(set) var availableAzureModels: [AzureOpenAIConfiguration.ModelDescriptor] = AzureOpenAIProvider.defaultModelDescriptors
    var isAzureKeyValid: Bool = false
    var azureCustomModel: String = UserDefaults.standard.string(forKey: "customModelAzure") ?? ""
    var anthropicApiKey: String = ""
    var openAIApiKey: String = ""
    var openAIHTTPConsentEndpoint: String? = UserDefaults.standard.string(forKey: "openAIHTTPConsentEndpoint")

    var openAIBaseURL: String = UserDefaults.standard.string(forKey: "customBaseURLOpenAI") ?? "" {
        didSet {
            if openAIHTTPConsentEndpoint != ProviderEndpointConsent.endpointIdentity(openAIConsentURL) {
                openAIHTTPConsentEndpoint = nil
            }
        }
    }

    var isOpenAIBaseURLValid: Bool = false
    var openAIServiceTier: String = UserDefaults.standard.string(forKey: "openAIServiceTier") ?? "auto"
    var openAIShowServiceTierVariants: Bool = UserDefaults.standard.bool(forKey: "openAIShowServiceTierVariants")
    var ollamaURL: String = "http://localhost:11434"
    var customProviderHTTPConsentEndpoint: String?
    var customProviderURL: String = "" {
        didSet {
            if customProviderHTTPConsentEndpoint != ProviderEndpointConsent.endpointIdentity(customProviderConsentURL) {
                customProviderHTTPConsentEndpoint = nil
            }
        }
    }

    var customProviderApiKey: String = ""
    var isCustomProviderValid: Bool = false
    private(set) var keychainAccessDiagnostics: [APIKeychainAccessDiagnostic] = []
    var availableCustomModels: [String] = []
    // Cached set for quick lookup – avoids repeated UserDefaults decoding
    private(set) var customEnabledModelSet: Set<String> = []
    var customProviderMaxTokensString: String = "8192" // Add the missing property with default
    var customProviderUserModel: String = UserDefaults.standard.string(forKey: "customProviderUserModel") ?? ""
    var customProviderIncludeContentType: Bool = false

    var geminiApiKey: String = ""
    var isGeminiKeyValid: Bool = false
    var isAnthropicKeyValid: Bool = false
    var isOpenAIKeyValid: Bool = false
    var isOllamaURLValid: Bool = false
    var isOllamaModelValid: Bool = false
    private(set) var availableModels: [AIModel] = []
    var availableLocalModels: [String] = []
    var ollamaModel: String {
        get { modelPreferences.ollamaModel }
        set { modelPreferences.ollamaModel = newValue }
    }

    var deepSeekApiKey: String = ""
    var isDeepSeekKeyValid: Bool = false
    var fireworksApiKey: String = ""
    var isFireworksKeyValid: Bool = false
    var grokApiKey: String = ""
    var isGrokKeyValid: Bool = false
    var groqApiKey: String = ""
    var isGroqKeyValid: Bool = false
    var zaiApiKey: String = ""
    var isZaiKeyValid: Bool = false

    // Claude Code
    var isClaudeCodeConnected: Bool = UserDefaults.standard.bool(forKey: "ClaudeCodeConnected")
    private(set) var claudeCodeCLIStatus: ClaudeCodeCLIStatus = UserDefaults.standard.bool(forKey: "ClaudeCodeConnected") ? .binaryPresent : .unknown
    var claudeCodeError: String?
    @ObservationIgnored var claudeCodeLogCollector: CLIProcessLogCollector?

    var showsClaudeCodeConnectedBadge: Bool {
        isClaudeCodeConnected && claudeCodeError == nil
    }

    var isClaudeCodeBinaryPresent: Bool {
        isClaudeCodeConnected || claudeCodeCLIStatus.binaryPresent
    }

    var isClaudeCodeAccountAuthorized: Bool {
        isClaudeCodeConnected
    }

    var hasActiveClaudeCompatibleBackend: Bool {
        ClaudeCodeCompatibleBackendID.allCases.contains { compatibleBackendIsActive($0) }
    }

    var isClaudeFamilyModelProviderAvailable: Bool {
        // Regular chat/oracle Claude Code models still route through the standard
        // Claude Code provider. Compatible backends are agent-mode runtimes, so do
        // not make `.claudeCode` chat models selectable from compatible backend state.
        isClaudeCodeConnected
    }

    // Codex CLI
    var isCodexConnected: Bool = UserDefaults.standard.bool(forKey: "CodexCLIConnected")
    var codexError: String?
    private(set) var codexConnectionPhase: CodexConnectionPhase = UserDefaults.standard.bool(forKey: "CodexCLIConnected") ? .connected(resolvedExecutable: nil) : .idle
    private(set) var codexManagedLoginFlow: CodexManagedLoginFlow?
    private(set) var managedCodexAccount: CodexManagedAccount?
    private(set) var availableCodexModels: [CodexAppServerClient.RemoteModel] = []
    @ObservationIgnored var codexLogCollector: CLIProcessLogCollector?
    @ObservationIgnored var codexManagedLoginOperationID: UUID?
    // OpenCode CLI / ACP
    var isOpenCodeConnected: Bool = UserDefaults.standard.bool(forKey: "OpenCodeCLIConnected")
    var openCodeError: String?
    private(set) var availableOpenCodeModelOptions: [AgentModelOption] = []
    @ObservationIgnored var openCodeLogCollector: CLIProcessLogCollector?
    // Cursor Agent CLI / ACP
    var isCursorConnected: Bool = UserDefaults.standard.bool(forKey: "CursorCLIConnected")
    var cursorError: String?
    private(set) var availableCursorModelOptions: [AgentModelOption] = []
    @ObservationIgnored var cursorLogCollector: CLIProcessLogCollector?
    // Grok Build CLI / ACP
    var isGrokBuildConnected: Bool = UserDefaults.standard.bool(forKey: "GrokBuildCLIConnected")
    var grokBuildError: String?
    private(set) var availableGrokBuildModelOptions: [AgentModelOption] = []
    @ObservationIgnored var grokBuildLogCollector: CLIProcessLogCollector?

    /// Installed-runtime inputs are refreshed when CLI Providers or Agent Decisions is shown.
    /// They intentionally remain separate from current-process Router verification.
    private(set) var isAntigravityRuntimeInstalled = false
    private(set) var isAntigravityCLIInstalled = false
    private(set) var isAntigravityConnected = false
    private(set) var isTestingAntigravity = false
    private(set) var antigravityError: String?
    @ObservationIgnored var antigravityModelsTask: Task<Void, Never>?

    enum AntigravitySetupStatus: String {
        case notInstalled = "Not Installed"
        case installed = "Installed"
        case connected = "Connected"
    }

    var antigravitySetupStatus: AntigravitySetupStatus {
        guard isAntigravityRuntimeInstalled else { return .notInstalled }
        return isAntigravityConnected ? .connected : .installed
    }

    private(set) var isDevinRuntimeInstalled = false
    private(set) var directConnectedCLIProviders: Set<AgentProviderKind> = []

    /// CLI connection flags are persisted configuration hints, not proof that the provider is
    /// usable in the current process. Context Builder restoration waits for this validation pass
    /// before accepting or replacing a saved provider/model selection.
    private(set) var isContextBuilderProviderValidationComplete = false
    private(set) var contextBuilderVerifiedCLIProviders: Set<AgentProviderKind> = []
    @ObservationIgnored var contextBuilderProviderValidationTask: Task<Void, Never>?

    var openRouterApiKey: String = ""
    var isOpenRouterKeyValid: Bool = false
    var customOpenRouterModels: [String] = []
    var validOpenRouterModels: Set<String> = []

    // New properties for fetched OpenRouter models
    var fetchedOpenRouterModels: [String] = []
    var openRouterModelsSearchText: String = ""

    // Per-provider custom model strings (persisted to UserDefaults)
    var openAICustomModel: String = UserDefaults.standard.string(forKey: "customModelOpenAI") ?? ""
    var anthropicCustomModel: String = UserDefaults.standard.string(forKey: "customModelAnthropic") ?? ""
    var geminiCustomModel: String = UserDefaults.standard.string(forKey: "customModelGemini") ?? ""
    var deepSeekCustomModel: String = UserDefaults.standard.string(forKey: "customModelDeepSeek") ?? ""
    var fireworksCustomModel: String = UserDefaults.standard.string(forKey: "customModelFireworks") ?? ""
    var grokCustomModel: String = UserDefaults.standard.string(forKey: "customModelGrok") ?? ""
    var groqCustomModel: String = UserDefaults.standard.string(forKey: "customModelGroq") ?? ""
    var zaiCustomModel: String = UserDefaults.standard.string(forKey: "customModelZAI") ?? ""
    var isFetchingOpenRouterModels: Bool = false
    var includeDefaultOpenRouterModels: Bool {
        get { modelPreferences.includeDefaultOpenRouterModels }
        set { modelPreferences.includeDefaultOpenRouterModels = newValue }
    }

    var isAddingCustomModel = false
    var lastErrorMessage: String?

    // Fetched model lists per provider
    var availableOpenAIModels: [String] = []
    var availableDeepSeekModels: [String] = []
    var availableFireworksModels: [String] = []
    var availableGrokModels: [String] = []
    var availableGroqModels: [String] = []
    var availableZAIModels: [String] = []

    // ── Model-list fetch tasks (one per provider) ───────────────────────────
    @ObservationIgnored var openAIModelsTask: Task<Void, Never>?
    @ObservationIgnored var deepSeekModelsTask: Task<Void, Never>?
    @ObservationIgnored var fireworksModelsTask: Task<Void, Never>?
    @ObservationIgnored var grokModelsTask: Task<Void, Never>?
    @ObservationIgnored var groqModelsTask: Task<Void, Never>?
    @ObservationIgnored var codexModelsTask: Task<Void, Never>?
    @ObservationIgnored var openCodeModelsTask: Task<Void, Never>?
    @ObservationIgnored var cursorModelsTask: Task<Void, Never>?
    @ObservationIgnored var cursorModelsRefreshTask: Task<Void, Never>?
    private(set) var isDiscoveringCursorModels = false
    private(set) var cursorModelDiscoveryMessage: String?
    @ObservationIgnored var grokBuildModelsTask: Task<Void, Never>?
    @ObservationIgnored var devinModelsTask: Task<Void, Never>?
    private(set) var isDiscoveringDevinModels = false
    private(set) var devinModelDiscoveryMessage: String?
    @ObservationIgnored var openRouterModelsTask: Task<Void, Never>?
    @ObservationIgnored var customModelsTask: Task<Void, Never>?
    @ObservationIgnored var initialLoadTask: Task<Void, Never>?
    @ObservationIgnored var cliConnectionCancellables = Set<AnyCancellable>()
    @ObservationIgnored var hasLoadedStoredData = false
    @ObservationIgnored var isLoadingStoredData = false
    @ObservationIgnored var hasStoredZAIKey = false

    /// Current Claude Code-compatible backend configurations (GLM/Z.ai, Kimi, Custom), keyed by backend ID.
    ///
    /// SEARCH-HELPER: Claude-Compatible Backends settings state, compatibleBackendConfigs,
    /// Claude Code GLM mapping edits, Kimi Code settings, Custom Claude-compatible backend
    var compatibleBackendConfigs: [ClaudeCodeCompatibleBackendID: ClaudeCodeCompatibleBackendConfig] = [:]

    /// Whether each Claude Code-compatible backend has a stored API secret. For `.glmZAI`
    /// this mirrors the shared Z.ai API provider key; for other backends it reflects
    /// the backend-specific secret in `ClaudeCodeCompatibleBackendStore`.
    var compatibleBackendSecretPresence: [ClaudeCodeCompatibleBackendID: Bool] = [:]
    private(set) var compatibleBackendLastTestResult: [ClaudeCodeCompatibleBackendID: ClaudeCompatibleBackendTestResult] = [:]

    let compatibleBackendStore: ClaudeCodeCompatibleBackendStore = .shared

    let defaultZAIModels = ["glm-5.2", "glm-5.1", "glm-5", "glm-5-turbo", "glm-4.7", "glm-4.7-flash", "glm-4.6", "glm-4.5", "glm-4.5-air", "glm-4.5-flash"]

    var agentModeAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        AgentModelCatalog.AvailabilityContext(
            claudeCodeAvailable: isClaudeCodeConnected,
            codexAvailable: isCodexConnected,
            openCodeAvailable: isOpenCodeConnected,
            cursorAvailable: isCursorConnected,
            grokBuildAvailable: isGrokBuildConnected,
            antigravityAvailable: isAntigravityRuntimeInstalled,
            antigravityCLIAvailable: isAntigravityCLIInstalled,
            devinAvailable: isDevinRuntimeInstalled,
            zaiConfigured: compatibleBackendIsActive(.glmZAI),
            kimiConfigured: compatibleBackendIsActive(.kimi),
            customClaudeCompatibleConfigured: compatibleBackendIsActive(.custom)
        )
    }

    /// Cached mirror of `agentModeAvailabilityContext`, also replayed via
    /// `events.agentAvailabilityChanges` for non-view subscribers constructed after a state change.
    private(set) var agentAvailability: AgentModelCatalog.AvailabilityContext = .none

    func refreshAgentAvailability() {
        let next = agentModeAvailabilityContext
        guard next != agentAvailability else { return }
        agentAvailability = next
        events.sendAgentAvailability(next)
    }

    /// Refreshes the availability used by provider cards and model pickers. Launches
    /// still validate executable metadata independently.
    @discardableResult
    func refreshDirectCLIProviderConnectionState(afterProviderChange: Bool = false, forceDevinRefresh: Bool = true) async -> Bool {
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
        if afterProviderChange, let refresh = cliAvailabilityRefresh {
            await refresh.task.value
        }
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
        _ = await refreshCLIAvailability(forceDevinRefresh: forceDevinRefresh)
        return !Task.isCancelled && !hasPreparedForWindowClose
    }

    private(set) var isCLIAvailabilityInitialized = false
    @ObservationIgnored var cliAvailabilityRefresh: (task: Task<Bool, Never>, forced: Bool)?

    /// Async consumers can join startup before treating a cached absence as authoritative.
    func awaitInitialCLIAvailability() async throws {
        if !isCLIAvailabilityInitialized {
            _ = await refreshCLIAvailability()
        }
        try Task.checkCancellation()
        guard isCLIAvailabilityInitialized, !hasPreparedForWindowClose else {
            throw CancellationError()
        }
    }

    /// Returns whether this refresh also rebuilt the model list.
    func refreshCLIAvailability(forceDevinRefresh: Bool = false) async -> Bool {
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
        if let refresh = cliAvailabilityRefresh {
            let rebuilt = await refresh.task.value
            if forceDevinRefresh, !refresh.forced {
                let forcedRebuilt = await refreshCLIAvailability(forceDevinRefresh: true)
                return rebuilt || forcedRebuilt
            }
            return rebuilt
        }
        let standaloneOverride = antigravityCLIInstalledProvider?()
        let runtimeOverride = antigravityRuntimeInstalledProvider?()
        let devinOverride = devinRuntimeInstalledProvider?()
        let task = Task { [weak self] in
            guard !Task.isCancelled, self?.hasPreparedForWindowClose == false else {
                self?.cliAvailabilityRefresh = nil
                return false
            }
            let probe = Task.detached(priority: .userInitiated) { () -> (Bool, Bool, Bool)? in
                guard !Task.isCancelled else { return nil }
                let standalone = standaloneOverride ?? (AntigravityCLILocator.installedCommand() != nil)
                let runtime = runtimeOverride ?? (standalone || AntigravityRuntimeManager.installedRuntimeSync() != nil)
                guard !Task.isCancelled else { return nil }
                let devin = devinOverride ?? DevinRuntimeLocator.isInstalledSync(forceRefresh: forceDevinRefresh)
                return (standalone, runtime, devin)
            }
            let result = await withTaskCancellationHandler {
                await probe.value
            } onCancel: {
                probe.cancel()
            }
            guard let self else { return false }
            cliAvailabilityRefresh = nil
            guard !Task.isCancelled, !hasPreparedForWindowClose, let (standalone, runtime, devin) = result else { return false }
            let modelsChanged = standalone != isAntigravityCLIInstalled || devin != isDevinRuntimeInstalled
            applyCLIAvailability(standalone: standalone, runtime: runtime, devin: devin)
            if modelsChanged { rebuildAvailableModels() }
            if !isCLIAvailabilityInitialized {
                isCLIAvailabilityInitialized = true
                events.sendCLIAvailabilityInitialized(true)
            }
            return modelsChanged
        }
        cliAvailabilityRefresh = (task, forceDevinRefresh)
        return await task.value
    }

    @ObservationIgnored var settingsCLIStatusRefresh: Task<Void, Never>?

    func refreshSettingsCLIStatus() {
        guard !hasPreparedForWindowClose, settingsCLIStatusRefresh == nil else { return }
        settingsCLIStatusRefresh = Task { [weak self] in
            guard let self else { return }
            defer { settingsCLIStatusRefresh = nil }
            await loadCompatibleBackendState()
            guard !Task.isCancelled else { return }
            await refreshClaudeCodeBinaryStatus()
        }
    }

    func applyCLIAvailability(standalone antigravityCLIInstalled: Bool, runtime antigravityInstalled: Bool, devin devinInstalled: Bool) {
        if isAntigravityCLIInstalled != antigravityCLIInstalled {
            isAntigravityCLIInstalled = antigravityCLIInstalled
        }
        if isAntigravityRuntimeInstalled != antigravityInstalled {
            isAntigravityRuntimeInstalled = antigravityInstalled
        }
        if !antigravityInstalled {
            isAntigravityConnected = false
            antigravityModelsTask?.cancel()
            antigravityModelsTask = nil
        }
        if isDevinRuntimeInstalled != devinInstalled {
            isDevinRuntimeInstalled = devinInstalled
        }
        refreshDirectConnectedCLIProviders()
        refreshAgentAvailability()
    }

    func refreshDirectConnectedCLIProviders() {
        var providers: Set<AgentProviderKind> = []
        if isCodexConnected { providers.insert(.codexExec) }
        if isClaudeCodeConnected { providers.insert(.claudeCode) }
        if isOpenCodeConnected { providers.insert(.openCode) }
        if isCursorConnected { providers.insert(.cursor) }
        if isGrokBuildConnected { providers.insert(.grokBuild) }
        if isAntigravityConnected { providers.insert(.antigravity) }
        if isDevinRuntimeInstalled { providers.insert(.devin) }
        guard providers != directConnectedCLIProviders else { return }
        directConnectedCLIProviders = providers
        events.sendDirectConnectedCLIProviders(providers)
    }

    /// Availability safe for restoring persisted Context Builder selections. A persisted
    /// "connected" bit is treated as configured-but-unverified until a current-process health
    /// check succeeds. Compatible backends are loaded from their actual config/secret state
    /// before the validation pass completes.
    var contextBuilderRestorationAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        verifiedAgentAvailability(antigravityCLIAvailable: isAntigravityCLIInstalled)
    }

    func verifiedAgentAvailability(antigravityCLIAvailable: Bool) -> AgentModelCatalog.AvailabilityContext {
        AgentModelCatalog.AvailabilityContext(
            claudeCodeAvailable: isVerifiedContextBuilderProvider(.claudeCode) && isClaudeCodeConnected,
            codexAvailable: isVerifiedContextBuilderProvider(.codexExec) && isCodexConnected,
            openCodeAvailable: isVerifiedContextBuilderProvider(.openCode) && isOpenCodeConnected,
            cursorAvailable: isVerifiedContextBuilderProvider(.cursor) && isCursorConnected,
            grokBuildAvailable: isVerifiedContextBuilderProvider(.grokBuild) && isGrokBuildConnected,
            antigravityCLIAvailable: antigravityCLIAvailable,
            devinAvailable: isDevinRuntimeInstalled,
            zaiConfigured: compatibleBackendIsActive(.glmZAI),
            kimiConfigured: compatibleBackendIsActive(.kimi),
            customClaudeCompatibleConfigured: compatibleBackendIsActive(.custom)
        )
    }

    /// Provider availability safe for automatic routing. Persisted connection flags are only
    /// configuration hints; Router may choose a provider only after this process has verified it.
    var modelRouterAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        verifiedAgentAvailability(antigravityCLIAvailable: false)
    }

    var recommendationProviderStatusSnapshot: ProviderStatusSnapshot {
        ProviderStatusSnapshot(
            claudeCodeCLI: recommendationAvailability(isConnected: isClaudeCodeConnected, provider: .claudeCode),
            codexCLI: recommendationAvailability(isConnected: isCodexConnected, provider: .codexExec),
            cursorCLI: recommendationAvailability(isConnected: isCursorConnected, provider: .cursor),
            grokBuildCLI: recommendationAvailability(isConnected: isGrokBuildConnected, provider: .grokBuild),
            openAI: isOpenAIKeyValid ? .ready : (!openAIApiKey.isEmpty ? .configured : .notConfigured),
            antigravityCLI: isAntigravityConnected && isAntigravityCLIInstalled
                ? .ready : (isAntigravityRuntimeInstalled ? .configured : .notConfigured)
        )
    }

    func recommendationAvailability(
        isConnected: Bool,
        provider: AgentProviderKind
    ) -> ProviderStatusSnapshot.Availability {
        guard isConnected else { return .notConfigured }
        if isVerifiedContextBuilderProvider(provider) { return .ready }
        return isContextBuilderProviderValidationComplete ? .notConfigured : .configured
    }

    func isVerifiedContextBuilderProvider(_ provider: AgentProviderKind) -> Bool {
        contextBuilderVerifiedCLIProviders.contains(provider)
    }

    func setContextBuilderProviderVerified(
        _ provider: AgentProviderKind,
        verified: Bool
    ) {
        var updated = contextBuilderVerifiedCLIProviders
        if verified {
            updated.insert(provider)
        } else {
            updated.remove(provider)
        }
        guard updated != contextBuilderVerifiedCLIProviders else { return }
        contextBuilderVerifiedCLIProviders = updated
        events.sendContextBuilderValidation(verified: updated, isComplete: isContextBuilderProviderValidationComplete)
    }

    func contextBuilderProviderIsConnected(_ provider: AgentProviderKind) -> Bool {
        switch provider {
        case .claudeCode:
            isClaudeCodeConnected
        case .codexExec:
            isCodexConnected
        case .openCode:
            isOpenCodeConnected
        case .cursor:
            isCursorConnected
        case .grokBuild:
            isGrokBuildConnected
        case .antigravity:
            isAntigravityRuntimeInstalled
        case .devin:
            isDevinRuntimeInstalled
        case .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            false
        }
    }

    func applyContextBuilderProviderValidationResult(
        _ verified: Bool,
        provider: AgentProviderKind
    ) {
        let isConnected = contextBuilderProviderIsConnected(provider)
        if verified, isConnected {
            setContextBuilderProviderVerified(provider, verified: true)
        } else if !isConnected || !isVerifiedContextBuilderProvider(provider) {
            // Preserve a newer successful manual/live verification that raced this startup check.
            setContextBuilderProviderVerified(provider, verified: false)
        }
    }

    var isCodexExecutableUnavailable: Bool {
        if case .executableUnavailable = codexConnectionPhase {
            return true
        }
        return false
    }

    var codexExecutableUnavailableMessage: String? {
        if case let .executableUnavailable(message) = codexConnectionPhase {
            return message
        }
        return nil
    }

    var canAttemptCodexManagedLogin: Bool {
        guard !codexSessionFence.isLogoutInProgress else { return false }
        return switch codexConnectionPhase {
        case .resolvingExecutable, .testingAppServer, .loggingIn, .executableUnavailable:
            false
        case .idle, .refreshingAuth, .authRequired, .connected, .failed:
            true
        }
    }

    func installCLIConnectionObservers() {
        Publishers.MergeMany([
            NotificationCenter.default.publisher(for: .claudeCodeConnectionChanged).map { _ in AgentProviderKind.claudeCode },
            NotificationCenter.default.publisher(for: .codexConnectionChanged).map { _ in AgentProviderKind.codexExec },
            NotificationCenter.default.publisher(for: .openCodeConnectionChanged).map { _ in AgentProviderKind.openCode },
            NotificationCenter.default.publisher(for: .cursorConnectionChanged).map { _ in AgentProviderKind.cursor },
            NotificationCenter.default.publisher(for: .grokBuildConnectionChanged).map { _ in AgentProviderKind.grokBuild }
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] provider in
            guard let self else { return }
            reloadCLIConnectionFlagsFromDefaults()
            setContextBuilderProviderVerified(
                provider,
                verified: contextBuilderProviderIsConnected(provider)
            )
            guard provider == .codexExec else { return }
            if isCodexConnected {
                Task { [weak self] in
                    await self?.refreshManagedCodexAccountSnapshotIfConnected()
                }
            } else {
                applyAuthoritativeCodexDisconnectedState()
            }
        }
        .store(in: &cliConnectionCancellables)
    }

    func applyAuthoritativeCodexDisconnectedState() {
        managedCodexAccount = nil
        codexConnectionPhase = .idle
        codexError = nil
        stopCodexModelsSubscription()
        availableCodexModels = []
        events.sendCodexModelsChanged()
    }

    func refreshManagedCodexAccountSnapshotIfConnected() async {
        guard isCodexConnected else { return }
        let publicationToken = codexSessionFence.capturePublicationToken()
        let account = await codexManagedAuthRecovery.managedAccountSnapshot()
        guard isCodexConnected,
              codexSessionFence.allowsAuthenticationPublication(publicationToken)
        else { return }
        managedCodexAccount = account
    }

    func reloadCLIConnectionFlagsFromDefaults() {
        let wasCursorConnected = isCursorConnected
        let wasGrokBuildConnected = isGrokBuildConnected
        isClaudeCodeConnected = UserDefaults.standard.bool(forKey: "ClaudeCodeConnected")
        if isClaudeCodeConnected {
            claudeCodeCLIStatus = .binaryPresent
        }
        isCodexConnected = UserDefaults.standard.bool(forKey: "CodexCLIConnected")
        if !isCodexConnected {
            managedCodexAccount = nil
        }
        isOpenCodeConnected = UserDefaults.standard.bool(forKey: "OpenCodeCLIConnected")
        isCursorConnected = UserDefaults.standard.bool(forKey: "CursorCLIConnected")
        isGrokBuildConnected = UserDefaults.standard.bool(forKey: "GrokBuildCLIConnected")
        if wasGrokBuildConnected != isGrokBuildConnected {
            if isGrokBuildConnected {
                startGrokBuildModelsSubscriptionIfNeeded(workspacePath: nil)
            } else {
                stopGrokBuildModelsSubscription(clearModels: true)
            }
        }
        if wasCursorConnected != isCursorConnected {
            if isCursorConnected {
                startCursorModelsSubscriptionIfNeeded(workspacePath: nil)
            } else {
                stopCursorModelsSubscription(clearModels: true)
            }
            Task { await updateAvailableModels() }
        }
    }

    func refreshClaudeCodeGLMAvailability() {
        ClaudeCodeGLMIntegration.setConfigured(hasStoredZAIKey)
        compatibleBackendSecretPresence[.glmZAI] = hasStoredZAIKey
        refreshAgentAvailability()
    }

    let aiQueriesService: AIQueriesService
    let keyManager: KeyManager
    let cursorModelPollingService: CursorACPModelPollingService
    let antigravityRuntimeInstalledProvider: (@MainActor () -> Bool)?
    let antigravityCLIInstalledProvider: (@MainActor () -> Bool)?
    let devinRuntimeInstalledProvider: (@MainActor () -> Bool)?
    let codexModelPollingService: CodexModelPollingService
    let codexManagedAuthRecovery: any CodexManagedAuthRecovering
    let codexSessionFence: CodexManagedSessionFence
    let codexExecutablePreflight: @MainActor @Sendable (CLIProcessLogCollector?) async -> CodexProviderHelpers.CodexExecutableResolution
    let storedDataLoadBoundary: (@MainActor @Sendable () async -> Void)?
    let contextBuilderProviderValidationWillBegin: (@MainActor @Sendable () async -> Void)?
    @ObservationIgnored var hasPreparedForWindowClose = false

    init(
        aiQueriesService: AIQueriesService,
        keyManager: KeyManager,
        loadStoredDataOnInit: Bool = true,
        modelPreferences: ProviderModelPreferences? = nil,
        codexModelPollingService: CodexModelPollingService = .shared,
        cursorModelPollingService: CursorACPModelPollingService = .shared,
        codexManagedAuthRecovery: any CodexManagedAuthRecovering = CodexManagedAuthRecoveryService.shared,
        codexSessionFence: CodexManagedSessionFence = .shared,
        codexExecutablePreflight: @escaping @MainActor @Sendable (CLIProcessLogCollector?) async -> CodexProviderHelpers.CodexExecutableResolution = { collector in
            await CodexProviderHelpers.preflightCodexExecutable(logCollector: collector)
        },
        storedDataLoadBoundary: (@MainActor @Sendable () async -> Void)? = nil,
        contextBuilderProviderValidationWillBegin: (@MainActor @Sendable () async -> Void)? = nil,
        antigravityRuntimeInstalledProvider: (@MainActor () -> Bool)? = nil,
        antigravityCLIInstalledProvider: (@MainActor () -> Bool)? = nil,
        devinRuntimeInstalledProvider: (@MainActor () -> Bool)? = nil
    ) {
        self.modelPreferences = modelPreferences ?? Self.sharedModelPreferences
        self.aiQueriesService = aiQueriesService
        self.keyManager = keyManager
        self.antigravityRuntimeInstalledProvider = antigravityRuntimeInstalledProvider
        self.antigravityCLIInstalledProvider = antigravityCLIInstalledProvider
        self.devinRuntimeInstalledProvider = devinRuntimeInstalledProvider
        self.codexModelPollingService = codexModelPollingService
        self.cursorModelPollingService = cursorModelPollingService
        self.codexManagedAuthRecovery = codexManagedAuthRecovery
        self.codexSessionFence = codexSessionFence
        self.codexExecutablePreflight = codexExecutablePreflight
        self.storedDataLoadBoundary = storedDataLoadBoundary
        self.contextBuilderProviderValidationWillBegin = contextBuilderProviderValidationWillBegin
        installCLIConnectionObservers()
        if antigravityCLIInstalledProvider != nil || antigravityRuntimeInstalledProvider != nil || devinRuntimeInstalledProvider != nil {
            let standalone = antigravityCLIInstalledProvider?() ?? false
            let devin = devinRuntimeInstalledProvider?() ?? false
            applyCLIAvailability(standalone: standalone, runtime: antigravityRuntimeInstalledProvider?() ?? standalone, devin: devin)
            if standalone || devin { rebuildAvailableModels() }
        }
        refreshDirectConnectedCLIProviders()
        refreshAgentAvailability()
        let hasCompleteOverride = antigravityCLIInstalledProvider != nil && antigravityRuntimeInstalledProvider != nil && devinRuntimeInstalledProvider != nil
        isCLIAvailabilityInitialized = hasCompleteOverride
        events.sendCLIAvailabilityInitialized(hasCompleteOverride)
        events.start(observing: self)
        if !loadStoredDataOnInit, !hasCompleteOverride {
            Task { [weak self] in _ = await self?.refreshCLIAvailability() }
        }
        if loadStoredDataOnInit {
            initialLoadTask = Task { [weak self] in
                guard let self else { return }
                _ = await refreshCLIAvailability()
                guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
                await loadStoredDataIfNeeded()
                guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
                refreshDevinModels()
                if let devinModelsTask {
                    await devinModelsTask.value
                }
                await validateCachedContextBuilderProvidersIfNeeded()
            }
        }
    }

    /// A fresh independent runtime must not decide that a provider is disconnected before
    /// the normal settings load and cached-provider validation have had a chance to settle.
    /// The deadline bounds admission, not Keychain or a provider probe that is already running.
    func awaitInitialAgentProviderSettings(until deadline: ContinuousClock.Instant) async -> Bool {
        guard let initialLoadTask, !Task.isCancelled else { return false }
        let (completion, signal) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let ready = Task {
            await initialLoadTask.value
            signal.yield(!initialLoadTask.isCancelled)
            signal.finish()
        }
        let timer = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            signal.finish()
        }
        defer {
            ready.cancel()
            timer.cancel()
            signal.finish()
        }
        var events = completion.makeAsyncIterator()
        let completed = await events.next() == true && !Task.isCancelled && ContinuousClock.now < deadline
        if !completed { initialLoadTask.cancel() }
        return completed && hasLoadedStoredData && isContextBuilderProviderValidationComplete
    }

    // Leases keep the exact captured settings owner active. Closing a window releases its UI
    // ownership, but subscriptions remain active while a runtime holds a lease.
    @ObservationIgnored private(set) var managedRuntimeLeaseCount = 0
    @ObservationIgnored var windowCloseRequested = false

    var canAcquireManagedRuntimeLease: Bool {
        !hasPreparedForWindowClose
    }

    func retainForManagedRuntime() {
        precondition(!hasPreparedForWindowClose)
        managedRuntimeLeaseCount += 1
    }

    func releaseManagedRuntime() {
        guard managedRuntimeLeaseCount > 0 else { return }
        managedRuntimeLeaseCount -= 1
        if managedRuntimeLeaseCount == 0, windowCloseRequested { prepareForWindowClose() }
    }

    func prepareForWindowClose() {
        windowCloseRequested = true
        guard managedRuntimeLeaseCount == 0, !hasPreparedForWindowClose else { return }
        hasPreparedForWindowClose = true
        cliAvailabilityRefresh?.task.cancel()
        settingsCLIStatusRefresh?.cancel()
        initialLoadTask?.cancel()
        initialLoadTask = nil
        antigravityModelsTask?.cancel()
        antigravityModelsTask = nil
        devinModelsTask?.cancel()
        devinModelsTask = nil
        openAIModelsTask?.cancel()
        openAIModelsTask = nil
        deepSeekModelsTask?.cancel()
        deepSeekModelsTask = nil
        fireworksModelsTask?.cancel()
        fireworksModelsTask = nil
        grokModelsTask?.cancel()
        grokModelsTask = nil
        groqModelsTask?.cancel()
        groqModelsTask = nil
        stopCodexModelsSubscription()
        openCodeModelsTask?.cancel()
        openCodeModelsTask = nil
        stopCursorModelsSubscription()
        stopGrokBuildModelsSubscription()
        openRouterModelsTask?.cancel()
        openRouterModelsTask = nil
        customModelsTask?.cancel()
        customModelsTask = nil
        contextBuilderProviderValidationTask?.cancel()
        contextBuilderProviderValidationTask = nil
        cliConnectionCancellables.removeAll()
        events.stop()
    }

    deinit {
        initialLoadTask?.cancel()
        devinModelsTask?.cancel()
        openAIModelsTask?.cancel()
        deepSeekModelsTask?.cancel()
        fireworksModelsTask?.cancel()
        grokModelsTask?.cancel() // NEW
        groqModelsTask?.cancel()
        codexModelsTask?.cancel()
        openCodeModelsTask?.cancel()
        cursorModelsRefreshTask?.cancel()
        cursorModelsTask?.cancel()
        grokBuildModelsTask?.cancel()
        openRouterModelsTask?.cancel()
        customModelsTask?.cancel()
        contextBuilderProviderValidationTask?.cancel()
    }

    // MARK: - Internal State Mutators (preserve private(set) encapsulation)

    func setAvailableAzureModels(_ models: [AzureOpenAIConfiguration.ModelDescriptor]) {
        availableAzureModels = models
    }

    func appendKeychainAccessDiagnostic(_ diagnostic: APIKeychainAccessDiagnostic) {
        keychainAccessDiagnostics.append(diagnostic)
    }

    func clearKeychainAccessDiagnostics() {
        keychainAccessDiagnostics.removeAll()
    }

    func setCustomEnabledModelSet(_ models: Set<String>) {
        customEnabledModelSet = models
    }

    func insertCustomEnabledModel(_ modelName: String) {
        customEnabledModelSet.insert(modelName)
    }

    func removeCustomEnabledModel(_ modelName: String) {
        customEnabledModelSet.remove(modelName)
    }

    func setAvailableModels(_ models: [AIModel]) {
        availableModels = models
        events.sendAvailableModels(models)
    }

    func setClaudeCodeCLIStatus(_ status: ClaudeCodeCLIStatus) {
        claudeCodeCLIStatus = status
    }

    func setCodexConnectionPhase(_ phase: CodexConnectionPhase) {
        codexConnectionPhase = phase
    }

    func setCodexManagedLoginFlow(_ flow: CodexManagedLoginFlow?) {
        codexManagedLoginFlow = flow
    }

    func setManagedCodexAccount(_ account: CodexManagedAccount?) {
        managedCodexAccount = account
    }

    func setAvailableCodexModels(_ models: [CodexAppServerClient.RemoteModel]) {
        availableCodexModels = models
        events.sendCodexModelsChanged()
    }

    func setAvailableOpenCodeModelOptions(_ options: [AgentModelOption]) {
        availableOpenCodeModelOptions = options
        events.sendACPModelOptionsChanged()
    }

    func setAvailableCursorModelOptions(_ options: [AgentModelOption]) {
        availableCursorModelOptions = options
        events.sendACPModelOptionsChanged()
    }

    func setAvailableGrokBuildModelOptions(_ options: [AgentModelOption]) {
        availableGrokBuildModelOptions = options
    }

    func setIsAntigravityConnected(_ connected: Bool) {
        isAntigravityConnected = connected
    }

    func setIsTestingAntigravity(_ testing: Bool) {
        isTestingAntigravity = testing
    }

    func setAntigravityError(_ error: String?) {
        antigravityError = error
    }

    func setIsContextBuilderProviderValidationComplete(_ complete: Bool) {
        guard complete != isContextBuilderProviderValidationComplete else { return }
        isContextBuilderProviderValidationComplete = complete
        events.sendContextBuilderValidation(verified: contextBuilderVerifiedCLIProviders, isComplete: complete)
    }

    func setContextBuilderVerifiedCLIProviders(_ providers: Set<AgentProviderKind>) {
        guard providers != contextBuilderVerifiedCLIProviders else { return }
        contextBuilderVerifiedCLIProviders = providers
        events.sendContextBuilderValidation(verified: providers, isComplete: isContextBuilderProviderValidationComplete)
    }

    func setIsDiscoveringCursorModels(_ discovering: Bool) {
        isDiscoveringCursorModels = discovering
    }

    func setCursorModelDiscoveryMessage(_ message: String?) {
        cursorModelDiscoveryMessage = message
    }

    func setIsDiscoveringDevinModels(_ discovering: Bool) {
        isDiscoveringDevinModels = discovering
    }

    func setDevinModelDiscoveryMessage(_ message: String?) {
        devinModelDiscoveryMessage = message
    }

    func setCompatibleBackendLastTestResult(
        _ result: ClaudeCompatibleBackendTestResult?,
        for id: ClaudeCodeCompatibleBackendID
    ) {
        compatibleBackendLastTestResult[id] = result
    }
}

// MARK: - Provider Flags Extension

extension APISettingsViewModel {
    /// Helper struct to expose provider status for the recommendation engine.
    struct ProviderFlags {
        let hasOpenAIKey: Bool
        let openAIValid: Bool
        let claudeCodeConnected: Bool
        let codexConnected: Bool
        let cursorConnected: Bool
    }

    /// Get a snapshot of all provider flags for use by other services.
    var providerFlags: ProviderFlags {
        ProviderFlags(
            hasOpenAIKey: !openAIApiKey.isEmpty,
            openAIValid: isOpenAIKeyValid,
            claudeCodeConnected: isClaudeCodeConnected,
            codexConnected: isCodexConnected,
            cursorConnected: isCursorConnected
        )
    }
}

extension APISettingsViewModel {
    func oracleModelIsAvailable(_ model: AIModel) -> Bool {
        AgentOperationEligibility.AIOperation.oracle.eligibility(for: model, available: isProviderConfigured(for: model)).isEligible
    }

    func isProviderConfigured(for model: AIModel) -> Bool {
        switch model.providerType {
        case .anthropic:
            return isAnthropicKeyValid
        case .openAI:
            return isOpenAIKeyValid
        case .gemini:
            return isGeminiKeyValid
        case .azure:
            return isAzureKeyValid
        case .openRouter:
            return isOpenRouterKeyValid
        case .ollama:
            return isOllamaURLValid && isOllamaModelValid
        case .deepseek:
            return isDeepSeekKeyValid
        case .fireworks:
            return isFireworksKeyValid
        case .customProvider:
            return isCustomProviderValid
        case .grok:
            return isGrokKeyValid
        case .groq:
            return isGroqKeyValid
        case .zAI:
            return isZaiKeyValid
        case .claudeCode:
            if let backendID = ClaudeCodeAIModelCatalog.compatibleBackendID(for: model) {
                return compatibleBackendIsActive(backendID)
            }
            return isClaudeCodeConnected
        case .codex:
            return isCodexConnected
        case .openCode:
            return isOpenCodeConnected
        case .cursor:
            return isCursorConnected
        case .grokBuild:
            return isGrokBuildConnected
        case .antigravity:
            return isAntigravityCLIInstalled
                && ACPAIModelCatalog.antigravityModelOption(for: model.modelName) != nil
        case .devin:
            return isDevinRuntimeInstalled
        }
    }
}
