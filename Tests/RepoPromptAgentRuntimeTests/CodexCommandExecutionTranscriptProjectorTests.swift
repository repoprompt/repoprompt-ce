import Foundation
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import XCTest

final class CodexCommandExecutionTranscriptProjectorTests: XCTestCase {
    func testApplyCommandExecutionRunningUpdatePromotesToolCallAndAppendsOutput() {
        let invocationID = UUID()
        var items = [
            AgentChatItem(
                kind: .toolCall,
                text: "",
                toolName: "exec_command",
                toolInvocationID: invocationID,
                toolArgsJSON: #"{"cmd":"echo hi"}"#
            )
        ]

        let update = CodexCommandExecutionRunningUpdate(
            invocationID: invocationID,
            processID: "session:12",
            appendedOutput: "hi\n"
        )
        let applied = CodexCommandExecutionTranscriptProjector.applyCommandExecutionRunningUpdate(
            update,
            to: &items
        )
        XCTAssertTrue(applied)
        XCTAssertEqual(items[0].kind, .toolResult)
        XCTAssertEqual(items[0].toolIsError, false)
        XCTAssertEqual(CodexRolloutSignals.commandExecutionProcessID(from: items[0].toolResultJSON), "session:12")
        XCTAssertEqual(CodexRolloutSignals.commandExecutionOutputText(from: items[0].toolResultJSON), "hi\n")
    }

    func testApplyCommandExecutionRunningUpdateIgnoresAlreadyTerminalCommand() {
        let invocationID = UUID()
        var items = [
            AgentChatItem(
                kind: .toolResult,
                text: "",
                toolName: "bash",
                toolInvocationID: invocationID,
                toolResultJSON: #"{"type":"commandExecution","status":"completed","exitCode":0}"#,
                toolIsError: false
            )
        ]

        let update = CodexCommandExecutionRunningUpdate(
            invocationID: invocationID,
            processID: "session:12",
            appendedOutput: "late delta"
        )
        XCTAssertFalse(
            CodexCommandExecutionTranscriptProjector.applyCommandExecutionRunningUpdate(update, to: &items)
        )
    }

    func testReconcilePersistedCommandExecutionStatusesRecoversRunningBashFromRollout() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-reconcile-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let lines = [
            #"{"type":"response_item","payload":{"type":"function_call","call_id":"call_rec","name":"exec_command","arguments":"{\"cmd\":\"sleep 5\"}"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call_rec","output":"Process running with session ID 99\nOutput:\nrunning output"}}"#
        ]
        try lines.joined(separator: "\n").write(to: tempURL, atomically: true, encoding: .utf8)

        var items = [
            AgentChatItem(
                kind: .toolResult,
                text: "",
                toolName: "bash",
                toolResultJSON: #"{"type":"commandExecution","status":"failed","processId":"session:99","exitCode":-1}"#,
                toolIsError: true
            )
        ]

        let reconciled = CodexCommandExecutionTranscriptProjector.reconcilePersistedCommandExecutionStatuses(
            in: &items,
            rolloutPath: tempURL.path
        )
        XCTAssertTrue(reconciled)
        XCTAssertEqual(items[0].toolIsError, false)
        XCTAssertTrue(CodexRolloutSignals.commandExecutionResultIndicatesRunning(raw: items[0].toolResultJSON))
        XCTAssertEqual(CodexRolloutSignals.commandExecutionOutputText(from: items[0].toolResultJSON), "running output")
    }
}
