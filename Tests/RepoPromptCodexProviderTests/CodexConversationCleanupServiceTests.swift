import Foundation
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import XCTest

final class CodexConversationCleanupServiceTests: XCTestCase {
    func testArchiveUsesDirectConversationIDWithoutSummaryLookup() async {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var methods: [String] = []
            var threadIDs: [String] = []

            func record(method: String, threadID: String?) {
                lock.withLock {
                    methods.append(method)
                    if let threadID { threadIDs.append(threadID) }
                }
            }
        }

        let recorder = Recorder()
        let service = CodexConversationCleanupService(requestExecutor: { method, params, _ in
            recorder.record(method: method, threadID: params?["threadId"] as? String)
            return [:]
        })

        let outcome = await service.cleanup(
            ProviderConversationCleanupHandle(provider: "codex", conversationID: "  thr_123  ", rolloutPath: "/tmp/ignored.jsonl"),
            action: .archive
        )

        XCTAssertEqual(outcome, .succeeded(message: "Archived Codex conversation."))
        XCTAssertEqual(recorder.methods, [CodexConversationCleanupService.archiveThreadMethod])
        XCTAssertEqual(recorder.threadIDs, ["thr_123"])
    }

    func testDeleteResolvesThreadIDFromNestedConversationSummaryWhenConversationIDMissing() async {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var calls: [(String, String?)] = []

            func record(_ method: String, _ value: String?) {
                lock.withLock { calls.append((method, value)) }
            }
        }

        let recorder = Recorder()
        let service = CodexConversationCleanupService(requestExecutor: { method, params, _ in
            if method == CodexConversationCleanupService.conversationSummaryMethod {
                recorder.record(method, params?["rolloutPath"] as? String)
                return ["summary": ["conversationId": "thr_from_summary"]]
            }
            recorder.record(method, params?["threadId"] as? String)
            return [:]
        })

        let outcome = await service.cleanup(
            ProviderConversationCleanupHandle(provider: "codex", conversationID: nil, rolloutPath: "/tmp/rollout.jsonl"),
            action: .delete
        )

        XCTAssertEqual(outcome, .succeeded(message: "Deleted Codex conversation."))
        XCTAssertEqual(recorder.calls.map(\.0), [
            CodexConversationCleanupService.conversationSummaryMethod,
            CodexConversationCleanupService.deleteThreadMethod
        ])
        XCTAssertEqual(recorder.calls.map(\.1), ["/tmp/rollout.jsonl", "thr_from_summary"])
    }

    func testCleanupReturnsUnsupportedWhenNeitherConversationIDNorRolloutPathPresent() async {
        let service = CodexConversationCleanupService(requestExecutor: { _, _, _ in
            XCTFail("Executor must not be invoked without handle identifiers")
            return [:]
        })

        let outcome = await service.cleanup(
            ProviderConversationCleanupHandle(provider: "codex", conversationID: "  ", rolloutPath: nil),
            action: .archive
        )

        guard case .unsupported = outcome else {
            return XCTFail("Expected .unsupported, got \(outcome)")
        }
    }

    func testCleanupPropagatesCancellationOutcome() async {
        let service = CodexConversationCleanupService(requestExecutor: { _, _, _ in
            throw CancellationError()
        })

        let outcome = await service.cleanup(
            ProviderConversationCleanupHandle(provider: "codex", conversationID: "thr_cancel", rolloutPath: nil),
            action: .delete
        )

        guard case .cancelled = outcome else {
            return XCTFail("Expected .cancelled, got \(outcome)")
        }
    }

    func testValidatedThreadNameCollapsesWhitespaceAndFallsBack() {
        XCTAssertEqual(CodexNativeSessionController.validatedThreadName("  Fix\t\nbug   now "), "Fix bug now")
        XCTAssertEqual(CodexNativeSessionController.validatedThreadName("   \n\t "), "Agent Session")
    }

    func testComputerUseCompanionAutoApprovalRequiresArmedFullAccess() {
        XCTAssertTrue(
            CodexComputerUsePolicy.automaticallyApprovesCompanion(
                armed: true,
                approvalPolicy: .never,
                sandboxMode: .dangerFullAccess
            )
        )
        XCTAssertFalse(
            CodexComputerUsePolicy.automaticallyApprovesCompanion(
                armed: false,
                approvalPolicy: .never,
                sandboxMode: .dangerFullAccess
            )
        )
        XCTAssertFalse(
            CodexComputerUsePolicy.automaticallyApprovesCompanion(
                armed: true,
                approvalPolicy: .onRequest,
                sandboxMode: .dangerFullAccess
            )
        )
        XCTAssertFalse(
            CodexComputerUsePolicy.automaticallyApprovesCompanion(
                armed: true,
                approvalPolicy: .never,
                sandboxMode: .workspaceWrite
            )
        )
    }
}
