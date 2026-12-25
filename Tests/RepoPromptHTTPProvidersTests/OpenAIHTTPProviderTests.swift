import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
@testable import RepoPromptHTTPProviders
import SwiftOpenAI
import XCTest

final class ProviderStreamCompletionTests: XCTestCase {
    func testOpenAIStopReasonReportsSuccessfulCompletion() {
        XCTAssertEqual(openAIChatCompletionOutcome(.string("stop")), .completed)
        XCTAssertNil(openAIChatCompletionOutcome(nil))
    }

    func testOpenAIIncompleteStopReasonIsPreserved() {
        XCTAssertEqual(
            openAIChatCompletionOutcome(.string("length")),
            .incomplete(reason: "length")
        )
    }
}

final class OpenAITransportChunkTests: XCTestCase {
    func testOpenAIDecodedChunkAdapterPreservesChoiceAndDeltaSemantics() throws {
        func chunk(_ object: [String: Any]) throws -> ChatCompletionChunkObject {
            let data = try JSONSerialization.data(withJSONObject: object)
            return try JSONDecoder().decode(ChatCompletionChunkObject.self, from: data)
        }

        let heartbeatChoice: [String: Any] = ["delta": [String: Any](), "index": 0]
        let semanticChoice: [String: Any] = ["delta": ["content": "content"], "index": 1]

        XCTAssertTrue(try OpenAIChatTransport.isTransportActivityChunk(chunk(["choices": [heartbeatChoice]])))
        XCTAssertTrue(try OpenAIChatTransport.isTransportActivityChunk(chunk([
            "choices": [heartbeatChoice, semanticChoice]
        ])))
        XCTAssertFalse(try OpenAIChatTransport.isTransportActivityChunk(chunk(["choices": []])))
        XCTAssertFalse(try OpenAIChatTransport.isTransportActivityChunk(chunk([
            "choices": [["index": 0]]
        ])))

        let semanticDeltas: [[String: Any]] = [
            ["content": "content"],
            ["reasoning_content": "reasoning"],
            ["role": "assistant"],
            ["tool_calls": [[
                "index": 0,
                "id": "call-1",
                "type": "function",
                "function": ["arguments": "{}", "name": "tool"]
            ]]],
            ["function_call": ["arguments": "{}", "name": "tool"]],
            ["refusal": "refusal"]
        ]
        for delta in semanticDeltas {
            XCTAssertFalse(try OpenAIChatTransport.isTransportActivityChunk(chunk([
                "choices": [["delta": delta, "index": 0]]
            ])))
        }

        XCTAssertFalse(try OpenAIChatTransport.isTransportActivityChunk(chunk([
            "choices": [["delta": [String: Any](), "finish_reason": "stop", "index": 0]]
        ])))
        XCTAssertFalse(try OpenAIChatTransport.isTransportActivityChunk(chunk([
            "choices": [heartbeatChoice],
            "usage": ["prompt_tokens": 1, "completion_tokens": 2, "total_tokens": 3]
        ])))
    }

    func testOpenAITransportPredicateRejectsEachSemanticFact() {
        func classifies(
            hasChoice: Bool = true,
            hasDelta: Bool = true,
            content: String? = nil,
            reasoning: String? = nil,
            role: String? = nil,
            hasToolCalls: Bool = false,
            hasFunctionCall: Bool = false,
            refusal: String? = nil,
            hasFinishReason: Bool = false,
            hasUsage: Bool = false
        ) -> Bool {
            OpenAIChatTransport.isTransportActivityChunk(
                hasChoice: hasChoice,
                hasDelta: hasDelta,
                content: content,
                reasoning: reasoning,
                role: role,
                hasToolCalls: hasToolCalls,
                hasFunctionCall: hasFunctionCall,
                refusal: refusal,
                hasFinishReason: hasFinishReason,
                hasUsage: hasUsage
            )
        }

        XCTAssertTrue(classifies())
        XCTAssertFalse(classifies(hasChoice: false))
        XCTAssertFalse(classifies(hasDelta: false))
        XCTAssertFalse(classifies(content: "content"))
        XCTAssertFalse(classifies(reasoning: "reasoning"))
        XCTAssertFalse(classifies(role: "assistant"))
        XCTAssertFalse(classifies(hasToolCalls: true))
        XCTAssertFalse(classifies(hasFunctionCall: true))
        XCTAssertFalse(classifies(refusal: "refusal"))
        XCTAssertFalse(classifies(hasFinishReason: true))
        XCTAssertFalse(classifies(hasUsage: true))
    }
}

final class OpenAIMessageEncodingTests: XCTestCase {
    func testOpenAITextOnlyMessagesRemainScalar() throws {
        let message = AIMessage(systemPrompt: "system", userMessage: "plain")
        let chat = try XCTUnwrap(try jsonObject(
            message.openAIChatMessages(embedSystemPrompt: false)
        ) as? [[String: Any]])
        XCTAssertTrue(chat.allSatisfy { $0["content"] is String })

        let assistantOnly = AIMessage(
            systemPrompt: "",
            fileTree: "root",
            conversationMessages: [.init(role: .assistant, content: "answer")],
            temperature: nil,
            promptSectionsOrder: [.fileMap],
            disabledPromptSections: []
        )
        let responses = try XCTUnwrap(try jsonObject(
            assistantOnly.openAIResponsesInput()
        ) as? [[String: Any]])
        XCTAssertEqual(responses.count, 1)
        XCTAssertEqual(responses.first?["role"] as? String, "assistant")
    }

    func testOpenAIChatAttachesOnlyToFinalUserTurn() throws {
        let json = try jsonObject(makeMessage().openAIChatMessages(embedSystemPrompt: false))
        let text = try jsonText(json)
        let messages = try XCTUnwrap(json as? [[String: Any]])

        XCTAssertEqual(countObjects(type: "image_url", in: json), 1)
        XCTAssertTrue(
            text.contains("data:image/png;base64,AQID") ||
                text.contains("data:image\\/png;base64,AQID")
        )
        XCTAssertTrue(text.contains("Image title: Diagram"))
        XCTAssertFalse(try jsonText(messages[1]).contains("AQID"))
        XCTAssertTrue(try jsonText(XCTUnwrap(messages.last)).contains("AQID"))
    }

    func testOpenAIChatMultiTurnKeepsContextAnchoredOnFirstUserTurn() throws {
        let turn1 = AIMessage(
            systemPrompt: "shared-system",
            fileTree: "Sources/App.swift",
            fileBlocks: ["File: Sources/App.swift\n```swift\nstruct App {}\n```"],
            conversationMessages: [.init(role: .user, content: "First question")],
            temperature: nil,
            promptSectionsOrder: PromptAssemblyBuilder.defaultSectionOrder,
            disabledPromptSections: []
        )
        let turn2 = AIMessage(
            systemPrompt: "shared-system",
            fileTree: "Sources/App.swift",
            fileBlocks: ["File: Sources/App.swift\n```swift\nstruct App {}\n```"],
            conversationMessages: [
                .init(role: .user, content: "First question"),
                .init(role: .assistant, content: "First answer"),
                .init(role: .user, content: "Second question")
            ],
            temperature: nil,
            promptSectionsOrder: PromptAssemblyBuilder.defaultSectionOrder,
            disabledPromptSections: []
        )

        let m1 = try XCTUnwrap(try jsonObject(turn1.openAIChatMessages(embedSystemPrompt: false)) as? [[String: Any]])
        let m2 = try XCTUnwrap(try jsonObject(turn2.openAIChatMessages(embedSystemPrompt: false)) as? [[String: Any]])

        // System (index 0) and first user turn with repo context (index 1) remain byte-for-byte identical across turns.
        XCTAssertEqual(try jsonText(m1[0]), try jsonText(m2[0]))
        XCTAssertEqual(try jsonText(m1[1]), try jsonText(m2[1]))
        XCTAssertEqual(m2[3]["content"] as? String, "Second question")
    }

    func testOpenAIResponsesAttachesOnlyToFinalUserTurn() throws {
        let json = try jsonObject(makeMessage().openAIResponsesInput())
        let text = try jsonText(json)

        XCTAssertEqual(countObjects(type: "input_image", in: json), 1)
        XCTAssertTrue(
            text.contains("data:image/png;base64,AQID") ||
                text.contains("data:image\\/png;base64,AQID")
        )
        XCTAssertTrue(text.contains("Image title: Diagram"))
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

final class OpenAIHTTPExecutionTests: XCTestCase {
    func testOpenAIResponsesEmitsStablePromptCacheKeyAcrossModesAndTurnsAndSkipsNonOpenAIHosts() throws {
        let host = HTTPTestHost()
        let openAIProvider = OpenAIProvider(host: host)
        let nonOpenAIURL = try XCTUnwrap(URL(string: "https://generativelanguage.googleapis.com"))
        let nonOpenAIProvider = OpenAIProvider(host: host, baseURL: nonOpenAIURL)

        // Small prompt below threshold omits prompt_cache_key.
        let tiny = AIMessage(systemPrompt: "system", userMessage: "Say hello")
        let tinyJSON = try json(openAIProvider.buildForegroundResponseParameters(tiny, model: .gpt41, maxTokens: 16, stream: false))
        XCTAssertNil(tinyJSON["prompt_cache_key"])

        // Large cacheable workspace context emits a stable key across Plan/Review modes and multi-turn follow-ups.
        let largeBody = String(repeating: "func compute(_ value: Int) -> Int { value + 1 }\n", count: 80)
        let planTurn1 = AIMessage(
            systemPrompt: "Invariant system prompt",
            metaPrompts: ["Plan mode instructions"],
            fileTree: "Sources/App.swift",
            fileBlocks: ["File: Sources/App.swift\n```swift\n\(largeBody)\n```"],
            conversationMessages: [.init(role: .user, content: "Make a plan")],
            temperature: nil,
            promptSectionsOrder: [.fileMap, .fileContents, .metaPrompts, .userInstructions],
            disabledPromptSections: []
        )
        let reviewTurn2 = AIMessage(
            systemPrompt: "Invariant system prompt",
            metaPrompts: ["Review mode instructions"],
            fileTree: "Sources/App.swift",
            fileBlocks: ["File: Sources/App.swift\n```swift\n\(largeBody)\n```"],
            gitDiff: "diff --git a/App.swift b/App.swift",
            conversationMessages: [
                .init(role: .user, content: "Make a plan"),
                .init(role: .assistant, content: "Here is the plan"),
                .init(role: .user, content: "Now review it")
            ],
            temperature: nil,
            promptSectionsOrder: [.fileMap, .fileContents, .gitDiff, .metaPrompts, .userInstructions],
            disabledPromptSections: []
        )
        let differentWorkspace = AIMessage(
            systemPrompt: "Invariant system prompt",
            metaPrompts: ["Plan mode instructions"],
            fileTree: "Sources/Other.swift",
            fileBlocks: ["File: Sources/Other.swift\n```swift\n\(largeBody)// changed\n```"],
            conversationMessages: [.init(role: .user, content: "Make a plan")],
            temperature: nil,
            promptSectionsOrder: [.fileMap, .fileContents, .metaPrompts, .userInstructions],
            disabledPromptSections: []
        )

        let planFG = try json(openAIProvider.buildForegroundResponseParameters(planTurn1, model: .gpt41, maxTokens: 64, stream: true))
        let reviewFG = try json(openAIProvider.buildForegroundResponseParameters(reviewTurn2, model: .gpt41, maxTokens: 64, stream: true))
        let planBG = try json(openAIProvider.buildBackgroundResponseParameters(planTurn1, model: .gpt41, maxTokens: 64))
        let otherFG = try json(openAIProvider.buildForegroundResponseParameters(differentWorkspace, model: .gpt41, maxTokens: 64, stream: true))
        let nonOpenAIFG = try json(nonOpenAIProvider.buildForegroundResponseParameters(planTurn1, model: .gpt41, maxTokens: 64, stream: true))

        let planKey = try XCTUnwrap(planFG["prompt_cache_key"] as? String)
        XCTAssertTrue(planKey.hasPrefix("rpce-v1-"))
        XCTAssertLessThanOrEqual(planKey.count, 64)
        XCTAssertEqual(reviewFG["prompt_cache_key"] as? String, planKey)
        XCTAssertEqual(planBG["prompt_cache_key"] as? String, planKey)
        XCTAssertNotEqual(otherFG["prompt_cache_key"] as? String, planKey)
        XCTAssertNil(nonOpenAIFG["prompt_cache_key"])

        for (order, role) in [
            ([PromptSection.metaPrompts, .fileContents], ConversationEntry.Role.user),
            ([.fileContents], .assistant)
        ] {
            let message = AIMessage(
                systemPrompt: "small",
                metaPrompts: ["new turn"],
                fileBlocks: [largeBody],
                conversationMessages: [.init(role: role, content: "text")],
                temperature: nil,
                promptSectionsOrder: order,
                disabledPromptSections: []
            )
            let request = try json(openAIProvider.buildForegroundResponseParameters(message, model: .gpt41, maxTokens: 64, stream: true))
            XCTAssertNil(request["prompt_cache_key"])
        }
    }

    func testResponseBuildersReadCurrentHostAtEachExistingPolicySite() throws {
        let host = HTTPTestHost()
        let provider = OpenAIProvider(host: host)
        XCTAssertTrue(host.calls.isEmpty, "Construction must not snapshot request-time policy")
        let message = AIMessage(systemPrompt: "system", userMessage: "question")
        host.baseOverride = .gpt41
        host.sdkModelName = "first-model"
        host.tier = "flex"
        let first = try json(provider.buildForegroundResponseParameters(message, model: .gpt41, maxTokens: 7, stream: false))
        host.sdkModelName = "second-model"
        host.tier = "priority"
        let second = try json(provider.buildForegroundResponseParameters(message, model: .gpt41, maxTokens: 9, stream: true))
        XCTAssertEqual(first["model"] as? String, "first-model")
        XCTAssertEqual(second["model"] as? String, "second-model")
        XCTAssertEqual(first["service_tier"] as? String, "flex")
        XCTAssertEqual(second["service_tier"] as? String, "priority")
        XCTAssertEqual(first["max_output_tokens"] as? Int, 7)
        XCTAssertEqual(second["max_output_tokens"] as? Int, 9)
        XCTAssertEqual(host.calls.count(where: { $0 == "serviceTierBase" }), 6)
        XCTAssertEqual(host.calls.count(where: { $0 == "providerModel" }), 2)
        XCTAssertEqual(host.calls.count(where: { $0 == "serviceTierOverride" }), 2)
        host.baseOverride = nil
        host.effort = "low"
        let low = try json(provider.buildForegroundResponseParameters(message, model: .gpt61Terra, maxTokens: nil, stream: false))
        host.effort = "high"
        let high = try json(provider.buildForegroundResponseParameters(message, model: .gpt61Terra, maxTokens: nil, stream: false))
        XCTAssertEqual((low["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        XCTAssertEqual((high["reasoning"] as? [String: Any])?["effort"] as? String, "high")
        XCTAssertEqual(host.calls.count(where: { $0 == "defaultReasoningEffort" }), 2)
    }

    func testBothCanStreamReadsAndCurrentTemperatureReachOnlyInjectedTransport() async throws {
        let fixture = HTTPFixture(mode: .completion)
        defer { fixture.dispose() }
        let host = HTTPTestHost()
        host.canStreamAnswers = [true, false]
        host.temperature = 0.7
        let provider = FixtureOpenAIProvider(host: host, fixture: fixture)
        let message = AIMessage(systemPrompt: "system", userMessage: "question")
        var events: [AIStreamResult] = []
        for try await event in try await provider.streamMessage(message, model: .gpt41, maxTokens: nil) {
            events.append(event)
        }
        XCTAssertEqual(events.map(\.type), ["content", "message_stop"])
        XCTAssertEqual(events.first?.text, "answer")
        XCTAssertEqual(events.last?.promptTokens, 3)
        XCTAssertEqual(events.last?.completionTokens, 2)
        XCTAssertEqual(host.calls.count(where: { $0 == "canStream" }), 2, "Keep both independent reads; the second can change routing")
        XCTAssertEqual(fixture.requests.count, 1)
        let first = try requestJSON(XCTUnwrap(fixture.requests.first))
        XCTAssertEqual(first["model"] as? String, "fixture-model")
        XCTAssertEqual(first["temperature"] as? Double, 0.7)
        host.sdkModelName = "changed-model"
        host.temperature = 0.2
        let completed = try await provider.completeMessage(message, model: .gpt41, maxTokens: 17)
        XCTAssertEqual(completed.text, "answer")
        XCTAssertEqual(fixture.requests.count, 2)
        let second = try requestJSON(XCTUnwrap(fixture.requests.last))
        XCTAssertEqual(second["model"] as? String, "changed-model")
        XCTAssertEqual(second["temperature"] as? Double, 0.2)
        XCTAssertEqual(second["max_tokens"] as? Int, 17)
        XCTAssertEqual(host.calls.count(where: { $0 == "effectiveTemperature" }), 2)
    }

    func testIncompleteResponsesStreamRetainsCacheReadUsage() async throws {
        let provider = OpenAIProvider(host: HTTPTestHost())
        let data = Data(#"{"type":"response.incomplete","response":{"created_at":0,"id":"resp-fixture","metadata":{},"model":"fixture","object":"response","output":[],"parallel_tool_calls":false,"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":30,"output_tokens":6,"total_tokens":36,"input_tokens_details":{"cached_tokens":20}}}}"#.utf8)
        let event = try JSONDecoder().decode(ResponseStreamEvent.self, from: data)
        let source = AsyncThrowingStream<ResponseStreamEvent, Error> { continuation in
            continuation.yield(event)
            continuation.finish()
        }
        var terminal: AIStreamResult?
        for try await value in provider.bridgeResponseStream(source) {
            terminal = value
        }
        XCTAssertEqual(terminal?.type, AIStreamResult.incompleteType)
        XCTAssertEqual(terminal?.stopReason, "max_output_tokens")
        XCTAssertEqual(terminal?.promptTokens, 30)
        XCTAssertEqual(terminal?.cacheReadTokens, 20)
        XCTAssertEqual(terminal?.completionTokens, 6)
    }

    func testInjectedSDKStreamKeepsTransportActivityBeforeAnswerAndTerminalUsage() async throws {
        let fixture = HTTPFixture(mode: .stream)
        defer { fixture.dispose() }
        let provider = FixtureOpenAIProvider(host: HTTPTestHost(), fixture: fixture)
        var events: [AIStreamResult] = []
        for try await event in try await provider.streamMessage(.init(systemPrompt: "", userMessage: "question"), model: .gpt41, maxTokens: nil) {
            events.append(event)
        }
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(events.first?.type, AIStreamResult.transportActivityType)
        let semantic = events.filter { $0.type != AIStreamResult.transportActivityType }
        XCTAssertEqual(semantic.map(\.type), ["content", "message_stop"])
        XCTAssertEqual(semantic.first?.text, "answer")
        XCTAssertEqual(semantic.last?.promptTokens, 3)
        XCTAssertEqual(semantic.last?.completionTokens, 2)
    }

    func testConsumerCancellationStopsTheExistingSDKRequest() async {
        let fixture = HTTPFixture(mode: .parkedStream)
        defer { fixture.dispose() }
        let provider = FixtureOpenAIProvider(host: HTTPTestHost(), fixture: fixture)
        let worker = Task {
            var types: [String] = []
            for try await event in try await provider.streamMessage(.init(systemPrompt: "", userMessage: "question"), model: .gpt41, maxTokens: nil) {
                types.append(event.type)
            }
            return types
        }
        await fulfillment(of: [fixture.started], timeout: 3)
        XCTAssertFalse(fixture.didStop, "The intercepted request must still be pending at the cancellation boundary")
        worker.cancel()
        await fulfillment(of: [fixture.stopped], timeout: 3)
        let outcome = await worker.result
        XCTAssertTrue(worker.isCancelled)
        if case let .success(types) = outcome {
            XCTAssertFalse(types.contains("message_stop"), "Cancellation must not deliver a successful terminal event")
        }
        // The existing API may surface SDK cancellation or end iteration; transport cancellation
        // is the observable contract here, not a new forced caller-error policy.
        XCTAssertTrue(fixture.didStop)
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testServiceReusesURLSessionWithoutSharingAcrossProviders() throws {
        let firstProvider = OpenAIProvider(host: HTTPTestHost(), apiKey: "first-fixture-key")
        let secondProvider = OpenAIProvider(host: HTTPTestHost(), apiKey: "second-fixture-key")
        let session = try firstProvider.getService().session
        for _ in 0 ..< 20 {
            XCTAssertTrue(try firstProvider.getService().session === session)
        }
        XCTAssertFalse(try secondProvider.getService().session === session)
        XCTAssertEqual(session.configuration.timeoutIntervalForRequest, 21600)
        XCTAssertEqual(session.configuration.timeoutIntervalForResource, 21600)
    }

    func testEndpointConsentPortRunsBeforeServiceConstructionAndIsNotCached() throws {
        let host = HTTPTestHost()
        host.endpointDenied = true
        let provider = try OpenAIProvider(host: host, apiKey: "fixture-key", baseURL: XCTUnwrap(URL(string: "http://fixture.invalid")))
        XCTAssertTrue(host.calls.isEmpty)
        XCTAssertThrowsError(try provider.getService()) { error in
            XCTAssertEqual(error as? HTTPFixtureError, .endpointDenied)
        }
        host.endpointDenied = false
        let session = try provider.getService().session // Constructs a service, never performs a request.
        XCTAssertTrue(try provider.getService().session === session)
        host.endpointDenied = true
        XCTAssertThrowsError(try provider.getService(), "Cached transport must not bypass revoked consent") { error in
            XCTAssertEqual(error as? HTTPFixtureError, .endpointDenied)
        }
        host.endpointDenied = false
        XCTAssertTrue(try provider.getService().session === session)
        XCTAssertEqual(host.calls, Array(repeating: "validateEndpoint", count: 5))
    }

    private func json(_ value: some Encodable) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    private func requestJSON(_ request: HTTPFixture.CapturedRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    }
}

/// The SDK chat path parses SSE itself; these pin its request parity with SwiftOpenAI and
/// its handling of in-band errors and marker-less end-of-file.
final class OpenAIChatStreamParsingTests: XCTestCase {
    func testChatStreamRequestMatchesSwiftOpenAIForEachServiceConfiguration() async throws {
        struct Case { let label: String
            let baseURL: URL?
            let version: String?
            let includeUsage: Bool
        }
        let host = "fixture-\(UUID().uuidString.lowercased()).invalid"
        let cases = [
            // Without a base URL the service uses factory defaults, ignoring both overrides.
            Case(label: "default endpoint", baseURL: nil, version: "v9", includeUsage: false),
            Case(label: "proxy path and version", baseURL: URL(string: "https://\(host)/proxy"), version: "v4", includeUsage: false),
            Case(label: "trailing slash, empty version", baseURL: URL(string: "https://\(host)/"), version: "", includeUsage: true)
        ]
        var parameters = try ChatCompletionParameters(
            messages: AIMessage(systemPrompt: "system", userMessage: "question").openAIChatMessages(embedSystemPrompt: false),
            model: .custom("fixture-model")
        )
        parameters.maxTokens = 99
        parameters.temperature = 0.5

        for testCase in cases {
            let fixture = HTTPFixture(mode: .sse("data: [DONE]\n\n"), baseURL: testCase.baseURL ?? URL(string: "https://api.openai.com"))
            defer { fixture.dispose() }
            let sdk: OpenAIService = if let baseURL = testCase.baseURL {
                OpenAIServiceFactory.service(
                    apiKey: "fixture-key",
                    overrideBaseURL: baseURL.absoluteString,
                    configuration: fixture.sessionConfiguration(),
                    overrideVersion: testCase.version,
                    includeUsageInStream: testCase.includeUsage,
                    debugEnabled: false
                )
            } else {
                OpenAIServiceFactory.service(apiKey: "fixture-key", configuration: fixture.sessionConfiguration())
            }
            for try await _ in try await sdk.startStreamedChat(parameters: parameters) {}
            let expected = try XCTUnwrap(fixture.requests.first, testCase.label)

            let provider = OpenAIProvider(
                host: HTTPTestHost(),
                apiKey: "fixture-key",
                baseURL: testCase.baseURL,
                overrideVersion: testCase.version,
                includeUsageInStream: testCase.includeUsage
            )
            let actual = try provider.buildChatStreamRequest(parameters)

            XCTAssertEqual(actual.url, expected.url, testCase.label)
            XCTAssertEqual(actual.httpMethod, "POST", testCase.label)
            // URLSession adds Content-Length on the wire; the body comparison covers it.
            XCTAssertEqual(actual.allHTTPHeaderFields, expected.headers.filter { $0.key != "Content-Length" }, testCase.label)
            let actualBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(actual.httpBody)) as? NSDictionary)
            let expectedBody = try XCTUnwrap(JSONSerialization.jsonObject(with: expected.body) as? NSDictionary)
            XCTAssertEqual(actualBody, expectedBody, testCase.label)
            XCTAssertEqual(actualBody["stream"] as? Bool, true, testCase.label)
        }
    }

    func testInBandErrorAfterContentFailsWithUpstreamMessageAndNoCompletion() async throws {
        let cases: [(label: String, tail: String, expected: [String])] = [
            (
                "error object",
                #"data: {"error":{"message":"upstream ended without a completion","type":"litellm_malformed_stream","code":502}}"#,
                ["upstream ended without a completion", "Type: litellm_malformed_stream", "Code: 502"]
            ),
            ("error event with message", "event: error\n" + #"data: {"message":"proxy failed"}"#, ["proxy failed"]),
            ("error string", #"data: {"error":"plain failure"}"#, ["plain failure"]),
            ("error without a space", #"data:{"error":"tight failure"}"#, ["tight failure"])
        ]
        for testCase in cases {
            let fixture = HTTPFixture(mode: .sse(Self.sse([Self.contentChunk("partial")]) + testCase.tail + "\n\n"))
            defer { fixture.dispose() }
            let (events, error) = await Self.collect(FixtureOpenAIProvider(host: HTTPTestHost(), fixture: fixture))

            XCTAssertEqual(events.map(\.type), ["content"], testCase.label)
            XCTAssertEqual(events.first?.text, "partial", testCase.label)
            let message = try XCTUnwrap(error as? AIProviderError, testCase.label).localizedDescription
            for fragment in testCase.expected {
                XCTAssertTrue(message.contains(fragment), "\(testCase.label): \(message)")
            }
            XCTAssertEqual(fixture.requests.count, 1, testCase.label)
        }
    }

    func testEndOfFileWithoutFinishReasonReportsDiagnosticsInsteadOfCompletion() async throws {
        let afterContent = HTTPFixture(mode: .sse(Self.sse([Self.contentChunk("partial")])))
        defer { afterContent.dispose() }
        let (contentEvents, contentError) = await Self.collect(FixtureOpenAIProvider(host: HTTPTestHost(), fixture: afterContent))
        XCTAssertNil(contentError)
        XCTAssertEqual(contentEvents.map(\.type), ["content", AIStreamResult.streamEndDiagnosticsType])
        let contentDiagnostics = try XCTUnwrap(contentEvents.last?.streamEndDiagnostics)
        XCTAssertTrue(contentDiagnostics.receivedContent)
        XCTAssertNotNil(contentDiagnostics.secondsSinceLastContent)
        XCTAssertFalse(contentDiagnostics.sawFinishReason)
        XCTAssertEqual(contentDiagnostics.decodedEventCount, 1)

        // A proxy keep-alive: an SSE comment plus an empty-delta chunk, repeated, then EOF.
        let keepaliveBody = String(repeating: ": keepalive\n\n" + Self.sse([#"{"choices":[{"index":0,"delta":{}}]}"#]), count: 2)
        let keepaliveOnly = HTTPFixture(mode: .sse(keepaliveBody))
        defer { keepaliveOnly.dispose() }
        let (keepaliveEvents, keepaliveError) = await Self.collect(FixtureOpenAIProvider(host: HTTPTestHost(), fixture: keepaliveOnly))
        XCTAssertNil(keepaliveError)
        XCTAssertEqual(keepaliveEvents.map(\.type), [
            AIStreamResult.transportActivityType, AIStreamResult.transportActivityType, AIStreamResult.streamEndDiagnosticsType
        ])
        let diagnostics = try XCTUnwrap(keepaliveEvents.last?.streamEndDiagnostics)
        XCTAssertTrue(diagnostics.receivedOnlyKeepalives)
        XCTAssertFalse(diagnostics.receivedContent)
        XCTAssertNil(diagnostics.secondsSinceLastContent)
        XCTAssertEqual(diagnostics.keepaliveEventCount, 2)
        XCTAssertEqual(diagnostics.decodedEventCount, 2)
        XCTAssertEqual(diagnostics.byteCount, keepaliveBody.utf8.count)
        XCTAssertTrue(diagnostics.summary.hasPrefix("received only keep-alive events for "), diagnostics.summary)
    }

    func testExplicitFinishReasonsKeepTheirTerminalMapping() async {
        let cases: [(reason: String, terminal: String, stopReason: String?)] = [
            ("stop", "message_stop", nil),
            ("length", AIStreamResult.incompleteType, "length")
        ]
        for testCase in cases {
            // `"error": null` appears in some compatible endpoints' ordinary chunks.
            let finish = #"{"error":null,"choices":[{"index":0,"delta":{},"finish_reason":"\#(testCase.reason)"}]}"#
            let fixture = HTTPFixture(mode: .sse(Self.sse([Self.contentChunk("answer"), finish]) + "data: [DONE]\n\n"))
            defer { fixture.dispose() }
            let (events, error) = await Self.collect(FixtureOpenAIProvider(host: HTTPTestHost(), fixture: fixture))
            XCTAssertNil(error, testCase.reason)
            XCTAssertEqual(events.map(\.type), ["content", testCase.terminal], testCase.reason)
            XCTAssertEqual(events.last?.stopReason, testCase.stopReason, testCase.reason)
        }
    }

    func testDoneMarkerFinishesTheStreamWhileTheConnectionStaysOpen() async {
        let usage = #"{"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}"#
        let finish = #"{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#
        // A bare CR is already a line ending and needs no next byte or EOF.
        let fixture = HTTPFixture(mode: .sseHeldOpen(Self.sse([Self.contentChunk("answer"), finish, usage]) + "data: [DONE]\r"))
        defer { fixture.dispose() }
        let provider = FixtureOpenAIProvider(host: HTTPTestHost(), fixture: fixture)
        let finished = expectation(description: "stream finished after [DONE]")
        let collector = Task {
            let result = await Self.collect(provider)
            finished.fulfill()
            return result
        }
        await fulfillment(of: [finished], timeout: 5)
        collector.cancel()
        let (events, error) = await collector.value
        XCTAssertNil(error)
        XCTAssertEqual(events.map(\.type), ["content", "message_stop"])
        XCTAssertEqual(events.last?.promptTokens, 3)
        XCTAssertEqual(events.last?.completionTokens, 2)
        await fulfillment(of: [fixture.stopped], timeout: 5)
    }

    func testSSEFieldParsingFollowsTheSpecForSpacesAndEventBoundaries() async {
        let body = "event: error\n\n"
            + "data:" + Self.contentChunk("answer") + "\n\n"
            + "data:" + #"{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"# + "\n\n"
            + "data:[DONE]\n\n"
        let fixture = HTTPFixture(mode: .sse(body))
        defer { fixture.dispose() }
        let (events, error) = await Self.collect(FixtureOpenAIProvider(host: HTTPTestHost(), fixture: fixture))
        XCTAssertNil(error)
        XCTAssertEqual(events.map(\.type), ["content", "message_stop"])
        XCTAssertEqual(events.first?.text, "answer")
    }

    func testNonSSEBodyIsNotReportedAsKeepalives() async throws {
        let fixture = HTTPFixture(mode: .sse(#"{"id":"x","choices":[{"index":0,"message":{"content":"SECRET-ANSWER"}}]}"#))
        defer { fixture.dispose() }
        let (events, error) = await Self.collect(FixtureOpenAIProvider(host: HTTPTestHost(), fixture: fixture))
        XCTAssertNil(error)
        XCTAssertEqual(events.map(\.type), [AIStreamResult.streamEndDiagnosticsType])
        let diagnostics = try XCTUnwrap(events.last?.streamEndDiagnostics)
        XCTAssertFalse(diagnostics.receivedOnlyKeepalives)
        XCTAssertEqual(diagnostics.dataEventCount, 0)
        XCTAssertEqual(diagnostics.unrecognizedLineCount, 1)
        XCTAssertTrue(diagnostics.summary.hasPrefix("received no SSE events for "), diagnostics.summary)
        XCTAssertFalse(diagnostics.summary.contains("SECRET"))
    }

    private static func contentChunk(_ text: String) -> String {
        #"{"id":"chatcmpl-fixture","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"\#(text)"}}]}"#
    }

    private static func sse(_ rows: [String]) -> String {
        rows.map { "data: \($0)\n\n" }.joined()
    }

    private static func collect(_ provider: OpenAIProvider) async -> ([AIStreamResult], Error?) {
        var events: [AIStreamResult] = []
        do {
            for try await event in try await provider.streamMessage(.init(systemPrompt: "", userMessage: "question"), model: .gpt41, maxTokens: nil) {
                events.append(event)
            }
            return (events, nil)
        } catch {
            return (events, error)
        }
    }
}

private enum HTTPFixtureError: Error, Equatable { case endpointDenied, missingFixture, unreadableBody }

/// Test-only mutable policy. It stores fixture answers, never production policy switches.
private final class HTTPTestHost: OpenAIProviderHost {
    var calls: [String] = []
    var baseOverride: AIModel?
    var tier: String?
    var sdkModelName = "fixture-model"
    var effort: String?
    var temperature: Double?
    var canStreamAnswers: [Bool] = []
    var endpointDenied = false

    func validateEndpoint(_: URL, apiKey _: String, consentEndpoint _: String?) throws {
        calls.append("validateEndpoint")
        if endpointDenied { throw HTTPFixtureError.endpointDenied }
    }

    func serviceTierBase(for model: AIModel) -> AIModel {
        calls.append("serviceTierBase")
        return baseOverride ?? model
    }

    func serviceTierOverride(for _: AIModel) -> String? {
        calls.append("serviceTierOverride")
        return tier
    }

    func usesResponsesAPI(for _: AIModel) -> Bool {
        calls.append("usesResponsesAPI")
        return false
    }

    func reasoningMode(for _: AIModel) -> String? {
        nil
    }

    func canStream(for _: AIModel) -> Bool {
        calls.append("canStream")
        return canStreamAnswers.isEmpty ? true : canStreamAnswers.removeFirst()
    }

    func providerModel(for _: AIModel) -> SwiftOpenAI.Model {
        calls.append("providerModel")
        return .custom(sdkModelName)
    }

    func defaultReasoningEffort(for _: AIModel) -> String? {
        calls.append("defaultReasoningEffort")
        return effort
    }

    func effectiveTemperature(for _: RepoPromptDomainRuntime.AIMessage, model _: AIModel) -> Double? {
        calls.append("effectiveTemperature")
        return temperature
    }

    func displayName(for _: AIModel) -> String {
        "fixture"
    }

    func maxTokens(for _: AIModel) -> Int? {
        nil
    }

    func friendlyErrorDescription(_: any Error) -> String {
        "fixture-error"
    }
}

private final class FixtureOpenAIProvider: OpenAIProvider {
    private let fixture: HTTPFixture

    init(host: HTTPTestHost, fixture: HTTPFixture) {
        self.fixture = fixture
        super.init(host: host, apiKey: "fixture-key", baseURL: fixture.baseURL)
    }

    override func getService() throws -> OpenAIService {
        OpenAIServiceFactory.service(apiKey: "fixture-key", overrideBaseURL: fixture.baseURL.absoluteString, configuration: fixture.sessionConfiguration())
    }
}

private final class HTTPFixture {
    enum Mode: Equatable { case completion, stream, parkedStream, sse(String), sseHeldOpen(String) }
    struct CapturedRequest { let url: URL?
        let headers: [String: String]
        let body: Data
    }

    let mode: Mode
    let baseURL: URL
    let started = XCTestExpectation(description: "intercepted SDK request started")
    let stopped = XCTestExpectation(description: "intercepted SDK request cancelled")
    private let lock = NSLock()
    private var recorded: [CapturedRequest] = []
    private var hasStarted = false
    private var hasStopped = false

    init(mode: Mode, baseURL: URL? = nil) {
        self.mode = mode
        self.baseURL = baseURL ?? URL(string: "https://fixture-\(UUID().uuidString.lowercased()).invalid")!
        HTTPFixtureURLProtocol.register(self)
    }

    func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HTTPFixtureURLProtocol.self]
        return configuration
    }

    var requests: [CapturedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var didStop: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasStopped
    }

    func dispose() {
        HTTPFixtureURLProtocol.unregister(self)
    }

    func record(_ request: URLRequest) throws {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count >= 0 else { throw HTTPFixtureError.unreadableBody }
                if count == 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        lock.lock()
        recorded.append(.init(url: request.url, headers: request.allHTTPHeaderFields ?? [:], body: body))
        lock.unlock()
    }

    func noteStarted() {
        lock.lock()
        let first = !hasStarted
        hasStarted = true
        lock.unlock()
        if first { started.fulfill() }
    }

    func noteStopped() {
        lock.lock()
        let first = !hasStopped
        hasStopped = true
        lock.unlock()
        if first { stopped.fulfill() }
    }
}

/// All URLSession requests are intercepted, including unexpected URLs (which fail locally).
private final class HTTPFixtureURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var fixtures: [String: HTTPFixture] = [:]
    private var fixture: HTTPFixture?

    static func register(_ fixture: HTTPFixture) {
        lock.lock()
        fixtures[fixture.baseURL.host!] = fixture
        lock.unlock()
    }

    static func unregister(_ fixture: HTTPFixture) {
        lock.lock()
        fixtures.removeValue(forKey: fixture.baseURL.host!)
        lock.unlock()
    }

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.lock()
        let selected = Self.fixtures[request.url?.host ?? ""]
        Self.lock.unlock()
        guard let selected else { client?.urlProtocol(self, didFailWithError: HTTPFixtureError.missingFixture)
            return
        }
        fixture = selected
        do { try selected.record(request) } catch { client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let isStream = selected.mode != .completion
        let headers = ["Content-Type": isStream ? "text/event-stream" : "application/json"]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        if selected.mode == .completion {
            let body = #"{"id":"chatcmpl-fixture","object":"chat.completion","created":0,"model":"fixture-model","choices":[{"index":0,"message":{"role":"assistant","content":"answer"},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}"#
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } else if selected.mode == .stream {
            let rows = [
                #"{"id":"chatcmpl-fixture","object":"chat.completion.chunk","created":0,"model":"fixture-model","choices":[{"index":0,"delta":{}}]}"#,
                #"{"id":"chatcmpl-fixture","object":"chat.completion.chunk","created":0,"model":"fixture-model","choices":[{"index":0,"delta":{"content":"answer"}}]}"#,
                #"{"id":"chatcmpl-fixture","object":"chat.completion.chunk","created":0,"model":"fixture-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}"#
            ]
            let body = rows.map { "data: \($0)\n\n" }.joined() + "data: [DONE]\n\n"
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } else if case let .sse(body) = selected.mode {
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } else if case let .sseHeldOpen(body) = selected.mode {
            // The server keeps the connection open after the body.
            client?.urlProtocol(self, didLoad: Data(body.utf8))
        }
        selected.noteStarted()
    }

    override func stopLoading() {
        fixture?.noteStopped()
    }
}
