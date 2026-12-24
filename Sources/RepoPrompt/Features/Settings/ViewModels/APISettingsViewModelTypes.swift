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

#if DEBUG
    private var apiSettingsViewModelDebugLoggingEnabled = false
    func apiSettingsViewModelDebugLog(_ message: @autoclosure () -> String) {
        guard apiSettingsViewModelDebugLoggingEnabled else { return }
        print("[APISettingsViewModel] \(message())")
    }
#else
    func apiSettingsViewModelDebugLog(_ message: @autoclosure () -> String) {}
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

// MARK: - Combine Event Bridge

/// Bridges `@Observable` mutations on `APISettingsViewModel` to Combine publishers for non-view
/// subscribers (ViewModels, routers, and tests) without re-introducing `ObservableObject` fan-out.
@MainActor
final class APISettingsEventBus {
    private struct AvailabilityInputs: Equatable {
        let isClaudeCodeConnected: Bool
        let isCodexConnected: Bool
        let isOpenCodeConnected: Bool
        let isCursorConnected: Bool
        let isGrokBuildConnected: Bool
        let isAntigravityRuntimeInstalled: Bool
        let isAntigravityCLIInstalled: Bool
        let isAntigravityConnected: Bool
        let isDevinRuntimeInstalled: Bool
        let claudeCodeCLIStatus: ClaudeCodeCLIStatus
        let compatibleBackendConfigs: [ClaudeCodeCompatibleBackendID: ClaudeCodeCompatibleBackendConfig]
        let compatibleBackendSecretPresence: [ClaudeCodeCompatibleBackendID: Bool]
    }

    private struct ReadinessInputs: Equatable {
        let isAnthropicKeyValid: Bool
        let isOpenAIKeyValid: Bool
        let isGeminiKeyValid: Bool
        let isAzureKeyValid: Bool
        let isOpenRouterKeyValid: Bool
        let isOllamaURLValid: Bool
        let isOllamaModelValid: Bool
        let isDeepSeekKeyValid: Bool
        let isFireworksKeyValid: Bool
        let isCustomProviderValid: Bool
        let isGrokKeyValid: Bool
        let isGroqKeyValid: Bool
        let isZaiKeyValid: Bool
        let isAntigravityCLIInstalled: Bool
    }

    private struct OnboardingInputs: Equatable {
        let isClaudeCodeConnected: Bool
        let claudeCodeError: String?
        let isCodexConnected: Bool
        let codexError: String?
        let isOpenCodeConnected: Bool
        let openCodeError: String?
        let isCursorConnected: Bool
        let cursorError: String?
        let isGrokBuildConnected: Bool
        let grokBuildError: String?
        let isAntigravityConnected: Bool
        let isAntigravityRuntimeInstalled: Bool
        let isTestingAntigravity: Bool
        let antigravityError: String?
        let isOpenAIKeyValid: Bool
    }

    private struct AutoApplyInputs: Equatable {
        let isClaudeCodeConnected: Bool
        let isCodexConnected: Bool
        let isCursorConnected: Bool
        let isOpenAIKeyValid: Bool
    }

    private struct WatchedSnapshot: Equatable {
        let availability: AvailabilityInputs
        let readiness: ReadinessInputs
        let onboarding: OnboardingInputs
        let autoApply: AutoApplyInputs
        let isAntigravityConnected: Bool
    }

    private weak var owner: APISettingsViewModel?
    private var isActive = false
    private var dispatchScheduled = false
    private var lastSnapshot: WatchedSnapshot?

    private let availableModelsSubject = CurrentValueSubject<[AIModel], Never>([])
    private let agentAvailabilitySubject = CurrentValueSubject<AgentModelCatalog.AvailabilityContext, Never>(.none)
    private let isCLIAvailabilityInitializedSubject = CurrentValueSubject<Bool, Never>(false)
    private let directConnectedCLIProvidersSubject = CurrentValueSubject<Set<AgentProviderKind>, Never>([])
    private let contextBuilderProviderValidationSubject = CurrentValueSubject<(verifiedProviders: Set<AgentProviderKind>, isComplete: Bool), Never>(([], false))
    private let codexModelsChangedSubject = PassthroughSubject<Void, Never>()
    private let acpModelOptionsChangedSubject = PassthroughSubject<Void, Never>()
    private let providerReadinessChangedSubject = PassthroughSubject<Void, Never>()
    private let onboardingProviderStatusChangedSubject = PassthroughSubject<Void, Never>()
    private let recommendationAutoApplyTriggerSubject = PassthroughSubject<Void, Never>()
    private let antigravityConnectionChangedSubject = PassthroughSubject<Void, Never>()

    var availableModelsChanges: AnyPublisher<[AIModel], Never> {
        availableModelsSubject.eraseToAnyPublisher()
    }

    var agentAvailabilityChanges: AnyPublisher<AgentModelCatalog.AvailabilityContext, Never> {
        agentAvailabilitySubject.eraseToAnyPublisher()
    }

    var isCLIAvailabilityInitializedChanges: AnyPublisher<Bool, Never> {
        isCLIAvailabilityInitializedSubject.eraseToAnyPublisher()
    }

    var directConnectedCLIProvidersChanges: AnyPublisher<Set<AgentProviderKind>, Never> {
        directConnectedCLIProvidersSubject.eraseToAnyPublisher()
    }

    var contextBuilderProviderValidationChanges: AnyPublisher<(verifiedProviders: Set<AgentProviderKind>, isComplete: Bool), Never> {
        contextBuilderProviderValidationSubject.eraseToAnyPublisher()
    }

    var availableCodexModelsChanges: AnyPublisher<Void, Never> {
        codexModelsChangedSubject.eraseToAnyPublisher()
    }

    var acpModelOptionsChanges: AnyPublisher<Void, Never> {
        acpModelOptionsChangedSubject.eraseToAnyPublisher()
    }

    var providerReadinessChanges: AnyPublisher<Void, Never> {
        providerReadinessChangedSubject.eraseToAnyPublisher()
    }

    var onboardingProviderStatusChanges: AnyPublisher<Void, Never> {
        onboardingProviderStatusChangedSubject.eraseToAnyPublisher()
    }

    var recommendationAutoApplyTriggerChanges: AnyPublisher<Void, Never> {
        recommendationAutoApplyTriggerSubject.prepend(()).eraseToAnyPublisher()
    }

    var antigravityConnectionChanges: AnyPublisher<Void, Never> {
        antigravityConnectionChangedSubject.eraseToAnyPublisher()
    }

    func start(observing owner: APISettingsViewModel) {
        self.owner = owner
        isActive = true
        lastSnapshot = armObservation(for: owner)
    }

    func stop() {
        isActive = false
        dispatchScheduled = false
        owner = nil
    }

    func sendAvailableModels(_ models: [AIModel]) {
        availableModelsSubject.send(models)
    }

    func sendAgentAvailability(_ availability: AgentModelCatalog.AvailabilityContext) {
        agentAvailabilitySubject.send(availability)
    }

    func sendCLIAvailabilityInitialized(_ initialized: Bool) {
        isCLIAvailabilityInitializedSubject.send(initialized)
    }

    func sendDirectConnectedCLIProviders(_ providers: Set<AgentProviderKind>) {
        directConnectedCLIProvidersSubject.send(providers)
    }

    func sendContextBuilderValidation(verified: Set<AgentProviderKind>, isComplete: Bool) {
        contextBuilderProviderValidationSubject.send((verified, isComplete))
    }

    func sendCodexModelsChanged() {
        codexModelsChangedSubject.send()
    }

    func sendACPModelOptionsChanged() {
        acpModelOptionsChangedSubject.send()
    }

    private func armObservation(for owner: APISettingsViewModel) -> WatchedSnapshot {
        withObservationTracking {
            Self.captureSnapshot(from: owner)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleDispatch()
            }
        }
    }

    private func scheduleDispatch() {
        guard isActive, !dispatchScheduled else { return }
        dispatchScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.drainObservation()
        }
    }

    private func drainObservation() {
        guard isActive, let owner else { return }
        dispatchScheduled = false
        let previous = lastSnapshot
        // Re-arm before notifying subscribers so mutations triggered by sinks are observed.
        let next = armObservation(for: owner)
        lastSnapshot = next
        guard let previous else { return }

        if next.availability != previous.availability {
            owner.refreshDirectConnectedCLIProviders()
            owner.refreshAgentAvailability()
        }
        if next.readiness != previous.readiness {
            providerReadinessChangedSubject.send()
        }
        if next.onboarding != previous.onboarding {
            onboardingProviderStatusChangedSubject.send()
        }
        if next.autoApply != previous.autoApply {
            recommendationAutoApplyTriggerSubject.send()
        }
        if next.isAntigravityConnected != previous.isAntigravityConnected {
            antigravityConnectionChangedSubject.send()
        }
    }

    private static func captureSnapshot(from owner: APISettingsViewModel) -> WatchedSnapshot {
        WatchedSnapshot(
            availability: AvailabilityInputs(
                isClaudeCodeConnected: owner.isClaudeCodeConnected,
                isCodexConnected: owner.isCodexConnected,
                isOpenCodeConnected: owner.isOpenCodeConnected,
                isCursorConnected: owner.isCursorConnected,
                isGrokBuildConnected: owner.isGrokBuildConnected,
                isAntigravityRuntimeInstalled: owner.isAntigravityRuntimeInstalled,
                isAntigravityCLIInstalled: owner.isAntigravityCLIInstalled,
                isAntigravityConnected: owner.isAntigravityConnected,
                isDevinRuntimeInstalled: owner.isDevinRuntimeInstalled,
                claudeCodeCLIStatus: owner.claudeCodeCLIStatus,
                compatibleBackendConfigs: owner.compatibleBackendConfigs,
                compatibleBackendSecretPresence: owner.compatibleBackendSecretPresence
            ),
            readiness: ReadinessInputs(
                isAnthropicKeyValid: owner.isAnthropicKeyValid,
                isOpenAIKeyValid: owner.isOpenAIKeyValid,
                isGeminiKeyValid: owner.isGeminiKeyValid,
                isAzureKeyValid: owner.isAzureKeyValid,
                isOpenRouterKeyValid: owner.isOpenRouterKeyValid,
                isOllamaURLValid: owner.isOllamaURLValid,
                isOllamaModelValid: owner.isOllamaModelValid,
                isDeepSeekKeyValid: owner.isDeepSeekKeyValid,
                isFireworksKeyValid: owner.isFireworksKeyValid,
                isCustomProviderValid: owner.isCustomProviderValid,
                isGrokKeyValid: owner.isGrokKeyValid,
                isGroqKeyValid: owner.isGroqKeyValid,
                isZaiKeyValid: owner.isZaiKeyValid,
                isAntigravityCLIInstalled: owner.isAntigravityCLIInstalled
            ),
            onboarding: OnboardingInputs(
                isClaudeCodeConnected: owner.isClaudeCodeConnected,
                claudeCodeError: owner.claudeCodeError,
                isCodexConnected: owner.isCodexConnected,
                codexError: owner.codexError,
                isOpenCodeConnected: owner.isOpenCodeConnected,
                openCodeError: owner.openCodeError,
                isCursorConnected: owner.isCursorConnected,
                cursorError: owner.cursorError,
                isGrokBuildConnected: owner.isGrokBuildConnected,
                grokBuildError: owner.grokBuildError,
                isAntigravityConnected: owner.isAntigravityConnected,
                isAntigravityRuntimeInstalled: owner.isAntigravityRuntimeInstalled,
                isTestingAntigravity: owner.isTestingAntigravity,
                antigravityError: owner.antigravityError,
                isOpenAIKeyValid: owner.isOpenAIKeyValid
            ),
            autoApply: AutoApplyInputs(
                isClaudeCodeConnected: owner.isClaudeCodeConnected,
                isCodexConnected: owner.isCodexConnected,
                isCursorConnected: owner.isCursorConnected,
                isOpenAIKeyValid: owner.isOpenAIKeyValid
            ),
            isAntigravityConnected: owner.isAntigravityConnected
        )
    }
}
