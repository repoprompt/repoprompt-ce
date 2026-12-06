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

    func markZAIValidationUnavailable() async {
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
            setCustomEnabledModelSet(config.enabledModels)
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
        setAvailableAzureModels(AzureOpenAIProvider.mergedWithDefaultDescriptors(models))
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
        setAvailableAzureModels(AzureOpenAIProvider.defaultModelDescriptors)
        isAzureKeyValid = false
        azureCustomModel = ""
        UserDefaults.standard.removeObject(forKey: "customModelAzure")
        await updateAvailableModels()
    }

    func normalizeAzureBaseURL(from rawValue: String) -> URL? {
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
    func updateAzureModels() async {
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
            setAvailableAzureModels(AzureOpenAIProvider.mergedWithDefaultDescriptors(descriptors))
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
        setCustomEnabledModelSet([])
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
                insertCustomEnabledModel(modelName)
            } else {
                removeCustomEnabledModel(modelName)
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
    func normalizedOpenAIBaseURL(_ raw: String) -> String {
        let (base, _) = normalizedOpenAIBaseURLAndVersion(raw)
        return base
    }

    func normalizedOpenAIBaseURLAndVersion(_ raw: String?) -> (String, String?) {
        let (u, v) = OpenAIURLHelper.splitBaseURLAndVersion(raw)
        return (u?.absoluteString ?? "", v)
    }

    func updateOpenAIModels() async {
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

    func updateDeepSeekModels() async {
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

    func updateFireworksModels() async {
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
    func startCodexModelsSubscriptionIfNeeded() {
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
                    setAvailableCodexModels(snapshot.models)
                    return true
                }
                guard didPublish else { continue }
                await updateAvailableModels()
            }
        }
    }

    func stopCodexModelsSubscription() {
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

    func updateGrokModels() async {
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

    func updateGroqModels() async {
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
