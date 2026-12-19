import Foundation
import RepoPromptCodexProvider
import XCTest

final class CodexRolloutSignalsTests: XCTestCase {
    func testSanitizerStripsANSIControlSequencesAndResolvesBackspacesAndCarriageReturns() {
        let raw = "\u{001B}[32mhello\u{001B}[0m\r\nprogress 10%\rprogress 100%\nabc\u{0008}d"
        XCTAssertEqual(CommandExecutionOutputSanitizer.sanitize(raw), "hello\nprogress 100%\nabd")
    }

    func testNormalizedExternalToolNameMapsShellAndPatchAliasesAndRejectsOversizedNames() {
        XCTAssertEqual(CodexRolloutSignals.normalizedExternalToolName("exec_command"), "bash")
        XCTAssertEqual(CodexRolloutSignals.normalizedExternalToolName("functions.local_shell"), "bash")
        XCTAssertEqual(CodexRolloutSignals.normalizedExternalToolName("file_change"), "apply_patch")
        XCTAssertNil(CodexRolloutSignals.normalizedExternalToolName(String(repeating: "a", count: 600)))
    }

    func testStableInvocationIDIsDeterministicForNonUUIDCallIDs() {
        let a = CodexRolloutSignals.stableInvocationID(from: "call_abc123")
        let b = CodexRolloutSignals.stableInvocationID(from: "call_abc123")
        let c = CodexRolloutSignals.stableInvocationID(from: "call_xyz789")
        XCTAssertNotNil(a)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
    }

    func testLoadPersistedCommandSignalsTracksRunningAndTerminalExecLifecycle() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-rollout-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let lines = [
            #"{"type":"response_item","payload":{"type":"function_call","call_id":"call_1","name":"exec_command","arguments":"{\"cmd\":\"sleep 10\"}"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call_1","output":"Process running with session ID 42\nOutput:\nstill working"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","call_id":"call_2","name":"wait_agent","arguments":"{}"}}"#
        ]
        try lines.joined(separator: "\n").write(to: tempURL, atomically: true, encoding: .utf8)

        let signals = CodexRolloutSignals.loadPersistedCommandSignals(fromRolloutPath: tempURL.path)
        XCTAssertTrue(signals.runningCallIDs.contains("call_1"))
        XCTAssertTrue(signals.runningProcessIDs.contains("42"))
        XCTAssertTrue(signals.runningProcessIDs.contains("session:42"))
        XCTAssertEqual(signals.outputByCallID["call_1"], "still working")
        XCTAssertEqual(
            CodexRolloutSignals.persistedOutstandingBlockingNativeToolCallNames(fromRolloutPath: tempURL.path),
            ["wait_agent"]
        )
    }

    func testMergeCommandExecutionCompletionPayloadPreservesExistingCommandAndOutputWhenIncomingOmitsThem() {
        let existing = #"{"type":"commandExecution","status":"running","command":"swift test","processId":"77","aggregatedOutput":"line 1"}"#
        let incoming = #"{"type":"commandExecution","status":"completed","exitCode":0}"#
        let merged = CodexRolloutSignals.mergeCommandExecutionCompletionPayload(
            existing: existing,
            incoming: incoming,
            argsJSON: nil
        )
        XCTAssertEqual(CodexRolloutSignals.commandExecutionProcessID(from: merged), "77")
        XCTAssertEqual(CodexRolloutSignals.commandExecutionOutputText(from: merged), "line 1")
        XCTAssertTrue(CodexRolloutSignals.commandExecutionResultIndicatesTerminal(raw: merged))
    }
}
