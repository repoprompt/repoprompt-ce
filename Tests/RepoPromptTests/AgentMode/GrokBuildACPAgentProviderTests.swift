import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptProcess
import XCTest

final class GrokBuildACPAgentProviderTests: XCTestCase {
    private func makeProvider(
        config: GrokBuildAgentConfig,
        resolver: GrokBuildACPLaunchResolver? = nil
    ) throws -> (GrokBuildACPAgentProvider, URL) {
        let directory = try makeTestDirectory(name: "GrokBuildACPAgentProviderTests")
        let executable = directory.appendingPathComponent("grok")
        try "#!/bin/sh\nexit 0\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let resolvedConfig = GrokBuildAgentConfig(
            commandName: executable.path,
            additionalPathHints: config.additionalPathHints,
            enableDebugLogging: config.enableDebugLogging,
            modelString: config.modelString,
            includeRepoPromptMCPServer: config.includeRepoPromptMCPServer,
            alwaysApproveTools: config.alwaysApproveTools,
            discoveryMode: config.discoveryMode,
            apiKey: config.apiKey,
            backgroundFeatureEnvironment: config.backgroundFeatureEnvironment
        )
        let provider = GrokBuildACPAgentProvider(
            config: resolvedConfig,
            launchResolver: resolver ?? GrokBuildACPLaunchResolver()
        )
        return (provider, directory)
    }

    private func makeRequest(
        workspacePath: String,
        resumeSessionID: String? = nil,
        attachments: [AgentFileAttachment] = [],
        autoApprove: Bool = false
    ) -> ACPRunRequest {
        ACPRunRequest(
            agentKind: .grokBuild,
            modelString: nil,
            workspacePath: workspacePath,
            resumeSessionID: resumeSessionID,
            attachments: attachments,
            taskLabelKind: nil,
            autoApproveAllToolPermissions: autoApprove
        )
    }

    func testLaunchUsesGrokAgentStdio() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig())
        let launch = try provider.makeLaunchConfiguration(for: makeRequest(workspacePath: directory.path))
        XCTAssertEqual(launch.arguments, ["agent", "--no-leader", "stdio"])
        XCTAssertNil(launch.cleanupArtifact)
        for key in ["GROK_MEMORY", "GROK_SUBAGENTS", "GROK_WORKFLOWS", "GROK_AUTO_WAKE"] {
            XCTAssertNil(launch.environment[key], "Default config must preserve native behavior for \(key)")
        }
    }

    func testManagedModeDoesNotAppendAlwaysApprove() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig(alwaysApproveTools: false))
        let launch = try provider.makeLaunchConfiguration(for: makeRequest(workspacePath: directory.path))
        XCTAssertFalse(launch.arguments.contains("--always-approve"))
    }

    func testRequestFullAccessAppendsAlwaysApproveAfterAgent() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig(alwaysApproveTools: false))
        let launch = try provider.makeLaunchConfiguration(
            for: makeRequest(workspacePath: directory.path, autoApprove: true)
        )
        XCTAssertEqual(launch.arguments, ["agent", "--always-approve", "--no-leader", "stdio"])
    }

    func testConfigFullAccessAppendsAlwaysApproveForHeadless() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig(alwaysApproveTools: true))
        let launch = try provider.makeLaunchConfiguration(for: makeRequest(workspacePath: directory.path))
        XCTAssertEqual(launch.arguments, ["agent", "--always-approve", "--no-leader", "stdio"])
    }

    func testAlwaysApproveIsNotDuplicatedWhenBothSourcesSet() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig(alwaysApproveTools: true))
        let launch = try provider.makeLaunchConfiguration(
            for: makeRequest(workspacePath: directory.path, autoApprove: true)
        )
        XCTAssertEqual(launch.arguments.count(where: { $0 == "--always-approve" }), 1)
    }

    func testLaunchIsolatesImportedMCPServersWithoutChangingUserDirectories() throws {
        let inheritedEnvironment = [
            "GROK_MAX_MCP_OUTPUT_BYTES": "200000",
            "MAX_MCP_OUTPUT_BYTES": "300000"
        ]
        for apiKey in [nil, "xai-test-key-123"] as [String?] {
            let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig(apiKey: apiKey))
            let launch = try provider.makeLaunchConfiguration(for: makeRequest(workspacePath: directory.path))
            XCTAssertEqual(launch.environment["GROK_CLAUDE_MCPS_ENABLED"], "0")
            XCTAssertEqual(launch.environment["GROK_CURSOR_MCPS_ENABLED"], "0")
            XCTAssertEqual(launch.environment["XAI_API_KEY"], apiKey)
            XCTAssertNil(launch.environment["HOME"])
            XCTAssertNil(launch.environment["GROK_HOME"])

            let environment = ProcessEnvironmentBuilder.composedEnvironment(
                base: inheritedEnvironment,
                inherited: inheritedEnvironment,
                overrides: launch.environment
            )
            XCTAssertEqual(
                environment["GROK_MAX_MCP_OUTPUT_BYTES"], "100000",
                "MCP output cap must override inherited values (storedKey=\(apiKey != nil))"
            )
        }
    }

    func testBackgroundFeatureEnvironmentPreservesImportIsolationAndStoredKey() throws {
        let config = GrokBuildAgentConfig(
            apiKey: "xai-test-key-123",
            backgroundFeatureEnvironment: [
                "GROK_MEMORY": "1",
                "GROK_CLAUDE_MCPS_ENABLED": "1",
                "GROK_CURSOR_MCPS_ENABLED": "1",
                "XAI_API_KEY": "background-test-key"
            ]
        )
        let (provider, directory) = try makeProvider(config: config)
        let launch = try provider.makeLaunchConfiguration(for: makeRequest(workspacePath: directory.path))
        XCTAssertEqual(launch.environment["GROK_MEMORY"], "1")
        XCTAssertEqual(launch.environment["GROK_CLAUDE_MCPS_ENABLED"], "0")
        XCTAssertEqual(launch.environment["GROK_CURSOR_MCPS_ENABLED"], "0")
        XCTAssertEqual(launch.environment["XAI_API_KEY"], "xai-test-key-123")
    }

    func testStoredGrokAPIKeyIsInjectedAsXAIAPIKey() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig(apiKey: "xai-test-key-123"))
        let launch = try provider.makeLaunchConfiguration(for: makeRequest(workspacePath: directory.path))
        XCTAssertEqual(launch.environment["XAI_API_KEY"], "xai-test-key-123")
    }

    func testMissingStoredKeyOmitsXAIAPIKey() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig(apiKey: nil))
        let launch = try provider.makeLaunchConfiguration(for: makeRequest(workspacePath: directory.path))
        XCTAssertNil(launch.environment["XAI_API_KEY"])
    }

    func testEmptyStoredKeyIsOmitted() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig(apiKey: "   "))
        let launch = try provider.makeLaunchConfiguration(for: makeRequest(workspacePath: directory.path))
        XCTAssertNil(launch.environment["XAI_API_KEY"])
    }

    func testNewAndLoadedSessionsUseGrokRuntimeMCPName() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig())
        for resumeSessionID in [nil, "sess-123"] as [String?] {
            let session = try provider.makeSessionConfiguration(
                for: makeRequest(workspacePath: directory.path, resumeSessionID: resumeSessionID),
                mcpServer: .repoPrompt
            )
            if let resumeSessionID {
                XCTAssertEqual(session.mode, .load(existingSessionID: resumeSessionID))
            } else {
                XCTAssertEqual(session.mode, .new)
            }
            XCTAssertEqual(session.mcpServers.count, 1)
            let server = try XCTUnwrap(session.mcpServers.first)
            XCTAssertEqual(server.name, "RepoPromptCEGrokRuntime")
            XCTAssertEqual(server.command, RepoPromptMCPServerConfiguration.repoPrompt.command)
            XCTAssertEqual(server.args, RepoPromptMCPServerConfiguration.repoPrompt.args)
            XCTAssertEqual(server.env, RepoPromptMCPServerConfiguration.repoPrompt.env)
        }
    }

    func testSessionPermissionOverridesFollowEffectiveFullAccess() throws {
        let factoryProvider = AgentRuntimeProviderService.shared.makeProvider(for: .grokBuild)
        let headlessProvider = try XCTUnwrap(factoryProvider as? GrokBuildACPHeadlessAgentProvider)
        let discoveryConfig = headlessProvider.test_config

        for discoveryMode in [false, true] {
            for configFullAccess in discoveryMode ? [false] : [false, true] {
                let config = discoveryMode ? discoveryConfig : GrokBuildAgentConfig(alwaysApproveTools: configFullAccess)
                let (provider, directory) = try makeProvider(config: config)
                // Discovery mirrors the production headless request, not an independent
                // Full Access override. Agent Mode retains all existing OR combinations.
                for requestFullAccess in discoveryMode ? [config.alwaysApproveTools] : [false, true] {
                    for resumeSessionID in [nil, "sess-123"] as [String?] {
                        let context = "discovery=\(discoveryMode), configFullAccess=\(config.alwaysApproveTools), requestFullAccess=\(requestFullAccess), resume=\(resumeSessionID ?? "new")"
                        let session = try provider.makeSessionConfiguration(
                            for: makeRequest(
                                workspacePath: directory.path,
                                resumeSessionID: resumeSessionID,
                                autoApprove: requestFullAccess
                            ),
                            mcpServer: .repoPrompt
                        )
                        let fullAccess = !discoveryMode && (configFullAccess || requestFullAccess)
                        var expectedMetadata: [String: AgentJSONValue] = fullAccess ? [:] : [
                            "yoloMode": .bool(false),
                            "autoMode": .bool(false)
                        ]
                        if discoveryMode {
                            expectedMetadata["agentProfile"] = .object([
                                "name": .string("repoprompt-discovery"),
                                "description": .string("RepoPrompt Context Builder discovery"),
                                "tools": .array([.string("search_tool"), .string("use_tool")])
                            ])
                        }
                        let expectedNotification: ACPSessionConfiguration.PostOpenNotification? = fullAccess ? nil : .init(
                            method: "_x.ai/yolo_mode_changed", params: ["auto_mode": .bool(false)]
                        )
                        XCTAssertEqual(session.metadata, expectedMetadata, context)
                        XCTAssertEqual(session.postOpenNotification, expectedNotification, context)
                    }
                }
            }
        }
    }

    func testSessionConfigCanDisableMCPInjection() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig(includeRepoPromptMCPServer: false))
        let session = try provider.makeSessionConfiguration(
            for: makeRequest(workspacePath: directory.path),
            mcpServer: .repoPrompt
        )
        XCTAssertTrue(session.mcpServers.isEmpty)
    }

    func testResumeUsesSessionLoad() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig())
        let session = try provider.makeSessionConfiguration(
            for: makeRequest(workspacePath: directory.path, resumeSessionID: "  sess-123  "),
            mcpServer: .repoPrompt
        )
        guard case let .load(existingSessionID) = session.mode else {
            return XCTFail("expected load, got \(session.mode)")
        }
        XCTAssertEqual(existingSessionID, "sess-123")
    }

    func testFirstPromptCombinesSystemAndUserText() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig())
        let blocks = try provider.buildPromptBlocks(
            for: AgentMessage(systemPrompt: "SYS", userMessage: "USER"),
            request: makeRequest(workspacePath: directory.path)
        )
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks.first?["text"] as? String, "SYS\n\nUSER")
    }

    func testFollowUpPromptOmitsSystemReplay() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig())
        let blocks = try provider.buildPromptBlocks(
            for: AgentMessage(systemPrompt: "SYS", userMessage: "USER"),
            request: makeRequest(workspacePath: directory.path, resumeSessionID: "sess-1")
        )
        XCTAssertEqual(blocks.first?["text"] as? String, "USER")
    }

    func testUnsupportedAttachmentIsRejected() throws {
        let (provider, directory) = try makeProvider(config: GrokBuildAgentConfig())
        let attachment = AgentFileAttachment(source: .url("https://example.com/image.png"))
        XCTAssertThrowsError(
            try provider.buildPromptBlocks(
                for: AgentMessage(systemPrompt: "", userMessage: "hi"),
                request: makeRequest(workspacePath: directory.path, attachments: [attachment])
            )
        ) { error in
            guard case let AIProviderError.invalidConfiguration(detail) = error else {
                return XCTFail("expected invalidConfiguration, got \(error)")
            }
            XCTAssertTrue(detail.contains("does not advertise image support"))
        }
    }

    func testPreferredAuthMethodIsNil() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let context = ACPAuthenticationContext(
            authMethodIDs: ["cached_token", "xai.api_key"],
            environment: ["XAI_API_KEY": "x"]
        )
        XCTAssertNil(provider.preferredAuthMethodID(context: context))
    }

    func testCommandNotFoundUsesGrokInstallGuidance() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let error = provider.normalizeError(CLIProcessRunnerError.commandNotFound("grok"))
        guard case let AIProviderError.invalidConfiguration(detail) = error else {
            return XCTFail("expected invalidConfiguration, got \(error)")
        }
        XCTAssertTrue(detail.contains("@xai-official/grok"))
    }

    func testAuthErrorUsesLoginOrEnvironmentGuidance() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let synthetic = NSError(domain: "GrokBuild", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Run `grok login` first, or set XAI_API_KEY."
        ])
        let error = provider.normalizeError(synthetic)
        guard case let AIProviderError.invalidConfiguration(detail) = error else {
            return XCTFail("expected invalidConfiguration, got \(error)")
        }
        XCTAssertTrue(detail.contains("grok login"))
        XCTAssertTrue(detail.contains("XAI_API_KEY"))
    }

    @MainActor
    func testSettingsConnectMessageMapsAuthenticationRequired() {
        let cases: [(defect: String, input: String, expected: String)] = [
            (
                defect: "Reported authentication-required fallthrough",
                input: "ACP request failed: Authentication required: no auth method id provided (code -32000)",
                expected: "Grok Build needs authentication. Run `grok login` in Terminal, or save a Grok (xAI) API key under Settings → API Providers, then try Connect again."
            ),
            (
                defect: "Matching on -32000, auth or authentication alone",
                input: "ACP request failed: Authentication service unavailable (code -32000)",
                expected: "ACP request failed: Authentication service unavailable (code -32000)"
            )
        ]

        for row in cases {
            let error = NSError(
                domain: "GrokBuildSettingsConnectMessage",
                code: -32000,
                userInfo: [NSLocalizedDescriptionKey: row.input]
            )
            XCTAssertEqual(
                APISettingsViewModel.friendlyGrokBuildMessage(for: error),
                row.expected,
                row.defect
            )
        }
    }

    // MARK: - ACPDirectSessionModelProvider

    func testSessionModelStateParsesIntoDiscoveredModels() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let response: [String: Any] = [
            "sessionId": "s1",
            "models": [
                "currentModelId": "grok-4.6",
                "availableModels": [
                    ["modelId": "grok-4.6", "name": "Grok 4.6", "description": "Frontier"],
                    ["modelId": "grok-4.5", "name": "Grok 4.5"]
                ]
            ]
        ]
        guard case let .valid(models) = provider.parseDirectSessionModelSnapshot(from: response) else {
            return XCTFail("expected valid snapshot")
        }
        XCTAssertEqual(models.options.map(\.rawValue), ["grok-4.6", "grok-4.5"])
        XCTAssertEqual(models.options.first?.displayName, "Grok 4.6")
        XCTAssertEqual(models.currentModelRaw, "grok-4.6")
    }

    func testSessionModelStateMissingModelsIsAbsent() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        guard case .absent = provider.parseDirectSessionModelSnapshot(from: ["sessionId": "s1"]) else {
            return XCTFail("expected absent")
        }
    }

    func testSessionModelStateMalformedShapes() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        guard case .malformed = provider.parseDirectSessionModelSnapshot(from: ["models": "nope"]) else {
            return XCTFail("expected malformed for non-object models")
        }
        guard case .malformed = provider.parseDirectSessionModelSnapshot(from: ["models": ["availableModels": "nope"]]) else {
            return XCTFail("expected malformed for non-array availableModels")
        }
        guard case .malformed = provider.parseDirectSessionModelSnapshot(from: ["models": ["availableModels": []]]) else {
            return XCTFail("expected malformed for empty availableModels")
        }
    }

    func testSessionModelStateResolvesCurrentModelCaseInsensitively() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let response: [String: Any] = [
            "models": [
                "currentModelId": "GROK-4.5",
                "availableModels": [["modelId": "grok-4.5"]]
            ]
        ]
        guard case let .valid(models) = provider.parseDirectSessionModelSnapshot(from: response) else {
            return XCTFail("expected valid snapshot")
        }
        XCTAssertEqual(models.currentModelRaw, "grok-4.5")
        // name falls back to modelId
        XCTAssertEqual(models.options.first?.displayName, "grok-4.5")
    }

    func testDirectModelSelectionRequestShape() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let request = provider.makeDirectModelSelectionRequest(
            sessionID: "s1",
            baseModelRaw: "grok-4.5",
            reasoningEffortRaw: nil
        )
        XCTAssertEqual(request.method, "session/set_model")
        XCTAssertEqual(request.params["sessionId"] as? String, "s1")
        XCTAssertEqual(request.params["modelId"] as? String, "grok-4.5")
        XCTAssertNil(request.params["_meta"])
        XCTAssertEqual(request.expectedConfirmationModelRaw, "grok-4.5")
    }

    func testDirectModelSelectionRequestCarriesEffortMeta() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let request = provider.makeDirectModelSelectionRequest(
            sessionID: "s1",
            baseModelRaw: "grok-4.5",
            reasoningEffortRaw: "low"
        )
        XCTAssertEqual(request.params["modelId"] as? String, "grok-4.5")
        XCTAssertEqual(
            (request.params["_meta"] as? [String: Any])?["reasoningEffort"] as? String,
            "low"
        )
        // The wire confirms the base model id, never the effort.
        XCTAssertEqual(request.expectedConfirmationModelRaw, "grok-4.5")
    }

    // MARK: - session/set_model acknowledgements

    private func modelStateAcknowledgement(current: String, effort: String?) -> [String: Any] {
        var currentEntry: [String: Any] = ["modelId": current, "name": current]
        if let effort {
            currentEntry["_meta"] = ["supportsReasoningEffort": true, "reasoningEffort": effort]
        }
        return ["_meta": ["modelState": [
            "currentModelId": current,
            "availableModels": [currentEntry, ["modelId": "grok-4.5", "name": "Grok 4.5"]],
            "_meta": ["acceptsUnlistedModelIds": true]
        ]]]
    }

    func testLegacyOkAcknowledgementConfirmsBaseOnly() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let request = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: "low")
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(["_meta": ["model": ["Ok": "GROK-4.7"]]], for: request),
            .confirmed(effortConfirmed: false)
        )
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(["_meta": ["model": ["Ok": "grok-4.6"]]], for: request) else {
            return XCTFail("expected a mismatched Ok to be ambiguous")
        }
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(
            ["_meta": ["model": ["Ok": "grok-4.7", "Err": "nope"]]], for: request
        ) else {
            return XCTFail("expected a mixed Ok/Err acknowledgement to be ambiguous")
        }
    }

    func testLegacyErrAcknowledgementIsRejection() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let request = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: nil)
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(["_meta": ["model": ["Err": "unknown model"]]], for: request),
            .rejected(reason: "unknown model")
        )
    }

    /// Unified grok agent-host 2.0.x (verified on 2.0.13 and 2.0.21) acknowledges with
    /// `_meta.modelState`, echoing the applied effort on the current model's entry.
    func testUnifiedModelStateAcknowledgementConfirmsModelAndEffort() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let request = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: "high")
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(modelStateAcknowledgement(current: "grok-4.7", effort: "high"), for: request),
            .confirmed(effortConfirmed: true)
        )
        // A base-only echo has the same strength as the legacy Ok.
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(modelStateAcknowledgement(current: "grok-4.7", effort: nil), for: request),
            .confirmed(effortConfirmed: false)
        )
        // A model-only request never claims effort confirmation.
        let modelOnly = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: nil)
        XCTAssertEqual(
            provider.parseDirectModelSelectionAcknowledgement(modelStateAcknowledgement(current: "grok-4.7", effort: "high"), for: modelOnly),
            .confirmed(effortConfirmed: false)
        )
    }

    func testUnifiedModelStateMismatchesAreAmbiguous() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        let request = provider.makeDirectModelSelectionRequest(sessionID: "s1", baseModelRaw: "grok-4.7", reasoningEffortRaw: "low")
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(
            modelStateAcknowledgement(current: "grok-4.6", effort: "low"), for: request
        ) else {
            return XCTFail("expected a different current model to be ambiguous")
        }
        guard case let .ambiguous(description) = provider.parseDirectModelSelectionAcknowledgement(
            modelStateAcknowledgement(current: "grok-4.7", effort: "high"), for: request
        ) else {
            return XCTFail("expected a different echoed effort to be ambiguous")
        }
        XCTAssertTrue(description.contains("'high' instead of 'low'"), description)
        var mixed = modelStateAcknowledgement(current: "grok-4.7", effort: "low")
        var mixedMeta = try XCTUnwrap(mixed["_meta"] as? [String: Any])
        mixedMeta["model"] = ["Ok": "grok-4.7"]
        mixed["_meta"] = mixedMeta
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(mixed, for: request) else {
            return XCTFail("expected both acknowledgement shapes at once to be ambiguous")
        }
        // A malformed sibling still makes the reply mixed; it must not fall through to the
        // other shape's confirmation.
        let malformedLegacyValues: [Any] = [NSNull(), "grok-4.7", ["Ok"]]
        for malformed in malformedLegacyValues {
            var mixedMalformed = modelStateAcknowledgement(current: "grok-4.7", effort: "low")
            var meta = try XCTUnwrap(mixedMalformed["_meta"] as? [String: Any])
            meta["model"] = malformed
            mixedMalformed["_meta"] = meta
            guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(mixedMalformed, for: request) else {
                return XCTFail("expected modelState with malformed model \(malformed) to be ambiguous")
            }
        }
        let legacyWithMalformedState: [String: Any] = ["_meta": ["model": ["Ok": "grok-4.7"], "modelState": NSNull()]]
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(legacyWithMalformedState, for: request) else {
            return XCTFail("expected Ok with malformed modelState to be ambiguous")
        }
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement(
            ["_meta": ["modelState": "grok-4.7"]], for: request
        ) else {
            return XCTFail("expected a malformed lone modelState to be ambiguous")
        }
        guard case .ambiguous = provider.parseDirectModelSelectionAcknowledgement([:], for: request) else {
            return XCTFail("expected a missing acknowledgement to be ambiguous")
        }
    }

    func testInvalidParamsErrorIsDefinitiveSelectionRejection() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        XCTAssertEqual(
            provider.directModelSelectionRejectionReason(responseErrorCode: -32602, message: "Invalid params: Cannot use this model: x"),
            "Invalid params: Cannot use this model: x"
        )
        // Verified live on grok 2.0.21: an unknown session is also -32602, but it does not
        // prove the model is untouched, so it stays ambiguous.
        XCTAssertNil(provider.directModelSelectionRejectionReason(
            responseErrorCode: -32602,
            message: "Invalid params: unknown session id: session s1 is not loaded in this process"
        ))
        XCTAssertNil(provider.directModelSelectionRejectionReason(responseErrorCode: -32603, message: "Cannot use this model: x"))
        XCTAssertNil(provider.directModelSelectionRejectionReason(responseErrorCode: -32603, message: "Internal error"))
        XCTAssertNil(provider.directModelSelectionRejectionReason(responseErrorCode: nil, message: "Internal error"))
    }
}

extension GrokBuildACPAgentProviderTests {
    /// The interactive factory must not OR the global Full Access preference into the
    /// launch config: the per-run permission binding (which honors .mcpSafeDefaults and
    /// custom profiles) is authoritative. Regression coverage for the Safe Managed bypass.
    func testInteractiveFactoryLeavesAlwaysApproveToRunRequest() async throws {
        let provider = try await ACPAgentProviderFactory.makeProvider(
            for: .grokBuild,
            modelString: nil,
            grokAPIKeyProvider: { nil }
        )
        let grokProvider = try XCTUnwrap(provider as? GrokBuildACPAgentProvider)
        XCTAssertFalse(grokProvider.test_config.alwaysApproveTools)
    }

    func testDiscoveryFactoryUsesManagedContainment() throws {
        let factoryProvider = AgentRuntimeProviderService.shared.makeProvider(for: .grokBuild)
        let headlessProvider = try XCTUnwrap(factoryProvider as? GrokBuildACPHeadlessAgentProvider)
        let config = headlessProvider.test_config
        XCTAssertTrue(config.discoveryMode, "Context Builder must carry explicit discovery intent")
        XCTAssertFalse(config.alwaysApproveTools, "Discovery must not inherit the ambient Agent Mode permission preference")

        let (provider, directory) = try makeProvider(config: config)
        let launch = try provider.makeLaunchConfiguration(
            for: makeRequest(workspacePath: directory.path, autoApprove: config.alwaysApproveTools)
        )
        XCTAssertFalse(launch.arguments.contains("--always-approve"))
        for key in ["GROK_MEMORY", "GROK_SUBAGENTS", "GROK_WORKFLOWS", "GROK_AUTO_WAKE"] {
            XCTAssertEqual(config.backgroundFeatureEnvironment[key], "0", "Discovery config must disable \(key)")
            XCTAssertEqual(launch.environment[key], "0", "Discovery launch must disable \(key)")
        }
    }

    func testInteractiveFactoryDisablesUnmanagedBackgroundFeatures() async throws {
        let factoryProvider = try await ACPAgentProviderFactory.makeProvider(
            for: .grokBuild,
            modelString: nil,
            grokAPIKeyProvider: { nil }
        )
        let grokProvider = try XCTUnwrap(factoryProvider as? GrokBuildACPAgentProvider)
        let (provider, directory) = try makeProvider(config: grokProvider.test_config)
        let launch = try provider.makeLaunchConfiguration(for: makeRequest(workspacePath: directory.path))

        for key in ["GROK_MEMORY", "GROK_SUBAGENTS", "GROK_WORKFLOWS", "GROK_AUTO_WAKE"] {
            XCTAssertEqual(launch.environment[key], "0", "Agent Mode must disable unmanaged background feature \(key)")
        }
    }
}

extension GrokBuildACPAgentProviderTests {
    func testBackgroundWorkerStderrNoiseIsSuppressed() throws {
        let (provider, _) = try makeProvider(config: GrokBuildAgentConfig())
        XCTAssertFalse(provider.shouldEmitStderrLine(
            "2026-08-14T13:48:59Z ERROR worker quit with fatal: Transport channel closed, when Auth(AuthorizationRequired)"
        ))
        XCTAssertTrue(provider.shouldEmitStderrLine("ERROR something genuinely useful failed"))
        XCTAssertTrue(provider.shouldEmitStderrLine("warning: low disk space"))
    }
}
