import Foundation
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import XCTest

final class CodexCommandExecutionReducerTests: XCTestCase {
    func testPureToolNamePIDExtractionAndOutputMerging() {
        XCTAssertEqual(CodexCommandExecutionReducer.normalizedExternalToolName("functions.exec_command"), "bash")
        XCTAssertEqual(CodexCommandExecutionReducer.normalizedExternalToolName("run_shell_command"), "bash")
        XCTAssertEqual(CodexCommandExecutionReducer.normalizedExternalToolName("local_shell"), "bash")
        XCTAssertNil(CodexCommandExecutionReducer.normalizedExternalToolName("   "))

        XCTAssertEqual(
            CodexCommandExecutionReducer.extractProcessIDFromArgsJSON(#"{"process_id": 4242, "cmd": "ls"}"#),
            "4242"
        )
        XCTAssertEqual(
            CodexCommandExecutionReducer.extractCommandFromArgsJSON(#"{"invocation": {"argv": ["swift", "test"]}}"#),
            "swift test"
        )

        XCTAssertEqual(CodexCommandExecutionReducer.canonicalProcessIDSet("4242"), ["4242", "session:4242"])
        XCTAssertTrue(CodexCommandExecutionReducer.processIDsMatch("4242", "session:4242"))
        XCTAssertFalse(CodexCommandExecutionReducer.processIDsMatch("4242", "9999"))

        let sigA = CodexCommandExecutionReducer.canonicalNativeToolFallbackSignature(
            toolName: "exec_command",
            argsJSON: #"{"b":2,"a":1}"#
        )
        let sigB = CodexCommandExecutionReducer.canonicalNativeToolFallbackSignature(
            toolName: "bash",
            argsJSON: #"{"a":1,"b":2}"#
        )
        XCTAssertEqual(sigA, sigB)

        let merged = CodexCommandExecutionReducer.mergeCommandRunningOutput(
            existing: "123456",
            incoming: "7890",
            maxCharacters: 6
        )
        XCTAssertEqual(merged, "567890")

        let id = UUID()
        let combined = CodexCommandExecutionReducer.mergeCommandRunningUpdates(
            .init(invocationID: nil, processID: "p1", appendedOutput: "abc", sealsAssistantBoundary: false),
            with: .init(invocationID: id, processID: nil, appendedOutput: "def", sealsAssistantBoundary: true),
            maxCharacters: 5
        )
        XCTAssertEqual(combined.invocationID, id)
        XCTAssertEqual(combined.processID, "p1")
        XCTAssertEqual(combined.appendedOutput, "bcdef")
        XCTAssertTrue(combined.sealsAssistantBoundary)
    }

    func testLateRunningOutputMergesIntoFailedTerminalJSONButNotSucceeded() throws {
        let failedJSON = #"{"type":"commandExecution","status":"failed","exitCode":1,"output":"err1\n"}"#
        let failedItem = AgentChatItem.toolResult(
            name: "bash",
            invocationID: UUID(),
            resultJSON: failedJSON,
            isError: true,
            sequenceIndex: 0
        )
        let failedMeta = BashToolResultParser.parseLivenessMetadata(raw: failedJSON)
        XCTAssertTrue(CodexCommandExecutionReducer.isTerminalBashTranscriptItem(failedItem, metadata: failedMeta))
        XCTAssertTrue(CodexCommandExecutionReducer.shouldRetainLateRunningOutputForTerminalBashResult(failedItem, metadata: failedMeta))

        let mergedJSON = try XCTUnwrap(
            CodexCommandExecutionReducer.commandExecutionTerminalResultJSONByMergingLateOutput(
                raw: failedJSON,
                appendedOutput: "err2\n"
            )
        )
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(mergedJSON.utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["aggregatedOutput"] as? String, "err1\nerr2\n")

        let succeededJSON = #"{"type":"commandExecution","status":"completed","exitCode":0,"output":"ok\n"}"#
        let succeededItem = AgentChatItem.toolResult(
            name: "bash",
            invocationID: UUID(),
            resultJSON: succeededJSON,
            isError: false,
            sequenceIndex: 1
        )
        let succeededMeta = BashToolResultParser.parseLivenessMetadata(raw: succeededJSON)
        XCTAssertTrue(CodexCommandExecutionReducer.isTerminalBashTranscriptItem(succeededItem, metadata: succeededMeta))
        XCTAssertFalse(CodexCommandExecutionReducer.shouldRetainLateRunningOutputForTerminalBashResult(succeededItem, metadata: succeededMeta))
    }

    @MainActor
    func testSessionLiveBashPromotionMaterializationCompletionAndRebuild() throws {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        session.selectedAgent = .codexExec
        let t0 = Date(timeIntervalSince1970: 1000)

        // PID-only start creates a running anchor; subsequent invocationID promotes it in place.
        let pidApply = session.applyLiveBashRunningUpdate(
            .init(invocationID: nil, processID: "pid-7", appendedOutput: "line1\n", sealsAssistantBoundary: false),
            observedAt: t0,
            canMaterializeRunningOutput: true
        )
        XCTAssertEqual(pidApply, .materializedTranscript)
        XCTAssertEqual(session.items.count, 1)
        let anchorID = session.items[0].id

        let invocationID = UUID()
        let promotedApply = session.applyLiveBashRunningUpdate(
            .init(invocationID: invocationID, processID: "pid-7", appendedOutput: "line2\n", sealsAssistantBoundary: false),
            observedAt: t0.addingTimeInterval(1),
            canMaterializeRunningOutput: true
        )
        XCTAssertEqual(promotedApply, .materializedTranscript)
        XCTAssertEqual(session.items.count, 1)
        XCTAssertEqual(session.items[0].id, anchorID)
        XCTAssertEqual(session.items[0].toolInvocationID, invocationID)

        // Steady-state running output updates live state without rewriting the transcript row.
        let steadyApply = session.applyLiveBashRunningUpdate(
            .init(invocationID: invocationID, processID: "pid-7", appendedOutput: "line3\n", sealsAssistantBoundary: false),
            observedAt: t0.addingTimeInterval(2),
            canMaterializeRunningOutput: true
        )
        XCTAssertEqual(steadyApply, .liveStateOnly)

        let lookup = try XCTUnwrap(
            session.existingBashExecutionLookup(invocationID: invocationID, processID: "pid-7", fallbackSignature: nil)
        )
        XCTAssertEqual(lookup.state.output, "line1\nline2\nline3\n")
        XCTAssertEqual(lookup.state.transcriptItemID, anchorID)

        // Rebuild recovers live state from running transcript items.
        session.clearBashLiveExecutions()
        XCTAssertNil(session.existingBashExecutionLookup(invocationID: invocationID, processID: "pid-7", fallbackSignature: nil))
        session.rebuildLiveBashExecutionState()

        // Completion updates the transcript row and removes the live tracking entry.
        let liveBeforeComplete = try XCTUnwrap(
            session.existingBashExecutionLookup(invocationID: invocationID, processID: nil, fallbackSignature: nil)?.state
        )
        XCTAssertEqual(liveBeforeComplete.transcriptItemID, anchorID)
        XCTAssertEqual(liveBeforeComplete.processID, "pid-7")
        XCTAssertTrue(liveBeforeComplete.isRunning)
        let committed = session.commitBashCompletion(
            liveBeforeComplete,
            invocationID: invocationID,
            argsJSON: #"{"cmd":"echo hi"}"#,
            resultJSON: #"{"type":"commandExecution","status":"completed","exitCode":0,"aggregatedOutput":"done\n"}"#,
            statusWord: "completed",
            isError: false
        )
        XCTAssertTrue(committed)
        XCTAssertNil(session.existingBashExecutionLookup(invocationID: invocationID, processID: "pid-7", fallbackSignature: nil))
        XCTAssertEqual(session.items[0].toolIsError, false)
        XCTAssertTrue(session.items[0].toolResultJSON?.contains("done") == true)
    }
}
