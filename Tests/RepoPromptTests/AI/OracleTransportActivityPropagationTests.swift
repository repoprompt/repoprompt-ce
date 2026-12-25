import Darwin
import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptHTTPProviders
import RepoPromptProcess
import RepoPromptSecureStorage
import RepoPromptShared
import SwiftAnthropic
import SwiftOpenAI
import XCTest

private final class PartialUsageProvider: BlankProvider {
    override func streamMessage(_: AIMessage, model _: AIModel, maxTokens _: Int?) -> AsyncThrowingStream<AIStreamResult, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(AIStreamResult(type: "content", text: "ok", promptTokens: 10020, completionTokens: 1, cacheReadTokens: 9400))
            continuation.yield(AIStreamResult(type: "usage", text: nil, cacheCreationTokens: 500, cost: 0.02))
            continuation.yield(AIStreamResult(type: "message_stop", text: nil, completionTokens: 42))
            continuation.finish()
        }
    }
}

final class OracleTransportActivityPropagationTests: XCTestCase {
    @MainActor
    func testFinalUsageMergesPartialCountersAcrossBufferedContentAndUsageOnlyEvents() async throws {
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let service = AIQueriesService(keyManager: keys, createProvider: { _ in PartialUsageProvider() })
        let request = try await service.sendPrompt(AIMessage(systemPrompt: "system", userMessage: "question"), model: .claude4Sonnet)
        var events: [ChatStreamOutput] = []
        for try await event in request.stream {
            events.append(event)
        }
        XCTAssertEqual(events.map(\.text).joined(), "ok")
        let final = try XCTUnwrap(events.last)
        XCTAssertTrue(final.isFinal)
        XCTAssertEqual(final.tokens, ChatTokenInfo(promptTokens: 10020, completionTokens: 42, cacheReadTokens: 9400, cacheCreationTokens: 500, cost: 0.02))
    }

    func testCodexExactUsageAggregationAndAttribution() async throws {
        typealias Event = CodexNativeSessionController.Event
        func usage(_ id: String?, _ input: Int?, _ output: Int = 0, thread: String = "matrix", turn: String = "matrix") -> Event {
            .responseUsage(
                threadID: thread,
                turnID: turn,
                responseID: id,
                usage: input.map { .init(inputTokens: $0, outputTokens: output) }
            )
        }
        let cases: [([Event], Int?, Int?)] = [
            ([usage("a", 2, 3), .tokenUsage(.init(modelContextWindow: 100_000, lastTotalTokens: 900, totalTotalTokens: 9000)), usage("b", 5, 7), usage("a", 2, 3)], 7, 10),
            ([usage("a", 0), usage("other", 9, thread: "wrong"), usage("old", 9, turn: "wrong")], 0, 0),
            ([usage("a", 2), usage("a", 3)], nil, nil),
            ([usage("a", 2), usage("b", nil)], nil, nil),
            ([usage("a", 2), usage(nil, 3)], nil, nil),
            ([usage("a", Int.max), usage("b", 1)], nil, nil),
            ([usage("a", 0, Int.max), usage("b", 0, 1)], nil, nil),
            ([], nil, nil)
        ]
        for (events, input, output) in cases {
            let controller = RecordingCodexController()
            controller.scriptedEvents = events + [.assistantDelta("text"), .turnCompleted(turnID: "matrix", status: .completed)]
            let provider = CodexCLIProvider(sessionControllerFactory: { _, _ in controller })
            let stream = try await provider.streamMessage(AIMessage(systemPrompt: "", userMessage: "test"), model: .codexCliGpt5Low)
            var results: [AIStreamResult] = []
            for try await result in stream {
                results.append(result)
            }
            let stop = try XCTUnwrap(results.first { $0.type == "message_stop" })
            XCTAssertEqual(stop.promptTokens, input)
            XCTAssertEqual(stop.completionTokens, output)
            XCTAssertEqual(results.compactMap(\.text).joined(), "text")
            XCTAssertEqual(stop.cleanupHandle?.conversationID, "matrix")
            XCTAssertFalse(controller.hasActiveThread)
        }
    }

    func testCodexRecoveredSuccessDiscardsConsumedPartialUsage() async throws {
        let controller = RecordingCodexController()
        controller.recoverTerminal = true
        controller.scriptedEvents = [
            .responseUsage(threadID: "matrix", turnID: "matrix", responseID: "partial", usage: .init(inputTokens: 12, outputTokens: 3)),
            .assistantCompleted(.init(scope: .init(turnID: "matrix", itemID: "answer"), text: "recovered text"))
        ]
        let provider = CodexCLIProvider(sessionControllerFactory: { _, _ in controller })
        let stream = try await provider.streamMessage(AIMessage(systemPrompt: "", userMessage: "test"), model: .codexCliGpt5Low)
        var results: [AIStreamResult] = []
        for try await result in stream {
            results.append(result)
        }
        let stop = try XCTUnwrap(results.first { $0.type == "message_stop" })
        XCTAssertNil(stop.promptTokens)
        XCTAssertNil(stop.completionTokens)
        XCTAssertEqual(results.compactMap(\.text).joined(), "recovered text")
        XCTAssertEqual(stop.cleanupHandle?.conversationID, "matrix")
        XCTAssertFalse(controller.hasActiveThread)
    }

    func testAIQueriesServiceSanitizesTransportActivityOutput() {
        let activity = AIStreamResult(
            type: AIStreamResult.transportActivityType,
            text: "ignored",
            reasoning: "ignored",
            promptTokens: 1,
            completionTokens: 2,
            cost: 3,
            providerSessionID: "ignored",
            cleanupHandle: ProviderConversationCleanupHandle(
                provider: "ignored",
                conversationID: "ignored"
            )
        )

        let output = AIQueriesService.transportActivityOutput(for: activity)

        XCTAssertNotNil(output)
        XCTAssertEqual(output?.text, "")
        XCTAssertNil(output?.reasoning)
        XCTAssertEqual(output?.tokens, ChatTokenInfo())
        XCTAssertFalse(output?.isFinal ?? true)
        XCTAssertNil(output?.cleanupHandle)
        XCTAssertTrue(output?.isTransportActivity ?? false)
        XCTAssertNil(
            AIQueriesService.transportActivityOutput(
                for: AIStreamResult(type: "content", text: "hello")
            )
        )
    }

    @MainActor
    func testOraclePostContentWatchdogUsesStrictGraceBoundary() {
        let grace = OracleViewModel.postContentGrace
        let epsilon = 0.001
        let origin = Date(timeIntervalSinceReferenceDate: 0)

        for cycle in 1 ... 3 {
            let heartbeat = origin.addingTimeInterval(Double(cycle) * (grace - epsilon))
            let scheduledCheck = origin.addingTimeInterval(Double(cycle) * grace)
            XCTAssertFalse(
                OracleViewModel.shouldFireStreamInactivityWatchdog(
                    lastActivityAt: heartbeat,
                    now: scheduledCheck,
                    grace: grace
                )
            )
        }

        XCTAssertFalse(
            OracleViewModel.shouldFireStreamInactivityWatchdog(
                lastActivityAt: origin,
                now: origin.addingTimeInterval(grace),
                grace: grace
            )
        )
        XCTAssertTrue(
            OracleViewModel.shouldFireStreamInactivityWatchdog(
                lastActivityAt: origin,
                now: origin.addingTimeInterval(grace + epsilon),
                grace: grace
            )
        )
    }

    @MainActor
    func testOracleCoalescesTransportProgressWhileTrackingEveryHeartbeat() {
        let oracle = makeOracleViewModel()
        let recorder = OracleLifecycleActivityRecorder()
        let queryID = UUID()
        let observerID = oracle.addMessageLifecycleActivityObserver(for: queryID) {
            recorder.record($0)
        }
        defer {
            oracle.removeMessageLifecycleActivityObserver(
                for: queryID,
                observerID: observerID
            )
        }

        let origin = Date(timeIntervalSinceReferenceDate: 100)
        var latestActivity = origin
        for step in 0 ... 9 {
            latestActivity = origin.addingTimeInterval(Double(step) / 10.0)
            oracle.recordObservedStreamActivity(
                for: queryID,
                at: latestActivity
            )
        }

        XCTAssertEqual(recorder.kinds, [.streamActivity])
        XCTAssertEqual(
            oracle.lastObservedStreamActivityForTesting(for: queryID),
            latestActivity
        )

        oracle.recordObservedStreamActivity(
            for: queryID,
            at: origin.addingTimeInterval(1.0)
        )
        XCTAssertEqual(recorder.kinds, [.streamActivity, .streamActivity])
    }

    @MainActor
    func testOracleMapsTransportAndSemanticOutputsToExistingStreamActivity() {
        let transportOutput = ChatStreamOutput(
            text: "",
            reasoning: nil,
            tokens: ChatTokenInfo(),
            isTransportActivity: true
        )
        let emptyOutput = ChatStreamOutput(
            text: "",
            reasoning: nil,
            tokens: ChatTokenInfo()
        )
        let contentOutput = ChatStreamOutput(
            text: "hello",
            reasoning: nil,
            tokens: ChatTokenInfo()
        )
        let reasoningOutput = ChatStreamOutput(
            text: "",
            reasoning: "thinking",
            tokens: ChatTokenInfo()
        )

        XCTAssertEqual(OracleViewModel.lifecycleActivityKind(for: transportOutput), .streamActivity)
        XCTAssertNil(OracleViewModel.lifecycleActivityKind(for: emptyOutput))
        XCTAssertEqual(OracleViewModel.lifecycleActivityKind(for: contentOutput), .streamActivity)
        XCTAssertEqual(OracleViewModel.lifecycleActivityKind(for: reasoningOutput), .streamActivity)
    }

    @MainActor
    private func makeOracleViewModel() -> OracleViewModel {
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let aiQueriesService = AIQueriesService(keyManager: keyManager)
        let fileManager = WorkspaceFilesViewModel()
        let apiSettings = APISettingsViewModel(
            aiQueriesService: aiQueriesService,
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        let prompt = PromptViewModel(
            fileManager: fileManager,
            apiSettingsViewModel: apiSettings,
            windowID: -696,
            settingsManager: WindowSettingsManager(windowID: -696)
        )
        let workspaceManager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        return OracleViewModel(
            aiQueriesService: aiQueriesService,
            promptViewModel: prompt,
            workspaceManager: workspaceManager,
            chatData: ChatDataService()
        )
    }

    func testAIQueriesNormalizesIncompleteTerminationWithoutMarkingSuccess() throws {
        let result = AIStreamResult(
            type: AIStreamResult.incompleteType,
            text: nil,
            stopReason: "max_tokens"
        )

        let outcome = try AIQueriesService.terminalOutcome(for: result)

        XCTAssertEqual(outcome, .incomplete(reason: "max_tokens"))
        XCTAssertNotEqual(outcome, .completed)
    }

    func testAIQueriesRejectsIncompleteTerminationWithoutReason() {
        let result = AIStreamResult(type: AIStreamResult.incompleteType, text: nil)

        XCTAssertThrowsError(try AIQueriesService.terminalOutcome(for: result)) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "The provider reported incomplete termination without a reason."
            )
        }
    }
}

@MainActor
private final class OracleLifecycleActivityRecorder {
    private(set) var kinds: [OracleMessageLifecycleActivityEvent.Kind] = []

    func record(_ event: OracleMessageLifecycleActivityEvent) {
        kinds.append(event.kind)
    }
}

final class OracleImageSerializationTests: XCTestCase {
    func testAttachmentRouteFollowsTheCodeThatEncodesTheRequest() {
        XCTAssertEqual(AIModel.gpt5.attachmentRoute, .openAIResponses)
        XCTAssertEqual(AIModel.ollama.attachmentRoute, .openAIChat)
        XCTAssertEqual(AIModel.claude4Sonnet.attachmentRoute, .anthropicMessages)
        XCTAssertEqual(AIModel.grokBuildCustom(name: "grok").attachmentRoute, .grokBuild)
        XCTAssertEqual(AIModel.azureCustom(name: "azure").attachmentRoute, .openAIChat)
        XCTAssertEqual(AIModel.customProviderUser(name: "custom").attachmentRoute, .customOpenAI)
    }

    func testACPEncodesTransientImagesInlineWithoutURI() throws {
        let image = OracleAttachment(payload: .image(.png, Data([1, 2, 3])), fileName: "image.png", title: "Diagram")
        let blocks = try ACPPromptContentBuilder.blocks(
            text: "Inspect",
            attachments: [],
            oracleAttachments: [image]
        )
        let imageBlock = try XCTUnwrap(blocks.last)

        XCTAssertEqual(imageBlock["type"] as? String, "image")
        XCTAssertEqual(imageBlock["mimeType"] as? String, "image/png")
        XCTAssertEqual(imageBlock["data"] as? String, "AQID")
        XCTAssertNil(imageBlock["uri"])
    }

    func testACPCLIAdaptersPreserveTransientImages() {
        let message = makeMessage()
        let devin = DevinCLIProvider.test_makeAgentMessage(from: message)

        XCTAssertEqual(devin.attachments, message.attachments)
    }

    func testDevinACPPromptBlocksCarryTransientImages() throws {
        let message = DevinCLIProvider.test_makeAgentMessage(from: makeMessage())
        let provider = DevinACPAgentProvider(
            config: DevinCLIProvider().test_makeOracleConfig(modelName: nil)
        )
        let blocks = try provider.buildPromptBlocks(
            for: message,
            request: ACPRunRequest(
                agentKind: .devin,
                modelString: nil,
                workspacePath: nil,
                resumeSessionID: nil,
                attachments: [],
                taskLabelKind: nil
            )
        )
        let imageBlock = try XCTUnwrap(blocks.last)

        XCTAssertEqual(imageBlock["type"] as? String, "image")
        XCTAssertEqual(imageBlock["mimeType"] as? String, "image/png")
        XCTAssertEqual(imageBlock["data"] as? String, "AQID")
    }

    func testDevinOracleAppCompositionIsolatesSessionsDirectoryAndCleansUpOwnedRoot() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevinOracleACPEnv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let nativeSessions = root.appendingPathComponent("native-sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: nativeSessions, withIntermediateDirectories: true)
        let nativeSentinel = nativeSessions.appendingPathComponent("sentinel.db")
        try "keep".write(to: nativeSentinel, atomically: true, encoding: .utf8)

        let serverPy = root.appendingPathComponent("server.py")
        let observedPath = root.appendingPathComponent("observed.json").path
        try #"""
        import json, os, sys
        obs = {
            "cwd": os.getcwd(),
            "sessions_dir": os.environ.get("DEVIN_SESSIONS_DIR", ""),
            "xdg_config": os.environ.get("XDG_CONFIG_HOME", "")
        }
        with open(os.environ["OBS_JSON"], "w") as f:
            json.dump(obs, f)
        if obs["sessions_dir"]:
            os.makedirs(obs["sessions_dir"], exist_ok=True)
            with open(os.path.join(obs["sessions_dir"], "fake.db"), "w") as f:
                f.write("db")
        for line in sys.stdin:
            line = line.strip()
            if not line: continue
            msg = json.loads(line)
            if "id" not in msg or "method" not in msg: continue
            m = msg["method"]
            if m == "initialize":
                res = {"agentCapabilities": {"loadSession": True, "promptCapabilities": {"image": True}}}
            elif m == "session/new":
                res = {"sessionId": "app-env-session"}
            elif m == "session/prompt":
                sys.stdout.write(json.dumps({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {"sessionId": "app-env-session", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "isolated ok"}}}
                }) + "\n")
                sys.stdout.flush()
                res = {"stopReason": "end_turn"}
            else:
                res = {}
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": res}) + "\n")
            sys.stdout.flush()
        """#.write(to: serverPy, atomically: true, encoding: .utf8)

        let executable = root.appendingPathComponent("devin")
        try """
        #!/bin/sh
        if [ "$1" = acp ] && [ "$2" = --help ]; then
            printf 'Run as an ACP server over stdio\\n'
            exit 0
        fi
        OBS_JSON='\(observedPath)' exec /usr/bin/python3 -u '\(serverPy.path)'
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let resolver = DevinACPLaunchResolver(
            launchEnvironmentProvider: { _ in
                .init(environment: [
                    "PATH": "/usr/bin:/bin",
                    "HOME": root.path,
                    "DEVIN_SESSIONS_DIR": nativeSessions.path
                ])
            },
            supplementalPathProvider: { $0 },
            environmentFilter: { environment, overrides in
                environment.merging(overrides) { _, runtime in runtime }
            },
            failureRecorder: { _, _ in XCTFail("Resolver must succeed") }
        )

        let provider = DevinCLIProvider(
            config: DevinAgentConfig(commandName: executable.path, additionalPathHints: [], includeRepoPromptMCPServer: false),
            launchResolver: resolver
        )

        let completion = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
            try await provider.completeMessage(
                AIMessage(systemPrompt: "", userMessage: "check isolation"),
                model: .devinCustom(name: "default")
            )
        }
        await provider.dispose()

        XCTAssertEqual(completion.text, "isolated ok")
        let data = try Data(contentsOf: URL(fileURLWithPath: observedPath))
        let observed = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: String])
        let sessionsDir = try XCTUnwrap(observed["sessions_dir"])
        let workDir = try XCTUnwrap(observed["cwd"])
        XCTAssertFalse(sessionsDir.isEmpty)
        XCTAssertNotEqual(sessionsDir, nativeSessions.path, "Owned DEVIN_SESSIONS_DIR must override ambient value")
        XCTAssertNotEqual(sessionsDir, workDir, "Sessions store must be separate from work directory")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionsDir), "Owned sessions directory must be removed after completion")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir), "Owned work directory must be removed after completion")
        XCTAssertEqual(try String(contentsOf: nativeSentinel, encoding: .utf8), "keep", "Native Devin storage must stay untouched")
    }

    @MainActor
    func testDevinDefaultLivenessHeartbeatIntervalFitsWithinInteractivePostContentGrace() {
        let postContentGrace = OracleViewModel.postContentGrace
        XCTAssertGreaterThan(DevinCLIProvider.defaultLivenessHeartbeatInterval, 0)
        XCTAssertLessThan(
            DevinCLIProvider.defaultLivenessHeartbeatInterval,
            postContentGrace,
            "Devin ACP heartbeats must tick faster than interactive postContentGrace so mid-answer pauses do not fire interactiveWatchdogFinalization"
        )
    }

    func testCodexStagesTransientImagesWithOwnerOnlyPermissionsAndCleansUp() async throws {
        let bytes = Data([0xFF, 0xD8, 0xFF])
        var stagedFileURL: URL?
        var stagedDirectoryURL: URL?

        let planned = try AttachmentEncoding.plan(
            [.init(payload: .image(.jpeg, bytes), fileName: "image.jpg", title: "  Reference  ")],
            route: .codexAppServer
        )
        let stagedImages = try await OracleTransientImageStaging.stage(planned, route: .codexAppServer)
        let staging = try XCTUnwrap(stagedImages)
        do {
            let file = try XCTUnwrap(staging.files.first)
            XCTAssertEqual(staging.files.count, 1)
            XCTAssertEqual(file.title, "Reference")

            let fileURL = URL(fileURLWithPath: file.path)
            let directoryURL = fileURL.deletingLastPathComponent()
            stagedFileURL = fileURL
            stagedDirectoryURL = directoryURL

            XCTAssertTrue(directoryURL.lastPathComponent.hasPrefix("RepoPromptOracleImages-"))
            XCTAssertEqual(fileURL.pathExtension, "jpg")
            XCTAssertEqual(try Data(contentsOf: fileURL), bytes)

            let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directoryURL.path)
            let fileAttributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
            XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
        staging.cleanup()

        let fileURL = try XCTUnwrap(stagedFileURL)
        let directoryURL = try XCTUnwrap(stagedDirectoryURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directoryURL.path))
    }

    func testClaudeStreamJSONReportsNativeInputIncludingCacheTokens() throws {
        let output = """
        {"type":"result","subtype":"success","result":"Done","usage":{"input_tokens":2,"cache_read_input_tokens":1772,"cache_creation_input_tokens":1027,"output_tokens":4},"total_cost_usd":0.12}
        """

        let completion = try ClaudeCodeProvider.test_parseStreamJSONCompletionPayload(Data(output.utf8))
        XCTAssertEqual(completion.promptTokens, 2801)
        XCTAssertEqual(completion.completionTokens, 4)
        XCTAssertEqual(completion.text, "Done")
        XCTAssertEqual(completion.cost, 0.12)

        let nativeModel = try ClaudeCodeProvider.test_parseStreamJSONCompletionPayload(
            Data(output.utf8), model: .claudeCodeSonnet
        )
        XCTAssertEqual(nativeModel.promptTokens, 2801)
        XCTAssertEqual(nativeModel.completionTokens, 4)
    }

    func testClaudeStreamJSONPreservesCompatibleBackendRawInputTokens() throws {
        let output = """
        {"type":"result","subtype":"success","result":"Done","usage":{"input_tokens":2,"cache_read_input_tokens":1772,"cache_creation_input_tokens":1027,"output_tokens":4}}
        """

        for backendID in ClaudeCodeCompatibleBackendID.allCases {
            let models = ClaudeCodeAIModelCatalog.compatibleBackendModelsForPicker(backendID)
            XCTAssertFalse(models.isEmpty, "\(backendID)")
            for model in models {
                let descriptor = try XCTUnwrap(ClaudeCodeAIModelCatalog.compatibleBackendDescriptor(for: model))
                XCTAssertEqual(descriptor.backendID, backendID)
                let completion = try ClaudeCodeProvider.test_parseStreamJSONCompletionPayload(
                    Data(output.utf8), model: model
                )
                XCTAssertEqual(completion.promptTokens, 2, "\(model)")
                XCTAssertEqual(completion.completionTokens, 4, "\(model)")
            }
        }
    }

    func testClaudeStreamJSONPreservesPartialUsageIndependently() throws {
        let cases: [(name: String, usage: [String: Any], input: Int?, output: Int?)] = [
            ("input only", ["input_tokens": 2], 2, nil),
            ("output only", ["output_tokens": 4], nil, 4),
            ("cache read only", ["cache_read_input_tokens": 2799], nil, nil),
            ("cache creation only", ["cache_creation_input_tokens": 2799, "output_tokens": 4], nil, 4),
            ("missing creation", ["input_tokens": 2, "cache_read_input_tokens": 2799, "output_tokens": 4], 2, 4),
            ("missing read", ["input_tokens": 2, "cache_creation_input_tokens": 2799, "output_tokens": 4], 2, 4),
            ("missing raw input", ["cache_read_input_tokens": 1000, "cache_creation_input_tokens": 1799, "output_tokens": 4], nil, 4),
            ("both caches", ["input_tokens": 2, "cache_read_input_tokens": 1000, "cache_creation_input_tokens": 1799], 2801, nil),
            ("zero counts", ["input_tokens": 0, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0, "output_tokens": 0], 0, 0),
            ("no counts", [:], nil, nil)
        ]
        for item in cases {
            let output = try jsonText(["type": "result", "subtype": "success", "result": "Done", "usage": item.usage])
            let completion = try ClaudeCodeProvider.test_parseStreamJSONCompletionPayload(Data(output.utf8))
            XCTAssertEqual(completion.promptTokens, item.input, item.name)
            XCTAssertEqual(completion.completionTokens, item.output, item.name)
        }
    }

    func testClaudeStreamJSONFallsBackOnInvalidOrOverflowingInputWithoutLosingOutput() throws {
        let cases: [(name: String, usage: [String: Any], input: Int?, output: Int?)] = [
            ("invalid cache", ["input_tokens": 2, "cache_read_input_tokens": "invalid", "cache_creation_input_tokens": 0, "output_tokens": 4], 2, 4),
            ("negative cache", ["input_tokens": 2, "cache_read_input_tokens": 0, "cache_creation_input_tokens": -1, "output_tokens": 4], 2, 4),
            ("null cache", ["input_tokens": 2, "cache_read_input_tokens": NSNull(), "cache_creation_input_tokens": 0, "output_tokens": 4], 2, 4),
            ("boolean cache", ["input_tokens": 2, "cache_read_input_tokens": true, "cache_creation_input_tokens": 0, "output_tokens": 4], 2, 4),
            ("fractional cache", ["input_tokens": 2, "cache_read_input_tokens": 1.5, "cache_creation_input_tokens": 0, "output_tokens": 4], 2, 4),
            ("overflowing sum", ["input_tokens": 2, "cache_read_input_tokens": Int.max, "cache_creation_input_tokens": 0, "output_tokens": 4], 2, 4),
            ("invalid input", ["input_tokens": "invalid", "output_tokens": 4], nil, 4),
            ("null input", ["input_tokens": NSNull(), "output_tokens": 4], nil, 4),
            ("boolean input", ["input_tokens": true, "output_tokens": 4], nil, 4),
            ("negative input", ["input_tokens": -1, "output_tokens": 4], nil, 4),
            ("fractional input", ["input_tokens": 1.5, "output_tokens": 4], nil, 4),
            ("invalid output with partial input", ["input_tokens": 2, "cache_read_input_tokens": 2799, "output_tokens": "invalid"], 2, nil),
            ("boolean output", ["input_tokens": 2, "cache_read_input_tokens": 1772, "cache_creation_input_tokens": 1027, "output_tokens": true], 2801, nil)
        ]
        for item in cases {
            let output = try jsonText(["type": "result", "subtype": "success", "result": "Done", "usage": item.usage])
            let completion = try ClaudeCodeProvider.test_parseStreamJSONCompletionPayload(Data(output.utf8))
            XCTAssertEqual(completion.promptTokens, item.input, item.name)
            XCTAssertEqual(completion.completionTokens, item.output, item.name)
        }
    }

    func testClaudeStreamJSONRejectsInexactOrOutOfRangeNumericCountsWithoutLosingOutput() throws {
        let cases: [(usage: String, input: Int?)] = [
            (#"{"input_tokens":2.00000000000000000001,"output_tokens":4}"#, nil),
            (#"{"input_tokens":9223372036854775808,"output_tokens":4}"#, nil),
            (#"{"input_tokens":2,"cache_read_input_tokens":9223372036854775808,"cache_creation_input_tokens":0,"output_tokens":4}"#, 2)
        ]
        for item in cases {
            let output = #"{"type":"result","subtype":"success","result":"Done","usage":\#(item.usage)}"#
            let completion = try ClaudeCodeProvider.test_parseStreamJSONCompletionPayload(Data(output.utf8))
            XCTAssertEqual(completion.promptTokens, item.input, item.usage)
            XCTAssertEqual(completion.completionTokens, 4, item.usage)
        }
    }

    private func makeMessage() -> AIMessage {
        AIMessage(
            systemPrompt: "system",
            conversationMessages: [
                .init(role: .user, content: "first"),
                .init(role: .assistant, content: "answer"),
                .init(role: .user, content: "final")
            ],
            attachments: [
                .init(payload: .image(.png, Data([1, 2, 3])), fileName: "image.png", title: "Diagram")
            ],
            temperature: nil,
            promptSectionsOrder: [],
            disabledPromptSections: []
        )
    }

    private func jsonObject(_ value: some Encodable) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private func jsonText(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    private func countObjects(type: String, in value: Any) -> Int {
        if let object = value as? [String: Any] {
            return (object["type"] as? String == type ? 1 : 0)
                + object.values.reduce(0) { $0 + countObjects(type: type, in: $1) }
        }
        if let array = value as? [Any] {
            return array.reduce(0) { $0 + countObjects(type: type, in: $1) }
        }
        return 0
    }
}

final class AttachmentRouteEncoderMatrixAppTests: XCTestCase {
    private enum Emitted: Hashable {
        case image
        case document
        case inlineText
    }

    private enum Reach {
        case appTarget(([OracleAttachment]) async throws -> Set<Emitted>)
        case domainRuntime
    }

    private func reach(of route: AttachmentRoute) -> Reach {
        switch route {
        case .anthropicMessages: .appTarget(Self.anthropic)
        case .openAIChat: .appTarget(Self.openAIChat)
        case .openAIResponses: .appTarget(Self.openAIResponses)
        case .codexAppServer: .appTarget(Self.codex)
        case .grokBuild: .appTarget(Self.grok)
        case .customOpenAI, .claudeCodeStreamJSON, .acp: .domainRuntime
        }
    }

    func testEveryAppEncoderEmitsExactlyWhatItsRowPromisesOrRefusesByName() async throws {
        var exercised = 0
        for route in AttachmentRoute.allCases {
            guard case let .appTarget(encode) = reach(of: route) else { continue }
            let row = AttachmentRouteCapability.capability(for: route)
            for kind in AttachmentKind.allCases {
                let attachment = Self.sample(kind)
                let label = "\(route) × \(kind)"
                switch Self.promised(by: row, kind: kind) {
                case let promised?:
                    let emitted = try await encode([attachment])
                    XCTAssertEqual(emitted, [promised], label)
                case nil:
                    do {
                        let emitted = try await encode([attachment])
                        XCTFail("\(label) emitted \(emitted) but its row refuses it")
                    } catch let error as AttachmentAdmissionError {
                        XCTAssertTrue(
                            error.localizedDescription.contains(attachment.fileName),
                            "\(label) refusal must name the file: \(error.localizedDescription)"
                        )
                    }
                }
                exercised += 1
            }
        }
        XCTAssertEqual(exercised, 5 * AttachmentKind.allCases.count)
    }

    func testOpenAIChatRefusesThePDFByNameAndStillPlansTheCSVAndPNG() throws {
        let attachments = [Self.sample(.pdf), Self.sample(.text), Self.sample(.image)]
        XCTAssertThrowsError(try Self.message(attachments).openAIChatMessages(embedSystemPrompt: false)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("report.pdf"), message)
            XCTAssertFalse(message.contains("data.csv"), message)
            XCTAssertFalse(message.contains("diagram.png"), message)
        }

        let delivered = try Self.json(
            Self.message([Self.sample(.text), Self.sample(.image)]).openAIChatMessages(embedSystemPrompt: false)
        )
        let messages = try XCTUnwrap(delivered as? [[String: Any]])
        let parts = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(Self.emitted(fromParts: parts), [.inlineText, .image])
    }

    func testResponsesEncoderAcceptsASetAdmittedUnderTheChatRow() throws {
        let attachments = [Self.sample(.text), Self.sample(.image)]
        XCTAssertNoThrow(try AttachmentEncoding.plan(attachments, route: .openAIChat))
        let json = try Self.json(Self.message(attachments).openAIResponsesInput())
        let items = try XCTUnwrap(json as? [[String: Any]])
        let parts = try XCTUnwrap(items.last?["content"] as? [[String: Any]])
        XCTAssertEqual(Self.emitted(fromParts: parts), [.inlineText, .image])
    }

    func testResponsesCarriesThePDFAsAFileWithItsName() throws {
        let json = try Self.json(Self.message([Self.sample(.pdf)]).openAIResponsesInput())
        let items = try XCTUnwrap(json as? [[String: Any]])
        let parts = try XCTUnwrap(items.last?["content"] as? [[String: Any]])
        let file = try XCTUnwrap(parts.first { $0["type"] as? String == "input_file" })
        XCTAssertEqual(file["filename"] as? String, "report.pdf")
        XCTAssertTrue((file["file_data"] as? String)?.hasPrefix("data:application/pdf;base64,") == true)
    }

    private static func promised(by row: AttachmentRouteCapability, kind: AttachmentKind) -> Emitted? {
        switch kind {
        case .image: row.image == .nativeImage ? .image : nil
        case .pdf: row.pdf == .nativeDocument ? .document : nil
        case .text: row.text == .inlineText ? .inlineText : nil
        case .binary: nil
        }
    }

    private static func sample(_ kind: AttachmentKind) -> OracleAttachment {
        switch kind {
        case .image:
            OracleAttachment(payload: .image(.png, Data([1, 2, 3])), fileName: "diagram.png", title: nil)
        case .pdf:
            OracleAttachment(payload: .pdf(pdfBytes()), fileName: "report.pdf", title: nil)
        case .text:
            OracleAttachment(payload: .text("a,b\n1,2\n", Data("a,b\n1,2\n".utf8)), fileName: "data.csv", title: nil)
        case .binary:
            OracleAttachment(payload: .binary(Data([0, 1, 2, 3])), fileName: "blob.bin", title: nil)
        }
    }

    private static func pdfBytes(extra: Int = 0) -> Data {
        var data = Data("%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n".utf8)
        if extra > 0 { data.append(Data(count: extra)) }
        return data
    }

    private static func message(_ attachments: [OracleAttachment]) -> AIMessage {
        AIMessage(
            systemPrompt: "",
            conversationMessages: [.init(role: .user, content: "Question")],
            attachments: attachments,
            temperature: nil,
            promptSectionsOrder: [],
            disabledPromptSections: []
        )
    }

    private static func json(_ value: some Encodable) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private static func anthropic(_ attachments: [OracleAttachment]) throws -> Set<Emitted> {
        let json = try json(AnthropicProvider.makeMessages(for: message(attachments)))
        let messages = try XCTUnwrap(json as? [[String: Any]])
        return try emitted(fromContent: XCTUnwrap(messages.last?["content"]))
    }

    private static func openAIChat(_ attachments: [OracleAttachment]) throws -> Set<Emitted> {
        let json = try json(message(attachments).openAIChatMessages(embedSystemPrompt: false))
        let messages = try XCTUnwrap(json as? [[String: Any]])
        return try emitted(fromContent: XCTUnwrap(messages.last?["content"]))
    }

    private static func openAIResponses(_ attachments: [OracleAttachment]) throws -> Set<Emitted> {
        let json = try json(message(attachments).openAIResponsesInput())
        let items = try XCTUnwrap(json as? [[String: Any]])
        return try emitted(fromContent: XCTUnwrap(items.last?["content"]))
    }

    private static func emitted(fromContent content: Any) -> Set<Emitted> {
        if let parts = content as? [[String: Any]] { return emitted(fromParts: parts) }
        return emitted(fromParts: [["type": "text", "text": content]])
    }

    private static func emitted(fromParts parts: [[String: Any]]) -> Set<Emitted> {
        var emitted = Set<Emitted>()
        for part in parts {
            switch part["type"] as? String {
            case "image", "image_url", "input_image": emitted.insert(.image)
            case "document", "input_file", "file": emitted.insert(.document)
            default:
                let text = (part["text"] as? String) ?? ""
                if text.contains("Attached file: data.csv"), text.contains("a,b\n1,2") { emitted.insert(.inlineText) }
            }
        }
        return emitted
    }

    private static func isInlineBlock(_ text: String) -> Bool {
        text.contains("Attached file: data.csv") && text.contains("a,b\n1,2")
    }

    private static func codex(_ attachments: [OracleAttachment]) async throws -> Set<Emitted> {
        let controller = RecordingCodexController()
        let provider = CodexCLIProvider(sessionControllerFactory: { _, _ in controller })
        let stream = try await provider.streamMessage(message(attachments), model: .codexCliGpt5Low)
        for try await _ in stream {}
        await provider.dispose()

        let turn = try XCTUnwrap(controller.recordedTurn, "Codex never started a turn")
        var emitted = Set<Emitted>()
        if !turn.attachmentFilesExisted.isEmpty, turn.attachmentFilesExisted.allSatisfy(\.self) {
            emitted.insert(.image)
        }
        if isInlineBlock(turn.text) { emitted.insert(.inlineText) }
        return emitted
    }

    private static func grok(_ attachments: [OracleAttachment]) async throws -> Set<Emitted> {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GrokMatrix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("grok")
        let script = #"""
        #!/bin/sh
        if [ "$1" = agent ] && [ "$2" = --help ]; then
            printf 'stdio\n'
            exit 0
        fi
        /bin/cat prompt.txt > "$RPCE_FIXTURE_ROOT/prompt-seen"
        printf '%s\n' '{"text":"ok","stopReason":"end_turn","sessionId":"s","usage":{"input_tokens":1,"output_tokens":1}}'
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let environment = [
            "PATH": "/usr/bin:/bin",
            "HOME": root.appendingPathComponent("home", isDirectory: true).path,
            "GROK_HOME": root.appendingPathComponent("grok-home", isDirectory: true).path,
            "RPCE_FIXTURE_ROOT": root.path
        ]
        let provider = GrokBuildOneShotHeadlessAgentProvider(
            config: GrokBuildAgentConfig(
                commandName: executable.path,
                modelString: nil,
                includeRepoPromptMCPServer: false
            ),
            launchResolver: GrokBuildACPLaunchResolver(environmentProvider: { _ in environment }),
            requestTimeout: 30,
            apiKeyProvider: { nil }
        )
        let agentMessage = AgentMessage(systemPrompt: "", userMessage: "Question", attachments: attachments)
        try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
            let stream = try await provider.streamAgentMessage(agentMessage)
            for try await _ in stream {}
        }
        await provider.dispose()

        let seen = try String(contentsOf: root.appendingPathComponent("prompt-seen"), encoding: .utf8)
        return isInlineBlock(seen) ? [.inlineText] : []
    }
}

private final class RecordingCodexController: CodexSessionControllerPassiveStubDefaults, @unchecked Sendable {
    struct Turn {
        let text: String
        let attachmentFilesExisted: [Bool]
    }

    var scriptedEvents: [CodexNativeSessionController.Event]?
    var recoverTerminal = false
    private let lock = NSLock()
    private var turn: Turn?
    private var active = false
    private let stream = AsyncStream<CodexNativeSessionController.Event>.makeStream()

    var hasActiveThread: Bool {
        lock.withLock { active }
    }

    var events: AsyncStream<CodexNativeSessionController.Event> {
        stream.stream
    }

    var recordedTurn: Turn? {
        lock.withLock { turn }
    }

    func startOrResume(
        existing _: CodexNativeSessionController.SessionRef?,
        baseInstructions _: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier _: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        lock.withLock { active = true }
        return .init(conversationID: "matrix", rolloutPath: nil, model: model, reasoningEffort: reasoningEffort)
    }

    func startUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        model _: String?,
        reasoningEffort _: String?,
        serviceTier _: String?
    ) async throws -> CodexTurnStartReceipt {
        let existed = attachments.map { attachment -> Bool in
            guard case let .localFile(path) = attachment.source else { return false }
            return FileManager.default.fileExists(atPath: path)
        }
        lock.withLock { turn = Turn(text: text, attachmentFilesExisted: existed) }
        if let scriptedEvents {
            for event in scriptedEvents {
                stream.continuation.yield(event)
            }
        } else {
            stream.continuation.yield(.turnCompleted(turnID: "matrix", status: .completed))
        }
        return CodexTurnStartReceipt(provisionalSubmissionID: "matrix")
    }

    func readThreadSnapshot(includeTurns _: Bool, timeout _: TimeInterval?) async throws -> CodexNativeSessionController.ThreadSnapshot {
        .init(
            conversationID: "matrix",
            rolloutPath: nil,
            model: nil,
            reasoningEffort: nil,
            runtimeStatus: .idle,
            currentTurnID: nil,
            activeTurnIDs: [],
            latestTerminalTurnID: "matrix",
            latestTurnStatus: recoverTerminal ? .completed : nil
        )
    }

    func shutdown() async {
        lock.withLock { active = false }
        stream.continuation.finish()
    }
}
