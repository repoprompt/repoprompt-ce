import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
@testable import RepoPromptHTTPProviders
import SwiftAnthropic
import XCTest

final class RemainingHTTPEncodingTests: XCTestCase {
    func testAnthropicSuccessfulCompletionReasonsAreExplicit() {
        XCTAssertTrue(AnthropicProvider.isSuccessfulCompletionStopReason("end_turn"))
        XCTAssertTrue(AnthropicProvider.isSuccessfulCompletionStopReason("stop_sequence"))
        XCTAssertFalse(AnthropicProvider.isSuccessfulCompletionStopReason("max_tokens"))
        XCTAssertFalse(AnthropicProvider.isSuccessfulCompletionStopReason("tool_use"))
    }

    func testAnthropicAttachesOnlyToFinalUserTurn() throws {
        let json = try jsonObject(AnthropicProvider.makeMessages(for: makeMessage()))
        let text = try jsonText(json)

        XCTAssertEqual(countObjects(type: "image", in: json), 1)
        XCTAssertTrue(text.contains("Image title: Diagram"))
        XCTAssertTrue(text.contains("AQID"))
        XCTAssertFalse(text.contains("/Users/secret.png"))
        let messages = try XCTUnwrap(json as? [[String: Any]])
        XCTAssertFalse(try jsonText(messages[0]).contains("AQID"))
        XCTAssertTrue(try jsonText(XCTUnwrap(messages.last)).contains("AQID"))
    }

    func testAnthropicSynthesizesUserTurnWhenNoUserEntryExists() throws {
        let message = AIMessage(
            systemPrompt: "system",
            fileTree: "root",
            conversationMessages: [.init(role: .assistant, content: "answer")],
            attachments: [
                .init(payload: .image(.png, Data([1, 2, 3])), fileName: "image.png", title: "Diagram")
            ],
            temperature: nil,
            promptSectionsOrder: [.fileMap],
            disabledPromptSections: []
        )
        let json = try jsonObject(AnthropicProvider.makeMessages(for: message))
        let messages = try XCTUnwrap(json as? [[String: Any]])
        let synthesized = try XCTUnwrap(messages.last)

        XCTAssertEqual(synthesized["role"] as? String, "user")
        XCTAssertEqual(countObjects(type: "image", in: json), 1)
        XCTAssertTrue(try jsonText(synthesized).contains("AQID"))
    }

    func testAnthropicImageTurnOmitsEmptyTextAndNormalizesTitles() throws {
        let message = AIMessage(
            systemPrompt: "system",
            conversationMessages: [.init(role: .user, content: "")],
            attachments: [
                .init(payload: .image(.png, Data([1, 2, 3])), fileName: "image.png", title: "  Diagram  ")
            ],
            temperature: nil,
            promptSectionsOrder: [],
            disabledPromptSections: []
        )
        let json = try jsonObject(AnthropicProvider.makeMessages(for: message))
        let messages = try XCTUnwrap(json as? [[String: Any]])
        let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        let textBlocks = content.filter { $0["type"] as? String == "text" }

        // Anthropic rejects empty text blocks; only the normalized title line may appear.
        XCTAssertTrue(textBlocks.allSatisfy { (($0["text"] as? String) ?? "").isEmpty == false })
        XCTAssertTrue(try jsonText(content).contains("Image title: Diagram"))
        XCTAssertFalse(try jsonText(content).contains("  Diagram  "))
        XCTAssertEqual(countObjects(type: "image", in: json), 1)
    }

    func testAnthropicCachesWorkspaceContextAndGitDiffSeparatelyFromMetaAndUserTurn() throws {
        func encoded(modeDirective: String, gitDiff: String?, question: String) throws -> [[String: Any]] {
            let message = AIMessage(
                systemPrompt: "shared-system",
                metaPrompts: ["<meta prompt \"Mode\">\n\(modeDirective)\n</meta prompt>"],
                fileTree: "Sources/App.swift",
                fileBlocks: ["File: Sources/App.swift\n```swift\nstruct App {}\n```"],
                gitDiff: gitDiff,
                conversationMessages: [.init(role: .user, content: "<user_instructions>\n\(question)\n</user_instructions>")],
                temperature: nil,
                promptSectionsOrder: PromptAssemblyBuilder.defaultSectionOrder,
                disabledPromptSections: []
            )
            let json = try jsonObject(AnthropicProvider.makeMessages(for: message))
            let messages = try XCTUnwrap(json as? [[String: Any]])
            return try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
        }

        let chatBlocks = try encoded(modeDirective: "Chat", gitDiff: nil, question: "Explain App")
        let planBlocks = try encoded(modeDirective: "Plan", gitDiff: nil, question: "Plan refactor")
        let reviewBlocks = try encoded(modeDirective: "Review", gitDiff: "diff --git a/App.swift b/App.swift", question: "Review diff")

        // Block 0 is the cached <file_tree> + <file_contents> prefix and is byte-for-byte identical
        // across chat, plan, and review modes.
        XCTAssertEqual(chatBlocks[0]["text"] as? String, planBlocks[0]["text"] as? String)
        XCTAssertEqual(chatBlocks[0]["text"] as? String, reviewBlocks[0]["text"] as? String)
        XCTAssertEqual((chatBlocks[0]["cache_control"] as? [String: Any])?["type"] as? String, "ephemeral")
        XCTAssertEqual((reviewBlocks[0]["cache_control"] as? [String: Any])?["type"] as? String, "ephemeral")

        // Review places <git_diff> in its own cached block 1; mode meta prompt and user question stay uncached after it.
        XCTAssertTrue((reviewBlocks[1]["text"] as? String)?.contains("<git_diff>") == true)
        XCTAssertEqual((reviewBlocks[1]["cache_control"] as? [String: Any])?["type"] as? String, "ephemeral")
        XCTAssertNil(reviewBlocks[2]["cache_control"])
        XCTAssertTrue((reviewBlocks[2]["text"] as? String)?.contains("Review") == true)
        XCTAssertNil(reviewBlocks[3]["cache_control"])
        XCTAssertTrue((reviewBlocks[3]["text"] as? String)?.contains("Review diff") == true)
    }

    func testAnthropicMultiTurnAnchorsContextOnFirstUserAndCachesPriorTurnWithinBreakpointLimit() throws {
        let turn1 = AIMessage(
            systemPrompt: "shared-system",
            fileTree: "Sources/App.swift",
            fileBlocks: ["File: Sources/App.swift\n```swift\nstruct App {}\n```"],
            gitDiff: "diff --git a/App.swift b/App.swift",
            conversationMessages: [.init(role: .user, content: "First question")],
            temperature: nil,
            promptSectionsOrder: PromptAssemblyBuilder.defaultSectionOrder,
            disabledPromptSections: []
        )
        let turn2 = AIMessage(
            systemPrompt: "shared-system",
            fileTree: "Sources/App.swift",
            fileBlocks: ["File: Sources/App.swift\n```swift\nstruct App {}\n```"],
            gitDiff: "diff --git a/App.swift b/App.swift",
            conversationMessages: [
                .init(role: .user, content: "First question"),
                .init(role: .assistant, content: "First answer"),
                .init(role: .user, content: "Follow-up question")
            ],
            attachments: [.init(payload: .image(.png, Data([1, 2, 3])), fileName: "shot.png", title: "Shot")],
            temperature: nil,
            promptSectionsOrder: PromptAssemblyBuilder.defaultSectionOrder,
            disabledPromptSections: []
        )

        let turn1Messages = try XCTUnwrap(try jsonObject(AnthropicProvider.makeMessages(for: turn1)) as? [[String: Any]])
        let turn2Messages = try XCTUnwrap(try jsonObject(AnthropicProvider.makeMessages(for: turn2)) as? [[String: Any]])

        // Message 0 is identical between turn 1 and turn 2 so the full repo context prefix stays cached.
        XCTAssertEqual(try jsonText(turn1Messages[0]), try jsonText(turn2Messages[0]))
        // Prior assistant message gets the 3rd message cache breakpoint (4th total including system).
        let assistantBlocks = try XCTUnwrap(turn2Messages[1]["content"] as? [[String: Any]])
        XCTAssertEqual((assistantBlocks.first?["cache_control"] as? [String: Any])?["type"] as? String, "ephemeral")
        // Final user turn carries only the follow-up text and image attachment (no duplicated context).
        let finalUserText = try jsonText(turn2Messages[2])
        XCTAssertTrue(finalUserText.contains("Follow-up question"))
        XCTAssertTrue(finalUserText.contains("AQID"))
        XCTAssertFalse(finalUserText.contains("<file_contents>"))
    }

    func testCachePrefixNeverMovesCurrentInstructionsBeforeConversationHistory() throws {
        for duplicate in [false, true] {
            let message = AIMessage(
                systemPrompt: "system",
                metaPrompts: ["new-directive"],
                fileTree: "stable-tree",
                fileBlocks: ["ordered-after-directive"],
                conversationMessages: [
                    .init(role: .user, content: "prior-question"),
                    .init(role: .assistant, content: "answer"),
                    .init(role: .user, content: "current-question")
                ],
                temperature: nil, promptSectionsOrder: [.fileMap, .metaPrompts, .fileContents],
                disabledPromptSections: [], duplicateUserInstructionsAtTop: duplicate
            )
            let encodings = try [
                jsonObject(AnthropicProvider.makeMessages(for: message)),
                jsonObject(message.openAIChatMessages(embedSystemPrompt: false)),
                jsonObject(message.openAIResponsesInput())
            ]
            for json in encodings {
                let rows = try XCTUnwrap(json as? [[String: Any]])
                let first = try jsonText(XCTUnwrap(rows.first { $0["role"] as? String == "user" }))
                let final = try jsonText(XCTUnwrap(rows.last))
                XCTAssertTrue(first.contains("prior-question"))
                XCTAssertFalse(first.contains("new-directive"))
                XCTAssertFalse(first.contains("ordered-after-directive"))
                XCTAssertFalse(first.contains("current-question"))
                XCTAssertEqual(first.contains("stable-tree"), !duplicate)
                XCTAssertEqual(final.contains("stable-tree"), duplicate)
                XCTAssertFalse(final.contains("cache_control"))
                XCTAssertTrue(final.contains("new-directive"))
                XCTAssertTrue(final.contains("ordered-after-directive"))
                XCTAssertEqual(final.components(separatedBy: "current-question").count, duplicate ? 3 : 2)
            }
        }
    }

    func testCustomOpenAITextOnlyMessagesRemainScalar() throws {
        let message = AIMessage(systemPrompt: "system", userMessage: "plain")
        let provider = CustomOpenAIProvider(
            host: RemainingHTTPTestHost(), baseURL: "https://example.test/v1",
            apiKey: "key",
            defaultModel: "text-model"
        )
        let custom = try XCTUnwrap(try jsonObject(
            provider.serializedMessagesForTesting(message)
        ) as? [[String: Any]])
        XCTAssertTrue(custom.allSatisfy { $0["content"] is String })
    }

    func testCustomOpenAIEncodesFinalUserAsContentArray() throws {
        let provider = CustomOpenAIProvider(
            host: RemainingHTTPTestHost(), baseURL: "https://example.test/v1",
            apiKey: "key",
            defaultModel: "vision-model"
        )
        let json = try jsonObject(provider.serializedMessagesForTesting(makeMessage()))
        let messages = try XCTUnwrap(json as? [[String: Any]])
        let earlierContent = messages[1]["content"]
        let finalMessage = try XCTUnwrap(messages.last)
        let finalContent = try XCTUnwrap(finalMessage["content"] as? [[String: Any]])

        XCTAssertTrue(earlierContent is String)
        XCTAssertEqual(countObjects(type: "image_url", in: finalContent), 1)
        let finalText = try jsonText(finalContent)
        XCTAssertTrue(
            finalText.contains("data:image/png;base64,AQID") ||
                finalText.contains("data:image\\/png;base64,AQID")
        )
    }

    func testCustomOpenAISynthesizedImageTurnKeepsAdditionsBeforeImages() throws {
        let provider = CustomOpenAIProvider(
            host: RemainingHTTPTestHost(), baseURL: "https://example.test/v1",
            apiKey: "key",
            defaultModel: "vision-model"
        )
        let message = AIMessage(
            systemPrompt: "system",
            fileTree: "root",
            conversationMessages: [.init(role: .assistant, content: "answer")],
            attachments: [
                .init(payload: .image(.png, Data([1, 2, 3])), fileName: "image.png", title: "Diagram")
            ],
            temperature: nil,
            promptSectionsOrder: [.fileMap],
            disabledPromptSections: []
        )
        let json = try jsonObject(provider.serializedMessagesForTesting(message))
        let messages = try XCTUnwrap(json as? [[String: Any]])
        let synthesized = try XCTUnwrap(messages.last)
        let parts = try XCTUnwrap(synthesized["content"] as? [[String: Any]])

        XCTAssertEqual(synthesized["role"] as? String, "user")
        XCTAssertEqual(parts.first?["type"] as? String, "text")
        XCTAssertTrue((parts.first?["text"] as? String)?.contains("root") == true)
        XCTAssertEqual(parts.last?["type"] as? String, "image_url")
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

final class RemainingHTTPPDFEncodingTests: XCTestCase {
    func testAnthropicSendsPDFCSVAndPNGInOneRequest() throws {
        let json = try Self.json(AnthropicProvider.makeMessages(for: Self.message([
            Self.sample(.pdf), Self.sample(.text), Self.sample(.image)
        ])))
        let messages = try XCTUnwrap(json as? [[String: Any]])
        let parts = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(parts.compactMap { $0["type"] as? String }.sorted(), ["document", "image", "text"])
        let text = try XCTUnwrap(parts.first { $0["type"] as? String == "text" }?["text"] as? String)
        XCTAssertTrue(text.hasPrefix("Attached file: data.csv\n```\na,b\n1,2\n```"), text)
        XCTAssertTrue(text.hasSuffix("Question"), text)
        let document = try XCTUnwrap(parts.first { $0["type"] as? String == "document" })
        XCTAssertEqual((document["source"] as? [String: Any])?["media_type"] as? String, "application/pdf")
    }

    func testAnthropicRefusesBeforeTheSDKWhenEncodedPDFsExceedTheRequestCap() throws {
        let limit = try XCTUnwrap(AttachmentRouteCapability.capability(for: .anthropicMessages).maxEncodedRequestBytes)
        let size = limit / 4 * 3 / 2 + 1024
        let pdfs = ["first.pdf", "second.pdf"].map {
            OracleAttachment(payload: .pdf(Self.pdfBytes(extra: size)), fileName: $0, title: nil)
        }
        XCTAssertThrowsError(try AnthropicProvider.makeMessages(for: Self.message(pdfs))) { error in
            XCTAssertTrue(error is AttachmentAdmissionError, "\(error)")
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
}

@MainActor
final class RemainingHTTPKeepaliveTests: XCTestCase {
    func testCustomOpenAIReportsKeepaliveBytesAsTransportActivity() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [KeepaliveSSEURLProtocol.self]
        let provider = CustomOpenAIProvider(
            host: RemainingHTTPTestHost(), baseURL: "https://liveness.invalid/v1",
            apiKey: "key",
            defaultModel: "reasoning-model",
            streamingHttpClient: DefaultHTTPClient(configuration: configuration)
        )
        let stream = try await provider.streamMessage(
            AIMessage(systemPrompt: "system", userMessage: "question"),
            model: .customProvider(name: "liveness", provider: "liveness", model: "reasoning-model"),
            maxTokens: nil
        )
        var events: [AIStreamResult] = []
        for try await event in stream {
            events.append(event)
        }

        XCTAssertEqual(events.first?.type, AIStreamResult.transportActivityType)
        let semantic = events.filter { $0.type != AIStreamResult.transportActivityType }
        XCTAssertEqual(semantic.map(\.type), ["content", "message_stop"])
        XCTAssertEqual(semantic.first?.text, "answer")
    }
}

/// Manual (non-SDK) Custom path: in-band SSE errors, no replay after output, and
/// count-only diagnostics when the body ends without `[DONE]` or a finish reason.
final class CustomOpenAIStreamFailureTests: XCTestCase {
    private static let partial = #"data: {"choices":[{"delta":{"content":"partial"},"index":0,"finish_reason":null}]}"# + "\n\n"

    func testInBandErrorAfterContentFailsWithoutReplayingTheRequest() async throws {
        // Transient errors: they would be retried before content, never after it.
        let tails = [
            ("error event", "event: error\n" + #"data: {"message":"proxy failed","type":"server_error"}"#),
            ("error string", #"data: {"error":"proxy failed","code":503}"#),
            ("error object", #"data: {"error":{"message":"proxy failed","type":"upstream_error","code":"502"}}"#)
        ]
        for (label, tail) in tails {
            let fixture = RemainingWireFixture { _, _ in (200, Self.partial + tail + "\n\n") }
            defer { fixture.dispose() }
            let (events, error) = await Self.collect(Self.provider(fixture) { _ in XCTFail("\(label): must not retry after content") })

            XCTAssertEqual(events.filter { $0.type == "content" }.compactMap(\.text), ["partial"], label)
            XCTAssertFalse(events.contains { $0.type == "message_stop" }, label)
            let message = try XCTUnwrap(error as? CustomOpenAIProviderError, label).errorMessage
            XCTAssertTrue(message.hasPrefix("proxy failed"), "\(label): \(message)")
            XCTAssertEqual(fixture.requests.count, 1, label)
        }
    }

    func testRetryableInBandErrorBeforeAnyContentStillRetries() async {
        let fixture = RemainingWireFixture { index, _ in
            index == 0
                ? (200, #"data: {"error":{"message":"busy","type":"overloaded_error"}}"# + "\n\n")
                : (200, #"data: {"choices":[{"delta":{"content":"answer"},"index":0,"finish_reason":"stop"}]}"# + "\n\n")
        }
        defer { fixture.dispose() }
        let sleeps = RemainingRetrySleeps()
        let (events, error) = await Self.collect(Self.provider(fixture) { sleeps.record($0) })

        XCTAssertNil(error)
        let semantic = events.filter { $0.type != AIStreamResult.transportActivityType }
        XCTAssertEqual(semantic.map(\.type), ["content", "message_stop"])
        XCTAssertEqual(semantic.first?.text, "answer")
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertEqual(sleeps.values, [1])
    }

    func testEndOfFileWithoutCompletionMarkerReportsDiagnostics() async throws {
        let commentsOnly = ": keep-alive\n\n: keep-alive\n\n"
        let cases = [("comments only", commentsOnly, false), ("content then EOF", Self.partial, true)]
        for (label, body, receivedContent) in cases {
            let fixture = RemainingWireFixture { _, _ in (200, body) }
            defer { fixture.dispose() }
            let (events, error) = await Self.collect(Self.provider(fixture) { _ in XCTFail("\(label): EOF is not retried") })

            XCTAssertNil(error, label)
            XCTAssertFalse(events.contains { $0.type == "message_stop" }, label)
            XCTAssertEqual(events.last?.type, AIStreamResult.streamEndDiagnosticsType, label)
            let diagnostics = try XCTUnwrap(events.last?.streamEndDiagnostics, label)
            XCTAssertEqual(diagnostics.receivedContent, receivedContent, label)
            XCTAssertEqual(diagnostics.receivedOnlyKeepalives, !receivedContent, label)
            XCTAssertFalse(diagnostics.sawFinishReason, label)
            XCTAssertFalse(diagnostics.sawDoneMarker, label)
            XCTAssertEqual(diagnostics.byteCount, body.utf8.count, label)
            XCTAssertEqual(fixture.requests.count, 1, label)
        }
    }

    func testSSEFieldsWithoutASpaceAfterTheColonAreParsed() async {
        let content = #"data:{"choices":[{"delta":{"content":"partial"},"index":0,"finish_reason":null}]}"# + "\n\n"
        let completes = RemainingWireFixture { _, _ in (200, content + "data:[DONE]\n\n") }
        defer { completes.dispose() }
        let (events, error) = await Self.collect(Self.provider(completes) { _ in XCTFail("must not retry") })
        XCTAssertNil(error)
        XCTAssertEqual(events.filter { $0.type != AIStreamResult.transportActivityType }.map(\.type), ["content", "message_stop"])
        XCTAssertEqual(events.first { $0.type == "content" }?.text, "partial")

        for (label, tail) in [("data error", #"data:{"error":"proxy failed"}"#), ("event error", "event:error\n" + #"data:{"message":"proxy failed"}"#)] {
            let fails = RemainingWireFixture { _, _ in (200, content + tail + "\n\n") }
            defer { fails.dispose() }
            let (failedEvents, failure) = await Self.collect(Self.provider(fails) { _ in XCTFail("\(label): must not retry after content") })
            XCTAssertFalse(failedEvents.contains { $0.type == "message_stop" }, label)
            guard case let .requestFailed(_, message) = failure as? CustomOpenAIProviderError else {
                XCTFail("\(label): unexpected error \(String(describing: failure))")
                continue
            }
            XCTAssertEqual(message, "proxy failed", label)
            XCTAssertEqual(fails.requests.count, 1, label)
        }
    }

    func testOnlyTransientInBandErrorsAreRetriedBeforeContent() async {
        let permanent = [
            #"{"error":{"message":"bad key","type":"authentication_error"}}"#,
            #"{"error":{"message":"denied","code":401}}"#,
            #"{"error":{"message":"too long","type":"invalid_request_error","code":"context_length_exceeded"}}"#,
            #"{"error":{"message":"no credit","type":"insufficient_quota","code":429}}"#,
            #"{"error":{"message":"missing","code":"404"}}"#,
            #"{"error":{"unexpected":true}}"#
        ]
        let transient = [
            #"{"error":{"message":"busy","code":503}}"#,
            #"{"error":{"message":"busy","type":"overloaded_error"}}"#,
            #"{"error":{"message":"slow down","type":"rate_limit_error"}}"#,
            #"{"error":{"message":"gateway","status":"502"}}"#,
            #"{"error":{"message":"boom","code":"500"}}"#
        ]
        for (payloads, expectedRequests, expectedSleeps) in [(permanent, 1, [TimeInterval]()), (transient, 3, [1, 2])] {
            for payload in payloads {
                let fixture = RemainingWireFixture { _, _ in (200, "data: \(payload)\n\n") }
                defer { fixture.dispose() }
                let sleeps = RemainingRetrySleeps()
                let (events, error) = await Self.collect(Self.provider(fixture) { sleeps.record($0) })
                XCTAssertNotNil(error as? CustomOpenAIProviderError, payload)
                XCTAssertFalse(events.contains { $0.type == "content" || $0.type == "message_stop" }, payload)
                XCTAssertEqual(fixture.requests.count, expectedRequests, payload)
                XCTAssertEqual(sleeps.values, expectedSleeps, payload)
            }
        }
    }

    func testBlankLineEndsAnErrorEventBeforeTheNextEvent() async {
        let body = "event: error\n\n"
            + #"data: {"choices":[{"delta":{"content":"answer"},"index":0,"finish_reason":null}]}"# + "\n\n"
            + "data: [DONE]\n\n"
        let fixture = RemainingWireFixture { _, _ in (200, body) }
        defer { fixture.dispose() }
        let (events, error) = await Self.collect(Self.provider(fixture) { _ in XCTFail("must not retry") })
        XCTAssertNil(error)
        XCTAssertEqual(events.filter { $0.type != AIStreamResult.transportActivityType }.map(\.type), ["content", "message_stop"])
        XCTAssertEqual(events.first { $0.type == "content" }?.text, "answer")
    }

    func testInBandErrorMessageUsesOnlyAllowlistedFields() async throws {
        let hostile = #"{"error":{"message":"denied","type":"permission_error","prompt":"SECRET-PROMPT","#
            + #""headers":{"Authorization":"Bearer sk-SECRET"},"code":{"echo":"SECRET-CODE"}}}"#
        let fixture = RemainingWireFixture { _, _ in (200, "data: \(hostile)\n\n") }
        defer { fixture.dispose() }
        let (_, error) = await Self.collect(Self.provider(fixture) { _ in XCTFail("permanent errors are not retried") })
        let providerError = try XCTUnwrap(error as? CustomOpenAIProviderError)
        XCTAssertEqual(providerError.errorMessage, "denied. Type: permission_error")
        XCTAssertFalse(providerError.friendlyErrorString.contains("SECRET"))
        XCTAssertFalse(String(describing: providerError).contains("SECRET"))
    }

    func testDiagnosticsDistinguishNonSSEAndUndecodableBodiesFromKeepalives() async throws {
        let cases: [(label: String, body: String, prefix: String, unrecognized: Int, undecodable: Int)] = [
            ("JSON body", #"{"id":"x","choices":[{"message":{"content":"SECRET-ANSWER"}}]}"#, "received no SSE events for ", 1, 0),
            ("undecodable data", "data: not json\n\n", "received no content in ", 0, 1)
        ]
        for testCase in cases {
            let fixture = RemainingWireFixture { _, _ in (200, testCase.body) }
            defer { fixture.dispose() }
            let (events, error) = await Self.collect(Self.provider(fixture) { _ in XCTFail("EOF is not retried") })
            XCTAssertNil(error, testCase.label)
            let diagnostics = try XCTUnwrap(events.last?.streamEndDiagnostics, testCase.label)
            XCTAssertFalse(diagnostics.receivedOnlyKeepalives, testCase.label)
            XCTAssertEqual(diagnostics.unrecognizedLineCount, testCase.unrecognized, testCase.label)
            XCTAssertEqual(diagnostics.undecodableEventCount, testCase.undecodable, testCase.label)
            XCTAssertTrue(diagnostics.summary.hasPrefix(testCase.prefix), "\(testCase.label): \(diagnostics.summary)")
            XCTAssertFalse(diagnostics.summary.contains("SECRET"), testCase.label)
        }
    }

    private static func provider(
        _ fixture: RemainingWireFixture,
        retrySleep: @escaping @Sendable (TimeInterval) async throws -> Void
    ) -> CustomOpenAIProvider {
        CustomOpenAIProvider(
            host: RemainingHTTPTestHost(),
            retrySleep: retrySleep,
            baseURL: fixture.url.absoluteString,
            apiKey: "fixture-key",
            defaultModel: "fixture",
            streamingHttpClient: DefaultHTTPClient(configuration: fixture.configuration())
        )
    }

    private static func collect(_ provider: CustomOpenAIProvider) async -> ([AIStreamResult], Error?) {
        var events: [AIStreamResult] = []
        do {
            let stream = try await provider.streamMessage(
                AIMessage(systemPrompt: "system", userMessage: "question"),
                model: .customProvider(name: "fixture", provider: "fixture", model: "fixture"),
                maxTokens: nil
            )
            for try await event in stream {
                events.append(event)
            }
            return (events, nil)
        } catch {
            return (events, error)
        }
    }
}

final class ProviderInBandStreamErrorTests: XCTestCase {
    func testMessageIsBuiltFromSanitizedAllowlistedFieldsOnly() {
        let cases: [(payload: String, isErrorEvent: Bool, detail: String)] = [
            (
                #"{"error":{"message":"denied","type":"permission_error","code":403,"param":"model","prompt":"SECRET","headers":{"x":"SECRET"}}}"#,
                false,
                "denied. Type: permission_error. Code: 403. Param: model"
            ),
            (#"{"error":{"echo":"SECRET-PROMPT","authorization":"Bearer sk-SECRET"}}"#, false, ProviderInBandStreamError.unrecognizedMessage),
            (#"{"error":["SECRET-PROMPT"]}"#, false, ProviderInBandStreamError.unrecognizedMessage),
            (#"{"error":{"message":{"nested":"SECRET"},"type":"server_error"}}"#, false, ProviderInBandStreamError.missingMessage + ". Type: server_error"),
            (#"{"error":"line one\n\tline two"}"#, false, "line one line two"),
            (#"{"detail":"proxy failed","trace":"SECRET"}"#, true, "proxy failed")
        ]
        for testCase in cases {
            let parsed = ProviderInBandStreamError.parse(payload: testCase.payload, isErrorEvent: testCase.isErrorEvent)
            XCTAssertEqual(parsed?.detail, testCase.detail, testCase.payload)
            XCTAssertFalse(parsed?.detail.contains("SECRET") ?? true, testCase.payload)
        }
        let long = ProviderInBandStreamError.parse(payload: #"{"error":""# + String(repeating: "a", count: 1000) + #""}"#, isErrorEvent: false)
        XCTAssertEqual(long?.message.count, 303)
    }

    func testNullFalseAndZeroErrorFieldsAreNotErrors() {
        for payload in [#"{"error":null,"choices":[]}"#, #"{"error":false}"#, #"{"error":0}"#, #"{"error":""}"#, #"{"error":{}}"#] {
            XCTAssertNil(ProviderInBandStreamError.parse(payload: payload, isErrorEvent: false), payload)
        }
    }
}

private final class RemainingRetrySleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []

    var values: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ delay: TimeInterval) {
        lock.lock()
        recorded.append(delay)
        lock.unlock()
    }
}

/// Serves a reasoning-model SSE response: a keepalive comment and a reasoning-only
/// delta (both dropped by the provider) before the answer.
private final class KeepaliveSSEURLProtocol: URLProtocol {
    private static let body = Data("""
    : keep-alive

    data: {"choices":[{"delta":{"reasoning_content":"thinking"},"index":0,"finish_reason":null}]}

    data: {"choices":[{"delta":{"content":"answer"},"index":0,"finish_reason":null}]}

    data: [DONE]

    """.utf8)

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "text/event-stream"]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class RemainingHTTPExecutionTests: XCTestCase {
    func testAzureDiscoveryKeepsValidationVersionFallbackFilteringAndPerVersionMapping() async throws {
        let host = RemainingHTTPTestHost()
        let fixture = RemainingWireFixture { index, _ in
            switch index {
            case 0: (503, "unavailable")
            case 1: (200, #"{"data":[{"id":"discard","status":"failed"}]}"#)
            default: (200, #"{"data":[{"id":"beta","model":"base-b","status":"running"},{"id":"alpha","model":"base-a","status":"succeeded"}]}"#)
            }
        }
        defer { fixture.dispose() }
        let result = try await AzureOpenAIProvider.discoverDeployments(
            baseURL: fixture.url, apiKey: "fixture-key", apiVersions: [" a ", "a", "", "b", "c"],
            host: host, httpClient: DefaultHTTPClient(configuration: fixture.configuration())
        )
        XCTAssertEqual(result.map(\.id), ["alpha", "beta"])
        XCTAssertEqual(result.map(\.displayName), ["mapped-alpha", "mapped-beta"])
        XCTAssertEqual(fixture.requests.compactMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }, ["a", "b", "c"])
        XCTAssertEqual(host.calls.filter { $0.hasPrefix("map:") }, ["map:beta", "map:alpha"])
        XCTAssertEqual(host.calls.first, "validate")
        XCTAssertEqual(host.calls.count(where: { $0 == "validate" }), 1)
    }

    func testAzureEmptyDiscoveryStillValidatesBeforeItsOriginalError() async throws {
        let host = RemainingHTTPTestHost()
        host.denies = true
        do {
            _ = try await AzureOpenAIProvider.discoverDeployments(baseURL: XCTUnwrap(URL(string: "https://empty.invalid")), apiKey: "fixture-key", apiVersions: [], host: host)
            XCTFail("must reject even without transport versions")
        } catch RemainingHTTPFailure.denied {} catch { XCTFail("unexpected \(error)") }
        XCTAssertEqual(host.calls, ["validate"])
        host.denies = false
        do {
            _ = try await AzureOpenAIProvider.discoverDeployments(baseURL: XCTUnwrap(URL(string: "https://empty.invalid")), apiKey: "fixture-key", apiVersions: [], host: host)
            XCTFail("original empty-version failure must remain")
        } catch {
            XCTAssertEqual((error as NSError).domain, "AzureDiscovery")
            XCTAssertEqual((error as NSError).code, -1)
            XCTAssertEqual(error.localizedDescription, "Unable to fetch Azure deployments.")
        }
        XCTAssertEqual(host.calls, ["validate", "validate"])
    }

    func testAzureValidatesEveryRequestBeforeItsOnceLazyServiceCreation() async throws {
        let host = RemainingHTTPTestHost()
        let fixture = RemainingWireFixture { _, _ in (200, Self.responseJSON(status: "completed")) }
        defer { fixture.dispose() }
        let provider = AzureOpenAIProvider(configuration: .init(baseURL: fixture.url, apiKey: "fixture-key", apiVersion: "fixture"), host: host, sessionConfigurationFactory: {
            host.record("session")
            return fixture.configuration()
        })
        XCTAssertTrue(host.calls.isEmpty)
        host.denies = true
        do { _ = try await provider.fetchResponse(id: "resp-fixture")
            XCTFail("must reject")
        } catch RemainingHTTPFailure.denied {} catch { XCTFail("unexpected \(error)") }
        XCTAssertEqual(host.calls, ["validate"])
        XCTAssertTrue(fixture.requests.isEmpty)
        host.denies = false
        let first = try await provider.fetchResponse(id: "resp-fixture")
        let second = try await provider.fetchResponse(id: "resp-fixture")
        XCTAssertEqual(first.status, .completed)
        XCTAssertEqual(second.status, .completed)
        XCTAssertEqual(host.calls.count(where: { $0 == "session" }), 1)
        XCTAssertEqual(host.calls.count(where: { $0 == "validate" }), 3)
        XCTAssertEqual(Array(host.calls.prefix(3)), ["validate", "validate", "session"])
        XCTAssertEqual(fixture.requests.count, 2)
    }

    func testAzurePollingCancellationKeepsTheExistingServerCancel() async throws {
        let cancelled = expectation(description: "intercepted server cancel")
        let fixture = RemainingWireFixture { _, request in
            if request.url.path.hasSuffix("/cancel") {
                cancelled.fulfill()
                return (200, Self.responseJSON(status: "cancelled"))
            }
            return (200, Self.responseJSON(status: "queued"))
        }
        defer { fixture.dispose() }
        let clock = RemainingPollClock()
        let provider = AzureOpenAIProvider(configuration: .init(baseURL: fixture.url, apiKey: "fixture-key", apiVersion: "fixture"), host: RemainingHTTPTestHost(), sessionConfigurationFactory: { fixture.configuration() }, pollSleep: { try await clock.sleep($0) })
        let stream = try await provider.streamResponse(id: "resp-fixture")
        let consumer = Task {
            var events: [AIStreamResult] = []
            for try await event in stream {
                events.append(event)
            }
            return events
        }
        await fulfillment(of: [clock.reached], timeout: 2)
        consumer.cancel()
        let events = try? await consumer.value
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertFalse(events?.contains { $0.type == "message_stop" } ?? false)
        let intervals = await clock.intervals
        XCTAssertEqual(intervals, [.seconds(3)])
        XCTAssertEqual(fixture.requests.count(where: { $0.url.path.hasSuffix("/cancel") }), 1)
    }

    func testAzureRawModelDiagnosticStaysInsideDisabledDebugAutoclosure() async throws {
        let host = RemainingHTTPTestHost()
        let fixture = RemainingWireFixture { _, _ in (200, Self.responseJSON(status: "queued")) }
        defer { fixture.dispose() }
        let old = AzureOpenAIProvider.enableDebugLogging
        defer { AzureOpenAIProvider.enableDebugLogging = old }
        let descriptor = AzureOpenAIConfiguration.ModelDescriptor(id: "deployment", endpoint: .responses, baseModelID: "base")
        let provider = AzureOpenAIProvider(configuration: .init(baseURL: fixture.url, apiKey: "fixture-key", apiVersion: "fixture", models: [descriptor]), host: host, sessionConfigurationFactory: { fixture.configuration() })
        AzureOpenAIProvider.enableDebugLogging = false
        _ = try await provider.createBackgroundResponse(AIMessage(systemPrompt: "system", userMessage: "question"), model: .azureCustom(name: "deployment"), maxTokens: 100)
        XCTAssertFalse(host.calls.contains("rawValue"))
        AzureOpenAIProvider.enableDebugLogging = true
        _ = try await provider.createBackgroundResponse(AIMessage(systemPrompt: "system", userMessage: "question"), model: .azureCustom(name: "deployment"), maxTokens: 100)
        XCTAssertEqual(host.calls.count(where: { $0 == "rawValue" }), 1)
    }

    func testOpenRouterReadsParameterAndHeaderConfigurationsIndependently() async throws {
        let host = RemainingHTTPTestHost()
        let fixture = RemainingWireFixture(aliasHost: "openrouter.ai") { _, _ in (200, Self.chatJSON) }
        defer { fixture.dispose() }
        let provider = OpenRouterProvider(apiKey: "fixture-key", host: host, sessionConfigurationFactory: { fixture.configuration() })
        XCTAssertTrue(host.calls.isEmpty)
        let result = try await provider.completeMessage(AIMessage(systemPrompt: "system", userMessage: "question"), model: .openrouterGpt5, maxTokens: nil)
        XCTAssertEqual(result.text, "answer")
        XCTAssertEqual(result.completionOutcome, .completed)
        XCTAssertEqual(host.calls.count(where: { $0 == "configuration" }), 2)
        let request = try XCTUnwrap(fixture.requests.first)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(body["max_tokens"] as? Int, 111)
        XCTAssertEqual(request.headers.first { $0.key.lowercased() == "x-fixture" }?.value, "2")
    }

    func testOpenRouterReusesTransportUntilEffectiveHeadersChange() async throws {
        let host = RemainingHTTPTestHost()
        host.routerConfiguration = .init(maxTokens: 111, customHeaders: ["X-Fixture": "first"])
        let fixture = RemainingWireFixture(aliasHost: "openrouter.ai") { _, _ in (200, Self.chatJSON) }
        defer { fixture.dispose() }
        var sessionCount = 0
        let provider = OpenRouterProvider(apiKey: "fixture-key", host: host, sessionConfigurationFactory: {
            sessionCount += 1
            return fixture.configuration()
        })
        let message = AIMessage(systemPrompt: "system", userMessage: "question")
        for _ in 0 ..< 2 {
            _ = try await provider.completeMessage(message, model: .openrouterGpt5, maxTokens: nil)
        }
        XCTAssertEqual(sessionCount, 1, "Repeated requests must retain the SDK's connection pool")

        // Parameter-only changes remain request-local and must not replace the transport.
        host.routerConfiguration = .init(maxTokens: 333, customHeaders: ["X-Fixture": "first"])
        _ = try await provider.completeMessage(message, model: .openrouterGpt5, maxTokens: nil)
        XCTAssertEqual(sessionCount, 1)
        let thirdRequest = try XCTUnwrap(fixture.requests.last)
        let thirdBody = try XCTUnwrap(try JSONSerialization.jsonObject(with: thirdRequest.body) as? [String: Any])
        XCTAssertEqual(thirdBody["max_tokens"] as? Int, 333)
        XCTAssertEqual(fixture.requests.map { request in
            request.headers.first { $0.key.lowercased() == "x-fixture" }?.value
        }, ["first", "first", "first"])

        host.routerConfiguration = .init(maxTokens: 333, customHeaders: ["X-Fixture": "second"])
        _ = try await provider.completeMessage(message, model: .openrouterGpt5, maxTokens: nil)
        XCTAssertEqual(sessionCount, 2, "Changed headers must invalidate the cached service")
        let last = try XCTUnwrap(fixture.requests.last)
        XCTAssertEqual(last.headers.first { $0.key.lowercased() == "x-fixture" }?.value, "second")
        XCTAssertEqual(host.calls.count(where: { $0 == "configuration" }), 8)
    }

    func testOpenRouterStreamKeepsUsageAfterFinishAndDoesNotCacheCurrentUser() async throws {
        let host = RemainingHTTPTestHost()
        host.name = "google/gemini-2.5-pro"
        let stream = [
            "event: message",
            #"data: {"id":"chat-1","object":"chat.completion.chunk","created":1,"model":"fixture","choices":[{"index":0,"delta":{"content":"part"},"finish_reason":null}]}"#,
            #"data: {"id":"chat-1","object":"chat.completion.chunk","created":1,"model":"fixture","choices":[{"index":0,"delta":{},"finish_reason":"length"}]}"#,
            #"data: {"id":"chat-1","object":"chat.completion.chunk","created":1,"model":"fixture","choices":[],"usage":{"prompt_tokens":120,"completion_tokens":3,"total_tokens":123,"cost":0.01,"prompt_tokens_details":{"cached_tokens":80,"cache_write_tokens":12}}}"#,
            "data: [DONE]",
            ""
        ].joined(separator: "\n\n")
        let fixture = RemainingWireFixture(aliasHost: "openrouter.ai") { _, _ in (200, stream) }
        defer { fixture.dispose() }
        let provider = OpenRouterProvider(apiKey: "fixture-key", host: host, sessionConfigurationFactory: { fixture.configuration() })
        let message = AIMessage(
            systemPrompt: "system",
            metaPrompts: ["turn instructions"],
            conversationMessages: [.init(role: .user, content: "question"), .init(role: .assistant, content: "prefill")],
            temperature: nil,
            promptSectionsOrder: [.metaPrompts, .userInstructions],
            disabledPromptSections: []
        )
        var events: [AIStreamResult] = []
        for try await event in try await provider.streamMessage(message, model: .openrouterGpt5, maxTokens: 64) {
            events.append(event)
        }
        XCTAssertEqual(events.compactMap(\.text).joined(), "part")
        let last = try XCTUnwrap(events.last)
        XCTAssertEqual(last.type, AIStreamResult.incompleteType)
        XCTAssertEqual(last.stopReason, "length")
        XCTAssertEqual(last.promptTokens, 120)
        XCTAssertEqual(last.completionTokens, 3)
        XCTAssertEqual(last.cacheReadTokens, 80)
        XCTAssertEqual(last.cacheCreationTokens, 12)
        XCTAssertEqual(last.cost, 0.01)
        let request = try XCTUnwrap(fixture.requests.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual((body["stream_options"] as? [String: Bool])?["include_usage"], true)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let user = try XCTUnwrap(messages.first { $0["role"] as? String == "user" })
        let parts = try XCTUnwrap(user["content"] as? [[String: Any]])
        XCTAssertEqual(parts.compactMap { $0["text"] as? String }, ["turn instructions", "question"])
        XCTAssertFalse(parts.contains { $0["cache_control"] != nil })
    }

    func testOpenRouterHTTPFailuresExcludeRequestMetadata() async throws {
        let host = RemainingHTTPTestHost()
        host.name = "anthropic/claude-sonnet-4.5"
        let failure = #"{"error":{"message":"bad model","metadata":{"request":"hidden-body"}},"headers":{"Authorization":"hidden-header"}}"#
        let fixture = RemainingWireFixture(aliasHost: "openrouter.ai") { _, _ in (400, failure) }
        defer { fixture.dispose() }
        let provider = OpenRouterProvider(apiKey: "fixture-key", host: host, sessionConfigurationFactory: { fixture.configuration() })
        let message = AIMessage(systemPrompt: "system", userMessage: "question")
        for streaming in [true, false] {
            do {
                if streaming {
                    for try await _ in try await provider.streamMessage(message, model: .openrouterGpt5, maxTokens: 64) {}
                } else {
                    _ = try await provider.completeMessage(message, model: .openrouterGpt5, maxTokens: 64)
                }
                XCTFail("Expected the provider to reject the request")
            } catch {
                let description = String(describing: error)
                XCTAssertTrue(description.contains("bad model"))
                XCTAssertFalse(description.contains("hidden-body"))
                XCTAssertFalse(description.contains("hidden-header"))
            }
        }
    }

    func testAzureChatCompletionAndNonstreamingAdapterRetainCacheReads() async throws {
        let host = RemainingHTTPTestHost()
        host.streaming = false
        let body = #"{"id":"chat-cache","object":"chat.completion","created":1,"model":"fixture","choices":[{"index":0,"message":{"role":"assistant","content":"partial"},"finish_reason":"length"}],"usage":{"prompt_tokens":200,"completion_tokens":9,"total_tokens":209,"prompt_tokens_details":{"cached_tokens":140}}}"#
        let fixture = RemainingWireFixture { _, _ in (200, body) }
        defer { fixture.dispose() }
        let provider = AzureOpenAIProvider(
            configuration: .init(baseURL: fixture.url, apiKey: "fixture-key", apiVersion: "fixture"),
            host: host, sessionConfigurationFactory: { fixture.configuration() }
        )
        let message = AIMessage(systemPrompt: "system", userMessage: "question")
        let model = AIModel.azureCustom(name: "deployment")
        let completion = try await provider.completeMessage(message, model: model, maxTokens: 64)
        XCTAssertEqual(completion.cacheReadTokens, 140)
        XCTAssertEqual(completion.promptTokens, 200)
        var last: AIStreamResult?
        for try await event in try await provider.streamMessage(message, model: model, maxTokens: 64) {
            last = event
        }
        XCTAssertEqual(last?.cacheReadTokens, 140)
        XCTAssertEqual(last?.promptTokens, 200)
        XCTAssertEqual(last?.stopReason, "length")
    }

    func testOpenRouterPreservesContextAndImageWithoutUserHistory() throws {
        let message = AIMessage(
            systemPrompt: "system",
            fileTree: "workspace/Sources",
            conversationMessages: [.init(role: .assistant, content: "earlier")],
            attachments: [.init(payload: .image(.png, Data([1, 2, 3])), fileName: "diagram.png", title: "Diagram")],
            temperature: nil,
            promptSectionsOrder: [.fileMap],
            disabledPromptSections: []
        )
        let body = try OpenRouterProvider.buildCacheableRequestBody(
            for: message, modelName: "google/gemini-2.5-pro", maxTokens: 512, temperature: nil, stream: false
        )
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.compactMap { $0["role"] as? String }, ["system", "assistant", "user"])
        let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        let text = content.compactMap { $0["text"] as? String }.joined()
        XCTAssertTrue(text.contains("workspace/Sources"))
        XCTAssertTrue(text.contains("Diagram"))
        let images = content.compactMap { $0["image_url"] as? [String: Any] }
        XCTAssertEqual(images.compactMap { $0["url"] as? String }, ["data:image/png;base64,AQID"])
    }

    func testOpenRouterEmitsExplicitCacheControlForAnthropicAndGeminiAndExtractsCachedTokens() async throws {
        XCTAssertTrue(OpenRouterProvider.supportsExplicitCacheControl(modelName: "anthropic/claude-sonnet-4.5"))
        XCTAssertTrue(OpenRouterProvider.supportsExplicitCacheControl(modelName: "google/gemini-2.5-pro"))
        XCTAssertFalse(OpenRouterProvider.supportsExplicitCacheControl(modelName: "openai/gpt-5"))
        XCTAssertFalse(OpenRouterProvider.supportsExplicitCacheControl(modelName: "deepseek/deepseek-r1"))
        XCTAssertFalse(OpenRouterProvider.supportsExplicitCacheControl(modelName: "google/gemma-3-27b-it"))

        let host = RemainingHTTPTestHost()
        host.name = "anthropic/claude-sonnet-4.5"
        let cachedChatJSON = #"{"id":"chat-cached","object":"chat.completion","created":1,"model":"anthropic/claude-sonnet-4.5","choices":[{"index":0,"message":{"role":"assistant","content":"cached-answer"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10000,"completion_tokens":40,"total_tokens":10040,"prompt_tokens_details":{"cached_tokens":8400,"cache_write_tokens":750},"cost":0.012}}"#
        let fixture = RemainingWireFixture(aliasHost: "openrouter.ai") { _, _ in (200, cachedChatJSON) }
        defer { fixture.dispose() }
        let provider = OpenRouterProvider(apiKey: "fixture-key", host: host, sessionConfigurationFactory: { fixture.configuration() })

        let message = AIMessage(
            systemPrompt: "Invariant system prompt",
            metaPrompts: ["Plan mode instructions"],
            fileTree: "Sources/\n  App.swift",
            fileBlocks: ["File: Sources/App.swift\n```swift\nstruct App {}\n```"],
            gitDiff: "diff --git a/App.swift b/App.swift\n+let x = 1",
            conversationMessages: [
                .init(role: .user, content: "First question"),
                .init(role: .assistant, content: "First answer"),
                .init(role: .user, content: "Follow-up question")
            ],
            temperature: nil,
            promptSectionsOrder: [.fileMap, .fileContents, .gitDiff, .metaPrompts, .userInstructions],
            disabledPromptSections: []
        )

        let result = try await provider.completeMessage(message, model: .openrouterGpt5, maxTokens: 512)
        XCTAssertEqual(result.text, "cached-answer")
        XCTAssertEqual(result.promptTokens, 10000)
        XCTAssertEqual(result.completionTokens, 40)
        XCTAssertEqual(result.cacheReadTokens, 8400)
        XCTAssertEqual(result.cacheCreationTokens, 750)
        XCTAssertEqual(result.completionOutcome, .completed)

        let request = try XCTUnwrap(fixture.requests.first)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let wireMessages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(wireMessages.count, 4) // system + 3 conversation turns

        let systemParts = try XCTUnwrap(wireMessages[0]["content"] as? [[String: Any]])
        XCTAssertEqual((systemParts[0]["cache_control"] as? [String: String])?["type"], "ephemeral")

        let firstUserParts = try XCTUnwrap(wireMessages[1]["content"] as? [[String: Any]])
        XCTAssertTrue((firstUserParts[0]["text"] as? String)?.contains("<file_tree>") == true)
        XCTAssertEqual((firstUserParts[0]["cache_control"] as? [String: String])?["type"], "ephemeral")
        XCTAssertTrue((firstUserParts[1]["text"] as? String)?.contains("<git_diff>") == true)
        XCTAssertEqual((firstUserParts[1]["cache_control"] as? [String: String])?["type"], "ephemeral")
        XCTAssertEqual(firstUserParts.last?["text"] as? String, "First question")
        XCTAssertFalse(firstUserParts.compactMap { $0["text"] as? String }.joined().contains("Plan mode instructions"))
        let lastUserParts = try XCTUnwrap(wireMessages.last?["content"] as? [[String: Any]])
        XCTAssertTrue((lastUserParts.first?["text"] as? String)?.contains("Plan mode instructions") == true)
        XCTAssertEqual(lastUserParts.last?["text"] as? String, "Follow-up question")
        XCTAssertFalse(lastUserParts.contains { $0["cache_control"] != nil })

        let allCacheControls = wireMessages.flatMap { msg -> [[String: Any]] in
            (msg["content"] as? [[String: Any]] ?? []).filter { $0["cache_control"] != nil }
        }
        XCTAssertEqual(allCacheControls.count, 4)
        XCTAssertLessThanOrEqual(allCacheControls.count, 4)
    }

    func testAnthropicStreamAndCompleteReportCacheReadAndCreationTokensAndTotalPromptTokens() async throws {
        let host = RemainingHTTPTestHost()
        host.name = "claude-sonnet-4"
        let nonStreamJSON = #"{"id":"msg-cache","type":"message","role":"assistant","model":"claude-sonnet-4","content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":100,"cache_creation_input_tokens":200,"cache_read_input_tokens":8000,"output_tokens":30}}"#
        let streamSSE = [
            "event: message_start",
            #"data: {"type":"message_start","message":{"id":"msg-s1","type":"message","role":"assistant","model":"claude-sonnet-4","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":120,"cache_creation_input_tokens":500,"cache_read_input_tokens":9400,"output_tokens":1}}}"#,
            "",
            "event: content_block_delta",
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"cached-reply"}}"#,
            "",
            "event: message_delta",
            #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":42}}"#,
            "",
            "event: message_stop",
            #"data: {"type":"message_stop"}"#,
            "",
            ""
        ].joined(separator: "\n")

        let fixture = RemainingWireFixture(aliasHost: "api.anthropic.com") { index, _ in
            index == 1 ? (200, streamSSE) : (200, nonStreamJSON)
        }
        defer { fixture.dispose() }
        let adapter = SwiftAnthropic.URLSessionHTTPClientAdapter(urlSession: URLSession(configuration: fixture.configuration()))
        let provider = AnthropicProvider(apiKey: "fixture-key", host: host, httpClient: adapter)
        let message = AIMessage(systemPrompt: "system", userMessage: "question")

        let completion = try await provider.completeMessage(message, model: .claude4Sonnet)
        XCTAssertEqual(completion.promptTokens, 8300)
        XCTAssertEqual(completion.cacheReadTokens, 8000)
        XCTAssertEqual(completion.cacheCreationTokens, 200)
        XCTAssertEqual(completion.completionTokens, 30)

        var events: [AIStreamResult] = []
        for try await event in try await provider.streamMessage(message, model: .claude4Sonnet) {
            events.append(event)
        }
        let terminal = try XCTUnwrap(events.last)
        XCTAssertEqual(terminal.type, "message_stop")
        XCTAssertEqual(terminal.promptTokens, 10020)
        XCTAssertEqual(terminal.contextUsedTokens, 10020)
        XCTAssertEqual(terminal.cacheReadTokens, 9400)
        XCTAssertEqual(terminal.cacheCreationTokens, 500)
        XCTAssertEqual(terminal.completionTokens, 42)

        host.streaming = false
        var fallback: AIStreamResult?
        for try await event in try await provider.streamMessage(message, model: .claude4Sonnet) {
            fallback = event
        }
        XCTAssertEqual(fallback?.contextUsedTokens, completion.promptTokens)
        XCTAssertEqual(fallback?.cacheReadTokens, completion.cacheReadTokens)
        XCTAssertEqual(fallback?.cacheCreationTokens, completion.cacheCreationTokens)
    }

    func testCustomRetryReadsCurrentPolicyInsideEachAttemptWithoutWallClockSleep() async throws {
        let host = RemainingHTTPTestHost()
        host.name = "before-retry"
        host.temperature = 0.1
        let fixture = RemainingWireFixture { index, _ in
            index == 0 ? (503, #"{"error":{"message":"retry"}}"#) : (200, Self.chatJSON)
        }
        defer { fixture.dispose() }
        let provider = CustomOpenAIProvider(host: host, retrySleep: { delay in
            XCTAssertEqual(delay, 1)
            host.name = "after-retry"
            host.temperature = 0.9
        }, baseURL: fixture.url.absoluteString, apiKey: "fixture-key", defaultModel: "fixture", httpClient: DefaultHTTPClient(configuration: fixture.configuration()))
        let result = try await provider.completeMessage(AIMessage(systemPrompt: "system", userMessage: "question"), model: .openrouterGpt5, maxTokens: nil)
        XCTAssertEqual(result.text, "answer")
        let bodies = try fixture.requests.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0.body) as? [String: Any]) }
        XCTAssertEqual(bodies.compactMap { $0["model"] as? String }, ["before-retry", "after-retry"])
        XCTAssertEqual(bodies.compactMap { $0["temperature"] as? Double }, [0.1, 0.9])
        XCTAssertEqual(host.calls.count(where: { $0 == "temperature" }), 2)
        XCTAssertEqual(host.calls.count(where: { $0 == "validate" }), 2)
    }

    func testAnthropicActualSDKKeepsNonstreamTemperatureAbsentAndStreamTerminalUsage() async throws {
        let host = RemainingHTTPTestHost()
        host.name = "claude-sonnet-4"
        let fixture = RemainingWireFixture(aliasHost: "api.anthropic.com") { index, _ in
            if index == 0 { return (200, #"{"id":"msg-fixture","type":"message","role":"assistant","model":"claude-sonnet-4","content":[{"type":"text","text":"answer"}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":3,"output_tokens":2}}"#) }
            return (200, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"answer\"}}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
        }
        defer { fixture.dispose() }
        let adapter = SwiftAnthropic.URLSessionHTTPClientAdapter(urlSession: URLSession(configuration: fixture.configuration()))
        let provider = AnthropicProvider(apiKey: "fixture-key", host: host, httpClient: adapter)
        let message = AIMessage(systemPrompt: "system", userMessage: "question")
        let result = try await provider.completeMessage(message, model: .claude4Sonnet)
        XCTAssertEqual(result.text, "answer")
        XCTAssertEqual(result.completionOutcome, .completed)
        XCTAssertFalse(host.calls.contains("temperature"))
        var events: [AIStreamResult] = []
        for try await event in try await provider.streamMessage(message, model: .claude4Sonnet) {
            events.append(event)
        }
        XCTAssertEqual(events.compactMap(\.text).joined(), "answer")
        XCTAssertEqual(events.count(where: { $0.type == "message_stop" }), 1)
        XCTAssertEqual(events.last?.promptTokens, 3)
        XCTAssertEqual(events.last?.completionTokens, 2)
        XCTAssertEqual(host.calls.count(where: { $0 == "temperature" }), 1)
        let bodies = try fixture.requests.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0.body) as? [String: Any]) }
        XCTAssertNil(bodies.first?["temperature"])
        XCTAssertEqual(bodies.last?["temperature"] as? Double, 0.4)
    }

    func testCustomErrorBridgeKeepsExistingDomainAndCaseOrdinals() throws {
        let errors: [CustomOpenAIProviderError] = [
            .invalidToken(), .invalidModel(), .requestFailed(statusCode: 418, message: "fixture"),
            .invalidResponse(), .streamingNotSupported(), .rateLimitExceeded(),
            .serverError(), .serviceUnavailable(), .requestTooLarge(),
            .invalidToken(statusCode: 410, message: "fixture-0"),
            .invalidModel(statusCode: 411, message: "fixture-1"),
            .requestFailed(statusCode: 412, message: "fixture-2"),
            .invalidResponse(statusCode: 413, message: "fixture-3"),
            .streamingNotSupported(statusCode: 414, message: "fixture-4"),
            .rateLimitExceeded(statusCode: 415, message: "fixture-5"),
            .serverError(statusCode: 416, message: "fixture-6"),
            .serviceUnavailable(statusCode: 417, message: "fixture-7"),
            .requestTooLarge(statusCode: 418, message: "fixture-8")
        ]
        var measured: [[String: Any]] = []
        for (index, error) in errors.enumerated() {
            let code = index % 9
            let bridged = error as NSError
            XCTAssertEqual(bridged.domain, "RepoPromptApp.CustomOpenAIProviderError")
            XCTAssertEqual(bridged.code, code)
            XCTAssertEqual(bridged.localizedDescription, NSError(domain: "RepoPromptApp.CustomOpenAIProviderError", code: code).localizedDescription)
            XCTAssertTrue(bridged.userInfo.isEmpty)
            measured.append([
                "index": index, "domain": bridged.domain, "code": bridged.code,
                "userInfo": bridged.userInfo, "localizedDescription": bridged.localizedDescription,
                "statusCode": error.statusCode, "message": error.errorMessage,
                "friendly": error.friendlyErrorString, "reflectedType": String(reflecting: type(of: error))
            ])
        }
        let data = try JSONSerialization.data(withJSONObject: measured, options: [.sortedKeys])
        print("M8_CUSTOM_ERROR_BRIDGE " + String(decoding: data, as: UTF8.self))
    }

    func testPortableConfigurationsKeepTheirExactLegacyWireEncoding() throws {
        let azure = try JSONDecoder().decode(AzureOpenAIConfiguration.self, from: Data(#"{"baseURL":"https://fixture.invalid","apiKey":"fixture-key","apiVersion":"version"}"#.utf8))
        XCTAssertEqual(azure.models, [])
        XCTAssertNil(azure.httpCredentialConsentEndpoint)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(azure)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["baseURL", "apiKey", "apiVersion", "models"])
        XCTAssertEqual(object["baseURL"] as? String, "https://fixture.invalid")
        let router = OpenRouterConfiguration(temperature: 0.7, maxTokens: 123, customHeaders: ["X-Test": "fixture"], useCustomSettings: false)
        let routerObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(router)) as? [String: Any])
        XCTAssertEqual(Set(routerObject.keys), ["baseConfig", "customHeaders", "useCustomSettings"])
        XCTAssertEqual((routerObject["baseConfig"] as? [String: Any])?["maxTokens"] as? Int, 123)
        XCTAssertEqual(routerObject["useCustomSettings"] as? Bool, false)
    }

    private static let chatJSON = #"{"id":"chat-fixture","object":"chat.completion","created":0,"model":"fixture","choices":[{"index":0,"message":{"role":"assistant","content":"answer"},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}"#
    private static func responseJSON(status: String) -> String {
        "{\"created_at\":0,\"id\":\"resp-fixture\",\"metadata\":{},\"model\":\"fixture\",\"object\":\"response\",\"output\":[],\"parallel_tool_calls\":false,\"status\":\"\(status)\"}"
    }
}

private enum RemainingHTTPFailure: Error { case denied, unexpectedRequest }

private final class RemainingHTTPTestHost: AnthropicHTTPHost, OpenRouterHTTPHost, CustomOpenAIHTTPHost, AzureOpenAIHTTPHost {
    var name = "fixture-model"
    var streaming = true
    var temperature = 0.4
    var denies = false
    private let lock = NSLock()
    private var recorded: [String] = []
    private var configurationCount = 0
    var routerConfiguration: OpenRouterConfiguration?
    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ value: String) {
        lock.lock()
        recorded.append(value)
        lock.unlock()
    }

    func canStream(for _: AIModel) -> Bool {
        record("canStream")
        return streaming
    }

    func modelName(for _: AIModel) -> String {
        record("modelName")
        return name
    }

    func rawValue(for _: AIModel) -> String {
        record("rawValue")
        return name
    }

    func displayName(for _: AIModel) -> String {
        name
    }

    func modelFromName(_: String) -> AIModel? {
        .gpt41
    }

    func usesResponsesAPI(for _: AIModel) -> Bool {
        false
    }

    func defaultReasoningEffort(for _: AIModel) -> String? {
        nil
    }

    func effectiveTemperature(for _: AIMessage, model _: AIModel) -> Double? {
        record("temperature")
        return temperature
    }

    func defaultDescriptor(for _: String) -> AzureOpenAIConfiguration.ModelDescriptor? {
        nil
    }

    func discoveryDescriptor(id: String, baseModelID: String?) -> AzureOpenAIConfiguration.ModelDescriptor {
        record("map:" + id)
        return .init(id: id, displayName: "mapped-" + id, baseModelID: baseModelID)
    }

    func configuration() -> OpenRouterConfiguration {
        lock.lock()
        configurationCount += 1
        let count = configurationCount
        recorded.append("configuration")
        lock.unlock()
        return routerConfiguration ?? .init(maxTokens: count == 1 ? 111 : 222, customHeaders: ["X-Fixture": String(count)])
    }

    func validateEndpoint(_: URL, apiKey _: String, customHeaders _: [String: String], consentEndpoint _: String?) throws {
        record("validate")
        if denies { throw RemainingHTTPFailure.denied }
    }

    func validateEndpoint(_: String, apiKey _: String, customHeaders _: [String: String], consentEndpoint _: String?) throws {
        record("validate")
        if denies { throw RemainingHTTPFailure.denied }
    }
}

private actor RemainingPollClock {
    nonisolated let reached = XCTestExpectation(description: "poll fake clock reached")
    private var waiter: CheckedContinuation<Void, Error>?
    private(set) var intervals: [Duration] = []
    func sleep(_ interval: Duration) async throws {
        intervals.append(interval)
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { waiter = continuation
                    reached.fulfill()
                }
            }
        } onCancel: { Task { await self.cancel() } }
    }

    private func cancel() {
        waiter?.resume(throwing: CancellationError())
        waiter = nil
    }
}

private final class RemainingWireFixture {
    struct Request { let url: URL
        let headers: [String: String]
        let body: Data
    }

    let url = URL(string: "https://remaining-\(UUID().uuidString.lowercased()).invalid")!
    private let lock = NSLock()
    private var captured: [Request] = []
    let reply: (Int, Request) -> (Int, String)
    init(aliasHost: String? = nil, reply: @escaping (Int, Request) -> (Int, String)) {
        self.reply = reply
        RemainingWireProtocol.register(self, alias: aliasHost)
    }

    func configuration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [RemainingWireProtocol.self]
        return c
    }

    func dispose() {
        RemainingWireProtocol.unregister(self)
    }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    func receive(_ request: URLRequest) throws -> (Int, String) {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n < 0 { throw RemainingHTTPFailure.unexpectedRequest }
                if n == 0 { break }
                body.append(contentsOf: buffer.prefix(n))
            }
        }
        let value = Request(url: request.url!, headers: request.allHTTPHeaderFields ?? [:], body: body)
        lock.lock()
        let index = captured.count
        captured.append(value)
        lock.unlock()
        return reply(index, value)
    }
}

/// Every request in each injected session is intercepted; unknown hosts fail locally.
private final class RemainingWireProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var fixtures: [String: RemainingWireFixture] = [:]
    static func register(_ fixture: RemainingWireFixture, alias: String?) {
        lock.lock()
        fixtures[fixture.url.host!] = fixture
        if let alias { fixtures[alias] = fixture }
        lock.unlock()
    }

    static func unregister(_ fixture: RemainingWireFixture) {
        lock.lock()
        fixtures = fixtures.filter { $0.value !== fixture }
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
        let fixture = Self.fixtures[request.url?.host ?? ""]
        Self.lock.unlock()
        guard let fixture else { client?.urlProtocol(self, didFailWithError: RemainingHTTPFailure.unexpectedRequest)
            return
        }
        do {
            let (status, body) = try fixture.receive(request)
            let headers = ["Content-Type": body.hasPrefix("event:") ? "text/event-stream" : "application/json"]
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    override func stopLoading() {}
}
