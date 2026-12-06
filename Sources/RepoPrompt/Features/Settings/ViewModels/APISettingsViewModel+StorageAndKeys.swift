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

extension APISettingsViewModel {
    @MainActor
    func loadNonSecretStoredData() {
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
            setClaudeCodeCLIStatus(.binaryPresent)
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
            setCustomEnabledModelSet(customConfig.enabledModels)
            customProviderMaxTokensString = String(customConfig.maxTokens ?? 8192)
            customProviderIncludeContentType = customConfig.includeContentTypeHeader
            isCustomProviderValid = true
        } else {
            customProviderURL = ""
            availableCustomModels = []
            setCustomEnabledModelSet([])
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
            setIsContextBuilderProviderValidationComplete(true)
            contextBuilderProviderValidationTask = nil
        }
        contextBuilderProviderValidationTask = task
        await task.value
    }

    func probeCachedClaudeCodeConnection(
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
        config.ensureAdditionalPaths(CLILaunchProfiles.claudeCodeProviderSpecificPaths)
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
                setClaudeCodeCLIStatus(.binaryPresent)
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

    func probeCachedCodexConnection(ifNeeded: Bool) async -> Bool {
        guard ifNeeded else { return false }
        let publicationToken = codexSessionFence.capturePublicationToken()
        let refreshResult = await codexManagedAuthRecovery.refreshManagedAccount()
        guard codexSessionFence.allowsAuthenticationPublication(publicationToken) else { return false }
        switch refreshResult {
        case let .recovered(account):
            setManagedCodexAccount(account)
            return true
        case .requiresUserLogin:
            setManagedCodexAccount(nil)
            return false
        case .temporarilyUnavailable, .executableUnavailable:
            // A transport or runtime failure says nothing about the saved connection.
            return false
        }
    }

    func probeCachedOpenCodeConnection(ifNeeded: Bool) async -> Bool {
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

    func probeCachedCursorConnection(ifNeeded: Bool) async -> Bool {
        guard ifNeeded else { return false }
        if let latest = await cursorModelPollingService.latestSnapshot(),
           latest.isLiveDiscovery
        {
            return true
        }
        return await cursorModelPollingService.refreshNow(workspacePath: nil)
    }

    func probeCachedGrokBuildConnection(ifNeeded: Bool) async -> Bool {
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

    func diagnosticReason(for error: Error) -> APIKeychainAccessDiagnostic.Reason {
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
    func recordKeychainAccessDiagnostic(provider: AIProviderType, error: Error) {
        let diagnostic = APIKeychainAccessDiagnostic(
            provider: provider,
            operation: .loadAPIKey,
            reason: diagnosticReason(for: error)
        )
        appendKeychainAccessDiagnostic(diagnostic)
        apiSettingsViewModelDebugLog("\(diagnostic.message)")
    }

    @MainActor
    func loadStoredAPIKey(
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

        clearKeychainAccessDiagnostics()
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
            setAvailableAzureModels(AzureOpenAIProvider.mergedWithDefaultDescriptors(config.models))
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
    var shouldUseResponsesRoutingForOpenAICustomModel: Bool {
        let trimmedBaseURL = openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBaseURL.isEmpty else { return true }
        guard let host = OpenAIURLHelper.splitBaseURLAndVersion(trimmedBaseURL).base?.host?.lowercased() else {
            return false
        }
        return host == "api.openai.com" || host.hasSuffix(".openai.com")
    }

    func testAntigravityConnection() async {
        guard !isTestingAntigravity else { return }
        setIsTestingAntigravity(true)
        defer { setIsTestingAntigravity(false) }
        await refreshDirectCLIProviderConnectionState()
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
        guard isAntigravityRuntimeInstalled else {
            setAntigravityError("Install the Antigravity CLI, then run agy to sign in with Google.")
            return
        }
        setAntigravityError(nil)
        let outcome = await AntigravityACPModelPollingService.shared.refreshNow(workspacePath: nil)
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
        switch outcome {
        case .cancelled:
            return
        case .connected:
            setIsAntigravityConnected(true)
            startAntigravityModelsSubscriptionIfNeeded()
        case .noModels, .signInRequired, .failed:
            setIsAntigravityConnected(false)
            setAntigravityError(outcome.connectionError)
        }
        refreshDirectConnectedCLIProviders()
        await updateAvailableModels()
    }

    func startAntigravityModelsSubscriptionIfNeeded() {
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
                    setIsAntigravityConnected(true)
                    setAntigravityError(nil)
                    refreshDirectConnectedCLIProviders()
                }
                await updateAvailableModels()
            }
        }
    }

    func refreshDevinModels(force: Bool = false) {
        guard !hasPreparedForWindowClose, devinModelsTask == nil else { return }
        setIsDiscoveringDevinModels(true)
        setDevinModelDiscoveryMessage(nil)
        devinModelsTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await DevinModelDiscoveryService.shared.discoverIfNeeded(force: force)
            guard !Task.isCancelled, !hasPreparedForWindowClose else { return }
            setIsDiscoveringDevinModels(false)
            switch outcome {
            case .notInstalled:
                setDevinModelDiscoveryMessage("Devin CLI is not installed.")
            case let .discovered(modelCount):
                setDevinModelDiscoveryMessage("\(modelCount) models advertised by Devin.")
            case .noModelsAdvertised:
                setDevinModelDiscoveryMessage("Devin ACP advertised no selectable models.")
            case let .failed(message):
                setDevinModelDiscoveryMessage("Model discovery failed: \(message)")
            case .cancelled:
                setDevinModelDiscoveryMessage(nil)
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

    func rebuildAvailableModels() {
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
        setAvailableModels(sortedProviders.flatMap { provider in
            AIModel.sortedForPicker(Array(groupedByProvider[provider] ?? []))
        })
    }

    func updateOllamaModel(_ newModel: String) {
        ollamaModel = newModel
    }

    func seedPreferredComposeModelIfMissing(_ model: AIModel, reason: String) {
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

    func providerDiagnosticSuffix(_ provider: AIProviderType) -> String {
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
                setAvailableAzureModels([])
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
            setClaudeCodeCLIStatus(status)
            notifyClaudeCompatibleBackendRuntimeAvailabilityIfNeeded(previousStatus: previousStatus)
        }

        func test_completeContextBuilderProviderValidation(
            verifiedProviders: Set<AgentProviderKind>
        ) {
            setContextBuilderVerifiedCLIProviders(verifiedProviders)
            setIsContextBuilderProviderValidationComplete(true)
        }

        func test_resetContextBuilderProviderValidation() {
            contextBuilderProviderValidationTask?.cancel()
            contextBuilderProviderValidationTask = nil
            setContextBuilderVerifiedCLIProviders([])
            setIsContextBuilderProviderValidationComplete(false)
        }
    #endif

    func resetPreferredModelIfNeeded(for provider: AIProviderType) {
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
}
