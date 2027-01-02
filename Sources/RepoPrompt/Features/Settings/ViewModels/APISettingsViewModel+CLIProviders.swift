import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptFoundation
import RepoPromptHTTPProviders
import RepoPromptProcess
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import SwiftUI

extension APISettingsViewModel {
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
            setClaudeCodeCLIStatus(.binaryPresent)
            notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
            return true
        }

        setClaudeCodeCLIStatus(.probing)
        defer {
            if claudeCodeCLIStatus == .probing { setClaudeCodeCLIStatus(previousStatus) }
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
        config.ensureAdditionalPaths(CLILaunchProfiles.claudeCodeProviderSpecificPaths)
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
                setClaudeCodeCLIStatus(.binaryMissing(message: Self.claudeCodeBinaryUnavailableMessage(from: result)))
                notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
                await refreshClaudeFamilyModelAvailabilityIfNeeded(previousAvailability: previousAvailability)
                return false
            }
            setClaudeCodeCLIStatus(.binaryPresent)
            notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
            await refreshClaudeFamilyModelAvailabilityIfNeeded(previousAvailability: previousAvailability)
            return true
        } catch {
            collector.append("Claude Code binary probe failed: \(error.localizedDescription)")
            await runner.cancelAll()
            guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
            setClaudeCodeCLIStatus(.binaryMissing(message: Self.claudeCodeBinaryUnavailableMessage(from: error)))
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
            setCompatibleBackendLastTestResult(result, for: id)
            return result
        }

        let binaryPresent = await refreshClaudeCodeBinaryStatus()
        guard binaryPresent else {
            let result = ClaudeCompatibleBackendTestResult.binaryMissing(message: currentClaudeCodeBinaryUnavailableMessage)
            setCompatibleBackendLastTestResult(result, for: id)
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
            setCompatibleBackendLastTestResult(result, for: id)
            return result
        } catch {
            await provider.dispose()
            let result = Self.compatibleBackendTestResult(from: error)
            setCompatibleBackendLastTestResult(result, for: id)
            if case let .binaryMissing(message) = result {
                let previousStatus = claudeCodeCLIStatus
                setClaudeCodeCLIStatus(.binaryMissing(message: message))
                notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
            }
            return result
        }
    }

    func invalidateCompatibleBackendTestResult(for id: ClaudeCodeCompatibleBackendID) {
        setCompatibleBackendLastTestResult(nil, for: id)
    }

    var currentClaudeCodeBinaryUnavailableMessage: String {
        if case let .binaryMissing(message) = claudeCodeCLIStatus {
            return message
        }
        return "Claude Code CLI isn't installed or isn't on PATH."
    }

    static func claudeCodeBinaryUnavailableMessage(from result: CLIProcessRunner.Result) -> String {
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

    static func claudeCodeBinaryUnavailableMessage(from error: Error) -> String {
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

    static func compatibleBackendTestResult(from error: Error) -> ClaudeCompatibleBackendTestResult {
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

    static func errorLooksLikeClaudeCodeBinaryMissing(_ error: Error) -> Bool {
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

    static func friendlyClaudeCodeErrorMessage(_ error: Error) -> String {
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

    func modelBehaviorKind(_ behavior: ClaudeCodeCompatibleBackendConfig.ModelBehavior) -> String {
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

    func notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus _: ClaudeCodeCLIStatus) {
        refreshAgentAvailability()
    }

    func queueClaudeFamilyModelAvailabilityRefreshIfNeeded(previousAvailability: Bool) {
        guard previousAvailability != isClaudeFamilyModelProviderAvailable else { return }
        Task { await self.updateAvailableModels() }
    }

    func refreshClaudeFamilyModelAvailabilityIfNeeded(previousAvailability: Bool) async {
        guard previousAvailability != isClaudeFamilyModelProviderAvailable else { return }
        await updateAvailableModels()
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
                await SettingsProviderRuntimeAccess.quota?.invalidateClaudeQuota()
            }
            setContextBuilderProviderVerified(.claudeCode, verified: true)
            setClaudeCodeCLIStatus(.binaryPresent)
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
            setClaudeCodeCLIStatus(
                Self.errorLooksLikeClaudeCodeBinaryMissing(error)
                    ? .binaryMissing(message: "Claude Code CLI isn't installed or isn't on PATH.")
                    : .binaryPresent
            )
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

    func applyCodexConnectionState(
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
        setCodexConnectionPhase(phase)
        UserDefaults.standard.set(connected, forKey: "CodexCLIConnected")
        if connected {
            startCodexModelsSubscriptionIfNeeded()
        } else {
            stopCodexModelsSubscription()
            setAvailableCodexModels([])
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

    func applyCodexConnectionPhase(_ phase: CodexConnectionPhase, error: String? = nil) {
        setCodexConnectionPhase(phase)
        codexError = error
    }

    func codexFailurePhase(for message: String) -> CodexConnectionPhase {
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

    func preservesCodexServerRequestGuidance(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("account/chatgptauthtokens/refresh")
            || lowered.contains("unsupported codex server request method:")
    }

    func isCodexUserActionablePathIssue(_ message: String) -> Bool {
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
        setCodexManagedLoginFlow(nil)
        guard let runtimeHost = SettingsProviderRuntimeAccess.managedAuth else {
            let message = "Managed Codex sign out is unavailable."
            applyCodexConnectionPhase(.failed(message: message), error: message)
            throw AIProviderError.invalidConfiguration(detail: message)
        }
        let result = await runtimeHost.stopCodexSessionsAndSignOut()
        switch result {
        case .signedOut:
            codexLogCollector = nil
            setManagedCodexAccount(nil)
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
            setManagedCodexAccount(nil)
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
            setManagedCodexAccount(nil)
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

        let result = await codexManagedAuthRecovery.startManagedChatgptLogin { url in
            await openURL(url)
        }
        guard codexManagedLoginOperationID == operationID,
              codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        else { return false }
        switch result {
        case let .authenticated(account):
            guard codexSessionFence.finishAuthentication(token: authenticationGeneration) else { return false }
            setManagedCodexAccount(account)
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
            setManagedCodexAccount(nil)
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
            setManagedCodexAccount(nil)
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
            setManagedCodexAccount(nil)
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

        let result = await codexManagedAuthRecovery.startManagedChatgptDeviceCodeLogin { code, isInitiator in
            await presentDeviceCode(code, isInitiator)
        }
        guard codexManagedLoginOperationID == operationID,
              codexSessionFence.allowsAuthenticationPublication(authenticationGeneration)
        else { return false }
        switch result {
        case let .authenticated(account):
            guard codexSessionFence.finishAuthentication(token: authenticationGeneration) else { return false }
            setManagedCodexAccount(account)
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
            setManagedCodexAccount(nil)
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
            setManagedCodexAccount(nil)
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

    func beginCodexManagedLogin(flow: CodexManagedLoginFlow) -> UUID {
        let operationID = UUID()
        codexManagedLoginOperationID = operationID
        setCodexManagedLoginFlow(flow)
        return operationID
    }

    func finishCodexManagedLogin(operationID: UUID) {
        guard codexManagedLoginOperationID == operationID else { return }
        codexManagedLoginOperationID = nil
        setCodexManagedLoginFlow(nil)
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
            setManagedCodexAccount(account)
            collector.append("Codex managed authentication preflight succeeded")
        case let .requiresUserLogin(message):
            setManagedCodexAccount(nil)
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

    func friendlyCodexMessage(for error: Error) -> String {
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
            setAvailableOpenCodeModelOptions(snapshot.models.options)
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

    func friendlyOpenCodeMessage(for error: Error) -> String {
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

    func startOpenCodeModelsSubscriptionIfNeeded(workspacePath: String?) {
        guard !hasPreparedForWindowClose else { return }
        guard openCodeModelsTask == nil else { return }
        openCodeModelsTask = Task { [weak self, workspacePath] in
            let stream = await OpenCodeACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    setAvailableOpenCodeModelOptions(snapshot.models.options)
                    if snapshot.isLiveDiscovery {
                        setContextBuilderProviderVerified(.openCode, verified: true)
                    }
                }
                await self?.updateAvailableModels()
            }
        }
    }

    func stopOpenCodeModelsSubscription(clearModels: Bool = false) {
        openCodeModelsTask?.cancel()
        openCodeModelsTask = nil
        if clearModels {
            setAvailableOpenCodeModelOptions([])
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
        setIsDiscoveringCursorModels(true)
        setCursorModelDiscoveryMessage(nil)
        cursorModelsRefreshTask = Task { [weak self] in
            let result = await cursorModelPollingService.refreshCatalog(workspacePath: nil)
            guard let self, !Task.isCancelled, !hasPreparedForWindowClose else { return }
            setIsDiscoveringCursorModels(false)
            cursorModelsRefreshTask = nil
            if let message = result.errorMessage {
                setCursorModelDiscoveryMessage("\(message) Try Refresh Models again.")
            } else if let count = result.advertisedCount {
                setCursorModelDiscoveryMessage("\(count) models advertised.")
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
                setAvailableCursorModelOptions(cursorOptions)
            } else {
                collector.append("Cursor ACP preflight completed without dynamic model metadata; using Auto fallback")
                setAvailableCursorModelOptions(cursorOptions)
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

    func friendlyCursorMessage(for error: Error) -> String {
        Self.friendlyCursorMessage(for: error)
    }

    private static func unifiedCursorMessage(_ detail: String) -> String? {
        guard detail.contains(CursorACPLaunchResolutionError.unifiedMarker) else { return nil }
        let guidance = "Grok Build was detected. Connect Grok Build in Settings → CLI Providers. It supports Cursor and xAI accounts."
        for source in [ShellEnvironmentSource.enrichedFallback, .previousCapturedFallback] {
            if let hint = AgentCLILaunchDiagnostics.fallbackEnvironmentHint(for: source), detail.contains(hint) {
                return "\(guidance) \(hint)"
            }
        }
        return guidance
    }

    static func friendlyCursorMessage(for error: Error) -> String {
        if let providerError = error as? AIProviderError {
            switch providerError {
            case let .invalidConfiguration(detail):
                return unifiedCursorMessage(detail) ?? detail
            case let .apiError(source):
                return source?.localizedDescription ?? "Unknown Cursor Agent CLI error"
            default:
                return error.localizedDescription
            }
        }
        let message = error.localizedDescription
        let lowered = message.lowercased()
        if let guidance = unifiedCursorMessage(message) { return guidance }
        if error is CursorACPLaunchResolutionError { return message }
        if lowered.contains("not installed") || lowered.contains("no such file") || lowered.contains("command not found") || lowered.contains("not found") {
            return "Cursor CLI was not found. \(CursorACPLaunchResolutionError.setupGuidance)"
        }
        if lowered.contains("permission denied") {
            return "Permission denied. Ensure the Cursor `cursor-agent` or `agent` executable is accessible."
        }
        if lowered.contains("unauthorized") || lowered.contains("not authenticated") || lowered.contains("login") {
            return "Cursor Agent CLI is not authenticated. Set `CURSOR_API_KEY`/`CURSOR_AUTH_TOKEN` or complete Cursor login. Note: Cursor CLI has rebranded to Grok Build."
        }
        if lowered.contains("does not advertise acp") || lowered.contains("acp support") {
            return "Installed Cursor Agent CLI does not support legacy Cursor ACP mode. Cursor CLI has been unified into Grok Build — connect Grok Build in Settings → CLI Providers instead."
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

    func startCursorModelsSubscriptionIfNeeded(workspacePath: String?) {
        guard !hasPreparedForWindowClose else { return }
        guard cursorModelsTask == nil else { return }
        cursorModelsTask = Task { [weak self, workspacePath] in
            let stream = await cursorModelPollingService.subscribe(workspacePath: workspacePath)
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    setAvailableCursorModelOptions(AgentModelCatalog.options(
                        for: .cursor,
                        availability: AgentModelCatalog.AvailabilityContext(cursorAvailable: true, zaiConfigured: false)
                    ))
                    if snapshot.isLiveDiscovery {
                        setContextBuilderProviderVerified(.cursor, verified: true)
                    }
                }
                await self?.updateAvailableModels()
            }
        }
    }

    func stopCursorModelsSubscription(clearModels: Bool = false) {
        cursorModelsRefreshTask?.cancel()
        cursorModelsRefreshTask = nil
        setIsDiscoveringCursorModels(false)
        setCursorModelDiscoveryMessage(nil)
        cursorModelsTask?.cancel()
        cursorModelsTask = nil
        if clearModels {
            setAvailableCursorModelOptions([])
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
                setAvailableGrokBuildModelOptions(grokOptions)
            } else {
                collector.append("Grok Build ACP preflight completed without dynamic model metadata; using Default")
                setAvailableGrokBuildModelOptions(grokOptions)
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
            if error is GrokBuildACPLaunchResolutionError { return message }
            return "Grok Build CLI (formerly Cursor CLI) was not found. \(GrokBuildACPLaunchResolutionError.setupGuidance)"
        }
        if lowered.contains("permission denied") {
            return "Permission denied. Ensure the `grok` executable is accessible."
        }
        if lowered.contains("unauthorized") || lowered.contains("not authenticated") || lowered.contains("login") {
            return "Grok Build is not authenticated. Run `grok login` (works with Cursor or xAI accounts) or set `XAI_API_KEY`."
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

    func startGrokBuildModelsSubscriptionIfNeeded(workspacePath: String?) {
        guard !hasPreparedForWindowClose else { return }
        guard grokBuildModelsTask == nil else { return }
        grokBuildModelsTask = Task { [weak self, workspacePath] in
            let stream = await GrokBuildACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    setAvailableGrokBuildModelOptions(AgentModelCatalog.options(
                        for: .grokBuild,
                        availability: AgentModelCatalog.AvailabilityContext(grokBuildAvailable: true)
                    ))
                    if snapshot.isLiveDiscovery {
                        setContextBuilderProviderVerified(.grokBuild, verified: true)
                    }
                }
                await self?.updateAvailableModels()
            }
        }
    }

    func stopGrokBuildModelsSubscription(clearModels: Bool = false) {
        grokBuildModelsTask?.cancel()
        grokBuildModelsTask = nil
        if clearModels {
            setAvailableGrokBuildModelOptions([])
        }
    }
}
