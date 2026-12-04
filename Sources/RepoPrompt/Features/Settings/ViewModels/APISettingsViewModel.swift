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

#if DEBUG
    private var apiSettingsViewModelDebugLoggingEnabled = false
    private func apiSettingsViewModelDebugLog(_ message: @autoclosure () -> String) {
        guard apiSettingsViewModelDebugLoggingEnabled else { return }
        print("[APISettingsViewModel] \(message())")
    }
#else
    private func apiSettingsViewModelDebugLog(_ message: @autoclosure () -> String) {}
#endif

// MARK: - Custom Provider Validation Errors

enum CustomProviderValidationError: Error, LocalizedError {
    case modelTestFailed(model: String, underlyingError: Error? = nil)
    case endpointError(endpoint: String, error: CustomOpenAIProviderError)
    case noModelsAvailable(endpoint: String)
    case networkError(Error)

    var errorDescription: String? {
        switch self {
        case let .modelTestFailed(model, underlying):
            if let error = underlying {
                return "Failed to validate model '\(model)': \(friendlyErrorDescription(error))"
            }
            return "Model '\(model)' did not respond correctly to test prompt"

        case let .endpointError(endpoint, error):
            return "Request to \(endpoint) failed: \(friendlyProviderErrorDescription(error))"

        case let .noModelsAvailable(endpoint):
            return "No models returned from \(endpoint). The endpoint may not support the /models API."

        case let .networkError(error):
            return "Network error: \(friendlyErrorDescription(error))"
        }
    }

    private func friendlyProviderErrorDescription(_ error: CustomOpenAIProviderError) -> String {
        switch error {
        case let .invalidToken(statusCode, message):
            "Authentication failed (HTTP \(statusCode)). Please check your API key. \(message)"
        case let .invalidModel(statusCode, message):
            "Invalid model (HTTP \(statusCode)). \(message)"
        case let .requestFailed(statusCode, message):
            "Request failed (HTTP \(statusCode)). \(message)"
        case let .invalidResponse(statusCode, message):
            "Invalid response (HTTP \(statusCode)). \(message)"
        case let .streamingNotSupported(statusCode, message):
            "Streaming not supported (HTTP \(statusCode)). \(message)"
        case let .rateLimitExceeded(statusCode, message):
            "Rate limit exceeded (HTTP \(statusCode)). \(message)"
        case let .serverError(statusCode, message):
            "Server error (HTTP \(statusCode)). \(message)"
        case let .serviceUnavailable(statusCode, message):
            "Service unavailable (HTTP \(statusCode)). \(message)"
        case let .requestTooLarge(statusCode, message):
            "Request too large (HTTP \(statusCode)). \(message)"
        }
    }

    private func friendlyErrorDescription(_ error: Error) -> String {
        // Try to extract useful information from various error types
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                return "No internet connection"
            case .cannotFindHost:
                return "Cannot find host - check the URL"
            case .timedOut:
                return "Request timed out"
            case .cannotConnectToHost:
                return "Cannot connect to host"
            default:
                return "Network error: \(urlError.localizedDescription)"
            }
        }

        return error.localizedDescription
    }
}

enum CodexConnectionPhase: Equatable {
    case idle
    case resolvingExecutable
    case executableUnavailable(message: String)
    case refreshingAuth
    case authRequired(message: String)
    case testingAppServer
    case loggingIn
    case connected(resolvedExecutable: String?)
    case failed(message: String)
}

enum ClaudeCodeCLIStatus: Equatable {
    case unknown
    case probing
    case binaryMissing(message: String)
    case binaryPresent

    var binaryPresent: Bool {
        switch self {
        case .binaryPresent:
            true
        case .unknown, .probing, .binaryMissing:
            false
        }
    }

    var isKnownMissing: Bool {
        if case .binaryMissing = self { return true }
        return false
    }
}

enum ClaudeCompatibleBackendTestResult: Equatable {
    case success(responseTimeMilliseconds: Int)
    case binaryMissing(message: String)
    case backendAuthRejected(message: String)
    case modelNotFound(message: String)
    case networkError(message: String)
    case failed(message: String)

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    var displayMessage: String {
        switch self {
        case let .success(responseTimeMilliseconds):
            "Backend reachable — responded in \(responseTimeMilliseconds) ms."
        case let .binaryMissing(message),
             let .backendAuthRejected(message),
             let .modelNotFound(message),
             let .networkError(message),
             let .failed(message):
            message
        }
    }
}

struct APIKeychainAccessDiagnostic: Identifiable, Equatable {
    enum Operation: Equatable {
        case loadAPIKey
    }

    enum Reason: Equatable {
        case interactionNotAllowed
        case authenticationFailed
        case userInteractionCancelled
        case keychainError
        case unexpectedError

        var displayMessage: String {
            switch self {
            case .interactionNotAllowed:
                "Keychain access was not allowed without user interaction."
            case .authenticationFailed:
                "Keychain authentication failed."
            case .userInteractionCancelled:
                "Keychain authentication was cancelled."
            case .keychainError:
                "Keychain access failed."
            case .unexpectedError:
                "Secret loading failed."
            }
        }
    }

    let id: UUID
    let provider: AIProviderType?
    let operation: Operation
    let reason: Reason
    let occurredAt: Date

    init(
        id: UUID = UUID(),
        provider: AIProviderType?,
        operation: Operation,
        reason: Reason,
        occurredAt: Date = Date()
    ) {
        self.id = id
        self.provider = provider
        self.operation = operation
        self.reason = reason
        self.occurredAt = occurredAt
    }

    var message: String {
        let providerName = provider?.displayName ?? "Provider"
        return "\(providerName): \(reason.displayMessage)"
    }
}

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
    private var claudeCodeLogCollector: CLIProcessLogCollector?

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
    private var codexLogCollector: CLIProcessLogCollector?
    private var codexManagedLoginOperationID: UUID?
    // OpenCode CLI / ACP
    @Published var isOpenCodeConnected: Bool = UserDefaults.standard.bool(forKey: "OpenCodeCLIConnected")
    @Published var openCodeError: String? = nil
    @Published private(set) var availableOpenCodeModelOptions: [AgentModelOption] = []
    private var openCodeLogCollector: CLIProcessLogCollector?
    // Cursor Agent CLI / ACP
    @Published var isCursorConnected: Bool = UserDefaults.standard.bool(forKey: "CursorCLIConnected")
    @Published var cursorError: String? = nil
    @Published private(set) var availableCursorModelOptions: [AgentModelOption] = []
    private var cursorLogCollector: CLIProcessLogCollector?
    // Grok Build CLI / ACP
    @Published var isGrokBuildConnected: Bool = UserDefaults.standard.bool(forKey: "GrokBuildCLIConnected")
    @Published var grokBuildError: String? = nil
    @Published private(set) var availableGrokBuildModelOptions: [AgentModelOption] = []
    private var grokBuildLogCollector: CLIProcessLogCollector?

    /// Installed-runtime inputs are refreshed when CLI Providers or Agent Decisions is shown.
    /// They intentionally remain separate from current-process Router verification.
    @Published private(set) var isAntigravityRuntimeInstalled = false
    @Published private(set) var isAntigravityCLIInstalled = false
    @Published private(set) var isAntigravityConnected = false
    @Published private(set) var isTestingAntigravity = false
    @Published private(set) var antigravityError: String?
    private var antigravityModelsTask: Task<Void, Never>?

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
    private var contextBuilderProviderValidationTask: Task<Void, Never>?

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
    private var openAIModelsTask: Task<Void, Never>?
    private var deepSeekModelsTask: Task<Void, Never>?
    private var fireworksModelsTask: Task<Void, Never>?
    private var grokModelsTask: Task<Void, Never>? // NEW
    private var groqModelsTask: Task<Void, Never>? // NEW
    private var codexModelsTask: Task<Void, Never>?
    private var openCodeModelsTask: Task<Void, Never>?
    private var cursorModelsTask: Task<Void, Never>?
    private var cursorModelsRefreshTask: Task<Void, Never>?
    @Published private(set) var isDiscoveringCursorModels = false
    @Published private(set) var cursorModelDiscoveryMessage: String?
    private var grokBuildModelsTask: Task<Void, Never>?
    private var devinModelsTask: Task<Void, Never>?
    @Published private(set) var isDiscoveringDevinModels = false
    @Published private(set) var devinModelDiscoveryMessage: String?
    private var openRouterModelsTask: Task<Void, Never>?
    private var customModelsTask: Task<Void, Never>?
    private var initialLoadTask: Task<Void, Never>?
    private var cliConnectionCancellables = Set<AnyCancellable>()
    private var hasLoadedStoredData = false
    private var isLoadingStoredData = false
    private var hasStoredZAIKey = false
    private var agentAvailabilityCancellable: AnyCancellable?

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

    private let compatibleBackendStore: ClaudeCodeCompatibleBackendStore = .shared

    private let defaultZAIModels = ["glm-5.2", "glm-5.1", "glm-5", "glm-5-turbo", "glm-4.7", "glm-4.7-flash", "glm-4.6", "glm-4.5", "glm-4.5-air", "glm-4.5-flash"]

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

    private func refreshAgentAvailability() {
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
    private var cliAvailabilityRefresh: (task: Task<Bool, Never>, forced: Bool)?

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
    private func refreshCLIAvailability(forceDevinRefresh: Bool = false) async -> Bool {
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

    private var settingsCLIStatusRefresh: Task<Void, Never>?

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

    private func applyCLIAvailability(standalone antigravityCLIInstalled: Bool, runtime antigravityInstalled: Bool, devin devinInstalled: Bool) {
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
    private func installAgentAvailabilityObservers() {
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

    private func verifiedAgentAvailability(antigravityCLIAvailable: Bool) -> AgentModelCatalog.AvailabilityContext {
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

    private func recommendationAvailability(
        isConnected: Bool,
        provider: AgentProviderKind
    ) -> ProviderStatusSnapshot.Availability {
        guard isConnected else { return .notConfigured }
        if isVerifiedContextBuilderProvider(provider) { return .ready }
        return isContextBuilderProviderValidationComplete ? .notConfigured : .configured
    }

    private func isVerifiedContextBuilderProvider(_ provider: AgentProviderKind) -> Bool {
        contextBuilderVerifiedCLIProviders.contains(provider)
    }

    private func setContextBuilderProviderVerified(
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

    private func contextBuilderProviderIsConnected(_ provider: AgentProviderKind) -> Bool {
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

    private func applyContextBuilderProviderValidationResult(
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

    private func installCLIConnectionObservers() {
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

    private func applyAuthoritativeCodexDisconnectedState() {
        managedCodexAccount = nil
        codexConnectionPhase = .idle
        codexError = nil
        stopCodexModelsSubscription()
        availableCodexModels = []
    }

    private func refreshManagedCodexAccountSnapshotIfConnected() async {
        guard isCodexConnected else { return }
        let publicationToken = codexSessionFence.capturePublicationToken()
        let account = await codexManagedAuthRecovery.managedAccountSnapshot()
        guard isCodexConnected,
              codexSessionFence.allowsAuthenticationPublication(publicationToken)
        else { return }
        managedCodexAccount = account
    }

    private func reloadCLIConnectionFlagsFromDefaults() {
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

    private func refreshClaudeCodeGLMAvailability() {
        ClaudeCodeGLMIntegration.setConfigured(hasStoredZAIKey)
        compatibleBackendSecretPresence[.glmZAI] = hasStoredZAIKey
        refreshAgentAvailability()
    }

    // MARK: - Claude Code-compatible backends ------------------------------------------------

    // SEARCH-HELPER: Claude Code-compatible backends, GLM/Z.ai preset, Kimi Code preset,
    // Custom Claude-compatible backend, ClaudeCodeCompatibleBackendStore integration

    /// Loads every Claude Code-compatible backend config + secret presence from the store into
    /// the published dictionaries. Safe to call from any context; publishes on the main actor.
    @MainActor
    func loadCompatibleBackendState(
        accessMode: KeychainAccessMode = .nonInteractive(reason: .backgroundAvailabilityCheck)
    ) async {
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
        let previousAvailability = isClaudeFamilyModelProviderAvailable
        let store = compatibleBackendStore
        var configs: [ClaudeCodeCompatibleBackendID: ClaudeCodeCompatibleBackendConfig] = [:]
        var presence: [ClaudeCodeCompatibleBackendID: Bool] = [:]
        for id in ClaudeCodeCompatibleBackendID.allCases {
            configs[id] = store.config(for: id)
            if id == .glmZAI {
                presence[id] = hasStoredZAIKey
            } else {
                presence[id] = await store.hasSecret(for: id, accessMode: accessMode)
            }
        }
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
        compatibleBackendConfigs = configs
        compatibleBackendSecretPresence = presence
        refreshAgentAvailability()
        await refreshClaudeFamilyModelAvailabilityIfNeeded(previousAvailability: previousAvailability)
    }

    /// Returns the cached config if loaded, otherwise falls back to the store snapshot. Never nil.
    func compatibleBackendConfig(for id: ClaudeCodeCompatibleBackendID) -> ClaudeCodeCompatibleBackendConfig {
        if let config = compatibleBackendConfigs[id] {
            return config
        }
        return compatibleBackendStore.config(for: id)
    }

    @discardableResult
    func refreshClaudeCodeBinaryStatus(
        timeout: TimeInterval = 10,
        forceProbe: Bool = false
    ) async -> Bool {
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
        let previousAvailability = isClaudeFamilyModelProviderAvailable
        let previousStatus = claudeCodeCLIStatus
        if case .probing = claudeCodeCLIStatus {
            // Avoid turning an in-flight binary probe into a hard block. The caller's
            // concrete launch/test attempt will still surface command-not-found if needed.
            return true
        }
        if isClaudeCodeConnected, !forceProbe {
            claudeCodeCLIStatus = .binaryPresent
            notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
            return true
        }

        claudeCodeCLIStatus = .probing
        defer {
            if claudeCodeCLIStatus == .probing { claudeCodeCLIStatus = previousStatus }
        }
        let collector = CLIProcessLogCollector()
        collector.append("Claude Code binary probe started")
        await CLIEnvironmentCache.shared.invalidate()
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
        var config = CLIProcessConfiguration(
            shellLookupMode: .fallbackOnly,
            captureStdoutTailBytes: 16 * 1024,
            captureStderrTailBytes: 16 * 1024
        )
        config.logCollector = collector
        config.ensureAdditionalPaths(CLIPathHints.claudeCode)
        let runner = CLIProcessRunner(config: config)

        do {
            let result = try await runner.run(
                args: ["--version"],
                stdin: nil,
                outputMode: .none,
                timeout: timeout,
                cancelChildOnTaskCancellation: true
            )
            collector.append("Claude Code binary probe exited with status \(result.status)")
            await runner.cancelAll()
            guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
            guard result.status == 0 else {
                claudeCodeCLIStatus = .binaryMissing(message: Self.claudeCodeBinaryUnavailableMessage(from: result))
                notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
                await refreshClaudeFamilyModelAvailabilityIfNeeded(previousAvailability: previousAvailability)
                return false
            }
            claudeCodeCLIStatus = .binaryPresent
            notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
            await refreshClaudeFamilyModelAvailabilityIfNeeded(previousAvailability: previousAvailability)
            return true
        } catch {
            collector.append("Claude Code binary probe failed: \(error.localizedDescription)")
            await runner.cancelAll()
            guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
            claudeCodeCLIStatus = .binaryMissing(message: Self.claudeCodeBinaryUnavailableMessage(from: error))
            notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
            await refreshClaudeFamilyModelAvailabilityIfNeeded(previousAvailability: previousAvailability)
            return false
        }
    }

    func compatibleBackendStatusLabel(for id: ClaudeCodeCompatibleBackendID) -> String {
        let config = compatibleBackendConfig(for: id)
        let hasSecret = compatibleBackendHasSecret(id)
        if id == .custom, !config.isEnabled { return "Off" }
        if claudeCodeCLIStatus.isKnownMissing { return "Needs Claude CLI" }
        if !hasSecret { return "Needs API key" }
        if !config.isValid { return "Incomplete" }
        if let result = compatibleBackendLastTestResult[id] {
            return result.isSuccess ? "Active · Tested" : "Test failed"
        }
        if compatibleBackendIsActive(id) { return "Ready" }
        return "Not Configured"
    }

    func canTestCompatibleBackend(_ id: ClaudeCodeCompatibleBackendID) -> Bool {
        let config = compatibleBackendConfig(for: id)
        return config.isEnabled && config.isValid && compatibleBackendHasSecret(id)
    }

    @discardableResult
    func testCompatibleBackendConnection(_ id: ClaudeCodeCompatibleBackendID) async -> ClaudeCompatibleBackendTestResult {
        guard canTestCompatibleBackend(id) else {
            let result: ClaudeCompatibleBackendTestResult = if claudeCodeCLIStatus.isKnownMissing {
                .binaryMissing(message: currentClaudeCodeBinaryUnavailableMessage)
            } else if !compatibleBackendConfig(for: id).isValid {
                .failed(message: "Backend configuration is incomplete.")
            } else {
                .failed(message: "Save an API key before testing this backend.")
            }
            compatibleBackendLastTestResult[id] = result
            return result
        }

        let binaryPresent = await refreshClaudeCodeBinaryStatus()
        guard binaryPresent else {
            let result = ClaudeCompatibleBackendTestResult.binaryMissing(message: currentClaudeCodeBinaryUnavailableMessage)
            compatibleBackendLastTestResult[id] = result
            return result
        }

        let provider = ClaudeCodeProvider()
        let start = Date()
        do {
            let ok = try await provider.testCompatibleBackendConnection(
                variant: ClaudeCLIAppModelPolicy.runtimeVariant(for: id),
                requestedModel: { ClaudeCLIAppModelPolicy.compatibleBackendTestRequestedModel(for: id) },
                timeout: 30
            )
            await provider.dispose()
            let elapsed = max(1, Int(Date().timeIntervalSince(start) * 1000))
            let result: ClaudeCompatibleBackendTestResult = ok
                ? .success(responseTimeMilliseconds: elapsed)
                : .failed(message: "Backend test returned an empty response.")
            compatibleBackendLastTestResult[id] = result
            return result
        } catch {
            await provider.dispose()
            let result = Self.compatibleBackendTestResult(from: error)
            compatibleBackendLastTestResult[id] = result
            if case let .binaryMissing(message) = result {
                let previousStatus = claudeCodeCLIStatus
                claudeCodeCLIStatus = .binaryMissing(message: message)
                notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
            }
            return result
        }
    }

    private func invalidateCompatibleBackendTestResult(for id: ClaudeCodeCompatibleBackendID) {
        compatibleBackendLastTestResult[id] = nil
    }

    private var currentClaudeCodeBinaryUnavailableMessage: String {
        if case let .binaryMissing(message) = claudeCodeCLIStatus {
            return message
        }
        return "Claude Code CLI isn't installed or isn't on PATH."
    }

    private static func claudeCodeBinaryUnavailableMessage(from result: CLIProcessRunner.Result) -> String {
        if result.timedOut {
            return "Claude Code CLI did not respond to `claude --version` before the timeout. Check that the installed `claude` command can run from Terminal."
        }
        let stderr = String(data: result.stderr.prefix(800), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stdout = String(data: result.stdout.prefix(800), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = stderr.isEmpty ? stdout : stderr
        guard !detail.isEmpty else {
            return "Claude Code CLI exited with status \(result.status) while running `claude --version`. Check that the installed `claude` command is runnable."
        }
        return "Claude Code CLI is installed but could not run `claude --version` (exit \(result.status)): \(detail)"
    }

    private static func claudeCodeBinaryUnavailableMessage(from error: Error) -> String {
        if let runnerError = error as? CLIProcessRunnerError {
            switch runnerError {
            case .commandNotFound:
                return "Claude Code CLI isn't installed or isn't on PATH."
            case let .spawnFailed(message):
                return "Claude Code CLI couldn't be launched: \(message)"
            case let .waitFailed(message):
                return "Claude Code CLI couldn't be verified: \(message)"
            case .inputEncodingFailed, .inputWriteFailed:
                return "Claude Code CLI couldn't be verified. Check that the installed `claude` command is runnable."
            }
        }
        let message = friendlyClaudeCodeErrorMessage(error)
        let lower = message.lowercased()
        if lower.contains("permission denied") {
            return "Permission denied while launching Claude Code CLI. Ensure the `claude` executable is runnable."
        }
        if lower.contains("no such file or directory") || lower.contains("command not found") || lower.contains("not installed") || lower.contains("not in path") {
            return "Claude Code CLI isn't installed or isn't on PATH."
        }
        return "Claude Code CLI couldn't be verified: \(message)"
    }

    private static func compatibleBackendTestResult(from error: Error) -> ClaudeCompatibleBackendTestResult {
        let message = friendlyClaudeCodeErrorMessage(error)
        let lower = message.lowercased()
        if errorLooksLikeClaudeCodeBinaryMissing(error) || lower.contains("not installed") || lower.contains("not in path") {
            return .binaryMissing(message: claudeCodeBinaryUnavailableMessage(from: error))
        }
        if lower.contains("401") || lower.contains("403") || lower.contains("unauthorized") || lower.contains("forbidden") || lower.contains("invalid api key") || lower.contains("authentication") || lower.contains("auth") {
            return .backendAuthRejected(message: "Backend rejected the API key. Check the key and auth header style.")
        }
        if lower.contains("404") || lower.contains("not found") || lower.contains("model") && lower.contains("missing") || lower.contains("model_not_found") {
            return .modelNotFound(message: "Backend could not find the configured model. Check the slot mapping or backend model settings.")
        }
        if lower.contains("network") || lower.contains("timed out") || lower.contains("timeout") || lower.contains("cannot connect") || lower.contains("cannot find host") || lower.contains("econnreset") || lower.contains("unreachable") {
            return .networkError(message: "Network error while reaching backend: \(message)")
        }
        return .failed(message: message)
    }

    private static func errorLooksLikeClaudeCodeBinaryMissing(_ error: Error) -> Bool {
        if let runnerError = error as? CLIProcessRunnerError,
           case .commandNotFound = runnerError
        {
            return true
        }
        let message = friendlyClaudeCodeErrorMessage(error).lowercased()
        return message.contains("command not found")
            || message.contains("no such file or directory")
            || message.contains("not installed")
            || message.contains("not in path")
            || message.contains("permission denied")
            || message.contains("not executable")
            || message.contains("couldn't be launched")
            || message.contains("could not be launched")
    }

    private static func friendlyClaudeCodeErrorMessage(_ error: Error) -> String {
        if let providerError = error as? AIProviderError {
            switch providerError {
            case let .invalidConfiguration(detail), let .invalidResponse(detail):
                return detail
            case let .apiError(source):
                return source?.localizedDescription ?? providerError.localizedDescription
            default:
                return providerError.localizedDescription
            }
        }
        return error.localizedDescription
    }

    /// Persists a Claude Code-compatible backend config and refreshes availability only if
    /// the active/enabled/valid state or model behavior actually changed. Text-field edits
    /// (display name, slot-mapping IDs) are persisted without queueing a Claude-family
    /// model refresh on every keystroke.
    ///
    /// - Parameter config: The new config to persist (display name, base URL, auth, model behavior).
    @MainActor
    func saveCompatibleBackendConfig(_ config: ClaudeCodeCompatibleBackendConfig) {
        let previousAvailability = isClaudeFamilyModelProviderAvailable
        invalidateCompatibleBackendTestResult(for: config.id)
        let previous = compatibleBackendConfig(for: config.id)
        let wasActive = compatibleBackendIsActive(config.id)
        compatibleBackendStore.saveConfig(config)
        let latest = compatibleBackendStore.config(for: config.id)
        compatibleBackendConfigs[config.id] = latest
        let isActive = compatibleBackendIsActive(config.id)
        // Only refresh availability when the material state changed: enable toggle,
        // validity of base URL / slot mapping, or switching between no-model and slot mapping.
        let materialStateChanged = wasActive != isActive
            || previous.isEnabled != latest.isEnabled
            || previous.isValid != latest.isValid
            || modelBehaviorKind(previous.modelBehavior) != modelBehaviorKind(latest.modelBehavior)
        if materialStateChanged {
            refreshAgentAvailability()
            queueClaudeFamilyModelAvailabilityRefreshIfNeeded(previousAvailability: previousAvailability)
        }
    }

    private func modelBehaviorKind(_ behavior: ClaudeCodeCompatibleBackendConfig.ModelBehavior) -> String {
        switch behavior {
        case .noModel: "noModel"
        case .claudeSlotMapping: "claudeSlotMapping"
        }
    }

    /// Persists a Claude Code-compatible backend secret. For `.glmZAI` this shares the
    /// `AIProviderType.zAI` key so Z.ai API Provider and GLM stay in sync.
    @MainActor
    func saveCompatibleBackendSecret(
        _ secret: String,
        for id: ClaudeCodeCompatibleBackendID
    ) async throws {
        let previousAvailability = isClaudeFamilyModelProviderAvailable
        invalidateCompatibleBackendTestResult(for: id)
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if id == .glmZAI {
            // Share the existing Z.ai API Provider key.
            try await keyManager.saveAPIKey(trimmed, for: .zAI)
            zaiApiKey = trimmed
            hasStoredZAIKey = !trimmed.isEmpty
            isZaiKeyValid = hasStoredZAIKey
            availableZAIModels = hasStoredZAIKey ? defaultZAIModels : []
            refreshClaudeCodeGLMAvailability()
            await updateAvailableModels()
        } else {
            try await compatibleBackendStore.saveSecret(trimmed, for: id)
            compatibleBackendSecretPresence[id] = !trimmed.isEmpty
            refreshAgentAvailability()
            await refreshClaudeFamilyModelAvailabilityIfNeeded(previousAvailability: previousAvailability)
        }
    }

    /// Deletes the stored secret for a Claude Code-compatible backend. For `.glmZAI`
    /// this clears the shared Z.ai API Provider key.
    @MainActor
    func deleteCompatibleBackendSecret(
        for id: ClaudeCodeCompatibleBackendID
    ) async throws {
        let previousAvailability = isClaudeFamilyModelProviderAvailable
        invalidateCompatibleBackendTestResult(for: id)
        if id == .glmZAI {
            try await keyManager.deleteAPIKey(for: .zAI)
            hasStoredZAIKey = false
            zaiApiKey = ""
            isZaiKeyValid = false
            availableZAIModels = []
            refreshClaudeCodeGLMAvailability()
            zaiCustomModel = ""
            UserDefaults.standard.removeObject(forKey: "customModelZAI")
            await updateAvailableModels()
            resetPreferredModelIfNeeded(for: .zAI)
        } else {
            try await compatibleBackendStore.deleteSecret(for: id)
            compatibleBackendSecretPresence[id] = false
            refreshAgentAvailability()
            await refreshClaudeFamilyModelAvailabilityIfNeeded(previousAvailability: previousAvailability)
        }
    }

    /// Resets a Claude Code-compatible backend config to its preset defaults.
    /// Secrets are left untouched; use `deleteCompatibleBackendSecret(for:)` for those.
    @MainActor
    func resetCompatibleBackendPreset(_ id: ClaudeCodeCompatibleBackendID) {
        let previousAvailability = isClaudeFamilyModelProviderAvailable
        invalidateCompatibleBackendTestResult(for: id)
        compatibleBackendStore.resetConfig(for: id)
        compatibleBackendConfigs[id] = compatibleBackendStore.config(for: id)
        refreshAgentAvailability()
        queueClaudeFamilyModelAvailabilityRefreshIfNeeded(previousAvailability: previousAvailability)
    }

    /// Whether the given backend has an API key stored (for Z.ai/GLM this is the shared key).
    func compatibleBackendHasSecret(_ id: ClaudeCodeCompatibleBackendID) -> Bool {
        compatibleBackendSecretPresence[id] ?? false
    }

    /// Whether a backend should be considered active in Agent Mode pickers.
    ///
    /// Active = enabled, valid config, secret present (or shared Z.ai key), and configured mirror flag set.
    func compatibleBackendIsActive(_ id: ClaudeCodeCompatibleBackendID) -> Bool {
        guard !claudeCodeCLIStatus.isKnownMissing else { return false }
        let config = compatibleBackendConfig(for: id)
        guard config.isEnabled, config.isValid else { return false }
        guard compatibleBackendHasSecret(id) else { return false }
        // .glmZAI uses the legacy `ClaudeCodeGLMZAIConfigured` mirror through ZAI flow.
        return compatibleBackendStore.isConfigured(id)
    }

    private func notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus _: ClaudeCodeCLIStatus) {
        refreshAgentAvailability()
    }

    private func queueClaudeFamilyModelAvailabilityRefreshIfNeeded(previousAvailability: Bool) {
        guard previousAvailability != isClaudeFamilyModelProviderAvailable else { return }
        Task { await self.updateAvailableModels() }
    }

    private func refreshClaudeFamilyModelAvailabilityIfNeeded(previousAvailability: Bool) async {
        guard previousAvailability != isClaudeFamilyModelProviderAvailable else { return }
        await updateAvailableModels()
    }

    let aiQueriesService: AIQueriesService
    private let keyManager: KeyManager
    private let cursorModelPollingService: CursorACPModelPollingService
    private let antigravityRuntimeInstalledProvider: (@MainActor () -> Bool)?
    private let antigravityCLIInstalledProvider: (@MainActor () -> Bool)?
    private let devinRuntimeInstalledProvider: (@MainActor () -> Bool)?
    private let codexModelPollingService: CodexModelPollingService
    private let codexManagedAuthRecovery: any CodexManagedAuthRecovering
    private let codexSessionFence: CodexManagedSessionFence
    private let codexExecutablePreflight: @MainActor @Sendable (CLIProcessLogCollector?) async -> CodexProviderHelpers.CodexExecutableResolution
    private let storedDataLoadBoundary: (@MainActor @Sendable () async -> Void)?
    private let contextBuilderProviderValidationWillBegin: (@MainActor @Sendable () async -> Void)?
    private var hasPreparedForWindowClose = false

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
    private var windowCloseRequested = false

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

    @MainActor
    private func loadNonSecretStoredData() {
        includeDefaultOpenRouterModels = UserDefaults.standard.bool(forKey: "includeDefaultOpenRouterModels")
        openRouterConfig = ProviderConfigurationManager.shared.getOpenRouterConfiguration()

        let storedCustomModels = UserDefaults.standard.stringArray(forKey: "CustomOpenRouterModels") ?? []
        customOpenRouterModels = storedCustomModels
        let prefix = "openrouter_custom_"
        validOpenRouterModels = Set(
            storedCustomModels.map { model in
                model.hasPrefix(prefix) ? String(model.dropFirst(prefix.count)) : model
            }
        )

        let storedLocalModels = UserDefaults.standard.stringArray(forKey: "OllamaLocalModels") ?? []
        availableLocalModels = storedLocalModels
        isOllamaModelValid = !storedLocalModels.isEmpty

        isClaudeCodeConnected = UserDefaults.standard.bool(forKey: "ClaudeCodeConnected")
        if isClaudeCodeConnected {
            claudeCodeCLIStatus = .binaryPresent
        }
        isCodexConnected = UserDefaults.standard.bool(forKey: "CodexCLIConnected")
        isOpenCodeConnected = UserDefaults.standard.bool(forKey: "OpenCodeCLIConnected")

        if let customConfig = try? CustomProviderConfiguration.load() {
            if let version = customConfig.apiVersion, !version.isEmpty {
                customProviderURL = "\(customConfig.url)/\(version)"
            } else {
                customProviderURL = customConfig.url
            }
            customProviderHTTPConsentEndpoint = customConfig.httpCredentialConsentEndpoint
            availableCustomModels = Array(customConfig.enabledModels).sorted()
            customEnabledModelSet = customConfig.enabledModels
            customProviderMaxTokensString = String(customConfig.maxTokens ?? 8192)
            customProviderIncludeContentType = customConfig.includeContentTypeHeader
            isCustomProviderValid = true
        } else {
            customProviderURL = ""
            availableCustomModels = []
            customEnabledModelSet = []
            customProviderMaxTokensString = "8192"
            isCustomProviderValid = false
        }
        customProviderUserModel = UserDefaults.standard.string(forKey: "customProviderUserModel") ?? ""
    }

    @MainActor
    func loadStoredData(
        accessMode: KeychainAccessMode = .nonInteractive(reason: .bulkSettingsLoad)
    ) async {
        await loadAllKeys(accessMode: accessMode) // returns immediately; fetch tasks run in background
        guard !Task.isCancelled, !hasPreparedForWindowClose else {
            isLoadingStoredData = false
            return
        }
        hasLoadedStoredData = true
        isLoadingStoredData = false
    }

    /// Loads stored data and calls the completion handler after models are fully updated
    @MainActor
    func loadStoredData(
        accessMode: KeychainAccessMode = .nonInteractive(reason: .bulkSettingsLoad),
        _ completion: @escaping () -> Void
    ) async {
        await loadAllKeys(accessMode: accessMode)
        guard !Task.isCancelled, !hasPreparedForWindowClose else {
            isLoadingStoredData = false
            return
        }
        hasLoadedStoredData = true
        isLoadingStoredData = false
        completion() // fires while background fetches still run
    }

    @MainActor
    func loadStoredDataIfNeeded(
        accessMode: KeychainAccessMode = .nonInteractive(reason: .bulkSettingsLoad)
    ) async {
        guard !Task.isCancelled,
              !hasPreparedForWindowClose,
              !hasLoadedStoredData,
              !isLoadingStoredData
        else { return }
        isLoadingStoredData = true
        await loadStoredData(accessMode: accessMode)
    }

    /// Revalidates persisted CLI connection hints once per view-model lifetime. Startup uses
    /// bounded, non-generation checks and the shared single-flight ACP pollers, so restoration
    /// cannot reject a saved dynamic model before discovery has had a chance to run.
    @MainActor
    func validateCachedContextBuilderProvidersIfNeeded() async {
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
        if isContextBuilderProviderValidationComplete { return }
        if let contextBuilderProviderValidationTask {
            await contextBuilderProviderValidationTask.value
            return
        }

        // Load persisted ACP catalogs before any provider result can trigger restoration.
        // A live refresh may legitimately omit dynamic metadata, especially for Cursor.
        await AgentModelCatalogRuntime.shared.acpRegistry.warmStandardStoreIfNeeded()
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
        if isContextBuilderProviderValidationComplete { return }
        if let contextBuilderProviderValidationTask {
            await contextBuilderProviderValidationTask.value
            return
        }
        await contextBuilderProviderValidationWillBegin?()
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }

        let shouldValidateClaude = isClaudeCodeConnected
        let shouldValidateClaudeBinary = hasActiveClaudeCompatibleBackend
        let shouldValidateCodex = isCodexConnected
        let codexPublicationToken = codexSessionFence.capturePublicationToken()
        let shouldValidateOpenCode = isOpenCodeConnected
        let shouldValidateCursor = isCursorConnected
        let shouldValidateGrokBuild = isGrokBuildConnected

        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, !hasPreparedForWindowClose else { return }

            async let claudeReady = probeCachedClaudeCodeConnection(
                ifNeeded: shouldValidateClaude,
                verifyBinaryForCompatibleBackends: shouldValidateClaudeBinary
            )
            async let codexReady = probeCachedCodexConnection(ifNeeded: shouldValidateCodex)
            async let openCodeReady = probeCachedOpenCodeConnection(ifNeeded: shouldValidateOpenCode)
            async let cursorReady = probeCachedCursorConnection(ifNeeded: shouldValidateCursor)
            async let grokBuildReady = probeCachedGrokBuildConnection(ifNeeded: shouldValidateGrokBuild)
            let readiness = await (claudeReady, codexReady, openCodeReady, cursorReady, grokBuildReady)
            guard !Task.isCancelled, !hasPreparedForWindowClose else { return }

            applyContextBuilderProviderValidationResult(readiness.0, provider: .claudeCode)
            let codexPublicationAllowed = codexSessionFence.allowsAuthenticationPublication(codexPublicationToken)
            applyContextBuilderProviderValidationResult(
                codexPublicationAllowed && readiness.1,
                provider: .codexExec
            )
            applyContextBuilderProviderValidationResult(readiness.2, provider: .openCode)
            applyContextBuilderProviderValidationResult(readiness.3, provider: .cursor)
            applyContextBuilderProviderValidationResult(readiness.4, provider: .grokBuild)
            if codexPublicationAllowed,
               isCodexConnected,
               isVerifiedContextBuilderProvider(.codexExec)
            {
                startCodexModelsSubscriptionIfNeeded()
            }
            isContextBuilderProviderValidationComplete = true
            contextBuilderProviderValidationTask = nil
        }
        contextBuilderProviderValidationTask = task
        await task.value
    }

    private func probeCachedClaudeCodeConnection(
        ifNeeded: Bool,
        verifyBinaryForCompatibleBackends: Bool
    ) async -> Bool {
        guard ifNeeded || verifyBinaryForCompatibleBackends else { return false }
        guard ifNeeded else {
            _ = await refreshClaudeCodeBinaryStatus(timeout: 10, forceProbe: true)
            return false
        }

        var config = CLIProcessConfiguration(
            shellLookupMode: .fallbackOnly,
            captureStdoutTailBytes: 8 * 1024,
            captureStderrTailBytes: 8 * 1024
        )
        config.ensureAdditionalPaths(CLIPathHints.claudeCode)
        let runner = CLIProcessRunner(config: config)
        do {
            let result = try await runner.run(
                args: ["auth", "status", "--json"],
                stdin: nil,
                outputMode: .none,
                timeout: 10
            )
            await runner.cancelAll()

            if !result.timedOut,
               let object = try? JSONSerialization.jsonObject(with: result.stdout),
               let payload = object as? [String: Any],
               let loggedIn = payload["loggedIn"] as? Bool
            {
                let previousStatus = claudeCodeCLIStatus
                claudeCodeCLIStatus = .binaryPresent
                notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
                return loggedIn
            }

            let diagnostic = String(data: result.stderr + result.stdout, encoding: .utf8)?.lowercased() ?? ""
            if diagnostic.contains("unknown command") || diagnostic.contains("unknown option") {
                return await refreshClaudeCodeBinaryStatus(timeout: 10, forceProbe: true)
            }
            return false
        } catch {
            await runner.cancelAll()
            _ = await refreshClaudeCodeBinaryStatus(timeout: 10, forceProbe: true)
            return false
        }
    }

    private func probeCachedCodexConnection(ifNeeded: Bool) async -> Bool {
        guard ifNeeded else { return false }
        let publicationToken = codexSessionFence.capturePublicationToken()
        let refreshResult = await codexManagedAuthRecovery.refreshManagedAccount()
        guard codexSessionFence.allowsAuthenticationPublication(publicationToken) else { return false }
        switch refreshResult {
        case let .recovered(account):
            managedCodexAccount = account
            return true
        case .requiresUserLogin:
            managedCodexAccount = nil
            return false
        case .temporarilyUnavailable, .executableUnavailable:
            // A transport or runtime failure says nothing about the saved connection.
            return false
        }
    }

    private func probeCachedOpenCodeConnection(ifNeeded: Bool) async -> Bool {
        guard ifNeeded else { return false }
        if let latest = await OpenCodeACPModelPollingService.shared.latestSnapshot(),
           latest.isLiveDiscovery
        {
            return true
        }
        let service = OpenCodeACPModelPollingService.shared
        let outcome = await service.refreshNow(workspacePath: nil)
        if outcome == .noModelsAdvertised {
            // Preserve the prior Boolean contract: empty discovery verified the connection only
            // when a usable retained registry snapshot existed.
            return await service.latestSnapshot() != nil
        }
        return outcome == .updated || outcome == .unchanged
    }

    private func probeCachedCursorConnection(ifNeeded: Bool) async -> Bool {
        guard ifNeeded else { return false }
        if let latest = await cursorModelPollingService.latestSnapshot(),
           latest.isLiveDiscovery
        {
            return true
        }
        return await cursorModelPollingService.refreshNow(workspacePath: nil)
    }

    private func probeCachedGrokBuildConnection(ifNeeded: Bool) async -> Bool {
        guard ifNeeded else { return false }
        if let latest = await GrokBuildACPModelPollingService.shared.latestSnapshot(),
           latest.isLiveDiscovery
        {
            return true
        }
        let outcome = await GrokBuildACPModelPollingService.shared.refreshNow(workspacePath: nil)
        // Historically any completed Grok discovery, including readiness-only discovery with
        // no model catalog, verified the connection for preflight.
        return outcome == .updated || outcome == .unchanged || outcome == .noModelsAdvertised
    }

    private func diagnosticReason(for error: Error) -> APIKeychainAccessDiagnostic.Reason {
        guard let keychainError = error as? KeychainService.KeychainError else {
            return .unexpectedError
        }
        switch keychainError {
        case .interactionNotAllowed:
            return .interactionNotAllowed
        case .authenticationFailed:
            return .authenticationFailed
        case .userInteractionCancelled:
            return .userInteractionCancelled
        case .itemNotFound:
            return .keychainError
        case .duplicateItem, .invalidData, .invalidOwnerEdit, .deletionNotConfirmed, .unexpectedStatus:
            return .keychainError
        }
    }

    @MainActor
    private func recordKeychainAccessDiagnostic(provider: AIProviderType, error: Error) {
        let diagnostic = APIKeychainAccessDiagnostic(
            provider: provider,
            operation: .loadAPIKey,
            reason: diagnosticReason(for: error)
        )
        keychainAccessDiagnostics.append(diagnostic)
        apiSettingsViewModelDebugLog("\(diagnostic.message)")
    }

    @MainActor
    private func loadStoredAPIKey(
        for provider: AIProviderType,
        accessMode: KeychainAccessMode,
        currentValue: String = "",
        preserveExistingValueOnFailure: Bool = true
    ) async -> String {
        do {
            return try await keyManager.getAPIKey(for: provider, accessMode: accessMode) ?? ""
        } catch {
            recordKeychainAccessDiagnostic(provider: provider, error: error)
            guard preserveExistingValueOnFailure, !currentValue.isEmpty else { return "" }
            return currentValue
        }
    }

    // MARK: - Stored keys / configuration --------------------------------------------------------------

    @MainActor
    func loadAllKeys(
        accessMode: KeychainAccessMode = .nonInteractive(reason: .bulkSettingsLoad)
    ) async {
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }

        // ── 0. Cancel previous background fetches ───────────────────────────────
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
        codexModelsTask?.cancel()
        codexModelsTask = nil
        openCodeModelsTask?.cancel()
        openCodeModelsTask = nil
        stopCursorModelsSubscription()
        openRouterModelsTask?.cancel()
        openRouterModelsTask = nil
        customModelsTask?.cancel()
        customModelsTask = nil

        keychainAccessDiagnostics.removeAll()
        loadNonSecretStoredData()
        await storedDataLoadBoundary?()
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }

        // ----------------------------------------------------------------
        // 1. Fetch tokens independently so one denied provider does not abort
        //    the rest of the bulk settings load.
        // ----------------------------------------------------------------
        let storedAnthropicKey = await loadStoredAPIKey(
            for: .anthropic,
            accessMode: accessMode,
            currentValue: anthropicApiKey
        )
        let storedOpenAIKey = await loadStoredAPIKey(
            for: .openAI,
            accessMode: accessMode,
            currentValue: openAIApiKey
        )
        let storedOllamaURL = await loadStoredAPIKey(
            for: .ollama,
            accessMode: accessMode,
            currentValue: ollamaURL,
            preserveExistingValueOnFailure: isOllamaURLValid
        )
        let storedOpenRouterKey = await loadStoredAPIKey(
            for: .openRouter,
            accessMode: accessMode,
            currentValue: openRouterApiKey
        )
        let storedGeminiKey = await loadStoredAPIKey(
            for: .gemini,
            accessMode: accessMode,
            currentValue: geminiApiKey
        )
        let storedDeepSeekKey = await loadStoredAPIKey(
            for: .deepseek,
            accessMode: accessMode,
            currentValue: deepSeekApiKey
        )
        let storedFireworksKey = await loadStoredAPIKey(
            for: .fireworks,
            accessMode: accessMode,
            currentValue: fireworksApiKey
        )
        let storedGrokKey = await loadStoredAPIKey(
            for: .grok,
            accessMode: accessMode,
            currentValue: grokApiKey
        )
        let storedGroqKey = await loadStoredAPIKey(
            for: .groq,
            accessMode: accessMode,
            currentValue: groqApiKey
        )
        let storedZAIKey = await loadStoredAPIKey(
            for: .zAI,
            accessMode: accessMode,
            currentValue: zaiApiKey
        )
        let storedCustomProviderKey = await loadStoredAPIKey(
            for: .customProvider,
            accessMode: accessMode,
            currentValue: customProviderApiKey
        )
        let storedAzureConfigJSON = await loadStoredAPIKey(
            for: .azure,
            accessMode: accessMode,
            preserveExistingValueOnFailure: false
        )
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }

        // ----------------------------------------------------------------
        // 2. Restore Azure configuration if it was readable. Denied/noninteractive
        //    reads leave any in-memory Azure fields untouched.
        // ----------------------------------------------------------------
        if !storedAzureConfigJSON.isEmpty,
           let data = storedAzureConfigJSON.data(using: .utf8),
           let config = try? JSONDecoder().decode(AzureOpenAIConfiguration.self, from: data)
        {
            azureBaseURL = config.baseURL.absoluteString
            azureHTTPConsentEndpoint = config.httpCredentialConsentEndpoint
            azureApiKey = config.apiKey
            azureApiVersion = config.apiVersion
            availableAzureModels = AzureOpenAIProvider.mergedWithDefaultDescriptors(config.models)
            isAzureKeyValid = !config.apiKey.isEmpty
            if !config.models.isEmpty {
                let selectionExists = config.models.contains { $0.id == azureCustomModel }
                if !selectionExists {
                    azureCustomModel = ""
                    UserDefaults.standard.removeObject(forKey: "customModelAzure")
                }
            }
            Task {
                await self.updateAzureModels()
            }
        }

        // ----------------------------------------------------------------
        // 3. Push fetched values into @Published state
        // ----------------------------------------------------------------
        anthropicApiKey = storedAnthropicKey
        isAnthropicKeyValid = !storedAnthropicKey.isEmpty

        openAIApiKey = storedOpenAIKey
        isOpenAIKeyValid = !storedOpenAIKey.isEmpty

        ollamaURL = storedOllamaURL.isEmpty ? "http://localhost:11434" : storedOllamaURL
        isOllamaURLValid = !storedOllamaURL.isEmpty

        openRouterApiKey = storedOpenRouterKey
        isOpenRouterKeyValid = !storedOpenRouterKey.isEmpty

        geminiApiKey = storedGeminiKey
        isGeminiKeyValid = !storedGeminiKey.isEmpty

        deepSeekApiKey = storedDeepSeekKey
        isDeepSeekKeyValid = !storedDeepSeekKey.isEmpty

        fireworksApiKey = storedFireworksKey
        isFireworksKeyValid = !storedFireworksKey.isEmpty

        grokApiKey = storedGrokKey
        isGrokKeyValid = !storedGrokKey.isEmpty

        groqApiKey = storedGroqKey
        isGroqKeyValid = !storedGroqKey.isEmpty

        hasStoredZAIKey = !storedZAIKey.isEmpty
        zaiApiKey = storedZAIKey
        isZaiKeyValid = hasStoredZAIKey
        availableZAIModels = isZaiKeyValid ? defaultZAIModels : []
        refreshClaudeCodeGLMAvailability()

        customProviderApiKey = storedCustomProviderKey

        // ----------------------------------------------------------------
        // 4. Fire-and-forget model-catalogue fetches (always refresh)
        // ----------------------------------------------------------------
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
        if isOpenAIKeyValid { openAIModelsTask = Task { await self.updateOpenAIModels() } }
        if isDeepSeekKeyValid { deepSeekModelsTask = Task { await self.updateDeepSeekModels() } }
        if isFireworksKeyValid { fireworksModelsTask = Task { await self.updateFireworksModels() } }
        if isGrokKeyValid { grokModelsTask = Task { await self.updateGrokModels() } }
        if isGroqKeyValid { groqModelsTask = Task { await self.updateGroqModels() } }
        if isCodexConnected, isVerifiedContextBuilderProvider(.codexExec) {
            startCodexModelsSubscriptionIfNeeded()
        } else {
            stopCodexModelsSubscription()
        }
        if isOpenCodeConnected { startOpenCodeModelsSubscriptionIfNeeded(workspacePath: nil) } else { stopOpenCodeModelsSubscription(clearModels: true) }
        if isCursorConnected { startCursorModelsSubscriptionIfNeeded(workspacePath: nil) } else { stopCursorModelsSubscription(clearModels: true) }
        if isGrokBuildConnected { startGrokBuildModelsSubscriptionIfNeeded(workspacePath: nil) } else { stopGrokBuildModelsSubscription(clearModels: true) }
        startAntigravityModelsSubscriptionIfNeeded()
        if isOpenRouterKeyValid { openRouterModelsTask = Task { await self.fetchOpenRouterModels() } }
        if isCustomProviderValid { customModelsTask = Task { await self.fetchCustomModels() } }

        // ----------------------------------------------------------------
        // 5. Build initial UI list from whatever caches we already have
        // ----------------------------------------------------------------
        await updateAvailableModels()
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }

        // ----------------------------------------------------------------
        // 6. Load Claude Code-compatible backend state (GLM/Kimi/Custom)
        // ----------------------------------------------------------------
        await loadCompatibleBackendState(accessMode: .nonInteractive(reason: .backgroundAvailabilityCheck))
    }

    /// Methods to save custom models explicitly
    func saveOpenAICustomModel() {
        let trimmedModel = openAICustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customModelOpenAI")
        } else {
            UserDefaults.standard.set(trimmedModel, forKey: "customModelOpenAI")
        }
        Task {
            await updateAvailableModels()
        }
    }

    func saveOpenAIServiceTier() {
        UserDefaults.standard.set(openAIServiceTier, forKey: "openAIServiceTier")
    }

    func saveOpenAIShowServiceTierVariants() {
        Self.persistOpenAIShowServiceTierVariants(openAIShowServiceTierVariants)

        Task {
            await updateAvailableModels()
        }
    }

    @MainActor
    static func persistOpenAIShowServiceTierVariants(
        _ enabled: Bool,
        defaults: UserDefaults = .standard,
        normalizeDisabledVariants: @MainActor () -> Void = {
            GlobalSettingsStore.shared.normalizeDisabledOpenAIServiceTierVariants()
        }
    ) {
        let wasEnabled = defaults.bool(forKey: "openAIShowServiceTierVariants")
        defaults.set(enabled, forKey: "openAIShowServiceTierVariants")

        // Install the parsing policy before synchronous Agent Models notifications fire.
        if wasEnabled, !enabled {
            normalizeDisabledVariants()
        }
    }

    func saveAnthropicCustomModel() {
        let trimmedModel = anthropicCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customModelAnthropic")
        } else {
            UserDefaults.standard.set(trimmedModel, forKey: "customModelAnthropic")
        }
        Task {
            await updateAvailableModels()
        }
    }

    func saveAzureCustomModel() {
        let trimmedModel = azureCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            azureCustomModel = ""
            UserDefaults.standard.removeObject(forKey: "customModelAzure")
        } else {
            azureCustomModel = trimmedModel
            UserDefaults.standard.set(trimmedModel, forKey: "customModelAzure")
        }
        Task {
            await updateAvailableModels()
        }
    }

    func saveGeminiCustomModel() {
        let trimmedModel = geminiCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customModelGemini")
        } else {
            UserDefaults.standard.set(trimmedModel, forKey: "customModelGemini")
        }
        Task {
            await updateAvailableModels()
        }
    }

    func saveDeepSeekCustomModel() {
        let trimmedModel = deepSeekCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customModelDeepSeek")
        } else {
            UserDefaults.standard.set(trimmedModel, forKey: "customModelDeepSeek")
        }
        Task {
            await updateAvailableModels()
        }
    }

    func saveFireworksCustomModel() {
        let trimmedModel = fireworksCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customModelFireworks")
        } else {
            UserDefaults.standard.set(trimmedModel, forKey: "customModelFireworks")
        }
        Task {
            await updateAvailableModels()
        }
    }

    func saveGrokCustomModel() {
        let trimmedModel = grokCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customModelGrok")
        } else {
            UserDefaults.standard.set(trimmedModel, forKey: "customModelGrok")
        }
        Task {
            await updateAvailableModels()
        }
    }

    func saveGroqCustomModel() {
        let trimmedModel = groqCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customModelGroq")
        } else {
            UserDefaults.standard.set(trimmedModel, forKey: "customModelGroq")
        }
        Task {
            await updateAvailableModels()
        }
    }

    func saveZaiCustomModel() {
        let trimmedModel = zaiCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customModelZAI")
        } else {
            UserDefaults.standard.set(trimmedModel, forKey: "customModelZAI")
        }
        Task {
            await updateAvailableModels()
        }
    }

    @MainActor
    private var shouldUseResponsesRoutingForOpenAICustomModel: Bool {
        let trimmedBaseURL = openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBaseURL.isEmpty else { return true }
        guard let host = OpenAIURLHelper.splitBaseURLAndVersion(trimmedBaseURL).base?.host?.lowercased() else {
            return false
        }
        return host == "api.openai.com" || host.hasSuffix(".openai.com")
    }

    func testAntigravityConnection() async {
        guard !isTestingAntigravity else { return }
        isTestingAntigravity = true
        defer { isTestingAntigravity = false }
        await refreshDirectCLIProviderConnectionState()
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
        guard isAntigravityRuntimeInstalled else {
            antigravityError = "Install the Antigravity CLI, then run agy to sign in with Google."
            return
        }
        antigravityError = nil
        let outcome = await AntigravityACPModelPollingService.shared.refreshNow(workspacePath: nil)
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
        switch outcome {
        case .cancelled:
            return
        case .connected:
            isAntigravityConnected = true
            startAntigravityModelsSubscriptionIfNeeded()
        case .noModels, .signInRequired, .failed:
            isAntigravityConnected = false
            antigravityError = outcome.connectionError
        }
        refreshDirectConnectedCLIProviders()
        await updateAvailableModels()
    }

    private func startAntigravityModelsSubscriptionIfNeeded() {
        // The managed legacy runtime can launch OAuth in a browser. Poll it only after
        // the user connects or opens an Agent Mode session.
        guard isAntigravityCLIInstalled,
              AntigravityRuntimeManager.installedRuntimeSync() == nil,
              antigravityModelsTask == nil
        else { return }
        antigravityModelsTask = Task { [weak self] in
            let snapshots = await AntigravityACPModelPollingService.shared.subscribe(workspacePath: nil)
            for await snapshot in snapshots {
                guard let self, !Task.isCancelled, !hasPreparedForWindowClose else { return }
                if snapshot.isLiveDiscovery {
                    isAntigravityConnected = true
                    antigravityError = nil
                    refreshDirectConnectedCLIProviders()
                }
                await updateAvailableModels()
            }
        }
    }

    func refreshDevinModels(force: Bool = false) {
        guard !hasPreparedForWindowClose, devinModelsTask == nil else { return }
        isDiscoveringDevinModels = true
        devinModelDiscoveryMessage = nil
        devinModelsTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await DevinModelDiscoveryService.shared.discoverIfNeeded(force: force)
            guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
            isDiscoveringDevinModels = false
            switch outcome {
            case .notInstalled:
                devinModelDiscoveryMessage = "Devin CLI is not installed."
            case let .discovered(modelCount):
                devinModelDiscoveryMessage = "\(modelCount) models advertised by Devin."
            case .noModelsAdvertised:
                devinModelDiscoveryMessage = "Devin ACP advertised no selectable models."
            case let .failed(message):
                devinModelDiscoveryMessage = "Model discovery failed: \(message)"
            case .cancelled:
                devinModelDiscoveryMessage = nil
            }
            refreshAgentAvailability()
            await updateAvailableModels()
            devinModelsTask = nil
        }
    }

    func updateAvailableModels() async {
        let rebuilt = await refreshCLIAvailability()
        guard !rebuilt, !Task.isCancelled, !hasPreparedForWindowClose else { return }
        rebuildAvailableModels()
    }

    private func rebuildAvailableModels() {
        var modelSet = Set<AIModel>()

        // ── Key-/token-based providers ─────────────────────────────────────────
        if isAnthropicKeyValid {
            modelSet.formUnion(AIModel.modelsForProvider(.anthropic))
            if !anthropicCustomModel.isEmpty {
                modelSet.insert(.anthropicCustom(name: anthropicCustomModel))
            }
        }

        if isOpenAIKeyValid {
            modelSet.formUnion(AIModel.modelsForProvider(.openAI))
            if !openAICustomModel.isEmpty {
                if shouldUseResponsesRoutingForOpenAICustomModel {
                    modelSet.formUnion(AIModel.openAICustomResponsesVariants(for: openAICustomModel))
                } else {
                    modelSet.insert(.openaiCustom(name: openAICustomModel))
                }
            }

            // Generate service tier variants for OpenAI Responses API models when enabled
            if openAIShowServiceTierVariants {
                let baseOpenAIModels = modelSet.filter {
                    $0.providerType == .openAI &&
                        $0.usesResponsesAPI &&
                        !$0.isOpenAIServiceTierVariant
                }
                for base in baseOpenAIModels {
                    modelSet.insert(.openAIServiceTierVariant(base: base, tier: "default"))
                    modelSet.insert(.openAIServiceTierVariant(base: base, tier: "flex"))
                    modelSet.insert(.openAIServiceTierVariant(base: base, tier: "priority"))
                }
            }
        }

        if isGeminiKeyValid {
            modelSet.formUnion(AIModel.modelsForProvider(.gemini))
            if !geminiCustomModel.isEmpty {
                modelSet.insert(.geminiCustom(name: geminiCustomModel))
            }
        }

        if isDeepSeekKeyValid {
            modelSet.formUnion(AIModel.modelsForProvider(.deepseek))
            if !deepSeekCustomModel.isEmpty {
                modelSet.insert(.deepseekCustom(name: deepSeekCustomModel))
            }
        }

        if isFireworksKeyValid {
            modelSet.formUnion(AIModel.modelsForProvider(.fireworks))
            if !fireworksCustomModel.isEmpty {
                modelSet.insert(.fireworksCustom(name: fireworksCustomModel))
            }
        }

        if isGrokKeyValid {
            modelSet.formUnion(AIModel.modelsForProvider(.grok))
            if !grokCustomModel.isEmpty {
                modelSet.insert(.grokCustom(name: grokCustomModel))
            }
        }

        if isGroqKeyValid {
            modelSet.formUnion(AIModel.modelsForProvider(.groq))
            if !groqCustomModel.isEmpty {
                modelSet.insert(.groqCustom(name: groqCustomModel))
            }
        }

        if isZaiKeyValid {
            modelSet.formUnion(AIModel.modelsForProvider(.zAI))
            if !zaiCustomModel.isEmpty {
                modelSet.insert(.zaiCustom(name: zaiCustomModel))
            }
        }

        if isAzureKeyValid {
            let trimmedSelection = azureCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let prioritizedDescriptors = AzureOpenAIProvider.prioritizedDeployments(from: availableAzureModels)
            for descriptor in prioritizedDescriptors {
                modelSet.insert(.azureCustom(name: descriptor.id))
            }
            if !trimmedSelection.isEmpty {
                modelSet.insert(.azureCustom(name: trimmedSelection))
            }
        }

        if isOpenRouterKeyValid {
            if includeDefaultOpenRouterModels {
                modelSet.formUnion(AIModel.modelsForProvider(.openRouter))
            }
            modelSet.formUnion(validOpenRouterModels.map { .openrouterCustom(name: $0) })
        }

        // ── Claude Code provider ────────────────────────────────
        if isClaudeCodeConnected {
            modelSet.formUnion(AIModel.modelsForProvider(.claudeCode))
        }
        for backendID in ClaudeCodeCompatibleBackendID.allCases where compatibleBackendIsActive(backendID) {
            modelSet.formUnion(ClaudeCodeAIModelCatalog.compatibleBackendModelsForPicker(backendID))
        }

        if isCodexConnected {
            modelSet.formUnion(AIModel.modelsForProvider(.codex))
        }

        if isOpenCodeConnected {
            modelSet.formUnion(AIModel.modelsForProvider(.openCode))
        }

        if isCursorConnected {
            modelSet.formUnion(AIModel.modelsForProvider(.cursor))
        }

        if isGrokBuildConnected {
            modelSet.formUnion(AIModel.modelsForProvider(.grokBuild))
        }

        if isAntigravityCLIInstalled {
            modelSet.formUnion(AIModel.modelsForProvider(.antigravity))
        }

        if isDevinRuntimeInstalled {
            modelSet.formUnion(AIModel.modelsForProvider(.devin))
        }

        // ── Custom provider (OpenAI compatible) ────────────────────────────────
        if isCustomProviderValid,
           let config = try? CustomProviderConfiguration.load()
        {
            modelSet.formUnion(config.enabledModels.map {
                .customProvider(name: $0, provider: config.name, model: $0)
            })
            if let userModel = config.userPreferredModel, !userModel.isEmpty {
                modelSet.insert(.customProviderUser(name: userModel))
            }
        }

        // ── Local Ollama provider ──────────────────────────────────────────────
        if isOllamaURLValid, isOllamaModelValid {
            modelSet.formUnion(AIModel.modelsForProvider(.ollama))
        }

        let groupedByProvider = Dictionary(grouping: modelSet, by: \.providerType)
        let sortedProviders = groupedByProvider.keys.sorted {
            AIProviderType.displayName(for: $0).localizedCaseInsensitiveCompare(AIProviderType.displayName(for: $1)) == .orderedAscending
        }
        availableModels = sortedProviders.flatMap { provider in
            AIModel.sortedForPicker(Array(groupedByProvider[provider] ?? []))
        }
    }

    func updateOllamaModel(_ newModel: String) {
        ollamaModel = newModel
    }

    private func seedPreferredComposeModelIfMissing(_ model: AIModel, reason: String) {
        let settingsStore = GlobalSettingsStore.shared
        let current = settingsStore.preferredComposeModelRaw()?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current?.isEmpty ?? true else { return }
        let planning = settingsStore.planningModelRaw()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if settingsStore.syncChatModelWithOracle(), !planning.isEmpty {
            settingsStore.setPreferredComposeModelRaw(
                planning,
                reason: "\(reason).sync_to_planning",
                honorSync: false
            )
        } else {
            settingsStore.setPreferredComposeModelRaw(
                model.rawValue,
                reason: reason,
                honorSync: false
            )
        }
    }

    private func providerDiagnosticSuffix(_ provider: AIProviderType) -> String {
        switch provider {
        case .anthropic: "anthropic"
        case .openAI: "openai"
        case .gemini: "gemini"
        case .openRouter: "openrouter"
        case .deepseek: "deepseek"
        case .fireworks: "fireworks"
        case .grok: "grok"
        case .groq: "groq"
        case .zAI: "zai"
        case .customProvider: "custom"
        case .azure: "azure"
        case .cursor: "cursor"
        case .grokBuild: "grok_build"
        case .ollama: "ollama"
        case .claudeCode: "claude_code"
        case .codex: "codex"
        case .openCode: "opencode"
        case .antigravity: "antigravity"
        case .devin: "devin"
        }
    }

    func validateAndSaveKey(
        key: String,
        for provider: AIProviderType,
        validationFunc: @escaping () async throws -> Bool
    ) async throws -> Bool {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let isValid = try await validationFunc()
        if isValid {
            try await keyManager.saveAPIKey(trimmedKey, for: provider)

            switch provider {
            case .anthropic:
                anthropicApiKey = trimmedKey
                isAnthropicKeyValid = true
                seedPreferredComposeModelIfMissing(AIModel.claudeSonnet55, reason: "api_settings.validate_key.default_seed.anthropic")
            case .openAI:
                openAIApiKey = trimmedKey
                isOpenAIKeyValid = true
                seedPreferredComposeModelIfMissing(AIModel.gpt6Luna, reason: "api_settings.validate_key.default_seed.openai")
            case .gemini:
                geminiApiKey = trimmedKey
                isGeminiKeyValid = true
                seedPreferredComposeModelIfMissing(AIModel.geminiProLatest, reason: "api_settings.validate_key.default_seed.gemini")
            case .ollama:
                ollamaURL = trimmedKey
                isOllamaURLValid = true
            case .openRouter:
                openRouterApiKey = trimmedKey
                isOpenRouterKeyValid = true
                seedPreferredComposeModelIfMissing(AIModel.openrouterClaudeSonnet55, reason: "api_settings.validate_key.default_seed.openrouter")
            case .azure:
                azureBaseURL = ""
                azureApiKey = ""
                azureApiVersion = "2025-04-01-preview"
                availableAzureModels = []
                isAzureKeyValid = false
            case .customProvider:
                customProviderApiKey = trimmedKey
                isCustomProviderValid = true
            case .deepseek:
                deepSeekApiKey = trimmedKey
                isDeepSeekKeyValid = true
                seedPreferredComposeModelIfMissing(AIModel.deepseekChat, reason: "api_settings.validate_key.default_seed.deepseek")
            case .fireworks:
                fireworksApiKey = trimmedKey
                isFireworksKeyValid = true
                seedPreferredComposeModelIfMissing(AIModel.fireworksDeepseekV3p1Terminus, reason: "api_settings.validate_key.default_seed.fireworks")
            case .grok:
                grokApiKey = trimmedKey
                isGrokKeyValid = true
                seedPreferredComposeModelIfMissing(AIModel.grokCodeFast1, reason: "api_settings.validate_key.default_seed.grok")
            case .groq:
                groqApiKey = trimmedKey
                isGroqKeyValid = true
                seedPreferredComposeModelIfMissing(AIModel.groqKimi, reason: "api_settings.validate_key.default_seed.groq")
            case .zAI:
                invalidateCompatibleBackendTestResult(for: .glmZAI)
                hasStoredZAIKey = true
                zaiApiKey = trimmedKey
                isZaiKeyValid = true
                availableZAIModels = defaultZAIModels
                refreshClaudeCodeGLMAvailability()
                seedPreferredComposeModelIfMissing(AIModel.zaiGLM52, reason: "api_settings.validate_key.default_seed.zai")
            case .claudeCode:
                break
            case .codex:
                break
            case .openCode:
                break
            case .cursor:
                break
            case .grokBuild:
                break
            case .antigravity, .devin:
                break
            }

            await updateAvailableModels()
        }
        return isValid
    }

    func deleteKey(for provider: AIProviderType) async throws {
        try await keyManager.deleteAPIKey(for: provider)
        switch provider {
        case .anthropic:
            anthropicApiKey = ""
            isAnthropicKeyValid = false
        case .openAI:
            openAIApiKey = ""
            isOpenAIKeyValid = false
        case .gemini:
            geminiApiKey = ""
            isGeminiKeyValid = false
        case .ollama:
            ollamaURL = "http://localhost:11434"
            isOllamaURLValid = false
        case .openRouter:
            openRouterApiKey = ""
            isOpenRouterKeyValid = false
        case .azure:
            break
        case .customProvider:
            customProviderApiKey = ""
            isCustomProviderValid = false
            availableCustomModels = []
        case .deepseek:
            deepSeekApiKey = ""
            isDeepSeekKeyValid = false
        case .fireworks:
            fireworksApiKey = ""
            isFireworksKeyValid = false
        case .grok:
            grokApiKey = ""
            isGrokKeyValid = false
        case .groq:
            groqApiKey = ""
            isGroqKeyValid = false
        case .zAI:
            invalidateCompatibleBackendTestResult(for: .glmZAI)
            hasStoredZAIKey = false
            zaiApiKey = ""
            isZaiKeyValid = false
            availableZAIModels = []
            refreshClaudeCodeGLMAvailability()
            zaiCustomModel = ""
            UserDefaults.standard.removeObject(forKey: "customModelZAI")
        case .claudeCode:
            break
        case .codex:
            break
        case .openCode:
            break
        case .cursor:
            break
        case .grokBuild:
            break
        case .antigravity, .devin:
            break
        }
        await updateAvailableModels()
        resetPreferredModelIfNeeded(for: provider)
    }

    #if DEBUG
        func test_resetPreferredModelIfNeeded(for provider: AIProviderType) {
            resetPreferredModelIfNeeded(for: provider)
        }

        func test_setClaudeCodeCLIStatus(_ status: ClaudeCodeCLIStatus) {
            let previousStatus = claudeCodeCLIStatus
            claudeCodeCLIStatus = status
            notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
        }

        func test_completeContextBuilderProviderValidation(
            verifiedProviders: Set<AgentProviderKind>
        ) {
            contextBuilderVerifiedCLIProviders = verifiedProviders
            isContextBuilderProviderValidationComplete = true
        }

        func test_resetContextBuilderProviderValidation() {
            contextBuilderProviderValidationTask?.cancel()
            contextBuilderProviderValidationTask = nil
            contextBuilderVerifiedCLIProviders = []
            isContextBuilderProviderValidationComplete = false
        }
    #endif

    private func resetPreferredModelIfNeeded(for provider: AIProviderType) {
        let currentPreferredModel = GlobalSettingsStore.shared.preferredComposeModelRaw() ?? ""
        let currentContextBuilderModel = UserDefaults.standard.string(forKey: "contextBuilderModel") ?? ""

        // Define conditions based on provider type
        let condition: (AIModel) -> Bool
        switch provider {
        case .openAI: condition = { $0.isOpenAIModel }
        case .anthropic: condition = { $0.isAnthropicModel }
        case .gemini: condition = { $0.isGeminiModel }
        case .openRouter: condition = { $0.isOpenRouterModel }
        case .deepseek: condition = { $0.providerType == .deepseek }
        case .customProvider: condition = { $0.providerType == .customProvider }
        case .azure: condition = { $0.providerType == .azure }
        case .fireworks: condition = { $0.providerType == .fireworks }
        case .grok: condition = { $0.providerType == .grok }
        case .groq: condition = { $0.providerType == .groq }
        case .zAI: condition = { $0.providerType == .zAI }
        case .cursor: condition = { $0.providerType == .cursor }
        // Add other providers if needed (Ollama usually doesn't need key resets this way)
        default: return // No reset needed for this provider type
        }

        let settingsStore = GlobalSettingsStore.shared
        if let model = AIModel.fromModelName(currentPreferredModel), condition(model) {
            let reasonSuffix = providerDiagnosticSuffix(provider)
            let planningRaw = settingsStore.planningModelRaw()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let planningModel = AIModel.fromModelName(planningRaw)
            if settingsStore.syncChatModelWithOracle(), !planningRaw.isEmpty, planningModel.map({ !condition($0) }) == true {
                settingsStore.setPreferredComposeModelRaw(
                    planningRaw,
                    reason: "api_settings.provider_reset.preferred_compose.\(reasonSuffix).sync_to_planning",
                    honorSync: false
                )
            } else {
                let replacement = availableModels.first(where: { !condition($0) })?.rawValue
                // Only re-point the Oracle when there is a real replacement model. When
                // `replacement` is nil (no other available model — e.g. the removed provider
                // was the only one), preserve the existing Oracle planningModel instead of
                // blanking it to nil: the Oracle is never auto-healed, so a nil write here
                // would persist as "Oracle reset to nothing". The strict MCP oracle path
                // already surfaces an explicit "not available" error for the stale value.
                if let replacement,
                   !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   settingsStore.syncChatModelWithOracle(),
                   planningRaw.isEmpty || planningModel.map(condition) == true
                {
                    settingsStore.setPlanningModelRaw(
                        replacement,
                        reason: "api_settings.provider_reset.planning.\(reasonSuffix)",
                        honorSync: true
                    )
                }
                settingsStore.setPreferredComposeModelRaw(
                    replacement,
                    reason: "api_settings.provider_reset.preferred_compose.\(reasonSuffix)",
                    honorSync: false
                )
            }
        }

        if let model = AIModel.fromModelName(currentContextBuilderModel), condition(model) {
            if let firstAvailableModel = availableModels.first(where: { !condition($0) }) {
                UserDefaults.standard.set(firstAvailableModel.rawValue, forKey: "contextBuilderModel")
            } else {
                UserDefaults.standard.removeObject(forKey: "contextBuilderModel")
            }
        }
    }

    func validateAnthropicKey() async throws -> Bool {
        let trimmedKey = anthropicApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let isValid = try await aiQueriesService.testAnthropicAPI(with: trimmedKey)
        if isValid {
            try await keyManager.saveAPIKey(trimmedKey, for: .anthropic)
        }
        isAnthropicKeyValid = isValid
        return isValid
    }

    func validateOpenAIKey() async throws -> Bool {
        let trimmed = openAIApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        // Use override if present; malformed overrides must not fall back to another endpoint.
        if !openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           OpenAIURLHelper.normalizeBaseURL(openAIBaseURL) == nil
        {
            throw ProviderEndpointConsent.ValidationError.invalidEndpoint
        }
        let base = normalizedOpenAIBaseURL(openAIBaseURL)
        let ok = try await aiQueriesService.testOpenAIAPI(
            with: trimmed,
            baseURL: base.isEmpty ? nil : base,
            httpCredentialConsentEndpoint: openAIHTTPConsentEndpoint
        )
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .openAI)
            openAIApiKey = trimmed
            isOpenAIKeyValid = true
            await updateOpenAIModels()
        } else { isOpenAIKeyValid = false }
        return ok
    }

    // SEARCH-HELPER: OpenAI Base URL, Validate Base URL, Custom Endpoint
    @MainActor
    func validateAndSaveOpenAIBaseURL() async throws -> Bool {
        // Parse base and optional version from the user input
        if !openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           OpenAIURLHelper.normalizeBaseURL(openAIBaseURL) == nil
        {
            throw ProviderEndpointConsent.ValidationError.invalidEndpoint
        }
        let (baseURLString, version) = normalizedOpenAIBaseURLAndVersion(openAIBaseURL)

        // If no key is present, persist base/version but mark as not validated (old behavior preserved)
        guard !openAIApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            UserDefaults.standard.set(baseURLString, forKey: "customBaseURLOpenAI")
            if let v = version, !v.isEmpty {
                UserDefaults.standard.set(v, forKey: "customOpenAIVersionOverride")
            } else {
                UserDefaults.standard.removeObject(forKey: "customOpenAIVersionOverride")
            }
            openAIBaseURL = baseURLString
            UserDefaults.standard.set(openAIHTTPConsentEndpoint, forKey: "openAIHTTPConsentEndpoint")
            isOpenAIBaseURLValid = false
            return true
        }

        // Validate using a temporary override that *includes* the version to ensure the probe hits the correct endpoint
        let baseForTest = version.map { "\(baseURLString)/\($0)" } ?? baseURLString
        let consentEndpoint = openAIHTTPConsentEndpoint
        let ok = try await aiQueriesService.testOpenAIAPI(with: openAIApiKey, baseURL: baseForTest, httpCredentialConsentEndpoint: consentEndpoint)
        if ok {
            UserDefaults.standard.set(baseURLString, forKey: "customBaseURLOpenAI")
            if let v = version, !v.isEmpty {
                UserDefaults.standard.set(v, forKey: "customOpenAIVersionOverride")
            } else {
                UserDefaults.standard.removeObject(forKey: "customOpenAIVersionOverride")
            }
            openAIBaseURL = baseURLString
            openAIHTTPConsentEndpoint = consentEndpoint
            UserDefaults.standard.set(consentEndpoint, forKey: "openAIHTTPConsentEndpoint")
            isOpenAIBaseURLValid = true
            await updateOpenAIModels()
        } else {
            isOpenAIBaseURLValid = false
        }
        return ok
    }

    // SEARCH-HELPER: Reset OpenAI Base URL, Clear Custom Endpoint
    @MainActor
    func resetOpenAIBaseURL() async {
        UserDefaults.standard.removeObject(forKey: "customBaseURLOpenAI")
        UserDefaults.standard.removeObject(forKey: "customOpenAIVersionOverride")
        UserDefaults.standard.removeObject(forKey: "openAIHTTPConsentEndpoint")
        openAIHTTPConsentEndpoint = nil
        openAIBaseURL = ""
        isOpenAIBaseURLValid = false
        await updateOpenAIModels()
    }

    func validateOllamaURL() async throws -> Bool {
        let baseURL = ollamaURL.hasSuffix("/v1") ? ollamaURL : (ollamaURL.hasSuffix("/") ? ollamaURL + "v1" : ollamaURL + "/v1")

        let provider = CustomOpenAIProvider(
            host: CustomOpenAIAppHost(), baseURL: baseURL,
            apiKey: "",
            defaultModel: "llama2",
            defaultTemperature: 0.7,
            customHeaders: [:]
        )

        do {
            let models = try await provider.getAvailableModels()
            availableLocalModels = models
            UserDefaults.standard.set(models, forKey: "OllamaLocalModels")
            ollamaModel = models.first ?? ""
            isOllamaURLValid = true
            validateOllamaModel()
            return true
        } catch {
            isOllamaURLValid = false
            isOllamaModelValid = false
            availableLocalModels = []
            UserDefaults.standard.removeObject(forKey: "OllamaLocalModels")
            throw error
        }
    }

    func validateOllamaModel() {
        let isValid = !ollamaModel.isEmpty && availableLocalModels.contains(ollamaModel)
        isOllamaModelValid = isValid

        if !isValid {
            ollamaModel = ""
            isOllamaModelValid = false
        }

        UserDefaults.standard.set(ollamaModel, forKey: "ollamaModel")

        Task {
            await updateAvailableModels()
        }
    }

    func addCustomOpenRouterModel(_ inputName: String) {
        Task {
            let prefix = "openrouter_custom_"
            let normalizedName = inputName.hasPrefix(prefix) ? inputName : (prefix + inputName)
            if !customOpenRouterModels.contains(normalizedName) {
                do {
                    let rawModelName = String(normalizedName.dropFirst(prefix.count))
                    let isValid = try await aiQueriesService.testOpenRouterAPI(
                        with: openRouterApiKey,
                        model: .openrouterCustom(name: rawModelName)
                    )
                    if isValid {
                        customOpenRouterModels.append(normalizedName)
                        validOpenRouterModels.insert(rawModelName)
                        UserDefaults.standard.set(customOpenRouterModels, forKey: "CustomOpenRouterModels")
                    } else {
                        print("The custom model \(normalizedName) is invalid.")
                    }
                    self.isAddingCustomModel = false
                    await updateAvailableModels()
                } catch {
                    print("Error testing OpenRouter model: \(error)")
                    self.isAddingCustomModel = false
                    self.lastErrorMessage = "Failed to add model: \(error.localizedDescription)"
                }
            }
        }
    }

    func removeCustomOpenRouterModel(at index: Int) {
        let modelName = customOpenRouterModels[index]
        customOpenRouterModels.remove(at: index)
        validOpenRouterModels.remove(modelName)
        UserDefaults.standard.set(customOpenRouterModels, forKey: "CustomOpenRouterModels")
        Task {
            await updateAvailableModels()
        }
    }

    func testOpenRouterModel(_ modelName: String) {
        Task {
            do {
                let isValid = try await aiQueriesService.testOpenRouterAPI(with: openRouterApiKey, model: .openrouterCustom(name: modelName))
                if isValid {
                    validOpenRouterModels.insert(modelName)
                } else {
                    validOpenRouterModels.remove(modelName)
                }
                await updateAvailableModels()
            } catch {
                print("Error testing OpenRouter model: \(error)")
                validOpenRouterModels.remove(modelName)
                await updateAvailableModels()
            }
        }
    }

    func validateOpenRouterKey() async throws -> Bool {
        let trimmedKey = openRouterApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            isOpenRouterKeyValid = false
            throw NSError(domain: "OpenRouterValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "OpenRouter API key cannot be empty."
            ])
        }

        do {
            try await keyManager.saveAPIKey(trimmedKey, for: .openRouter)
            await fetchOpenRouterModels()

            if fetchedOpenRouterModels.isEmpty {
                isOpenRouterKeyValid = false
                try? await keyManager.deleteAPIKey(for: .openRouter)
                return false
            } else {
                isOpenRouterKeyValid = true
                return true
            }
        } catch {
            isOpenRouterKeyValid = false
            try? await keyManager.deleteAPIKey(for: .openRouter)
            throw error
        }
    }

    /// Method to update OpenRouter configuration
    func updateOpenRouterConfig(maxTokens: Int? = nil, useCustomSettings: Bool? = nil) {
        var config = openRouterConfig

        if let maxTokens {
            config.baseConfig.maxTokens = maxTokens
        }

        if let useCustomSettings {
            config.useCustomSettings = useCustomSettings
        }

        openRouterConfig = config
    }

    /// Methods for custom headers
    func setOpenRouterHeader(key: String, value: String) {
        var config = openRouterConfig
        config.customHeaders[key] = value
        openRouterConfig = config
    }

    func removeOpenRouterHeader(key: String) {
        var config = openRouterConfig
        config.customHeaders.removeValue(forKey: key)
        openRouterConfig = config
    }

    func validateGeminiKey() async throws -> Bool {
        let trimmed = geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = try await aiQueriesService.testGeminiAPI(with: trimmed)
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .gemini)
            geminiApiKey = trimmed
            isGeminiKeyValid = true
        } else { isGeminiKeyValid = false }
        return ok
    }

    /// NEW:
    func validateDeepSeekKey() async throws -> Bool {
        let trimmed = deepSeekApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = try await aiQueriesService.testDeepSeekAPI(with: trimmed)
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .deepseek)
            deepSeekApiKey = trimmed
            isDeepSeekKeyValid = true
            await updateDeepSeekModels()
        } else { isDeepSeekKeyValid = false }
        return ok
    }

    /// NEW: Fireworks
    func validateFireworksKey() async throws -> Bool {
        let trimmed = fireworksApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = try await aiQueriesService.testFireworksAPI(with: trimmed)
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .fireworks)
            fireworksApiKey = trimmed
            isFireworksKeyValid = true
            await updateFireworksModels()
        } else { isFireworksKeyValid = false }
        return ok
    }

    func validateGrokKey() async throws -> Bool {
        let trimmed = grokApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = try await aiQueriesService.testGrokAPI(with: trimmed)
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .grok)
            grokApiKey = trimmed
            isGrokKeyValid = true
            await updateGrokModels()
        } else { isGrokKeyValid = false }
        return ok
    }

    func validateGroqKey() async throws -> Bool {
        let trimmed = groqApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = try await aiQueriesService.testGroqAPI(with: trimmed)
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .groq)
            groqApiKey = trimmed
            isGroqKeyValid = true
            await updateGroqModels()
        } else { isGroqKeyValid = false }
        return ok
    }

    func validateZAIKey() async throws -> Bool {
        let trimmed = zaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = try await aiQueriesService.testZAIAPI(with: trimmed)
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .zAI)
            invalidateCompatibleBackendTestResult(for: .glmZAI)
            hasStoredZAIKey = true
            zaiApiKey = trimmed
            isZaiKeyValid = true
            availableZAIModels = defaultZAIModels
            refreshClaudeCodeGLMAvailability()
            await updateAvailableModels()
        } else {
            isZaiKeyValid = false
            availableZAIModels = []
            refreshClaudeCodeGLMAvailability()
        }
        return ok
    }

    func validateZAICodingPlanKey() async throws -> Bool {
        let trimmed = zaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok: Bool
        do {
            ok = try await aiQueriesService.testZAICodingPlanAPI(with: trimmed)
        } catch {
            await markZAIValidationUnavailable()
            throw error
        }
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .zAI)
            invalidateCompatibleBackendTestResult(for: .glmZAI)
            hasStoredZAIKey = true
            zaiApiKey = trimmed
            isZaiKeyValid = true
            availableZAIModels = defaultZAIModels
            refreshClaudeCodeGLMAvailability()
            await updateAvailableModels()
        } else {
            await markZAIValidationUnavailable()
        }
        return ok
    }

    private func markZAIValidationUnavailable() async {
        isZaiKeyValid = false
        availableZAIModels = []
        refreshClaudeCodeGLMAvailability()
        await updateAvailableModels()
    }

    func setOpenAIHTTPConsent(_ endpoint: String?) {
        UserDefaults.standard.set(endpoint, forKey: "openAIHTTPConsentEndpoint")
        openAIHTTPConsentEndpoint = endpoint
    }

    func setCustomProviderHTTPConsent(_ endpoint: String?) throws {
        if endpoint == nil { try CustomProviderConfiguration.revokeHTTPConsent() }
        customProviderHTTPConsentEndpoint = endpoint
    }

    func setAzureHTTPConsent(_ endpoint: String?) async throws {
        if endpoint == nil, let stored = try await keyManager.getAPIKey(for: .azure), !stored.isEmpty {
            guard let data = stored.data(using: .utf8) else { throw AIProviderError.providerNotConfigured }
            let config = try JSONDecoder().decode(AzureOpenAIConfiguration.self, from: data).revokingHTTPConsent()
            let encoded = try JSONEncoder().encode(config)
            guard let json = String(data: encoded, encoding: .utf8) else { throw AIProviderError.providerNotConfigured }
            try await keyManager.saveAPIKey(json, for: .azure)
        }
        azureHTTPConsentEndpoint = endpoint
    }

    var customProviderConsentURL: String {
        OpenAIURLHelper.normalizeBaseURLString(customProviderURL) ?? customProviderURL
    }

    var openAIConsentURL: String {
        OpenAIURLHelper.normalizeBaseURLString(openAIBaseURL) ?? openAIBaseURL
    }

    var azureConsentURL: String {
        normalizeAzureBaseURL(from: azureBaseURL)?.absoluteString ?? azureBaseURL
    }

    // MARK: - Custom Provider (OpenAI-compatible)

    func validateCustomProvider() async throws -> Bool {
        // 0️⃣ Basic validation --------------------------------------------------
        let trimmedURL = customProviderURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            throw CustomProviderValidationError.networkError(
                NSError(domain: "CustomProvider", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Base URL is required. Please enter your provider's API endpoint."
                ])
            )
        }

        // Parse base + optional version
        let split = OpenAIURLHelper.splitBaseURLAndVersion(trimmedURL)
        guard let baseURL = split.base?.absoluteString, !baseURL.isEmpty else {
            throw CustomProviderValidationError.networkError(
                NSError(domain: "CustomProvider", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Invalid URL format: '\(trimmedURL)'. Please check the URL and try again."
                ])
            )
        }
        let detectedVersion = split.version

        // ─── Fetch current config (if any) so we can retain the user's model list
        let existingConfig = try? CustomProviderConfiguration.load()
        let previouslyEnabled = existingConfig?.enabledModels ?? []

        let apiKey = customProviderApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let consentEndpoint = customProviderHTTPConsentEndpoint
        try ProviderEndpointConsent.validate(baseURL, credentialBearing: !apiKey.isEmpty, consentEndpoint: consentEndpoint)
        let userModel = customProviderUserModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxTokensValue = Int(customProviderMaxTokensString)

        // 1️⃣ Validate endpoint: either test custom model OR fetch model list
        var fetchedModels: [String] = []

        if !userModel.isEmpty {
            // User specified a model → validate it with a test completion (skip model list fetch)
            let testProvider = OpenAIProvider(
                host: OpenAIProviderAppHost(),
                apiKey: apiKey,
                baseURL: URL(string: baseURL),
                configuredMaxTokens: 16,
                overrideVersion: detectedVersion,
                includeUsageInStream: false,
                httpCredentialConsentEndpoint: consentEndpoint
            )

            let testMessage = AIMessage(
                systemPrompt: "You are a helpful assistant.",
                userMessage: "Say hello"
            )

            do {
                let result = try await testProvider.completeMessage(
                    testMessage,
                    model: .customProviderUser(name: userModel),
                    maxTokens: 10
                )
                guard result.text.lowercased().contains("hello") else {
                    throw CustomProviderValidationError.modelTestFailed(model: userModel)
                }
            } catch let error as CustomProviderValidationError {
                throw error
            } catch {
                throw CustomProviderValidationError.modelTestFailed(model: userModel, underlyingError: error)
            }
        } else {
            // No custom model → fetch available models to validate endpoint
            let probeProvider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: baseURL,
                apiKey: apiKey,
                defaultModel: "gpt-4o",
                defaultTemperature: 0.7,
                apiVersion: detectedVersion,
                httpCredentialConsentEndpoint: consentEndpoint
            )

            do {
                fetchedModels = try await probeProvider.getAvailableModels()
                guard !fetchedModels.isEmpty else {
                    throw CustomProviderValidationError.noModelsAvailable(endpoint: "\(baseURL)\(detectedVersion.map { "/\($0)" } ?? "")/models")
                }
            } catch let error as CustomOpenAIProviderError {
                throw CustomProviderValidationError.endpointError(endpoint: "\(baseURL)\(detectedVersion.map { "/\($0)" } ?? "")/models", error: error)
            } catch let error as CustomProviderValidationError {
                throw error
            } catch {
                throw CustomProviderValidationError.networkError(error)
            }
        }

        await MainActor.run { self.availableCustomModels = fetchedModels }

        // 3️⃣ Decide default / preferred model
        let defaultModelToSave: String
        if !userModel.isEmpty {
            // User overrides everything
            defaultModelToSave = userModel
        } else {
            // Mimic legacy behaviour – require at least one model from /models
            guard let first = fetchedModels.first else { throw AIProviderError.invalidModel }
            defaultModelToSave = first
        }

        // 4️⃣ Build configuration ---------------------------------------------
        // Keep only enabled models which still exist (plus the user-override if any)
        var retainedEnabled = previouslyEnabled
        if !fetchedModels.isEmpty {
            retainedEnabled = retainedEnabled.filter { fetchedModels.contains($0) }
        }
        // Ensure the user-preferred model is *not* duplicated in enabledModels
        if !userModel.isEmpty {
            retainedEnabled.remove(userModel) // remove if present
        }

        let config = try CustomProviderConfiguration(
            url: baseURL,
            defaultModel: defaultModelToSave,
            headers: [:],
            name: "Custom",
            enabledModels: retainedEnabled, // ← preserve!
            maxTokens: maxTokensValue,
            userPreferredModel: userModel.isEmpty ? nil : userModel,
            includeContentTypeHeader: customProviderIncludeContentType,
            apiVersion: detectedVersion,
            httpCredentialConsentEndpoint: consentEndpoint
        )
        try CustomProviderConfiguration.save(config)

        // Refresh the cached sets so look-ups are instant
        await MainActor.run {
            self.customEnabledModelSet = config.enabledModels
        }

        // 5️⃣ Persist / clear API key like the old implementation --------------
        if apiKey.isEmpty {
            try? await keyManager.deleteAPIKey(for: .customProvider)
        } else {
            try await keyManager.saveAPIKey(apiKey, for: .customProvider)
        }

        // 6️⃣ Update in-memory / UserDefaults ----------------------------------
        await MainActor.run {
            self.customProviderApiKey = apiKey
            self.customProviderUserModel = userModel // keep UI in sync
            self.isCustomProviderValid = true
        }
        if userModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customProviderUserModel")
        } else {
            UserDefaults.standard.set(userModel, forKey: "customProviderUserModel")
        }

        await updateAvailableModels()
        return true
    }

    func validateAzureSettings() async throws -> Bool {
        let trimmedBase = azureBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = azureApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVersion = azureApiVersion.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let normalizedURL = normalizeAzureBaseURL(from: trimmedBase) else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Azure base URL must be provided."
            ])
        }

        guard !trimmedKey.isEmpty else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Azure API key must be provided."
            ])
        }

        guard !trimmedVersion.isEmpty else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Azure API version must be provided."
            ])
        }

        AzureOpenAIProvider.debug("Starting validation for base URL \(normalizedURL.absoluteString) using API version \(trimmedVersion)")

        let consentEndpoint = azureHTTPConsentEndpoint
        try ProviderEndpointConsent.validate(normalizedURL, apiKey: trimmedKey, consentEndpoint: consentEndpoint)
        let discoveryVersions = AzureOpenAIProvider.discoveryAPIVersions
        let models = try await AzureOpenAIProvider.discoverDeployments(
            baseURL: normalizedURL,
            apiKey: trimmedKey,
            apiVersions: discoveryVersions,
            httpCredentialConsentEndpoint: consentEndpoint,
            host: AzureOpenAIAppHost()
        )
        let resolvedAPIVersion = trimmedVersion
        AzureOpenAIProvider.debug("Retrieved \(models.count) Azure deployments")

        guard !models.isEmpty else {
            AzureOpenAIProvider.debug("No deployments returned from Azure")
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "No Azure deployments were returned for this resource."
            ])
        }

        let trimmedSelection = azureCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedDescriptor: AzureOpenAIConfiguration.ModelDescriptor
        if let match = models.first(where: { $0.id == trimmedSelection }) {
            selectedDescriptor = match
        } else if let defaultID = AzureOpenAIProvider.preferredDeploymentID(from: models),
                  let fallback = models.first(where: { $0.id == defaultID })
        {
            selectedDescriptor = fallback
        } else if let first = models.first {
            selectedDescriptor = first
        } else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Unable to determine a default Azure deployment."
            ])
        }

        let finalConfig = AzureOpenAIConfiguration(
            baseURL: normalizedURL,
            apiKey: trimmedKey,
            apiVersion: resolvedAPIVersion,
            extraHeaders: nil,
            models: models,
            defaultModelID: selectedDescriptor.id,
            httpCredentialConsentEndpoint: consentEndpoint
        )

        AzureOpenAIProvider.debug("Testing Azure credentials against deployment \(selectedDescriptor.id) (base model: \(selectedDescriptor.baseModelID ?? "unknown"))")

        let validationPassed = try await aiQueriesService.testAzureOpenAIAPI(configuration: finalConfig)
        guard validationPassed else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Azure deployment \(selectedDescriptor.id) did not respond as expected during final validation."
            ])
        }

        let encoder = JSONEncoder()
        let data = try encoder.encode(finalConfig)
        guard let jsonString = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to persist Azure configuration."
            ])
        }

        try await keyManager.saveAPIKey(jsonString, for: .azure)

        azureBaseURL = normalizedURL.absoluteString
        azureApiKey = trimmedKey
        azureApiVersion = resolvedAPIVersion
        availableAzureModels = AzureOpenAIProvider.mergedWithDefaultDescriptors(models)
        isAzureKeyValid = true
        AzureOpenAIProvider.debug("Azure configuration saved and validated for deployment \(selectedDescriptor.id)")

        await updateAvailableModels()
        return validationPassed
    }

    func deleteAzureKey() async throws {
        try await keyManager.deleteAPIKey(for: .azure)
        azureBaseURL = ""
        azureApiKey = ""
        azureApiVersion = "2025-04-01-preview"
        availableAzureModels = AzureOpenAIProvider.defaultModelDescriptors
        isAzureKeyValid = false
        azureCustomModel = ""
        UserDefaults.standard.removeObject(forKey: "customModelAzure")
        await updateAvailableModels()
    }

    private func normalizeAzureBaseURL(from rawValue: String) -> URL? {
        var cleaned = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if !cleaned.lowercased().hasPrefix("http") {
            cleaned = "https://\(cleaned)"
        }
        if cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard var components = URLComponents(string: cleaned), let host = components.host else {
            return nil
        }
        components.scheme = components.scheme ?? "https"
        components.host = host
        components.path = ""
        guard let url = components.url, ProviderEndpointConsent.endpointIdentity(url.absoluteString) != nil else { return nil }
        return url
    }

    @MainActor
    private func updateAzureModels() async {
        let trimmedKey = azureApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isAzureKeyValid,
              !trimmedKey.isEmpty,
              let normalizedURL = normalizeAzureBaseURL(from: azureBaseURL)
        else {
            return
        }
        let discoveryVersions = AzureOpenAIProvider.discoveryAPIVersions
        do {
            let descriptors = try await AzureOpenAIProvider.discoverDeployments(
                baseURL: normalizedURL,
                apiKey: trimmedKey,
                apiVersions: discoveryVersions,
                httpCredentialConsentEndpoint: azureHTTPConsentEndpoint,
                host: AzureOpenAIAppHost()
            )
            availableAzureModels = AzureOpenAIProvider.mergedWithDefaultDescriptors(descriptors)
        } catch {
            AzureOpenAIProvider.debug("Azure deployment refresh failed: \(error)")
        }
        await updateAvailableModels()
    }

    func deleteCustomProvider() async throws {
        CustomProviderConfiguration.delete()
        try await keyManager.deleteAPIKey(for: .customProvider)

        UserDefaults.standard.removeObject(forKey: "customProviderUserModel")
        customProviderUserModel = ""

        customProviderURL = ""
        customProviderApiKey = ""
        isCustomProviderValid = false
        availableCustomModels = []
        customEnabledModelSet = []
        customProviderMaxTokensString = "8192" // Reset to default

        await updateAvailableModels()

        UserDefaults.standard.removeObject(forKey: "CustomProviderSettings")
    }

    func fetchCustomModels() async {
        guard !customProviderURL.isEmpty else { return }

        do {
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: customProviderConsentURL,
                apiKey: customProviderApiKey,
                defaultModel: "",
                defaultTemperature: 0.7,
                apiVersion: OpenAIURLHelper.splitBaseURLAndVersion(customProviderURL).version,
                httpCredentialConsentEndpoint: customProviderHTTPConsentEndpoint
            )

            let models = try await provider.getAvailableModels()
            guard !Task.isCancelled else { return }
            availableCustomModels = models
        } catch {
            guard !Task.isCancelled else { return }
            availableCustomModels = []
            apiSettingsViewModelDebugLog("Error fetching custom models: \(error)")
        }
    }

    // MARK: - Claude Code

    func testClaudeCodeConnection(
        probe: @MainActor (ClaudeCodeProvider) async throws -> Bool = { try await $0.testConnection(timeout: 30) }
    ) async throws -> Bool {
        let wasConnected = isClaudeCodeConnected
        let previousStatus = claudeCodeCLIStatus
        let collector = CLIProcessLogCollector()
        collector.append("Claude Code connection test started")
        claudeCodeLogCollector = collector

        collector.append("Refreshing login-shell environment cache")
        await CLIEnvironmentCache.shared.invalidate()

        let provider = ClaudeCodeProvider(logCollector: collector)
        collector.append("Created Claude Code provider for health check")

        do {
            let ok = try await probe(provider)
            collector.append("Health check completed with status: \(ok ? "success" : "empty response")")
            collector.append("Disposing Claude Code provider resources")
            await provider.dispose()
            collector.append("Claude Code provider disposed")
            guard ok else {
                claudeCodeError = "Claude Code CLI returned no text during the connection check. Try again."
                return false
            }
            isClaudeCodeConnected = true
            if !wasConnected {
                await WindowStatesManager.shared.providerQuotaRuntime.claude.invalidate()
            }
            setContextBuilderProviderVerified(.claudeCode, verified: true)
            claudeCodeCLIStatus = .binaryPresent
            notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
            claudeCodeError = nil
            UserDefaults.standard.set(isClaudeCodeConnected, forKey: "ClaudeCodeConnected")
            await updateAvailableModels()
            NotificationCenter.default.post(
                name: .claudeCodeConnectionChanged,
                object: nil,
                userInfo: ["windowID": 0]
            )
            collector.append("Claude Code marked as connected")
            claudeCodeLogCollector = nil
            return true
        } catch {
            collector.append("Connection test threw error: \(error.localizedDescription)")
            collector.append("Disposing Claude Code provider resources after failure")
            await provider.dispose()
            collector.append("Claude Code provider disposed")
            claudeCodeCLIStatus = Self.errorLooksLikeClaudeCodeBinaryMissing(error)
                ? .binaryMissing(message: "Claude Code CLI isn't installed or isn't on PATH.")
                : .binaryPresent
            notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
            var friendlyMessage: String = if let providerError = error as? AIProviderError {
                switch providerError {
                case let .invalidConfiguration(detail):
                    detail
                case let .apiError(source):
                    source?.localizedDescription ?? "Unknown API error"
                default:
                    error.localizedDescription
                }
            } else {
                error.localizedDescription
            }
            claudeCodeError = friendlyMessage
            if claudeCodeError?.contains("not installed") == true {
                claudeCodeError = "Claude Code CLI is not installed. Please install it first."
            } else if claudeCodeError?.contains("not found") == true {
                claudeCodeError = "Claude Code CLI not found. Make sure it's installed and in your PATH."
            } else if claudeCodeError?.contains("permission denied") == true {
                claudeCodeError = "Permission denied. Ensure the 'claude' executable is installed and accessible."
            } else if claudeCodeError?.contains("unauthorized") == true ||
                claudeCodeError?.contains("authentication") == true
            {
                claudeCodeError = "Not authenticated. Please run 'claude login' in your terminal."
            } else if claudeCodeError?.contains("unknown option") == true,
                      claudeCodeError?.contains("--system-prompt") == true
            {
                claudeCodeError = "Your Claude Code CLI version is too old. Please update to the latest version to use this provider."
            }
            let finalMessage = claudeCodeError ?? friendlyMessage
            collector.append("User guidance: \(finalMessage)")
            throw error
        }
    }

    private func applyCodexConnectionState(
        connected: Bool,
        error: String?,
        phase: CodexConnectionPhase,
        updateModels: Bool,
        windowID: Int = 0,
        publicationToken: CodexManagedSessionFence.Token? = nil
    ) async {
        guard publicationToken.map { codexSessionFence.allowsAuthenticationPublication($0) } ?? true else { return }
        if connected {
            await codexModelPollingService.resumeAfterManagedAuthentication()
            guard publicationToken.map { codexSessionFence.allowsAuthenticationPublication($0) } ?? true else { return }
        }
        isCodexConnected = connected
        setContextBuilderProviderVerified(.codexExec, verified: connected)
        codexError = error
        codexConnectionPhase = phase
        UserDefaults.standard.set(connected, forKey: "CodexCLIConnected")
        if connected {
            startCodexModelsSubscriptionIfNeeded()
        } else {
            stopCodexModelsSubscription()
            availableCodexModels = []
        }
        if updateModels {
            await updateAvailableModels()
        }
        guard publicationToken.map { codexSessionFence.allowsAuthenticationPublication($0) } ?? true else { return }
        NotificationCenter.default.post(
            name: .codexConnectionChanged,
            object: nil,
            userInfo: ["windowID": windowID]
        )
    }

    private func applyCodexConnectionPhase(_ phase: CodexConnectionPhase, error: String? = nil) {
        codexConnectionPhase = phase
        codexError = error
    }

    private func codexFailurePhase(for message: String) -> CodexConnectionPhase {
        if CodexProviderHelpers.isCodexExecutableUnavailableMessage(message) {
            return .executableUnavailable(message: message)
        }
        if CodexManagedAuthRecoveryClassifier.preservesAsUserFacingGuidance(message) {
            return .authRequired(message: message)
        }
        let lowered = message.lowercased()
        if lowered.contains("unauthorized") || lowered.contains("not authenticated") || lowered.contains("run 'codex login'") {
            return .authRequired(message: message)
        }
        return .failed(message: message)
    }

    private func preservesCodexServerRequestGuidance(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("account/chatgptauthtokens/refresh")
            || lowered.contains("unsupported codex server request method:")
    }

    private func isCodexUserActionablePathIssue(_ message: String) -> Bool {
        if CodexProviderHelpers.isCodexExecutableUnavailableMessage(message) {
            return true
        }
        let lowered = message.lowercased()
        return lowered.contains("codex cli is not installed")
            || lowered.contains("codex cli executable")
            || lowered.contains("'codex' executable")
    }

    func stopCodexSessionsAndSignOut(windowID: Int) async throws {
        guard managedCodexAccount?.isConfirmedManagedAuthentication == true else {
            throw AIProviderError.invalidConfiguration(
                detail: "Managed Codex sign out is only available for a confirmed managed account."
            )
        }
        codexManagedLoginOperationID = nil
        codexManagedLoginFlow = nil
        let result = await WindowStatesManager.shared.stopCodexSessionsAndSignOut()
        switch result {
        case .signedOut:
            codexLogCollector = nil
            managedCodexAccount = nil
            await applyCodexConnectionState(
                connected: false,
                error: nil,
                phase: .idle,
                updateModels: true,
                windowID: windowID
            )
        case let .failed(message):
            applyCodexConnectionPhase(.failed(message: message), error: message)
            throw AIProviderError.invalidConfiguration(detail: message)
        case let .executableUnavailable(message):
            managedCodexAccount = nil
            await applyCodexConnectionState(
                connected: false,
                error: message,
                phase: .executableUnavailable(message: message),
                updateModels: true,
                windowID: windowID
            )
            throw AIProviderError.invalidConfiguration(detail: message)
        }
    }

    func startCodexManagedChatgptLogin(
        openURL: @MainActor @escaping @Sendable (URL) -> Void
    ) async throws -> Bool {
        guard let authenticationGeneration = codexSessionFence.beginAuthenticationAttempt() else {
            throw AIProviderError.invalidConfiguration(detail: "Wait for Codex sign out to finish before signing in again.")
        }
        let operationID = beginCodexManagedLogin(flow: .browser)
        defer { finishCodexManagedLogin(operationID: operationID) }
        await CLIEnvironmentCache.shared.invalidate()
        guard codexManagedLoginOperationID == operationID,
              codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        else { return false }
        applyCodexConnectionPhase(.resolvingExecutable)

        let resolution = await codexExecutablePreflight(nil)
        guard codexManagedLoginOperationID == operationID,
              codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        else { return false }
        guard resolution.status == .available else {
            managedCodexAccount = nil
            await applyCodexConnectionState(
                connected: false,
                error: resolution.userMessage,
                phase: .executableUnavailable(message: resolution.userMessage),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            throw AIProviderError.invalidConfiguration(detail: resolution.userMessage)
        }

        applyCodexConnectionPhase(.loggingIn)

        let result = await codexManagedAuthRecovery.startManagedChatgptLogin(openURL: openURL)
        guard codexManagedLoginOperationID == operationID,
              codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        else { return false }
        switch result {
        case let .authenticated(account):
            guard codexSessionFence.finishAuthentication(token: authenticationGeneration) else { return false }
            managedCodexAccount = account
            await applyCodexConnectionState(
                connected: true,
                error: nil,
                phase: .connected(resolvedExecutable: resolution.displayDescription),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            return codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        case .authenticatedWithoutManagedAccount:
            guard codexSessionFence.finishAuthentication(token: authenticationGeneration) else { return false }
            managedCodexAccount = nil
            await applyCodexConnectionState(
                connected: true,
                error: nil,
                phase: .connected(resolvedExecutable: resolution.displayDescription),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            return codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        case let .failed(message):
            await applyCodexConnectionState(
                connected: false,
                error: message,
                phase: codexFailurePhase(for: message),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            throw AIProviderError.invalidConfiguration(detail: message)
        case let .executableUnavailable(message):
            managedCodexAccount = nil
            await applyCodexConnectionState(
                connected: false,
                error: message,
                phase: .executableUnavailable(message: message),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            throw AIProviderError.invalidConfiguration(detail: message)
        }
    }

    func startCodexManagedChatgptDeviceCodeLogin(
        presentDeviceCode: @MainActor @escaping @Sendable (CodexManagedChatgptDeviceCode, Bool) -> Void
    ) async throws -> Bool {
        guard let authenticationGeneration = codexSessionFence.beginAuthenticationAttempt() else {
            throw AIProviderError.invalidConfiguration(detail: "Wait for Codex sign out to finish before signing in again.")
        }
        let operationID = beginCodexManagedLogin(flow: .deviceCode)
        defer { finishCodexManagedLogin(operationID: operationID) }
        await CLIEnvironmentCache.shared.invalidate()
        guard codexManagedLoginOperationID == operationID,
              codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        else { return false }
        applyCodexConnectionPhase(.resolvingExecutable)

        let resolution = await codexExecutablePreflight(nil)
        guard codexManagedLoginOperationID == operationID,
              codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        else { return false }
        guard resolution.status == .available else {
            managedCodexAccount = nil
            await applyCodexConnectionState(
                connected: false,
                error: resolution.userMessage,
                phase: .executableUnavailable(message: resolution.userMessage),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            throw AIProviderError.invalidConfiguration(detail: resolution.userMessage)
        }

        applyCodexConnectionPhase(.loggingIn)

        let result = await codexManagedAuthRecovery.startManagedChatgptDeviceCodeLogin(
            presentDeviceCode: presentDeviceCode
        )
        guard codexManagedLoginOperationID == operationID,
              codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        else { return false }
        switch result {
        case let .authenticated(account):
            guard codexSessionFence.finishAuthentication(token: authenticationGeneration) else { return false }
            managedCodexAccount = account
            await applyCodexConnectionState(
                connected: true,
                error: nil,
                phase: .connected(resolvedExecutable: resolution.displayDescription),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            return codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        case .authenticatedWithoutManagedAccount:
            guard codexSessionFence.finishAuthentication(token: authenticationGeneration) else { return false }
            managedCodexAccount = nil
            await applyCodexConnectionState(
                connected: true,
                error: nil,
                phase: .connected(resolvedExecutable: resolution.displayDescription),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            return codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        case let .failed(message):
            await applyCodexConnectionState(
                connected: false,
                error: message,
                phase: codexFailurePhase(for: message),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            throw AIProviderError.invalidConfiguration(detail: message)
        case let .executableUnavailable(message):
            managedCodexAccount = nil
            await applyCodexConnectionState(
                connected: false,
                error: message,
                phase: .executableUnavailable(message: message),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            throw AIProviderError.invalidConfiguration(detail: message)
        }
    }

    private func beginCodexManagedLogin(flow: CodexManagedLoginFlow) -> UUID {
        let operationID = UUID()
        codexManagedLoginOperationID = operationID
        codexManagedLoginFlow = flow
        return operationID
    }

    private func finishCodexManagedLogin(operationID: UUID) {
        guard codexManagedLoginOperationID == operationID else { return }
        codexManagedLoginOperationID = nil
        codexManagedLoginFlow = nil
    }

    func testCodexConnection() async throws -> Bool {
        guard let authenticationGeneration = codexSessionFence.beginAuthenticationAttempt() else {
            throw AIProviderError.invalidConfiguration(detail: "Wait for Codex sign out to finish before testing the connection.")
        }
        let collector = CLIProcessLogCollector()
        collector.append("Codex CLI connection test started")
        codexLogCollector = collector

        collector.append("Refreshing login-shell environment cache")
        await CLIEnvironmentCache.shared.invalidate()
        guard codexSessionFence.allowsAuthenticationPublication(authenticationGeneration) else { return false }

        applyCodexConnectionPhase(.resolvingExecutable)
        collector.append("Resolving Codex CLI executable before authentication checks")
        let resolution = await codexExecutablePreflight(collector)
        guard codexSessionFence.allowsAuthenticationPublication(authenticationGeneration) else { return false }
        guard resolution.status == .available else {
            collector.append("Codex executable unavailable before managed authentication refresh")
            applyCodexConnectionPhase(.executableUnavailable(message: resolution.userMessage), error: resolution.userMessage)
            collector.append("User guidance: \(resolution.userMessage)")
            throw AIProviderError.invalidConfiguration(detail: resolution.userMessage)
        }
        collector.append("Codex executable resolved: \(resolution.displayDescription ?? resolution.debugMessage)")

        applyCodexConnectionPhase(.refreshingAuth)
        collector.append("Checking Codex managed authentication state before health check")
        let refreshResult = await codexManagedAuthRecovery.refreshManagedAccount()
        guard codexSessionFence.allowsAuthenticationPublication(authenticationGeneration) else { return false }
        switch refreshResult {
        case let .recovered(account):
            guard codexSessionFence.finishAuthentication(token: authenticationGeneration) else { return false }
            managedCodexAccount = account
            collector.append("Codex managed authentication preflight succeeded")
        case let .requiresUserLogin(message):
            managedCodexAccount = nil
            collector.append("Codex managed authentication preflight requires user login")
            await applyCodexConnectionState(
                connected: false,
                error: message,
                phase: .authRequired(message: message),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            collector.append("User guidance: \(message)")
            throw AIProviderError.invalidConfiguration(detail: message)
        case let .executableUnavailable(message):
            applyCodexConnectionPhase(.executableUnavailable(message: message), error: message)
            collector.append("User guidance: \(message)")
            throw AIProviderError.invalidConfiguration(detail: message)
        case let .temporarilyUnavailable(message):
            applyCodexConnectionPhase(.failed(message: message), error: message)
            collector.append("User guidance: \(message)")
            throw AIProviderError.invalidConfiguration(detail: message)
        }

        applyCodexConnectionPhase(.testingAppServer)

        // Use an owned non-agent Codex client so health-check failures cannot poison chat or polling.
        let provider = CodexCLIProvider(logCollector: collector, perfRecorder: AIProviderFactory.perfRecorder)
        collector.append("Created Codex CLI provider for health check")

        do {
            let ok = try await provider.testConnection(timeout: 30)
            collector.append("Health check completed with status: \(ok ? "success" : "empty response")")
            collector.append("Disposing Codex CLI provider resources")
            await provider.dispose()
            guard codexSessionFence.allowsAuthenticationPublication(authenticationGeneration) else { return false }
            collector.append("Codex CLI provider disposed")
            guard ok else {
                let message = "Codex CLI health check returned an empty response."
                applyCodexConnectionPhase(.failed(message: message), error: message)
                return false
            }
            await applyCodexConnectionState(
                connected: true,
                error: nil,
                phase: .connected(resolvedExecutable: resolution.displayDescription),
                updateModels: true,
                publicationToken: authenticationGeneration
            )
            guard codexSessionFence.allowsAuthenticationPublication(authenticationGeneration) else { return false }
            if ok {
                collector.append("Codex CLI marked as connected")
                codexLogCollector = nil
            }
            return ok
        } catch {
            collector.append("Connection test threw error: \(error.localizedDescription)")
            collector.append("Disposing Codex CLI provider resources after failure")
            await provider.dispose()
            guard codexSessionFence.allowsAuthenticationPublication(authenticationGeneration) else { return false }
            collector.append("Codex CLI provider disposed")
            let finalMessage = friendlyCodexMessage(for: error)
            applyCodexConnectionPhase(codexFailurePhase(for: finalMessage), error: finalMessage)
            collector.append("User guidance: \(finalMessage)")
            throw error
        }
    }

    private func friendlyCodexMessage(for error: Error) -> String {
        let message: String = if let providerError = error as? AIProviderError {
            switch providerError {
            case let .invalidConfiguration(detail):
                detail
            case let .apiError(source):
                source?.localizedDescription ?? "Unknown Codex CLI error"
            default:
                error.localizedDescription
            }
        } else {
            error.localizedDescription
        }

        if CodexProviderHelpers.isCodexExecutableUnavailableMessage(message)
            || CodexManagedAuthRecoveryClassifier.preservesAsUserFacingGuidance(message)
            || preservesCodexServerRequestGuidance(message)
        {
            return message
        }

        let lowered = message.lowercased()
        if lowered.contains("not installed") || lowered.contains("no such file") || lowered.contains("command not found") {
            return "The selected Codex runtime is unavailable. Reinstall RepoPrompt CE or configure a valid explicit override."
        }
        if lowered.contains("permission denied") {
            return "Permission denied. Ensure the 'codex' executable is accessible."
        }
        if lowered.contains("unauthorized") || lowered.contains("not authenticated") {
            return CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage
        }
        return message
    }

    func hasClaudeCodeTrace() -> Bool {
        claudeCodeLogCollector?.isEmpty == false
    }

    func dumpClaudeCodeTrace() throws -> URL {
        guard let collector = claudeCodeLogCollector else {
            throw CLIProcessLogCollectorError.noEntries
        }
        collector.append("Exporting trace to Downloads folder")
        let exportDate = Date()
        let url = try collector.writeMarkdownToDownloads(
            baseFilename: "RepoPrompt-ClaudeCodeTrace",
            title: "Claude Code Connection Trace",
            timestamp: exportDate
        )
        collector.append("Trace exported to \(url.lastPathComponent)")
        return url
    }

    func hasCodexTrace() -> Bool {
        codexLogCollector?.isEmpty == false
    }

    func shouldOfferCodexTraceDump() -> Bool {
        guard hasCodexTrace() else { return false }
        guard let codexError, !codexError.isEmpty else { return true }
        if isCodexUserActionablePathIssue(codexError) {
            return false
        }
        if CodexManagedAuthRecoveryClassifier.preservesAsUserFacingGuidance(codexError) {
            return false
        }
        let lowered = codexError.lowercased()
        if lowered.contains("not authenticated") || lowered.contains("run 'codex login'") {
            return false
        }
        return true
    }

    func dumpCodexTrace() throws -> URL {
        guard let collector = codexLogCollector else {
            throw CLIProcessLogCollectorError.noEntries
        }
        collector.append("Exporting trace to Downloads folder")
        let exportDate = Date()
        let url = try collector.writeMarkdownToDownloads(
            baseFilename: "RepoPrompt-CodexTrace",
            title: "Codex CLI Connection Trace",
            timestamp: exportDate
        )
        collector.append("Trace exported to \(url.lastPathComponent)")
        return url
    }

    // MARK: - OpenCode CLI / ACP

    func testOpenCodeConnection() async throws -> Bool {
        let collector = CLIProcessLogCollector()
        collector.append("OpenCode CLI connection test started")
        openCodeLogCollector = collector

        collector.append("Refreshing login-shell environment cache")
        await CLIEnvironmentCache.shared.invalidate()
        collector.append("Starting OpenCode ACP model discovery preflight")

        do {
            let snapshot = try await OpenCodeACPModelPollingService.shared.discoverOnce(workspacePath: nil)
            guard let snapshot else {
                throw AIProviderError.invalidConfiguration(detail: "OpenCode ACP preflight completed but no model metadata was discovered.")
            }
            collector.append("Discovered \(snapshot.models.options.count) OpenCode model option(s)")
            availableOpenCodeModelOptions = snapshot.models.options
            isOpenCodeConnected = true
            setContextBuilderProviderVerified(.openCode, verified: true)
            openCodeError = nil
            UserDefaults.standard.set(true, forKey: "OpenCodeCLIConnected")
            startOpenCodeModelsSubscriptionIfNeeded(workspacePath: nil)
            await updateAvailableModels()
            collector.append("OpenCode CLI marked as connected")
            openCodeLogCollector = nil
            NotificationCenter.default.post(
                name: .openCodeConnectionChanged,
                object: nil,
                userInfo: ["windowID": 0]
            )
            return true
        } catch {
            collector.append("Connection test threw error: \(error.localizedDescription)")
            isOpenCodeConnected = false
            setContextBuilderProviderVerified(.openCode, verified: false)
            openCodeError = friendlyOpenCodeMessage(for: error)
            UserDefaults.standard.set(false, forKey: "OpenCodeCLIConnected")
            stopOpenCodeModelsSubscription(clearModels: true)
            await updateAvailableModels()
            let finalMessage = openCodeError ?? error.localizedDescription
            collector.append("User guidance: \(finalMessage)")
            NotificationCenter.default.post(
                name: .openCodeConnectionChanged,
                object: nil,
                userInfo: ["windowID": 0]
            )
            throw error
        }
    }

    func disconnectOpenCode() {
        isOpenCodeConnected = false
        setContextBuilderProviderVerified(.openCode, verified: false)
        openCodeError = nil
        UserDefaults.standard.set(false, forKey: "OpenCodeCLIConnected")
        stopOpenCodeModelsSubscription(clearModels: true)
        Task { await updateAvailableModels() }
        NotificationCenter.default.post(
            name: .openCodeConnectionChanged,
            object: nil,
            userInfo: ["windowID": 0]
        )
    }

    private func friendlyOpenCodeMessage(for error: Error) -> String {
        if let providerError = error as? AIProviderError {
            switch providerError {
            case let .invalidConfiguration(detail):
                return detail
            case let .apiError(source):
                return source?.localizedDescription ?? "Unknown OpenCode CLI error"
            default:
                return error.localizedDescription
            }
        }
        let message = error.localizedDescription
        let lowered = message.lowercased()
        if lowered.contains("not installed") || lowered.contains("no such file") || lowered.contains("command not found") {
            return "OpenCode CLI is not installed. Install it and ensure `opencode` is available on PATH."
        }
        if lowered.contains("permission denied") {
            return "Permission denied. Ensure the `opencode` executable is accessible."
        }
        if lowered.contains("unauthorized") || lowered.contains("not authenticated") || lowered.contains("login") {
            return "OpenCode CLI is not authenticated. Run `opencode auth login` in your terminal."
        }
        if lowered.contains("does not advertise acp") || lowered.contains("acp support") {
            return "Installed OpenCode CLI does not support ACP. Update OpenCode and try again."
        }
        return message
    }

    func hasOpenCodeTrace() -> Bool {
        openCodeLogCollector?.isEmpty == false
    }

    func dumpOpenCodeTrace() throws -> URL {
        guard let collector = openCodeLogCollector else {
            throw CLIProcessLogCollectorError.noEntries
        }
        collector.append("Exporting trace to Downloads folder")
        let exportDate = Date()
        let url = try collector.writeMarkdownToDownloads(
            baseFilename: "RepoPrompt-OpenCodeTrace",
            title: "OpenCode CLI Connection Trace",
            timestamp: exportDate
        )
        collector.append("Trace exported to \(url.lastPathComponent)")
        return url
    }

    private func startOpenCodeModelsSubscriptionIfNeeded(workspacePath: String?) {
        guard !hasPreparedForWindowClose else { return }
        guard openCodeModelsTask == nil else { return }
        openCodeModelsTask = Task { [weak self, workspacePath] in
            let stream = await OpenCodeACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    availableOpenCodeModelOptions = snapshot.models.options
                    if snapshot.isLiveDiscovery {
                        setContextBuilderProviderVerified(.openCode, verified: true)
                    }
                }
                await self?.updateAvailableModels()
            }
        }
    }

    private func stopOpenCodeModelsSubscription(clearModels: Bool = false) {
        openCodeModelsTask?.cancel()
        openCodeModelsTask = nil
        if clearModels {
            availableOpenCodeModelOptions = []
        }
    }

    // MARK: - Cursor CLI / ACP

    #if DEBUG
        func test_waitForCursorModelRefresh() async {
            await cursorModelsRefreshTask?.value
        }
    #endif

    func refreshCursorModels() {
        guard !hasPreparedForWindowClose, isCursorConnected, cursorModelsRefreshTask == nil else { return }
        isDiscoveringCursorModels = true
        cursorModelDiscoveryMessage = nil
        cursorModelsRefreshTask = Task { [weak self] in
            let result = await cursorModelPollingService.refreshCatalog(workspacePath: nil)
            guard let self, !Task.isCancelled, !hasPreparedForWindowClose else { return }
            isDiscoveringCursorModels = false
            cursorModelsRefreshTask = nil
            if let message = result.errorMessage {
                cursorModelDiscoveryMessage = "\(message) Try Refresh Models again."
            } else if let count = result.advertisedCount {
                cursorModelDiscoveryMessage = "\(count) models advertised."
            }
        }
    }

    func testCursorConnection() async throws -> Bool {
        let collector = CLIProcessLogCollector()
        collector.append("Cursor Agent CLI connection test started")
        collector.append("Preferred Cursor model fallback: \(AgentModel.cursorAuto.rawValue)")
        cursorLogCollector = collector

        collector.append("Refreshing login-shell environment cache")
        await CLIEnvironmentCache.shared.invalidate()
        collector.append("Starting Cursor ACP model discovery preflight")

        do {
            let snapshot = try await cursorModelPollingService.discoverOnce(workspacePath: nil)
            let cursorOptions = AgentModelCatalog.options(
                for: .cursor,
                availability: AgentModelCatalog.AvailabilityContext(cursorAvailable: true, zaiConfigured: false)
            )
            if let snapshot {
                collector.append("Discovered \(snapshot.models.options.count) Cursor model option(s)")
                let reconciliationIssues = CursorAIModelCatalog.reconciliationIssues(comparedTo: snapshot.models)
                if reconciliationIssues.isEmpty {
                    collector.append("Release-gated Cursor model metadata matches the live catalog")
                } else {
                    collector.append("Release-gated Cursor model metadata has \(reconciliationIssues.count) live difference(s)")
                    for issue in reconciliationIssues {
                        collector.append("Cursor metadata difference: \(issue)")
                    }
                }
                availableCursorModelOptions = cursorOptions
            } else {
                collector.append("Cursor ACP preflight completed without dynamic model metadata; using Auto fallback")
                availableCursorModelOptions = cursorOptions
            }
            isCursorConnected = true
            setContextBuilderProviderVerified(.cursor, verified: true)
            cursorError = nil
            UserDefaults.standard.set(true, forKey: "CursorCLIConnected")
            startCursorModelsSubscriptionIfNeeded(workspacePath: nil)
            await updateAvailableModels()
            collector.append("Cursor Agent CLI marked as connected")
            cursorLogCollector = nil
            NotificationCenter.default.post(
                name: .cursorConnectionChanged,
                object: nil,
                userInfo: ["windowID": 0]
            )
            return true
        } catch {
            collector.append("Connection test threw error: \(error.localizedDescription)")
            isCursorConnected = false
            setContextBuilderProviderVerified(.cursor, verified: false)
            cursorError = friendlyCursorMessage(for: error)
            UserDefaults.standard.set(false, forKey: "CursorCLIConnected")
            stopCursorModelsSubscription(clearModels: true)
            await updateAvailableModels()
            let finalMessage = cursorError ?? error.localizedDescription
            collector.append("User guidance: \(finalMessage)")
            NotificationCenter.default.post(
                name: .cursorConnectionChanged,
                object: nil,
                userInfo: ["windowID": 0]
            )
            throw error
        }
    }

    func disconnectCursor() {
        isCursorConnected = false
        setContextBuilderProviderVerified(.cursor, verified: false)
        cursorError = nil
        UserDefaults.standard.set(false, forKey: "CursorCLIConnected")
        stopCursorModelsSubscription(clearModels: true)
        Task {
            await updateAvailableModels()
            resetPreferredModelIfNeeded(for: .cursor)
        }
        NotificationCenter.default.post(
            name: .cursorConnectionChanged,
            object: nil,
            userInfo: ["windowID": 0]
        )
    }

    private func friendlyCursorMessage(for error: Error) -> String {
        if let providerError = error as? AIProviderError {
            switch providerError {
            case let .invalidConfiguration(detail):
                return detail
            case let .apiError(source):
                return source?.localizedDescription ?? "Unknown Cursor Agent CLI error"
            default:
                return error.localizedDescription
            }
        }
        let message = error.localizedDescription
        let lowered = message.lowercased()
        if lowered.contains("not installed") || lowered.contains("no such file") || lowered.contains("command not found") || lowered.contains("not found") {
            return "Cursor Agent CLI ACP server was not found. Install Cursor Agent CLI and ensure `cursor-agent acp` or the verified `agent acp` entrypoint is available."
        }
        if lowered.contains("permission denied") {
            return "Permission denied. Ensure the Cursor `cursor-agent` or `agent` executable is accessible."
        }
        if lowered.contains("unauthorized") || lowered.contains("not authenticated") || lowered.contains("login") {
            return "Cursor Agent CLI is not authenticated. Set `CURSOR_API_KEY`/`CURSOR_AUTH_TOKEN` or complete Cursor login."
        }
        if lowered.contains("does not advertise acp") || lowered.contains("acp support") {
            return "Installed Cursor Agent CLI does not support ACP mode. Update Cursor Agent CLI and ensure `cursor-agent acp --help` or `agent acp --help` identifies Cursor ACP."
        }
        return message
    }

    func hasCursorTrace() -> Bool {
        cursorLogCollector?.isEmpty == false
    }

    func dumpCursorTrace() throws -> URL {
        guard let collector = cursorLogCollector else {
            throw CLIProcessLogCollectorError.noEntries
        }
        collector.append("Exporting trace to Downloads folder")
        let exportDate = Date()
        let url = try collector.writeMarkdownToDownloads(
            baseFilename: "RepoPrompt-CursorTrace",
            title: "Cursor Agent CLI Connection Trace",
            timestamp: exportDate
        )
        collector.append("Trace exported to \(url.lastPathComponent)")
        return url
    }

    private func startCursorModelsSubscriptionIfNeeded(workspacePath: String?) {
        guard !hasPreparedForWindowClose else { return }
        guard cursorModelsTask == nil else { return }
        cursorModelsTask = Task { [weak self, workspacePath] in
            let stream = await cursorModelPollingService.subscribe(workspacePath: workspacePath)
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    availableCursorModelOptions = AgentModelCatalog.options(
                        for: .cursor,
                        availability: AgentModelCatalog.AvailabilityContext(cursorAvailable: true, zaiConfigured: false)
                    )
                    if snapshot.isLiveDiscovery {
                        setContextBuilderProviderVerified(.cursor, verified: true)
                    }
                }
                await self?.updateAvailableModels()
            }
        }
    }

    private func stopCursorModelsSubscription(clearModels: Bool = false) {
        cursorModelsRefreshTask?.cancel()
        cursorModelsRefreshTask = nil
        isDiscoveringCursorModels = false
        cursorModelDiscoveryMessage = nil
        cursorModelsTask?.cancel()
        cursorModelsTask = nil
        if clearModels {
            availableCursorModelOptions = []
        }
    }

    // MARK: - Grok Build CLI / ACP

    func testGrokBuildConnection() async throws -> Bool {
        let collector = CLIProcessLogCollector()
        collector.append("Grok Build CLI connection test started")
        grokBuildLogCollector = collector

        collector.append("Refreshing login-shell environment cache")
        await CLIEnvironmentCache.shared.invalidate()
        collector.append("Starting Grok Build ACP model discovery preflight")

        do {
            let snapshot = try await GrokBuildACPModelPollingService.shared.discoverOnce(workspacePath: nil)
            let grokOptions = AgentModelCatalog.options(
                for: .grokBuild,
                availability: AgentModelCatalog.AvailabilityContext(grokBuildAvailable: true)
            )
            if let snapshot {
                collector.append("Discovered \(snapshot.models.options.count) Grok Build model option(s)")
                availableGrokBuildModelOptions = grokOptions
            } else {
                collector.append("Grok Build ACP preflight completed without dynamic model metadata; using Default")
                availableGrokBuildModelOptions = grokOptions
            }
            isGrokBuildConnected = true
            setContextBuilderProviderVerified(.grokBuild, verified: true)
            grokBuildError = nil
            UserDefaults.standard.set(true, forKey: "GrokBuildCLIConnected")
            startGrokBuildModelsSubscriptionIfNeeded(workspacePath: nil)
            await updateAvailableModels()
            collector.append("Grok Build CLI marked as connected")
            grokBuildLogCollector = nil
            NotificationCenter.default.post(
                name: .grokBuildConnectionChanged,
                object: nil,
                userInfo: ["windowID": 0]
            )
            return true
        } catch {
            collector.append("Connection test threw error: \(error.localizedDescription)")
            isGrokBuildConnected = false
            setContextBuilderProviderVerified(.grokBuild, verified: false)
            grokBuildError = Self.friendlyGrokBuildMessage(for: error)
            UserDefaults.standard.set(false, forKey: "GrokBuildCLIConnected")
            stopGrokBuildModelsSubscription(clearModels: true)
            await updateAvailableModels()
            let finalMessage = grokBuildError ?? error.localizedDescription
            collector.append("User guidance: \(finalMessage)")
            NotificationCenter.default.post(
                name: .grokBuildConnectionChanged,
                object: nil,
                userInfo: ["windowID": 0]
            )
            throw error
        }
    }

    func disconnectGrokBuild() {
        isGrokBuildConnected = false
        setContextBuilderProviderVerified(.grokBuild, verified: false)
        grokBuildError = nil
        UserDefaults.standard.set(false, forKey: "GrokBuildCLIConnected")
        stopGrokBuildModelsSubscription(clearModels: true)
        Task {
            await updateAvailableModels()
        }
        NotificationCenter.default.post(
            name: .grokBuildConnectionChanged,
            object: nil,
            userInfo: ["windowID": 0]
        )
    }

    static func friendlyGrokBuildMessage(for error: Error) -> String {
        if let providerError = error as? AIProviderError {
            switch providerError {
            case let .invalidConfiguration(detail):
                return detail
            case let .apiError(source):
                return source?.localizedDescription ?? "Unknown Grok Build CLI error"
            default:
                return error.localizedDescription
            }
        }
        let message = error.localizedDescription
        let lowered = message.lowercased()
        if lowered.contains("not installed") || lowered.contains("no such file") || lowered.contains("command not found") || lowered.contains("not found") {
            return "Grok Build CLI was not found. Install it (`npm i -g @xai-official/grok` or https://x.ai/cli/install.sh) and ensure `grok agent stdio` is available."
        }
        if lowered.contains("permission denied") {
            return "Permission denied. Ensure the `grok` executable is accessible."
        }
        if lowered.contains("unauthorized") || lowered.contains("not authenticated") || lowered.contains("login") {
            return "Grok Build is not authenticated. Run `grok login` or set `XAI_API_KEY`."
        }
        if lowered.contains("stdio") {
            return "Installed Grok Build CLI does not advertise the ACP stdio subcommand. Update Grok Build and ensure `grok agent --help` lists `stdio`."
        }
        if lowered.contains("authentication required") {
            return "Grok Build needs authentication. Run `grok login` in Terminal, or save a Grok (xAI) API key under Settings → API Providers, then try Connect again."
        }
        return message
    }

    func hasGrokBuildTrace() -> Bool {
        grokBuildLogCollector?.isEmpty == false
    }

    func dumpGrokBuildTrace() throws -> URL {
        guard let collector = grokBuildLogCollector else {
            throw CLIProcessLogCollectorError.noEntries
        }
        collector.append("Exporting trace to Downloads folder")
        let exportDate = Date()
        let url = try collector.writeMarkdownToDownloads(
            baseFilename: "RepoPrompt-GrokBuildTrace",
            title: "Grok Build CLI Connection Trace",
            timestamp: exportDate
        )
        collector.append("Trace exported to \(url.lastPathComponent)")
        return url
    }

    private func startGrokBuildModelsSubscriptionIfNeeded(workspacePath: String?) {
        guard !hasPreparedForWindowClose else { return }
        guard grokBuildModelsTask == nil else { return }
        grokBuildModelsTask = Task { [weak self, workspacePath] in
            let stream = await GrokBuildACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    availableGrokBuildModelOptions = AgentModelCatalog.options(
                        for: .grokBuild,
                        availability: AgentModelCatalog.AvailabilityContext(grokBuildAvailable: true)
                    )
                    if snapshot.isLiveDiscovery {
                        setContextBuilderProviderVerified(.grokBuild, verified: true)
                    }
                }
                await self?.updateAvailableModels()
            }
        }
    }

    private func stopGrokBuildModelsSubscription(clearModels: Bool = false) {
        grokBuildModelsTask?.cancel()
        grokBuildModelsTask = nil
        if clearModels {
            availableGrokBuildModelOptions = []
        }
    }

    func isCustomModelEnabled(_ modelName: String) -> Bool {
        customEnabledModelSet.contains(modelName)
    }

    // MARK: - Stand-alone Custom-Provider settings

    func saveCustomProviderMaxTokens() async throws {
        // Accept blank → nil  (model default)
        let trimmed = customProviderMaxTokensString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let config = try? CustomProviderConfiguration.load() else {
            throw AIProviderError.providerNotConfigured
        }
        var newConfig = config
        if let intVal = Int(trimmed), intVal > 0 {
            newConfig.maxTokens = intVal
        } else {
            newConfig.maxTokens = nil // 0 or invalid ⇒ use provider default
        }
        try CustomProviderConfiguration.save(newConfig)
        // No need to hit the network – just update cached string so UI stays in sync
        await MainActor.run {
            self.customProviderMaxTokensString = trimmed.isEmpty ? "" : trimmed
        }
    }

    func toggleCustomModel(_ modelName: String) {
        do {
            var config = try CustomProviderConfiguration.load()
            let isEnabled = !config.enabledModels.contains(modelName)
            config.updateModelSettings(model: modelName, isEnabled: isEnabled)
            try CustomProviderConfiguration.save(config)

            // Keep the in-memory cache in sync
            if isEnabled {
                customEnabledModelSet.insert(modelName)
            } else {
                customEnabledModelSet.remove(modelName)
            }

            Task {
                await updateAvailableModels()
            }
        } catch {
            print("Error toggling custom model: \(error)")
        }
    }

    func fetchOpenRouterModels() async {
        guard !openRouterApiKey.isEmpty else {
            return
        }

        await MainActor.run {
            isFetchingOpenRouterModels = true
            lastErrorMessage = nil
        }

        do {
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://openrouter.ai/api/v1",
                apiKey: openRouterApiKey,
                defaultModel: "openai/gpt-4o-mini",
                defaultTemperature: 0.7,
                customHeaders: [
                    "HTTP-Referer": "https://repoprompt.com/",
                    "X-Title": "Repo Prompt"
                ]
            )
            let models = try await provider.getAvailableModels()
            await MainActor.run {
                self.fetchedOpenRouterModels = Array(Set(models)).sorted()
                self.isFetchingOpenRouterModels = false
            }
        } catch {
            await MainActor.run {
                self.lastErrorMessage = "Failed to fetch OpenRouter models: \(error.localizedDescription)"
                self.fetchedOpenRouterModels = []
                self.isFetchingOpenRouterModels = false
            }
        }
    }

    // MARK: - Remote-model fetch helpers

    // SEARCH-HELPER: OpenAI Base URL, Custom Base URL, Normalization
    private func normalizedOpenAIBaseURL(_ raw: String) -> String {
        let (base, _) = normalizedOpenAIBaseURLAndVersion(raw)
        return base
    }

    private func normalizedOpenAIBaseURLAndVersion(_ raw: String?) -> (String, String?) {
        let (u, v) = OpenAIURLHelper.splitBaseURLAndVersion(raw)
        return (u?.absoluteString ?? "", v)
    }

    private func updateOpenAIModels() async {
        guard isOpenAIKeyValid else { return }
        do {
            // Compute base + version from current field (fallback to stored version if not present in field)
            let (baseFromField, versionFromField) = normalizedOpenAIBaseURLAndVersion(openAIBaseURL)
            let base = baseFromField.isEmpty ? "https://api.openai.com" : baseFromField
            let version = versionFromField ?? (UserDefaults.standard.string(forKey: "customOpenAIVersionOverride") ?? "v1")

            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: base,
                apiKey: openAIApiKey,
                defaultModel: "gpt-3.5-turbo",
                defaultTemperature: 0.7,
                apiVersion: version,
                httpCredentialConsentEndpoint: openAIHTTPConsentEndpoint
            )
            let models = try await provider.getAvailableModels()
            await MainActor.run { availableOpenAIModels = models }
        } catch {
            await MainActor.run { availableOpenAIModels = [] }
        }
        await updateAvailableModels()
    }

    private func updateDeepSeekModels() async {
        guard isDeepSeekKeyValid else { return }
        do {
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://api.deepseek.com/v1",
                apiKey: deepSeekApiKey,
                defaultModel: "deepseek-chat",
                defaultTemperature: 0.7
            )
            let models = try await provider.getAvailableModels()
            await MainActor.run { availableDeepSeekModels = models }
        } catch {
            await MainActor.run { availableDeepSeekModels = [] }
        }
        await updateAvailableModels()
    }

    private func updateFireworksModels() async {
        guard isFireworksKeyValid else { return }
        do {
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://api.fireworks.ai/inference/v1",
                apiKey: fireworksApiKey,
                defaultModel: "accounts/fireworks/models/llama-v4-maverick",
                defaultTemperature: 0.7
            )
            let models = try await provider.getAvailableModels()
            await MainActor.run { availableFireworksModels = models }
        } catch {
            await MainActor.run { availableFireworksModels = [] }
        }
        await updateAvailableModels()
    }

    /// Starts a subscription to the centralized Codex model polling service.
    /// Replaces the previous ephemeral-client one-shot refresh.
    private func startCodexModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose else { return }
        guard codexModelsTask == nil else { return }
        let codexModelPollingService = codexModelPollingService
        codexModelsTask = Task { [weak self, codexModelPollingService] in
            guard let self else { return }

            // subscribe() starts the polling loop if idle and immediately yields the latest
            // snapshot (if available). The polling loop refreshes immediately on first tick,
            // so no explicit refreshNow() is needed here.
            let stream = await codexModelPollingService.subscribe()
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                let didPublish = await MainActor.run {
                    guard snapshot.isAuthorizedForPublication else { return false }
                    self.availableCodexModels = snapshot.models
                    return true
                }
                guard didPublish else { continue }
                await updateAvailableModels()
            }
        }
    }

    private func stopCodexModelsSubscription() {
        codexModelsTask?.cancel()
        codexModelsTask = nil
    }

    #if DEBUG
        func test_refreshManagedCodexAccountSnapshotIfConnected() async {
            await refreshManagedCodexAccountSnapshotIfConnected()
        }

        func test_applyAuthoritativeCodexDisconnectedState() {
            applyAuthoritativeCodexDisconnectedState()
        }

        func test_startCodexModelsSubscriptionIfNeeded() {
            startCodexModelsSubscriptionIfNeeded()
        }

        var test_hasCodexModelsSubscriptionTask: Bool {
            codexModelsTask != nil
        }

        var test_hasPreparedForWindowClose: Bool {
            hasPreparedForWindowClose
        }

        var test_hasFinishedInitialStoredDataLoad: Bool {
            hasLoadedStoredData && !isLoadingStoredData
        }

        var test_initialLoadTask: Task<Void, Never>? {
            initialLoadTask
        }

        var test_hasContextBuilderProviderValidationTask: Bool {
            contextBuilderProviderValidationTask != nil
        }

        func test_cancelAndDrainCodexModelsSubscription() async {
            let task = codexModelsTask
            task?.cancel()
            codexModelsTask = nil
            await task?.value
        }
    #endif

    private func updateGrokModels() async {
        guard isGrokKeyValid else { return }
        do {
            // GrokProvider inherits from OpenAIProvider, so CustomOpenAIProvider can be used for model listing
            // if Grok's /models endpoint is OpenAI-compatible.
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://api.x.ai/v1", // Grok API base URL for models
                apiKey: grokApiKey,
                defaultModel: "grok-3-mini-beta", // A known Grok model
                defaultTemperature: 0.7
            )
            let models = try await provider.getAvailableModels()
            await MainActor.run { availableGrokModels = models }
        } catch {
            await MainActor.run { availableGrokModels = [] }
            print("Error fetching Grok models: \(error.asFriendlyString())")
        }
        await updateAvailableModels()
    }

    private func updateGroqModels() async {
        guard isGroqKeyValid else { return }
        do {
            // GroqProvider inherits from OpenAIProvider, so CustomOpenAIProvider can be used for model listing
            // if Groq's /models endpoint is OpenAI-compatible.
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://api.groq.com/openai/v1", // Groq API base URL for models
                apiKey: groqApiKey,
                defaultModel: "moonshotai/kimi-k2-instruct", // Default Groq model
                defaultTemperature: 0.7
            )
            let models = try await provider.getAvailableModels()
            await MainActor.run { availableGroqModels = models }
        } catch {
            await MainActor.run { availableGroqModels = [] }
            print("Error fetching Groq models: \(error.asFriendlyString())")
        }
        await updateAvailableModels()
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
