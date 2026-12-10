@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

final class AgentControlToolCardPresentationTests: XCTestCase {
    func testUltraReasoningEffortBuildsBadgeAndIsNotDuplicatedInSubtitle() throws {
        let presentation = try XCTUnwrap(AgentRunCardPresentation(resultObject: resultObject(reasoningEffort: "ultra")))

        XCTAssertEqual(presentation.reasoningBadge?.rawValue, "ultra")
        XCTAssertEqual(presentation.reasoningBadge?.displayLabel, "Ultra")
        XCTAssertFalse(presentation.subtitle?.contains("reasoning ultra") == true, presentation.subtitle ?? "")
        XCTAssertTrue(presentation.subtitle?.contains("gpt-5.6-sol-ultra") == true, presentation.subtitle ?? "")
    }

    func testRecognizedReasoningEffortBadgeNormalizesXHighAndMax() throws {
        let xhigh = try XCTUnwrap(AgentRunCardPresentation(resultObject: resultObject(reasoningEffort: "xhigh")))
        XCTAssertEqual(xhigh.reasoningBadge?.displayLabel, "XHigh")

        let max = try XCTUnwrap(AgentRunCardPresentation(resultObject: resultObject(reasoningEffort: "max")))
        XCTAssertEqual(max.reasoningBadge?.displayLabel, "Max")
    }

    func testUnknownReasoningEffortBadgeUsesReadableRawFallback() throws {
        let presentation = try XCTUnwrap(AgentRunCardPresentation(resultObject: resultObject(reasoningEffort: "provider_super")))

        XCTAssertEqual(presentation.reasoningBadge?.rawValue, "provider_super")
        XCTAssertEqual(presentation.reasoningBadge?.displayLabel, "Provider Super")
        XCTAssertFalse(presentation.subtitle?.contains("reasoning provider_super") == true, presentation.subtitle ?? "")
    }

    func testOmittedTimeoutRendersWaitDefaultLabel() {
        let subtitle = ToolCardRouter.callSubtitle(
            for: "agent_run",
            argsJSON: #"{"op":"wait","session_id":"11111111-1111-1111-1111-111111111111"}"#
        )
        XCTAssertEqual(subtitle, "wait • 11111111-1111-1111-1111-111111111111 • wait (default)", subtitle ?? "")
    }

    func testExplicitTimeoutRendersBoundedWaitLabel() {
        let subtitle = ToolCardRouter.callSubtitle(
            for: "agent_run",
            argsJSON: #"{"op":"wait","session_id":"11111111-1111-1111-1111-111111111111","timeout":120}"#
        )
        XCTAssertEqual(subtitle, "wait • 11111111-1111-1111-1111-111111111111 • wait ≤2m", subtitle ?? "")
    }

    func testDetachRendersDetachLabel() {
        let subtitle = ToolCardRouter.callSubtitle(
            for: "agent_run",
            argsJSON: #"{"op":"start","detach":true,"message":"probe"}"#
        )
        XCTAssertEqual(subtitle, "start • detach")
    }

    func testReasoningEffortFallsBackToArgsWhenResultAgentObjectOmitsIt() throws {
        let args = try runArgs([
            "op": "start",
            "model": "gpt-5.6-sol-xhigh",
            "reasoning_effort": "xhigh"
        ])
        let presentation = try XCTUnwrap(AgentRunCardPresentation(
            resultObject: resultObject(reasoningEffort: nil),
            args: args
        ))

        XCTAssertEqual(presentation.reasoningBadge?.rawValue, "xhigh")
        XCTAssertEqual(presentation.reasoningBadge?.displayLabel, "XHigh")
        XCTAssertFalse(presentation.subtitle?.contains("reasoning xhigh") == true, presentation.subtitle ?? "")
    }

    private func resultObject(reasoningEffort: String?) -> [String: Any] {
        var agent: [String: Any] = [
            "id": "codex_exec",
            "name": "Codex",
            "model": "gpt-5.6-sol-ultra"
        ]
        if let reasoningEffort {
            agent["reasoning_effort"] = reasoningEffort
        }
        return [
            "status": "completed",
            "session": ["id": "11111111-1111-1111-1111-111111111111", "name": "Sub-agent"],
            "agent": agent,
            "assistant_text": "Done"
        ]
    }

    private func runArgs(_ object: [String: Any]) throws -> ToolArgsDTOs.AgentRunArgs {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ToolArgsDTOs.AgentRunArgs.self, from: data)
    }
}

final class AgentSessionLinkToolCardPresentationTests: XCTestCase {
    private let firstID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let secondID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    func testEveryTargetOperationShowsTheExplicitTargetBeforeAndAfterCompletion() throws {
        for op in ["wait", "send", "steer", "poll", "read", "respond", "stop", "compact", "snooze_auto_wake", "retire_lane", "set_model", "cancel_pending_send"] {
            let args = #"{"op":"\#(op)","session_id":"\#(firstID)"}"#
            for result in [nil, #"{"session_id":"\#(secondID)"}"#] {
                let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: result))
                XCTAssertEqual(presentation.jumpSessionID, firstID, op)
                XCTAssertEqual(presentation.subtitle(displayName: "Lane A"), "\(op) · Lane A", op)
                XCTAssertEqual(presentation.subtitle(), "\(op) · \(AgentMonitorSessionIDFormatter.short(firstID))", op)
            }
        }
    }

    func testSingleAndMultiTargetArraysAndExplicitCursors() throws {
        for op in ["poll", "wait"] {
            let single = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"\#(op)","session_ids":["\#(firstID)"]}"#))
            XCTAssertEqual(single.jumpSessionID, firstID)
            let multi = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"\#(op)","session_ids":["\#(firstID)","\#(secondID)"]}"#))
            XCTAssertNil(multi.jumpSessionID)
            XCTAssertEqual(multi.subtitle(displayName: "Lane A"), "\(op) · Lane A (+1)")
        }
        let singleCursor = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"wait","cursors":[{"session_id":"\#(firstID)","cursor":"w_opaque"}]}"#))
        XCTAssertEqual(singleCursor.jumpSessionID, firstID)
        let multiCursor = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"wait","cursors":[{"session_id":"\#(firstID)","cursor":"w_first"},{"session_id":"\#(secondID)","cursor":"w_second"}]}"#))
        XCTAssertNil(multiCursor.jumpSessionID)
        XCTAssertEqual(multiCursor.subtitle(displayName: "Lane A"), "wait · Lane A (+1)")
    }

    func testOpaqueCursorsNeverGuessTargetAndMultiTargetReceiptDoesNotCreateJump() throws {
        let single = #"{"op":"wait","cursors":["w_opaque"]}"#
        let running = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: single))
        XCTAssertNil(running.jumpSessionID)
        XCTAssertEqual(running.subtitle(), "wait")
        let receipt = #"{"result":"timeout","triggered_session_id":null,"targets":[{"session_id":"\#(firstID)","snapshot":{"session_id":"\#(firstID)"}}]}"#
        for result in [receipt, #"{"structuredContent":\#(receipt)}"#] {
            let completed = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: single, resultJSON: result))
            XCTAssertEqual(completed.jumpSessionID, firstID)
            XCTAssertEqual(completed.subtitle(displayName: "Lane A"), "wait · Lane A")
        }
        let multi = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"wait","cursors":["w_first","w_second"]}"#, resultJSON: receipt))
        XCTAssertNil(multi.jumpSessionID)
        XCTAssertEqual(multi.subtitle(), "wait · 2 lanes")

        for result in [
            #"{"result":"changed","triggered_session_id":"\#(firstID)","targets":[]}"#,
            #"{"result":"changed","targets":[{"session_id":"\#(firstID)"},{"session_id":"\#(secondID)"}]}"#,
            #"{"result":"changed","targets":[{"session_id":"\#(firstID)"}],"unavailable_session_ids":["\#(secondID)"]}"#,
            #"{"result":"changed","snapshot":{"session_id":"\#(firstID)"}}"#
        ] {
            XCTAssertNil(AgentSessionLinkCardPresentation.build(argsJSON: single, resultJSON: result)?.jumpSessionID, result)
        }
    }

    func testExplicitTargetsWithOpaqueWaitCursorsRetainTheirCardinality() throws {
        let singleReceipt = #"{"result":"changed","targets":[{"session_id":"\#(firstID)"}]}"#
        for args in [
            #"{"op":"wait","session_id":"\#(firstID)","cursors":["w_first"]}"#,
            #"{"op":"wait","session_ids":["\#(firstID)"],"cursors":["w_first"]}"#
        ] {
            for receipt in [nil, singleReceipt] {
                let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: receipt))
                XCTAssertEqual(presentation.targetCount, 1, args)
                XCTAssertEqual(presentation.jumpSessionID, firstID, args)
                XCTAssertEqual(presentation.subtitle(displayName: "Lane A"), "wait · Lane A", args)
            }
        }
        let multiReceipt = #"{"result":"changed","targets":[{"session_id":"\#(firstID)"},{"session_id":"\#(secondID)"}]}"#
        for args in [
            #"{"op":"wait","session_ids":["\#(firstID)","\#(secondID)"],"cursors":["w_first","w_second"]}"#,
            #"{"op":"wait","session_ids":["\#(firstID)","\#(secondID)"],"cursors":["w_second"]}"#,
            #"{"op":"wait","session_ids":["\#(firstID)","\#(secondID)"],"cursors":[{"session_id":"\#(firstID)","cursor":"w_first"},"w_second"]}"#
        ] {
            for receipt in [nil, multiReceipt] {
                let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: receipt))
                XCTAssertEqual(presentation.targetCount, 2, args)
                XCTAssertNil(presentation.jumpSessionID, args)
                XCTAssertEqual(presentation.subtitle(displayName: "Lane A"), "wait · Lane A (+1)", args)
            }
        }
    }

    func testConflictingSelectorsCannotProduceSingleTargetJump() throws {
        let result = #"{"session_id":"\#(firstID)"}"#
        for args in [
            #"{"op":"wait","session_id":"\#(firstID)","session_ids":["\#(secondID)"]}"#,
            #"{"op":"wait","session_id":"\#(firstID)","cursors":[" "]}"#,
            #"{"op":"wait","session_id":"\#(firstID)","cursors":[42]}"#,
            #"{"op":"wait","session_id":"\#(firstID)","cursors":[{"session_id":"\#(firstID)"}]}"#,
            #"{"op":"wait","session_id":"invalid","cursors":["w_first"]}"#,
            #"{"op":"wait","session_ids":[42],"cursors":["w_first"]}"#,
            #"{"op":"wait","session_ids":["\#(firstID)"],"cursors":[{"session_id":"\#(secondID)","cursor":"w_other"}]}"#,
            #"{"op":"wait","session_ids":[],"cursors":["w_first","w_second"]}"#,
            #"{"op":"wait","session_id":" ","cursors":["w_first","w_second"]}"#
        ] {
            for receipt in [nil, result] {
                let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: receipt))
                XCTAssertNil(presentation.jumpSessionID, args)
                XCTAssertEqual(presentation.targetCount, 2, args)
            }
        }
        let matching = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"WAIT","session_ids":["\#(firstID)"],"cursors":[{"session_id":"\#(firstID)","cursor":"w_first"}]}"#))
        XCTAssertEqual(matching.jumpSessionID, firstID)
        XCTAssertEqual(matching.subtitle(displayName: "Lane A"), "wait · Lane A")
        for args in [#"{"op":"wait"}"#, #"{"op":"poll","session_ids":[]}"#, #"{"op":"wait","session_ids":[],"cursors":["w_first"]}"#] {
            XCTAssertNil(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: result)?.jumpSessionID, args)
        }
    }

    func testCreateLaneUsesProposedNameThenReturnedIdentityAndSettledName() throws {
        let args = #"{"op":"CREATE_LANE","session_name":"Proposed"}"#
        let running = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args))
        XCTAssertNil(running.jumpSessionID)
        XCTAssertEqual(running.subtitle(), "create_lane · Proposed")
        let completed = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: args,
            resultJSON: #"{"structuredContent":{"result":"created","session_id":"\#(firstID)","session_name":"Actual"}}"#
        ))
        XCTAssertEqual(completed.jumpSessionID, firstID)
        XCTAssertEqual(completed.subtitle(), "create_lane · Actual")
        XCTAssertEqual(completed.subtitle(displayName: "Renamed"), "create_lane · Renamed")
        let rejected = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: #"{"session_id":"\#(firstID)"}"#, toolIsError: true))
        XCTAssertNil(rejected.jumpSessionID)
        let failedReceipt = #"{"status":"failed","session_id":"\#(firstID)"}"#
        for result in [failedReceipt, #"{"structuredContent":\#(failedReceipt)}"#] {
            XCTAssertNil(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: result)?.jumpSessionID)
        }
        let oldRead = AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"read"}"#, resultJSON: #"{"session_id":"\#(firstID)"}"#)
        XCTAssertEqual(oldRead?.jumpSessionID, firstID)
    }

    func testAttentionAndTargetlessOperations() throws {
        let attention = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"request_attention","observer_session_id":"\#(firstID)"}"#))
        XCTAssertEqual(attention.jumpSessionID, firstID)
        XCTAssertEqual(attention.subtitle(displayName: "Observer"), "request_attention · Observer")
        for op in ["request_attention", "list", "set_waiting_on", "future_op"] {
            let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"\#(op)","summary":"Working"}"#, resultJSON: #"{"session_id":"\#(firstID)"}"#))
            XCTAssertNil(presentation.jumpSessionID)
            XCTAssertEqual(presentation.subtitle(), op)
        }
    }

    func testMalformedOrMissingPayloadAndNameFallback() throws {
        for args in [nil, "not JSON", "[]", "{}", #"{"op":1}"#, #"{"op":" "}"#] {
            XCTAssertNil(AgentSessionLinkCardPresentation.build(argsJSON: args))
        }
        for args in [#"{"op":"wait","session_id":"invalid"}"#, #"{"op":"wait","session_ids":[42]}"#, #"{"op":"wait","cursors":[{}]}"#] {
            let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: "broken"))
            XCTAssertNil(presentation.jumpSessionID)
            XCTAssertEqual(presentation.subtitle(), "wait")
        }
        let single = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"read","session_id":"\#(firstID)"}"#))
        XCTAssertEqual(single.subtitle(displayName: "  "), "read · \(AgentMonitorSessionIDFormatter.short(firstID))")
        let nested = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"read"}"#, resultJSON: #"{"snapshot":{"session_id":"\#(firstID)"}}"#))
        XCTAssertNil(nested.jumpSessionID)
    }

    func testRouterRecognizesSessionLinkAndProducesCallSubtitle() {
        XCTAssertTrue(ToolCardRouter.knownResultTools.contains("agent_session_link"))
        let args = #"{"op":"wait","session_id":"\#(firstID)"}"#
        for tool in ["agent_session_link", "functions.agent_session_link"] {
            XCTAssertEqual(ToolCardRouter.callSubtitle(for: tool, argsJSON: args), "wait · \(AgentMonitorSessionIDFormatter.short(firstID))")
        }
        XCTAssertEqual(ToolCardRouter.callSubtitle(for: "agent_session_link", argsJSON: #"{"op":"list"}"#), "list")
        XCTAssertNil(ToolCardRouter.callSubtitle(for: "agent_session_link", argsJSON: "invalid"))
    }
}
