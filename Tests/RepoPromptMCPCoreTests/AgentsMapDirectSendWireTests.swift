import Foundation
@testable import RepoPromptMCPCore
import RepoPromptShared
import XCTest

final class AgentsMapDirectSendWireTests: XCTestCase {
    private let id = "01234567-89ab-cdef-0123-456789abcdef"

    func testDirectChannelsCannotSilentlyDiscardAnInheritedRunTicket() throws {
        for channel in [AgentsMapDirectSend.clientName, ExternalClientSend.clientName] {
            let request = try InteractiveMCPClientSession.interactiveBootstrapRequest(
                sessionToken: id, clientName: channel, environment: [:]
            )
            XCTAssertEqual(request.protocolVersion, MCPBootstrapProtocol.legacyCompatibleVersion)
            XCTAssertEqual(request.clientName, channel)
            XCTAssertNil(request.runBindingTicket)
            for value in ["", UUID().uuidString] {
                XCTAssertThrowsError(try InteractiveMCPClientSession.interactiveBootstrapRequest(
                    sessionToken: id, clientName: channel,
                    environment: [MCPBootstrapProtocol.runBindingTicketEnvironmentKey: value]
                )) { error in
                    guard case InteractiveSessionError.approvalDenied = error else { return XCTFail("Expected direct channel refusal") }
                }
            }
        }
    }

    func testDedicatedArgumentsRejectLegacySideEffectsAndAlternateBackends() {
        let cases: [([String], Bool)] = [
            (["--agents-map-send"], true),
            (["--backend", "app", "--agents-map-send"], true),
            (["--agents-map-send", "--backend", "app"], true),
            (["--launch-app", "--agents-map-send"], false),
            (["--backend", "headless", "--agents-map-send"], false),
            (["--backend", "auto", "--agents-map-send"], false),
            (["--agents-map-send", "--agents-map-send"], false),
            (["-c", "agent_run", "--agents-map-send"], false)
        ]
        for (arguments, expected) in cases {
            guard case let .agentsMapSend(valid) = parseCLIMode(arguments: ["rpce-cli"] + arguments) else {
                return XCTFail("Expected dedicated mode")
            }
            XCTAssertEqual(valid, expected)
        }
    }

    func testResolveOnlyAcceptsSessionAndOptionalAssertions() throws {
        let document = #"{"version":1,"op":"resolve","target":{"session_id":"\#(id)"}}"#
        let request = try AgentsMapDirectSend.Request.decodeDocument(Data(document.utf8))
        guard case let .resolve(lookup) = request else { return XCTFail("Expected resolve") }
        XCTAssertEqual(lookup.sessionID, UUID(uuidString: id))
        XCTAssertNil(lookup.workspaceID)
        XCTAssertNil(lookup.tabID)

        for extra in [#","window_id":1"#, #","tab_id":null"#, #","workspace_id":"not-a-uuid""#] {
            let invalid = document.replacingOccurrences(of: "}}", with: extra + "}}")
            XCTAssertThrowsError(try AgentsMapDirectSend.Request.decodeDocument(Data(invalid.utf8)))
        }
    }

    func testSubmitPreservesExactTextAndMaximumGeneration() throws {
        let original = try submitDocument(text: String(repeating: "é", count: 4096))
        let request = try AgentsMapDirectSend.Request.decodeDocument(original)
        guard case let .submit(_, target, text) = request else { return XCTFail("Expected submit") }
        XCTAssertEqual(target.bindingTransitionGeneration, String(UInt64.max))
        XCTAssertEqual(text.utf8.count, 8192)
        XCTAssertEqual(try AgentsMapDirectSend.Request.decodeDocument(JSONEncoder().encode(request)), request)

        let spaced = "  preserve these spaces\n"
        guard case let .submit(_, _, text) = try AgentsMapDirectSend.Request.decodeDocument(submitDocument(text: spaced))
        else { return XCTFail("Expected submit") }
        XCTAssertEqual(text, spaced)
    }

    func testRejectsInvalidGenerationWindowAndText() throws {
        for generation in ["01", "-1", "18446744073709551616"] {
            XCTAssertThrowsError(try AgentsMapDirectSend.Request.decodeDocument(submitDocument(generation: generation)))
        }
        for window in [0, -1, 9_007_199_254_740_992] {
            XCTAssertThrowsError(try AgentsMapDirectSend.Request.decodeDocument(submitDocument(window: window)))
        }
        for text in [" \n\t", String(repeating: "é", count: 4097)] {
            XCTAssertThrowsError(try AgentsMapDirectSend.Request.decodeDocument(submitDocument(text: text)))
        }
    }

    func testRejectsWrongVersionOversizeAndInvalidUTF8() throws {
        let raw = #"{"version":2,"op":"receipt","request_id":"\#(id)","app_epoch":"\#(id)"}"#
        XCTAssertThrowsError(try AgentsMapDirectSend.Request.decodeDocument(Data(raw.utf8))) { error in
            guard case AgentsMapDirectSend.ValidationError.unsupportedVersion = error else {
                return XCTFail("Expected unsupported version")
            }
        }
        XCTAssertThrowsError(try AgentsMapDirectSend.Request.decodeDocument(Data(repeating: 0x20, count: 16385)))
        XCTAssertThrowsError(try AgentsMapDirectSend.Request.decodeDocument(Data([0xFF])))
    }

    func testReceiptIncludesExplicitNullsAndRejectsUnexpectedReasonFields() throws {
        let receipt = AgentsMapDirectSend.Response.receipt(
            id: UUID(uuidString: id), status: .error, accepted: false, persisted: false, dispatched: false,
            transcriptItemID: nil, target: nil, reason: .init(.receiptUnavailable, acceptanceUnknown: true)
        )
        let data = try JSONEncoder().encode(receipt)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(object["target"] is NSNull)
        XCTAssertTrue(object["transcript_item_id"] is NSNull)
        XCTAssertEqual(try JSONDecoder().decode(AgentsMapDirectSend.Response.self, from: data), receipt)

        var invalid = object
        invalid["reason"] = ["code": "receipt_unavailable", "acceptance_unknown": true, "text": "unexpected"]
        let invalidData = try JSONSerialization.data(withJSONObject: invalid)
        XCTAssertThrowsError(try JSONDecoder().decode(AgentsMapDirectSend.Response.self, from: invalidData))
    }

    func testGenericArgumentsAreAppOnlyAndDoNotMixChannels() {
        for (flags, expected) in [
            (["--external-client-send"], true),
            (["--backend", "app", "--external-client-send"], true),
            (["--external-client-send", "--backend", "app"], true),
            (["--external-client-send", "--agents-map-send"], false),
            (["--backend", "headless", "--external-client-send"], false),
            (["--launch-app", "--external-client-send"], false)
        ] {
            guard case let .externalClientSend(valid) = parseCLIMode(arguments: ["rpce-cli"] + flags) else {
                return XCTFail("Expected generic mode")
            }
            XCTAssertEqual(valid, expected)
        }
    }

    func testGenericFieldsAreStrictAndLegacyKeysStayFrozen() throws {
        let legacy = try submitDocument()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        object["message"] = object.removeValue(forKey: "text")
        object["client_label"] = String(repeating: "é", count: 64)
        object["context"] = String(repeating: "é", count: 1024)
        let data = try JSONSerialization.data(withJSONObject: object)
        let request = try ExternalClientSend.Request.decodeDocument(data)
        guard case let .submit(_, _, message, label, context) = request else { return XCTFail("Expected submit") }
        XCTAssertEqual(message, "hello")
        XCTAssertEqual(label?.utf8.count, 128)
        XCTAssertEqual(context?.utf8.count, 2048)
        XCTAssertEqual(try ExternalClientSend.Request.decodeDocument(JSONEncoder().encode(request)), request)
        XCTAssertThrowsError(try AgentsMapDirectSend.Request.decodeDocument(data))
        XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(legacy))
        for value in [NSNull(), "", " ", "a\nb", "a\tb", "a\u{0085}b", "a\u{202E}b", String(repeating: "é", count: 65)] as [Any] {
            var invalid = object
            invalid["client_label"] = value
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(JSONSerialization.data(withJSONObject: invalid)))
        }
        for value in [NSNull(), " ", "a\u{0}b", "a\u{FFFF}b", String(repeating: "é", count: 1025)] as [Any] {
            var invalid = object
            invalid["context"] = value
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(JSONSerialization.data(withJSONObject: invalid)))
        }
        object["message"] = String(repeating: "é", count: 4096)
        XCTAssertNoThrow(try ExternalClientSend.Request.decodeDocument(JSONSerialization.data(withJSONObject: object)))
        for value in [NSNull(), " \n\t", String(repeating: "é", count: 4097)] as [Any] {
            var invalid = object
            invalid["message"] = value
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(JSONSerialization.data(withJSONObject: invalid)))
        }
        object["text"] = "unexpected"
        XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(JSONSerialization.data(withJSONObject: object)))
        XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(Data(repeating: 0x20, count: 16385)))
    }

    func testGenericResolveAndReceiptDisallowExtraFieldsAndWrongVersion() throws {
        let resolve = #"{"version":1,"op":"resolve","target":{"session_id":"\#(id)"}}"#
        let receipt = #"{"version":1,"op":"receipt","request_id":"\#(id)","app_epoch":"\#(id)"}"#
        for document in [resolve, receipt] {
            XCTAssertNoThrow(try ExternalClientSend.Request.decodeDocument(Data(document.utf8)))
            for key in ["client_label", "context", "message", "text"] {
                let extra = String(document.dropLast()) + ",\"\(key)\":\"unexpected\"}"
                XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(Data(extra.utf8)))
            }
            let wrongVersion = document.replacingOccurrences(of: "\"version\":1", with: "\"version\":2")
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(Data(wrongVersion.utf8))) { error in
                guard case AgentsMapDirectSend.ValidationError.unsupportedVersion = error else { return XCTFail("Expected unsupported version") }
            }
        }
    }

    private func submitDocument(
        window: Int = 4, generation: String = String(UInt64.max), text: String = "hello"
    ) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "version": 1, "op": "submit", "request_id": id, "text": text,
            "target": [
                "window_id": window, "workspace_id": id, "tab_id": id, "session_id": id,
                "app_epoch": id, "persistent_binding_generation": id, "binding_transition_generation": generation
            ]
        ])
    }
}
