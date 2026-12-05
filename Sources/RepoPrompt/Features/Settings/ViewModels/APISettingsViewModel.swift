import Combine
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
public class APISettingsViewModel: ObservableObject {
    @Published var openRouterConfig: OpenRouterConfiguration = ProviderConfigurationManager.shared.getOpenRouterConfiguration() {
        didSet {
            ProviderConfigurationManager.shared.saveOpenRouterConfiguration(openRouterConfig)
        }
    }

    @Published var azureHTTPConsentEndpoint: String?
    @Published var azureBaseURL: String = "" {
        didSet {
            if azureHTTPConsentEndpoint != ProviderEndpointConsent.endpointIdentity(azureConsentURL) {
                azureHTTPConsentEndpoint = nil
            }
        }
    }

    @Published var azureApiKey: String = ""
    @Published var azureApiVersion: String = "2025-04-01-preview"
    @Published private(set) var availableAzureModels: [AzureOpenAIConfiguration.ModelDescriptor] = AzureOpenAIProvider.defaultModelDescriptors
    @Published var isAzureKeyValid: Bool = false
    @Published var azureCustomModel: String = UserDefaults.standard.string(forKey: "customModelAzure") ?? ""
    @Published var anthropicApiKey: String = ""
    @Published var openAIApiKey: String = ""
    @Published var openAIHTTPConsentEndpoint: String? = UserDefaults.standard.string(forKey: "openAIHTTPConsentEndpoint")

    @Published var openAIBaseURL: String = UserDefaults.standard.string(forKey: "customBaseURLOpenAI") ?? "" {
        didSet {
            if openAIHTTPConsentEndpoint != ProviderEndpointConsent.endpointIdentity(openAIConsentURL) {
                openAIHTTPConsentEndpoint = nil
            }
        }
    }

    @Published var isOpenAIBaseURLValid: Bool = false
    @Published var openAIServiceTier: String = UserDefaults.standard.string(forKey: "openAIServiceTier") ?? "auto"
    @Published var openAIShowServiceTierVariants: Bool = UserDefaults.standard.bool(forKey: "openAIShowServiceTierVariants")
    @Published var ollamaURL: String = "http://localhost:11434"
    @Published var customProviderHTTPConsentEndpoint: String?
    @Published var customProviderURL: String = "" {
        didSet {
            if customProviderHTTPConsentEndpoint != ProviderEndpointConsent.endpointIdentity(customProviderConsentURL) {
                customProviderHTTPConsentEndpoint = nil
            }
        }
    }

    @Published var customProviderApiKey: String = ""
    @Published var isCustomProviderValid: Bool = false
    @Published private(set) var keychainAccessDiagnostics: [APIKeychainAccessDiagnostic] = []
    @Published var availableCustomModels: [String] = []
    // Cached set for quick lookup – avoids repeated UserDefaults decoding
    @Published private(set) var customEnabledModelSet: Set<String> = []
    @Published var customProviderMaxTokensString: String = "8192" // Add the missing property with default
    @Published var customProviderUserModel: String = UserDefaults.standard.string(forKey: "customProviderUserModel") ?? ""
    @Published var customProviderIncludeContentType: Bool = false

    @Published var geminiApiKey: String = ""
    @Published var isGeminiKeyValid: Bool = false
    @Published var isAnthropicKeyValid: Bool = false
    @Published var isOpenAIKeyValid: Bool = false
    @Published var isOllamaURLValid: Bool = false
    @Published var isOllamaModelValid: Bool = false
    @Published private(set) var availableModels: [AIModel] = []
    @Published var availableLocalModels: [String] = []
    @AppStorage("ollamaModel") var ollamaModel: String = ""

    // NEW:
    @Published var deepSeekApiKey: String = ""
    @Published var isDeepSeekKeyValid: Bool = false

    // NEW: Fireworks
    @Published var fireworksApiKey: String = ""
    @Published var isFireworksKeyValid: Bool = false

    // NEW: Grok
    @Published var grokApiKey: String = ""
    @Published var isGrokKeyValid: Bool = false

    // NEW: Groq
    @Published var groqApiKey: String = ""
    @Published var isGroqKeyValid: Bool = false

    // NEW: Z.AI
    @Published var zaiApiKey: String = ""
    @Published var isZaiKeyValid: Bool = false

    // Claude Code
    @Published var isClaudeCodeConnected: Bool = UserDefaults.standard.bool(forKey: "ClaudeCodeConnected")
    @Published private(set) var claudeCodeCLIStatus: ClaudeCodeCLIStatus = UserDefaults.standard.bool(forKey: "ClaudeCodeConnected") ? .binaryPresent : .unknown
    @Published var claudeCodeError: String? = nil
    var claudeCodeLogCollector: CLIProcessLogCollector?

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
    @Published var isCodexConnected: Bool = UserDefaults.standard.bool(forKey: "CodexCLIConnected")
    @Published var codexError: String? = nil
    @Published private(set) var codexConnectionPhase: CodexConnectionPhase = UserDefaults.standard.bool(forKey: "CodexCLIConnected") ? .connected(resolvedExecutable: nil) : .idle
    @Published private(set) var codexManagedLoginFlow: CodexManagedLoginFlow?
    @Published private(set) var managedCodexAccount: CodexManagedAccount?
    @Published private(set) var availableCodexModels: [CodexAppServerClient.RemoteModel] = []
    var codexLogCollector: CLIProcessLogCollector?
    var codexManagedLoginOperationID: UUID?
    // OpenCode CLI / ACP
    @Published var isOpenCodeConnected: Bool = UserDefaults.standard.bool(forKey: "OpenCodeCLIConnected")
    @Published var openCodeError: String? = nil
    @Published private(set) var availableOpenCodeModelOptions: [AgentModelOption] = []
    var openCodeLogCollector: CLIProcessLogCollector?
    // Cursor Agent CLI / ACP
    @Published var isCursorConnected: Bool = UserDefaults.standard.bool(forKey: "CursorCLIConnected")
    @Published var cursorError: String? = nil
    @Published private(set) var availableCursorModelOptions: [AgentModelOption] = []
    var cursorLogCollector: CLIProcessLogCollector?
    // Grok Build CLI / ACP
    @Published var isGrokBuildConnected: Bool = UserDefaults.standard.bool(forKey: "GrokBuildCLIConnected")
    @Published var grokBuildError: String? = nil
    @Published private(set) var availableGrokBuildModelOptions: [AgentModelOption] = []
    var grokBuildLogCollector: CLIProcessLogCollector?

    /// Installed-runtime inputs are refreshed when CLI Providers or Agent Decisions is shown.
    /// They intentionally remain separate from current-process Router verification.
    @Published private(set) var isAntigravityRuntimeInstalled = false
    @Published private(set) var isAntigravityCLIInstalled = false
    @Published private(set) var isAntigravityConnected = false
    @Published private(set) var isTestingAntigravity = false
    @Published private(set) var antigravityError: String?
    var antigravityModelsTask: Task<Void, Never>?

    enum AntigravitySetupStatus: String {
        case notInstalled = "Not Installed"
        case installed = "Installed"
        case connected = "Connected"
    }

    var antigravitySetupStatus: AntigravitySetupStatus {
        guard isAntigravityRuntimeInstalled else { return .notInstalled }
        return isAntigravityConnected ? .connected : .installed
    }

    @Published private(set) var isDevinRuntimeInstalled = false
    @Published private(set) var directConnectedCLIProviders: Set<AgentProviderKind> = []

    /// CLI connection flags are persisted configuration hints, not proof that the provider is
    /// usable in the current process. Context Builder restoration waits for this validation pass
    /// before accepting or replacing a saved provider/model selection.
    @Published private(set) var isContextBuilderProviderValidationComplete = false
    @Published private(set) var contextBuilderVerifiedCLIProviders: Set<AgentProviderKind> = []
    var contextBuilderProviderValidationTask: Task<Void, Never>?

    @Published var openRouterApiKey: String = ""
    @Published var isOpenRouterKeyValid: Bool = false
    @Published var customOpenRouterModels: [String] = []
    @Published var validOpenRouterModels: Set<String> = []

    // New properties for fetched OpenRouter models
    @Published var fetchedOpenRouterModels: [String] = []
    @Published var openRouterModelsSearchText: String = ""

    // Per-provider custom model strings (persisted to UserDefaults)
    @Published var openAICustomModel: String = UserDefaults.standard.string(forKey: "customModelOpenAI") ?? ""
    @Published var anthropicCustomModel: String = UserDefaults.standard.string(forKey: "customModelAnthropic") ?? ""
    @Published var geminiCustomModel: String = UserDefaults.standard.string(forKey: "customModelGemini") ?? ""
    @Published var deepSeekCustomModel: String = UserDefaults.standard.string(forKey: "customModelDeepSeek") ?? ""
    @Published var fireworksCustomModel: String = UserDefaults.standard.string(forKey: "customModelFireworks") ?? ""
    @Published var grokCustomModel: String = UserDefaults.standard.string(forKey: "customModelGrok") ?? "" // NEW
    @Published var groqCustomModel: String = UserDefaults.standard.string(forKey: "customModelGroq") ?? "" // NEW
    @Published var zaiCustomModel: String = UserDefaults.standard.string(forKey: "customModelZAI") ?? ""
    @Published var isFetchingOpenRouterModels: Bool = false
    @AppStorage("includeDefaultOpenRouterModels") var includeDefaultOpenRouterModels: Bool = true

    @Published var isAddingCustomModel = false
    @Published var lastErrorMessage: String?

    // NEW – fetched model lists per provider
    @Published var availableOpenAIModels: [String] = []
    @Published var availableDeepSeekModels: [String] = []
    @Published var availableFireworksModels: [String] = []
    @Published var availableGrokModels: [String] = [] // NEW
    @Published var availableGroqModels: [String] = [] // NEW
    @Published var availableZAIModels: [String] = []

    // ── Model-list fetch tasks (one per provider) ───────────────────────────
    var openAIModelsTask: Task<Void, Never>?
    var deepSeekModelsTask: Task<Void, Never>?
    var fireworksModelsTask: Task<Void, Never>?
    var grokModelsTask: Task<Void, Never>? // NEW
    var groqModelsTask: Task<Void, Never>? // NEW
    var codexModelsTask: Task<Void, Never>?
    var openCodeModelsTask: Task<Void, Never>?
    var cursorModelsTask: Task<Void, Never>?
    var cursorModelsRefreshTask: Task<Void, Never>?
    @Published private(set) var isDiscoveringCursorModels = false
    @Published private(set) var cursorModelDiscoveryMessage: String?
    var grokBuildModelsTask: Task<Void, Never>?
    var devinModelsTask: Task<Void, Never>?
    @Published private(set) var isDiscoveringDevinModels = false
    @Published private(set) var devinModelDiscoveryMessage: String?
    var openRouterModelsTask: Task<Void, Never>?
    var customModelsTask: Task<Void, Never>?
    var initialLoadTask: Task<Void, Never>?
    var cliConnectionCancellables = Set<AnyCancellable>()
    var hasLoadedStoredData = false
    var isLoadingStoredData = false
    var hasStoredZAIKey = false
    var agentAvailabilityCancellable: AnyCancellable?

    /// Current Claude Code-compatible backend configurations (GLM/Z.ai, Kimi, Custom), keyed by backend ID.
    ///
    /// SEARCH-HELPER: Claude-Compatible Backends settings state, compatibleBackendConfigs,
    /// Claude Code GLM mapping edits, Kimi Code settings, Custom Claude-compatible backend
    @Published var compatibleBackendConfigs: [ClaudeCodeCompatibleBackendID: ClaudeCodeCompatibleBackendConfig] = [:]

    /// Whether each Claude Code-compatible backend has a stored API secret. For `.glmZAI`
    /// this mirrors the shared Z.ai API provider key; for other backends it reflects
    /// the backend-specific secret in `ClaudeCodeCompatibleBackendStore`.
    @Published var compatibleBackendSecretPresence: [ClaudeCodeCompatibleBackendID: Bool] = [:]
    @Published private(set) var compatibleBackendLastTestResult: [ClaudeCodeCompatibleBackendID: ClaudeCompatibleBackendTestResult] = [:]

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

    /// Published mirror of `agentModeAvailabilityContext`. Consumers subscribe to this
    /// instead of listening for change notifications: `@Published` replays the current
    /// value on subscription, so observers constructed after a state change still
    /// initialize correctly, and duplicate emissions are filtered by value with
    /// `removeDuplicates()` rather than by guessing on the producer side whether a
    /// notification is "needed".
    @Published private(set) var agentAvailability: AgentModelCatalog.AvailabilityContext = .none

    func refreshAgentAvailability() {
        let next = agentModeAvailabilityContext
        guard next != agentAvailability else { return }
        agentAvailability = next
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

    @Published private(set) var isCLIAvailabilityInitialized = false
    var cliAvailabilityRefresh: (task: Task<Bool, Never>, forced: Bool)?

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
            if !isCLIAvailabilityInitialized { isCLIAvailabilityInitialized = true }
            return modelsChanged
        }
        cliAvailabilityRefresh = (task, forceDevinRefresh)
        return await task.value
    }

    var settingsCLIStatusRefresh: Task<Void, Never>?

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
    }

    /// Safety net behind the explicit `refreshAgentAvailability()` calls: recompute
    /// whenever any published input of the availability context changes, so mutation
    /// paths without an explicit refresh still converge. The main-queue hop defers the
    /// recompute past `@Published`'s willSet emission, when the new value is readable.
    func installAgentAvailabilityObservers() {
        agentAvailabilityCancellable = Publishers.MergeMany([
            $isClaudeCodeConnected.map { _ in () }.eraseToAnyPublisher(),
            $isCodexConnected.map { _ in () }.eraseToAnyPublisher(),
            $isOpenCodeConnected.map { _ in () }.eraseToAnyPublisher(),
            $isCursorConnected.map { _ in () }.eraseToAnyPublisher(),
            $isGrokBuildConnected.map { _ in () }.eraseToAnyPublisher(),
            $isAntigravityRuntimeInstalled.map { _ in () }.eraseToAnyPublisher(),
            $isAntigravityConnected.map { _ in () }.eraseToAnyPublisher(),
            $isDevinRuntimeInstalled.map { _ in () }.eraseToAnyPublisher(),
            $claudeCodeCLIStatus.map { _ in () }.eraseToAnyPublisher(),
            $compatibleBackendConfigs.map { _ in () }.eraseToAnyPublisher(),
            $compatibleBackendSecretPresence.map { _ in () }.eraseToAnyPublisher()
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.refreshDirectConnectedCLIProviders()
            self?.refreshAgentAvailability()
        }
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
    var hasPreparedForWindowClose = false

    init(
        aiQueriesService: AIQueriesService,
        keyManager: KeyManager,
        loadStoredDataOnInit: Bool = true,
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
        installAgentAvailabilityObservers()
        refreshAgentAvailability()
        let hasCompleteOverride = antigravityCLIInstalledProvider != nil && antigravityRuntimeInstalledProvider != nil && devinRuntimeInstalledProvider != nil
        isCLIAvailabilityInitialized = hasCompleteOverride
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
    private(set) var managedRuntimeLeaseCount = 0
    var windowCloseRequested = false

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
        agentAvailabilityCancellable?.cancel()
        agentAvailabilityCancellable = nil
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
    }

    func setAvailableOpenCodeModelOptions(_ options: [AgentModelOption]) {
        availableOpenCodeModelOptions = options
    }

    func setAvailableCursorModelOptions(_ options: [AgentModelOption]) {
        availableCursorModelOptions = options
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
        isContextBuilderProviderValidationComplete = complete
    }

    func setContextBuilderVerifiedCLIProviders(_ providers: Set<AgentProviderKind>) {
        contextBuilderVerifiedCLIProviders = providers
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
