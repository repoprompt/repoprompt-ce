@testable import RepoPromptClaudeCompatibleProvider
import XCTest

final class ClaudeCompatibleRuntimeSupportTests: XCTestCase {
    func testCustomBackendPersistsAndAppliesRequestLimits() throws {
        let preset = ClaudeCompatibleBackendConfig(
            id: .custom, isEnabled: true, displayName: "Local", baseURL: "http://127.0.0.1:8000",
            auth: .anthropicAPIKey, modelBehavior: .claudeSlotMapping(.init(haiku: "qwen", sonnet: "qwen", opus: "qwen")),
            requestTimeoutMilliseconds: nil, contextWindowTokens: nil
        )
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(preset)) as? [String: Any])
        document["requestTimeoutMilliseconds"] = 600_000
        document["contextWindowTokens"] = 262_144
        let config = try JSONDecoder().decode(ClaudeCompatibleBackendConfig.self, from: JSONSerialization.data(withJSONObject: document))
        let restored = try JSONDecoder().decode(ClaudeCompatibleBackendConfig.self, from: JSONEncoder().encode(config))
        let overridden = restored.normalized.withSlotOverride(slot: "sonnet", backendModelID: "other")
        let environment = try ClaudeCompatibleBackendEnvironmentBuilder.environment(config: overridden, apiKey: "dummy")
        XCTAssertEqual(environment["API_TIMEOUT_MS"], "600000")
        XCTAssertEqual(environment["CLAUDE_CODE_MAX_CONTEXT_TOKENS"], "262144")
        XCTAssertNil(environment["CLAUDE_CODE_AUTO_COMPACT_WINDOW"])

        for invalid in [0, -1] {
            document["requestTimeoutMilliseconds"] = invalid
            document["contextWindowTokens"] = invalid
            let invalidConfig = try JSONDecoder().decode(ClaudeCompatibleBackendConfig.self, from: JSONSerialization.data(withJSONObject: document))
            XCTAssertFalse(invalidConfig.isValid)
            let invalidEnvironment = try ClaudeCompatibleBackendEnvironmentBuilder.environment(config: invalidConfig, apiKey: "dummy")
            XCTAssertNil(invalidEnvironment["API_TIMEOUT_MS"])
            XCTAssertNil(invalidEnvironment["CLAUDE_CODE_MAX_CONTEXT_TOKENS"])
        }
        for window in [32768, 262_144, 1_000_000] {
            document["contextWindowTokens"] = window
            document["requestTimeoutMilliseconds"] = Int(Int32.max)
            let bounded = try JSONDecoder().decode(ClaudeCompatibleBackendConfig.self, from: JSONSerialization.data(withJSONObject: document))
            XCTAssertTrue(bounded.isValid)
            let limits = try ClaudeCompatibleBackendEnvironmentBuilder.environment(config: bounded, apiKey: "dummy")
            XCTAssertEqual(limits["CLAUDE_CODE_MAX_CONTEXT_TOKENS"], String(window))
            XCTAssertEqual(limits["API_TIMEOUT_MS"], "2147483647")
            XCTAssertNil(limits["CLAUDE_CODE_AUTO_COMPACT_WINDOW"])
        }
        for timeout in [600, 999, Int(Int32.max) + 1] {
            document["requestTimeoutMilliseconds"] = timeout
            let invalid = try JSONDecoder().decode(ClaudeCompatibleBackendConfig.self, from: JSONSerialization.data(withJSONObject: document))
            XCTAssertFalse(invalid.isValid)
            XCTAssertNil(try ClaudeCompatibleBackendEnvironmentBuilder.environment(config: invalid, apiKey: "dummy")["API_TIMEOUT_MS"])
        }
        document["requestTimeoutMilliseconds"] = 1000
        document["contextWindowTokens"] = Int(Int32.max) + 1
        let tooLarge = try JSONDecoder().decode(ClaudeCompatibleBackendConfig.self, from: JSONSerialization.data(withJSONObject: document))
        XCTAssertFalse(tooLarge.isValid)
        XCTAssertNil(try ClaudeCompatibleBackendEnvironmentBuilder.environment(config: tooLarge, apiKey: "dummy")["CLAUDE_CODE_MAX_CONTEXT_TOKENS"])
        let legacy = try JSONDecoder().decode(ClaudeCompatibleBackendConfig.self, from: JSONEncoder().encode(preset))
        let legacyEnvironment = try ClaudeCompatibleBackendEnvironmentBuilder.environment(config: legacy, apiKey: "dummy")
        XCTAssertNil(legacyEnvironment["API_TIMEOUT_MS"])
        XCTAssertNil(legacyEnvironment["CLAUDE_CODE_MAX_CONTEXT_TOKENS"])
    }

    func testRuntimeLaunchAndHeadlessSmokesPromptEnvironmentAndModels() async throws {
        let decorated = ClaudeCompatiblePromptDelivery.decoratedUserMessage(
            "Do the work",
            instructions: " Be careful "
        )
        XCTAssertEqual(decorated, """
        <claude_code_instructions>
        Be careful
        </claude_code_instructions>

        Do the work
        """)
        XCTAssertTrue(ClaudeCompatiblePromptDeliveryMode.userMessageXML.sendsRepoPromptAsUserMessage)
        XCTAssertEqual(
            ClaudeCompatiblePromptDeliveryMode.userMessageXMLWithEmptySystemPrompt.nativeSystemPromptOverride(instructions: "ignored"),
            ""
        )
        XCTAssertEqual(
            ClaudeCompatiblePromptDeliveryMode.nativeSystemPrompt.nativeSystemPromptOverride(instructions: "system"),
            "system"
        )

        let config = ClaudeCompatibleBackendConfig(
            id: .glmZAI,
            isEnabled: true,
            displayName: " Claude Code GLM ",
            baseURL: " https://api.z.ai/api/anthropic ",
            auth: .anthropicAuthToken,
            modelBehavior: .claudeSlotMapping(.init(haiku: " h ", sonnet: " s ", opus: " o ")),
            requestTimeoutMilliseconds: nil, contextWindowTokens: nil
        )
        let environment = try ClaudeCompatibleBackendEnvironmentBuilder.environment(config: config, apiKey: "secret")
        XCTAssertEqual(config.normalizedDisplayName, "Claude Code GLM")
        XCTAssertEqual(environment["ANTHROPIC_BASE_URL"], "https://api.z.ai/api/anthropic")
        XCTAssertEqual(environment["ANTHROPIC_AUTH_TOKEN"], "secret")
        XCTAssertEqual(environment["API_TIMEOUT_MS"], "3000000")
        XCTAssertNil(environment["CLAUDE_CODE_AUTO_COMPACT_WINDOW"])
        XCTAssertEqual(environment["ANTHROPIC_DEFAULT_HAIKU_MODEL"], "h")
        XCTAssertEqual(environment["ANTHROPIC_DEFAULT_SONNET_MODEL"], "s")
        XCTAssertEqual(environment["ANTHROPIC_DEFAULT_OPUS_MODEL"], "o")
        XCTAssertEqual(ClaudeCompatibleBackendEnvironmentBuilder.removedEnvironmentKeys(config: config), ["ANTHROPIC_API_KEY"])

        let oneMillionEnvironment = try ClaudeCompatibleBackendEnvironmentBuilder.environment(
            config: ClaudeCompatibleBackendID.glmZAI.defaultPreset,
            apiKey: "secret",
            selectedBackendModelID: "glm-5.2[1m]"
        )
        XCTAssertEqual(oneMillionEnvironment["API_TIMEOUT_MS"], "3000000")
        XCTAssertEqual(oneMillionEnvironment["CLAUDE_CODE_AUTO_COMPACT_WINDOW"], "1000000")
        let haikuEnvironment = try ClaudeCompatibleBackendEnvironmentBuilder.environment(
            config: ClaudeCompatibleBackendID.glmZAI.defaultPreset,
            apiKey: "secret",
            selectedBackendModelID: "glm-4.5-air"
        )
        XCTAssertEqual(haikuEnvironment["API_TIMEOUT_MS"], "3000000")
        XCTAssertNil(haikuEnvironment["CLAUDE_CODE_AUTO_COMPACT_WINDOW"])

        let resolver = ClaudeCompatibleLaunchEnvironmentResolver(
            backendConfigProvider: { id in
                switch id {
                case .glmZAI:
                    ClaudeCompatibleBackendConfig(
                        id: .glmZAI,
                        isEnabled: true,
                        displayName: "CC Zai",
                        baseURL: "https://api.z.ai/api/anthropic",
                        auth: .anthropicAuthToken,
                        modelBehavior: .claudeSlotMapping(.init(haiku: "glm-haiku", sonnet: "glm-sonnet", opus: "glm-opus")),
                        requestTimeoutMilliseconds: nil, contextWindowTokens: nil
                    )
                case .kimi:
                    .init(
                        id: .kimi,
                        isEnabled: true,
                        displayName: "CC Moonshot",
                        baseURL: "https://api.kimi.com/coding/",
                        auth: .anthropicAPIKey,
                        modelBehavior: .noModel,
                        requestTimeoutMilliseconds: nil, contextWindowTokens: nil
                    )
                case .custom:
                    ClaudeCompatibleBackendID.custom.defaultPreset
                }
            },
            zaiSecretProvider: { " zai-secret " },
            backendSecretProvider: { id in
                XCTAssertEqual(id, .kimi)
                return "kimi-secret"
            }
        )

        let glm = try await resolver.resolve(variant: .glm, requestedModel: "glm-opus")
        XCTAssertEqual(glm.backendID, .glmZAI)
        XCTAssertEqual(glm.effectiveModel, "opus")
        XCTAssertEqual(glm.environmentOverrides["ANTHROPIC_AUTH_TOKEN"], "zai-secret")
        XCTAssertFalse(glm.suppressesEffortSettings)

        let kimi = try await resolver.resolve(variant: .kimi, requestedModel: "kimi-code")
        XCTAssertEqual(kimi.backendID, .kimi)
        XCTAssertNil(kimi.effectiveModel)
        XCTAssertEqual(kimi.environmentOverrides["ANTHROPIC_API_KEY"], "kimi-secret")
        XCTAssertTrue(kimi.suppressesEffortSettings)

        let runtimeConfig = ClaudeCompatibleRuntimeConfig(
            pluginID: .claudeCode,
            mode: .discovery,
            commandName: "claude",
            additionalPathHints: [],
            modelString: "sonnet",
            enableDebugLogging: false,
            sdkConnectTimeoutSeconds: 10,
            sdkRelaunchMaxAttempts: 1,
            permissionMode: "bypassPermissions",
            allowNativeBashTool: false,
            toolContext: .discoverRun,
            disallowedBuiltInTools: ["Bash", "Edit"],
            mcpStrictMode: true,
            toolSearchEnabled: false,
            effortLevel: nil,
            processEnvironmentOverrides: [:],
            effortEnvironmentOverrides: [:],
            backendConfig: nil
        )
        let args = ClaudeCompatibleHeadlessRuntime.buildArguments(.init(
            runtimeConfig: runtimeConfig,
            mcpConfigPath: "/tmp/mcp.json",
            launchEnvironment: .init(
                effectiveModel: "sonnet:xhigh",
                environmentOverrides: [:],
                backendID: nil
            ),
            resumeSessionID: "session-1",
            systemPromptOverride: "system"
        ))

        XCTAssertEqual(args, [
            "-p",
            "--verbose",
            "--output-format", "stream-json",
            "--resume", "session-1",
            "--model", "sonnet",
            "--system-prompt", "system",
            "--dangerously-skip-permissions",
            "--mcp-config", "/tmp/mcp.json",
            "--strict-mcp-config",
            "--disallowedTools", "Bash,Edit"
        ])
    }

    func testProviderCatalogDefaultsExposeStableRawValues() throws {
        XCTAssertEqual(ClaudeCompatibleProviderPluginID.allCases.map(\.rawValue), [
            "claude-code",
            "zai-claude-code",
            "kimi-claude-code",
            "custom-claude-compatible"
        ])
        XCTAssertEqual(ClaudeCompatibleRuntimeVariant(pluginID: .claudeCode), .standard)
        XCTAssertEqual(ClaudeCompatibleRuntimeVariant(pluginID: .zaiClaudeCode), .glm)
        XCTAssertEqual(ClaudeCompatibleRuntimeVariant(pluginID: .kimiClaudeCode), .kimi)
        XCTAssertEqual(ClaudeCompatibleRuntimeVariant(pluginID: .customClaudeCompatible), .customCompatible)

        let claude = ClaudeCompatibleModelCatalog.snapshot(pluginID: .claudeCode, includeEffortVariants: false)
        XCTAssertEqual(claude.pluginID, .claudeCode)
        XCTAssertEqual(claude.defaultModelRaw, "opus")
        XCTAssertEqual(claude.options.first?.rawValue, "default")
        XCTAssertEqual(claude.options.first?.isPlaceholderDefault, true)
        XCTAssertEqual(claude.options.map(\.rawValue), [
            "default",
            "fable",
            "claude-fable-5-2",
            "claude-fable-5-1",
            "claude-fable-5",
            "claude-mythos-5-1",
            "opus[1m]",
            "opus",
            "claude-opus-5-6",
            "claude-opus-5-5",
            "claude-opus-5",
            "claude-opus-4-8",
            "claude-opus-4-7",
            "claude-opus-4-6",
            "claude-opus-4-5",
            "sonnet",
            "claude-sonnet-5-5",
            "claude-sonnet-5",
            "claude-sonnet-4-6",
            "claude-sonnet-4-5",
            "haiku",
            "claude-haiku-4-5"
        ])
        XCTAssertTrue(claude.options.contains { $0.rawValue == "claude-fable-5" && $0.supportedEffortLevels.contains("xhigh") })
        XCTAssertTrue(claude.options.contains { $0.rawValue == "opus[1m]" && $0.supportedEffortLevels.contains("xhigh") })
        let fable52 = try XCTUnwrap(claude.options.first { $0.rawValue == "claude-fable-5-2" })
        XCTAssertEqual(fable52.displayName, "Fable 5.2")
        XCTAssertEqual(fable52.supportedEffortLevels, ["low", "medium", "high", "xhigh", "max"])
        let opus56 = try XCTUnwrap(claude.options.first { $0.rawValue == "claude-opus-5-6" })
        XCTAssertEqual(opus56.displayName, "Opus 5.6")
        XCTAssertEqual(opus56.supportedEffortLevels, ["low", "medium", "high", "xhigh", "max"])
        XCTAssertFalse(opus56.isProviderDefault)
        let opus55 = try XCTUnwrap(claude.options.first { $0.rawValue == "claude-opus-5-5" })
        XCTAssertEqual(opus55.displayName, "Opus 5.5")
        XCTAssertEqual(opus55.supportedEffortLevels, ["low", "medium", "high", "xhigh", "max"])
        let opus5 = try XCTUnwrap(claude.options.first { $0.rawValue == "claude-opus-5" })
        XCTAssertEqual(opus5.displayName, "Opus 5")
        XCTAssertEqual(opus5.supportedEffortLevels, ["low", "medium", "high", "xhigh", "max"])
        let opus48 = try XCTUnwrap(claude.options.first { $0.rawValue == "claude-opus-4-8" })
        XCTAssertEqual(opus48.displayName, "Opus 4.8")
        XCTAssertEqual(opus48.supportedEffortLevels, ["low", "medium", "high", "xhigh", "max"])
        XCTAssertFalse(opus48.isProviderDefault)
        let sonnet55 = try XCTUnwrap(claude.options.first { $0.rawValue == "claude-sonnet-5-5" })
        XCTAssertEqual(sonnet55.displayName, "Sonnet 5.5")
        XCTAssertEqual(sonnet55.supportedEffortLevels, ["low", "medium", "high", "xhigh", "max"])
        XCTAssertFalse(sonnet55.isProviderDefault)
        let mythos51 = try XCTUnwrap(claude.options.first { $0.rawValue == "claude-mythos-5-1" })
        XCTAssertEqual(mythos51.displayName, "Mythos 5.1 (Restricted)")
        XCTAssertEqual(mythos51.supportedEffortLevels, ["low", "medium", "high", "xhigh", "max"])
        XCTAssertFalse(mythos51.isProviderDefault)
        XCTAssertNotEqual(claude.defaultModelRaw, "claude-mythos-5-1")
        let sonnet5 = try XCTUnwrap(claude.options.first { $0.rawValue == "claude-sonnet-5" })
        XCTAssertEqual(sonnet5.displayName, "Sonnet 5")
        XCTAssertEqual(sonnet5.supportedEffortLevels, ["low", "medium", "high", "xhigh", "max"])

        let expandedClaude = ClaudeCompatibleModelCatalog.snapshot(pluginID: .claudeCode)
        XCTAssertEqual(
            expandedClaude.options.filter { $0.rawValue.hasPrefix("claude-opus-5-6:") }.map(\.rawValue),
            [
                "claude-opus-5-6:low",
                "claude-opus-5-6:medium",
                "claude-opus-5-6:high",
                "claude-opus-5-6:xhigh",
                "claude-opus-5-6:max"
            ]
        )
        XCTAssertEqual(
            expandedClaude.options.filter { $0.rawValue.hasPrefix("claude-opus-5-5:") }.map(\.rawValue),
            [
                "claude-opus-5-5:low",
                "claude-opus-5-5:medium",
                "claude-opus-5-5:high",
                "claude-opus-5-5:xhigh",
                "claude-opus-5-5:max"
            ]
        )
        XCTAssertEqual(
            expandedClaude.options.filter { $0.rawValue.hasPrefix("claude-opus-5:") }.map(\.rawValue),
            [
                "claude-opus-5:low",
                "claude-opus-5:medium",
                "claude-opus-5:high",
                "claude-opus-5:xhigh",
                "claude-opus-5:max"
            ]
        )
        XCTAssertEqual(
            expandedClaude.options.filter { $0.rawValue.hasPrefix("claude-opus-4-8:") }.map(\.rawValue),
            [
                "claude-opus-4-8:low",
                "claude-opus-4-8:medium",
                "claude-opus-4-8:high",
                "claude-opus-4-8:xhigh",
                "claude-opus-4-8:max"
            ]
        )
        XCTAssertFalse(expandedClaude.options.contains { $0.rawValue == "claude-opus-4-8[1m]" })
        XCTAssertFalse(expandedClaude.options.contains { $0.rawValue.hasPrefix("claude-opus-4-8[1m]:") })
        XCTAssertEqual(
            expandedClaude.options.filter { $0.rawValue.hasPrefix("claude-sonnet-5-5:") }.map(\.rawValue),
            [
                "claude-sonnet-5-5:low",
                "claude-sonnet-5-5:medium",
                "claude-sonnet-5-5:high",
                "claude-sonnet-5-5:xhigh",
                "claude-sonnet-5-5:max"
            ]
        )
        XCTAssertTrue(expandedClaude.options.contains { $0.rawValue == "claude-sonnet-5:max" })
        XCTAssertTrue(expandedClaude.options.contains { $0.rawValue == "claude-sonnet-5:xhigh" })

        let zai = ClaudeCompatibleModelCatalog.snapshot(pluginID: .zaiClaudeCode, includeEffortVariants: false)
        XCTAssertEqual(zai.defaultModelRaw, "sonnet")
        XCTAssertEqual(zai.options.map(\.rawValue), ["haiku", "sonnet", "opus", "glm-4.7", "glm-5-turbo", "glm-5.1"])
        XCTAssertEqual(zai.options.first { $0.rawValue == "haiku" }?.displayName, "GLM 4.5 Air — Haiku")
        XCTAssertEqual(zai.options.first { $0.rawValue == "sonnet" }?.displayName, "GLM 5.2 (1M) — Sonnet")
        XCTAssertEqual(zai.options.first { $0.rawValue == "opus" }?.displayName, "GLM 5.2 (1M) — Opus")
        XCTAssertEqual(zai.options.first { $0.rawValue == "glm-4.7" }?.displayName, "GLM 4.7")
        XCTAssertEqual(zai.options.first { $0.rawValue == "glm-5-turbo" }?.displayName, "GLM 5 Turbo")
        XCTAssertEqual(zai.options.first { $0.rawValue == "glm-5.1" }?.displayName, "GLM 5.1")
        XCTAssertEqual(zai.options.first { $0.rawValue == "haiku" }?.supportedEffortLevels, ["low", "medium", "high", "max"])
        XCTAssertEqual(zai.options.first { $0.rawValue == "sonnet" }?.supportedEffortLevels, ["low", "medium", "high", "xhigh", "max"])
        XCTAssertEqual(zai.options.first { $0.rawValue == "opus" }?.supportedEffortLevels, ["low", "medium", "high", "xhigh", "max"])
        XCTAssertEqual(zai.options.first { $0.isProviderDefault }?.rawValue, "sonnet")

        let expandedZai = ClaudeCompatibleModelCatalog.snapshot(pluginID: .zaiClaudeCode)
        XCTAssertTrue(expandedZai.options.contains { $0.rawValue == "sonnet:xhigh" })
        XCTAssertTrue(expandedZai.options.contains { $0.rawValue == "opus:xhigh" })
        XCTAssertTrue(expandedZai.options.contains { $0.rawValue == "glm-4.7:max" })
        XCTAssertTrue(expandedZai.options.contains { $0.rawValue == "glm-5-turbo:max" })
        XCTAssertTrue(expandedZai.options.contains { $0.rawValue == "glm-5.1:max" })
        XCTAssertFalse(expandedZai.options.contains { $0.rawValue == "haiku:xhigh" })
        XCTAssertFalse(expandedZai.options.contains { $0.rawValue == "glm-4.7:xhigh" })
        XCTAssertFalse(expandedZai.options.contains { $0.rawValue == "glm-5-turbo:xhigh" })
        XCTAssertFalse(expandedZai.options.contains { $0.rawValue == "glm-5.1:xhigh" })

        XCTAssertEqual(ClaudeCompatibleBackendID.glmZAI.defaultPreset.modelBehavior, .claudeSlotMapping(.init(
            haiku: "glm-4.5-air",
            sonnet: "glm-5.2[1m]",
            opus: "glm-5.2[1m]"
        )))
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.normalizedRequestedModel("sonnet:xhigh"), "sonnet")
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.normalizedSlotModel("sonnet:xhigh", config: ClaudeCompatibleBackendID.glmZAI.defaultPreset), "sonnet")
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.normalizedSlotModel("glm-5.2[1m]:xhigh", config: ClaudeCompatibleBackendID.glmZAI.defaultPreset), "sonnet")
        XCTAssertEqual(ClaudeCompatibleHeadlessRuntime.runtimeModelParam("opus:xhigh"), "opus")
        XCTAssertEqual(ClaudeCompatibleHeadlessRuntime.runtimeModelParam("claude-fable-5-2:xhigh"), "claude-fable-5-2")
        XCTAssertEqual(ClaudeCompatibleHeadlessRuntime.runtimeModelParam("claude-opus-5-6:max"), "claude-opus-5-6")
        XCTAssertEqual(ClaudeCompatibleHeadlessRuntime.runtimeModelParam("claude-opus-5-5:max"), "claude-opus-5-5")
        XCTAssertEqual(ClaudeCompatibleHeadlessRuntime.runtimeModelParam("claude-opus-5-5:xhigh"), "claude-opus-5-5")
        XCTAssertEqual(ClaudeCompatibleHeadlessRuntime.runtimeModelParam("claude-opus-5:max"), "claude-opus-5")
        XCTAssertEqual(ClaudeCompatibleHeadlessRuntime.runtimeModelParam("claude-opus-4-8:max"), "claude-opus-4-8")
        XCTAssertEqual(ClaudeCompatibleHeadlessRuntime.runtimeModelParam("claude-opus-5:xhigh"), "claude-opus-5")
        XCTAssertEqual(ClaudeCompatibleHeadlessRuntime.runtimeModelParam("claude-sonnet-5:xhigh"), "claude-sonnet-5")
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.normalizedGLMModel("glm-4.5-air", config: ClaudeCompatibleBackendID.glmZAI.defaultPreset), "haiku")
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.normalizedGLMModel("glm-4.7", config: ClaudeCompatibleBackendID.glmZAI.defaultPreset), "haiku")
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.normalizedGLMModel("glm-5.2", config: ClaudeCompatibleBackendID.glmZAI.defaultPreset), "sonnet")
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.normalizedGLMModel("glm-5.2[1m]", config: ClaudeCompatibleBackendID.glmZAI.defaultPreset), "sonnet")
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.normalizedGLMModel("glm-5-turbo", config: ClaudeCompatibleBackendID.glmZAI.defaultPreset), "sonnet")
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.normalizedGLMModel("glm-5.1", config: ClaudeCompatibleBackendID.glmZAI.defaultPreset), "opus")
        XCTAssertTrue(ClaudeCompatibleModelNormalizer.isDirectSelectableGLMModel("glm-5-turbo:max"))
        XCTAssertTrue(ClaudeCompatibleModelNormalizer.isDirectSelectableGLMModel("glm-5.1"))
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.directSelectableGLMSlotRawValue(for: "glm-5-turbo:max"), "sonnet")
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.directSelectableGLMSlotRawValue(for: "glm-5.1"), "opus")
        XCTAssertTrue(ClaudeCompatibleModelNormalizer.supportsXHighEffort("glm-5.2"))
        XCTAssertTrue(ClaudeCompatibleModelNormalizer.supportsXHighEffort("glm-5.2[1m]"))
        XCTAssertEqual(ClaudeCompatibleModelNormalizer.contextWindowTokens(forBackendModelID: "glm-5.2[1m]"), 1_000_000)

        let kimi = ClaudeCompatibleModelCatalog.snapshot(pluginID: .kimiClaudeCode, includeEffortVariants: false)
        XCTAssertEqual(kimi.defaultModelRaw, "kimi-code")
        XCTAssertEqual(kimi.options.map(\.rawValue), ["kimi-code"])
        XCTAssertEqual(kimi.options.first?.displayName, "Kimi Code")
        XCTAssertEqual(kimi.options.first?.isProviderDefault, true)

        let custom = ClaudeCompatibleModelCatalog.snapshot(pluginID: .customClaudeCompatible, includeEffortVariants: false)
        XCTAssertEqual(custom.defaultModelRaw, "custom-claude-compatible")
        XCTAssertEqual(custom.options.map(\.rawValue), ["custom-claude-compatible"])
        XCTAssertEqual(custom.options.first?.displayName, "CC Custom")
        XCTAssertEqual(custom.options.first?.isProviderDefault, true)
    }

    func testResolverStripsEncodedEffortAndValidatesXHighAgainstBackendModelID() async throws {
        let config = ClaudeCompatibleBackendConfig(
            id: .glmZAI,
            isEnabled: true,
            displayName: "CC Zai",
            baseURL: "https://api.z.ai/api/anthropic",
            auth: .anthropicAuthToken,
            modelBehavior: .claudeSlotMapping(.init(
                haiku: "glm-4.5-air",
                sonnet: "glm-5.2[1m]",
                opus: "glm-5.2"
            )),
            requestTimeoutMilliseconds: nil, contextWindowTokens: nil
        )
        let resolver = ClaudeCompatibleLaunchEnvironmentResolver(
            backendConfigProvider: { id in
                id == .glmZAI ? config : id.defaultPreset
            },
            zaiSecretProvider: { "secret" },
            backendSecretProvider: { _ in "secret" }
        )

        let sonnet = try await resolver.resolve(variant: .glm, requestedModel: "sonnet:xhigh")
        XCTAssertEqual(sonnet.effectiveModel, "sonnet")
        XCTAssertEqual(sonnet.environmentOverrides["CLAUDE_CODE_AUTO_COMPACT_WINDOW"], "1000000")

        let opus = try await resolver.resolve(variant: .glm, requestedModel: "opus:xhigh")
        XCTAssertEqual(opus.effectiveModel, "opus")
        XCTAssertNil(opus.environmentOverrides["CLAUDE_CODE_AUTO_COMPACT_WINDOW"])

        let haikuMax = try await resolver.resolve(variant: .glm, requestedModel: "haiku:max")
        XCTAssertEqual(haikuMax.effectiveModel, "haiku")

        let directTurbo = try await resolver.resolve(variant: .glm, requestedModel: "glm-5-turbo:max")
        XCTAssertEqual(directTurbo.effectiveModel, "sonnet")
        XCTAssertEqual(directTurbo.environmentOverrides["ANTHROPIC_DEFAULT_HAIKU_MODEL"], "glm-4.5-air")
        XCTAssertEqual(directTurbo.environmentOverrides["ANTHROPIC_DEFAULT_SONNET_MODEL"], "glm-5-turbo")
        XCTAssertEqual(directTurbo.environmentOverrides["ANTHROPIC_DEFAULT_OPUS_MODEL"], "glm-5.2")
        XCTAssertNil(directTurbo.environmentOverrides["CLAUDE_CODE_AUTO_COMPACT_WINDOW"])

        let directGLM51 = try await resolver.resolve(variant: .glm, requestedModel: "glm-5.1")
        XCTAssertEqual(directGLM51.effectiveModel, "opus")
        XCTAssertEqual(directGLM51.environmentOverrides["ANTHROPIC_DEFAULT_HAIKU_MODEL"], "glm-4.5-air")
        XCTAssertEqual(directGLM51.environmentOverrides["ANTHROPIC_DEFAULT_SONNET_MODEL"], "glm-5.2[1m]")
        XCTAssertEqual(directGLM51.environmentOverrides["ANTHROPIC_DEFAULT_OPUS_MODEL"], "glm-5.1")
        XCTAssertEqual(config.modelBehavior, .claudeSlotMapping(.init(
            haiku: "glm-4.5-air",
            sonnet: "glm-5.2[1m]",
            opus: "glm-5.2"
        )))

        do {
            _ = try await resolver.resolve(variant: .glm, requestedModel: "glm-5-turbo:xhigh")
            XCTFail("Expected glm-5-turbo:xhigh to be rejected")
        } catch ClaudeCompatibleProviderError.invalidConfiguration {
            // Expected.
        }

        do {
            _ = try await resolver.resolve(variant: .glm, requestedModel: "glm-5.1:xhigh")
            XCTFail("Expected glm-5.1:xhigh to be rejected")
        } catch ClaudeCompatibleProviderError.invalidConfiguration {
            // Expected.
        }

        do {
            _ = try await resolver.resolve(variant: .glm, requestedModel: "haiku:xhigh")
            XCTFail("Expected haiku:xhigh to be rejected when haiku maps to glm-4.5-air")
        } catch ClaudeCompatibleProviderError.invalidConfiguration {
            // Expected.
        }

        do {
            _ = try await resolver.resolve(variant: .glm, requestedModel: "glm-4.5-air:xhigh")
            XCTFail("Expected glm-4.5-air:xhigh to be rejected")
        } catch ClaudeCompatibleProviderError.invalidConfiguration {
            // Expected.
        }
    }

    func testNoModelBackendRejectsEffortEncodedSelections() async throws {
        let resolver = ClaudeCompatibleLaunchEnvironmentResolver(
            backendConfigProvider: { id in id.defaultPreset },
            zaiSecretProvider: { "secret" },
            backendSecretProvider: { _ in "secret" }
        )

        let kimi = try await resolver.resolve(variant: .kimi, requestedModel: "kimi-code")
        XCTAssertNil(kimi.effectiveModel)
        XCTAssertTrue(kimi.suppressesEffortSettings)

        do {
            _ = try await resolver.resolve(variant: .kimi, requestedModel: "kimi-code:xhigh")
            XCTFail("Expected no-model backend to reject effort-encoded selections")
        } catch ClaudeCompatibleProviderError.invalidConfiguration {
            // Expected.
        }
    }
}
