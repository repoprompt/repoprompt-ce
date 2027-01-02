import AppKit
import Foundation
import Observation
import os
@testable import RepoPromptApp
import RepoPromptDesignSystem
import SwiftUI
import XCTest

final class MessageBubbleActionPolicyTests: XCTestCase {
    func testOracleElapsedFooterRequiresCompletedExactFinalizedAssistant() {
        let replyID = UUID()
        let result = OracleMemberPresentation(status: .completed, elapsedSeconds: 0.25, assistantReplyID: replyID)
        let exact = AIChatMessage(id: replyID, content: "answer", isUser: false, isFinalized: true)
        XCTAssertEqual(result.completedElapsedSeconds(for: exact), 0.25)
        for message in [
            AIChatMessage(content: "answer", isUser: false, isFinalized: true),
            AIChatMessage(id: replyID, content: "answer", isUser: true, isFinalized: true),
            AIChatMessage(id: replyID, content: "answer", isUser: false, isFinalized: false)
        ] {
            XCTAssertNil(result.completedElapsedSeconds(for: message))
        }
        for status in [OracleMemberPresentation.Status.streaming, .settled, .failed, .cancelled, .unknown] {
            XCTAssertNil(
                OracleMemberPresentation(status: status, elapsedSeconds: 5, assistantReplyID: replyID)
                    .completedElapsedSeconds(for: exact)
            )
        }
        XCTAssertNil(OracleMemberPresentation(status: .completed, elapsedSeconds: 5).completedElapsedSeconds(for: exact))
        XCTAssertNil(OracleMemberPresentation(status: .completed, assistantReplyID: replyID).completedElapsedSeconds(for: exact))
    }

    func testOracleElapsedFooterFormatsOnlyKnownDurationsWithSpokenUnits() throws {
        let cases: [(Double, String, String)] = [
            (0.25, "0s", "0 seconds"), (1.9, "1s", "1 second"), (2, "2s", "2 seconds"),
            (60, "1m 00s", "1 minute, 0 seconds"), (61.8, "1m 01s", "1 minute, 1 second"),
            (62, "1m 02s", "1 minute, 2 seconds"), (121, "2m 01s", "2 minutes, 1 second")
        ]
        for (seconds, visible, spoken) in cases {
            let label = try XCTUnwrap(TokenUsagePresentation.elapsedText(seconds: seconds))
            XCTAssertEqual(label.visible, visible)
            XCTAssertEqual(label.spoken, "Elapsed \(spoken)")
        }
        let invalid: [Double?] = [nil, -1, .infinity, .nan, Double.greatestFiniteMagnitude]
        for value in invalid {
            XCTAssertNil(TokenUsagePresentation.elapsedText(seconds: value))
        }
    }

    func testTokenUsagePreservesCompletePartialAndUnavailableCounters() {
        let cases: [(Int?, Int?, String)] = [
            (12345, 1940, "Tokens: 12.35k in | 1.94k out"),
            (12345, nil, "Tokens: 12.35k in | unavailable out"),
            (nil, 1940, "Tokens: unavailable in | 1.94k out"),
            (nil, nil, "Usage unavailable"),
            (0, nil, "Tokens: 0 in | unavailable out"),
            (nil, 0, "Tokens: unavailable in | 0 out")
        ]
        for (input, output, expected) in cases {
            XCTAssertEqual(TokenUsagePresentation.text(inputTokens: input, outputTokens: output), expected)
        }
    }

    func testTokenUsageDistinguishesZeroAndSmallPositiveCounts() {
        let cases: [(Int, String)] = [
            (0, "0"), (1, "1"), (3, "3"), (4, "4"), (5, "5"),
            (999, "999"), (1000, "1.00k")
        ]
        for (tokens, expected) in cases {
            XCTAssertEqual(
                TokenUsagePresentation.text(inputTokens: tokens, outputTokens: tokens),
                "Tokens: \(expected) in | \(expected) out"
            )
        }
    }
}

@MainActor
final class MessageBubbleInvalidationTests: XCTestCase {
    private struct ObservingTranscript: View {
        let oracle: OracleViewModel
        let message: AIChatMessage
        let onProjection: () -> Void
        let onRender: (Bool) -> Void
        let drafts = MessageEditDrafts()

        var body: some View {
            let _ = onProjection()
            let _ = oracle.tokenDisplayText
            let debug = oracle.debugMode
            MessageBubble(
                message: message,
                viewModel: oracle,
                isLatestMessage: false,
                actionPolicy: .nonMutating,
                mutationSessionID: nil,
                isSessionStreaming: false,
                debugMode: debug,
                editDrafts: drafts,
                // Reuse the same probe across projections, just as a production row has stable inputs.
                onBodyEvaluatedForTesting: onRender
            )
            .equatable()
        }
    }

    private func makeComposition(_ windowID: Int) async -> WindowStateComposition {
        let composition = WindowStateCompositionFactory.make(
            windowID: windowID,
            sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        await composition.workspaceManager.awaitInitialized()
        return composition
    }

    func testOracleViewModelObjectWillChangeDoesNotInvalidateSettledMessageBubble() async {
        let composition = await makeComposition(-9412)
        defer { composition.workspaceManager.prepareForWindowClose() }
        let oracle = composition.oracleViewModel
        oracle.debugMode = true
        let settled = expectation(description: "Initial transition to the normal bubble completed")
        let projected = expectation(description: "Parent reprojected identical inputs")
        let changed = expectation(description: "Debug mode reached the message body")
        var waitingForProjection = false
        var renders: [Bool] = []
        let root = ObservingTranscript(
            oracle: oracle,
            message: AIChatMessage(content: "Settled assistant response.", isUser: false, isFinalized: true),
            onProjection: {
                if waitingForProjection {
                    waitingForProjection = false
                    projected.fulfill()
                }
            },
            onRender: { debug in
                if let previous = renders.last, previous != debug {
                    if debug { changed.fulfill() } else { settled.fulfill() }
                }
                renders.append(debug)
            }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: root)
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(renders.last, true)

        // SwiftUI can evaluate the first update after mounting without comparing the row.
        // Wait for a real input transition before counting unchanged projections.
        oracle.debugMode = false
        host.layoutSubtreeIfNeeded()
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertEqual(renders.last, false)
        let baseline = renders.count

        waitingForProjection = true
        for tick in 0 ..< 10 {
            oracle.setTokenDisplayText("tick-\(tick)")
        }
        host.layoutSubtreeIfNeeded()
        await fulfillment(of: [projected], timeout: 5)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(renders.count, baseline)

        oracle.debugMode = true
        host.layoutSubtreeIfNeeded()
        await fulfillment(of: [changed], timeout: 5)
        XCTAssertEqual(renders.last, true)
    }

    func testOracleViewModelObservationIsolatesUnrelatedPropertyMutations() async {
        let composition = await makeComposition(-9414)
        defer { composition.workspaceManager.prepareForWindowClose() }
        let oracle = composition.oracleViewModel
        let debugModeInvalidations = OSAllocatedUnfairLock(initialState: 0)

        withObservationTracking {
            _ = oracle.debugMode
        } onChange: {
            debugModeInvalidations.withLock { $0 += 1 }
        }

        oracle.setTokenDisplayText("42k tokens")
        oracle.inputText = "Draft message"
        XCTAssertEqual(debugModeInvalidations.withLock { $0 }, 0)

        oracle.debugMode.toggle()
        XCTAssertEqual(debugModeInvalidations.withLock { $0 }, 1)
    }

    func testMessageBubbleEquatableDetectsMeaningfulPropChanges() async {
        let composition = await makeComposition(-9413)
        defer { composition.workspaceManager.prepareForWindowClose() }
        let id = UUID()
        let owner = UUID()
        let drafts = MessageEditDrafts()
        func row(
            user: Bool = true, text: String = "Hello", reasoning: String = "",
            attachment: AIChatFileAttachment? = nil, streaming: Bool = false,
            debug: Bool = false, session: UUID? = nil
        ) -> MessageBubble {
            MessageBubble(
                message: AIChatMessage(
                    id: id, content: text, isUser: user, isFinalized: true,
                    reasoningContent: reasoning, fileAttachments: attachment.map { [$0] } ?? []
                ),
                viewModel: composition.oracleViewModel,
                isLatestMessage: false,
                actionPolicy: .standard,
                mutationSessionID: session,
                isSessionStreaming: streaming,
                debugMode: debug,
                editDrafts: drafts
            )
        }
        XCTAssertEqual(row(), row())
        XCTAssertNotEqual(row(), row(user: false))
        XCTAssertNotEqual(row(session: owner), row(streaming: true, session: owner))
        XCTAssertNotEqual(row(session: owner), row(session: UUID()))
        XCTAssertNotEqual(row(user: false), row(user: false, debug: true))
        XCTAssertNotEqual(row(), row(text: "Updated"))
        XCTAssertNotEqual(row(text: "\u{E9}"), row(text: "e\u{301}"))
        XCTAssertNotEqual(row(user: false, reasoning: "\u{E9}"), row(user: false, reasoning: "e\u{301}"))
        let original = AIChatFileAttachment(id: id, thumbnailData: Data([1]), fileName: "image.jpg")
        let replaced = AIChatFileAttachment(id: id, thumbnailData: Data([2]), fileName: "image.jpg")
        XCTAssertNotEqual(row(attachment: original), row(attachment: replaced))
        let value = MessageBubbleValue(message: row(text: "\u{E9}").message)
        XCTAssertEqual(value, MessageBubbleValue(message: row(text: "\u{E9}").message))
        XCTAssertNotEqual(value, MessageBubbleValue(message: row(text: "e\u{301}").message))
        XCTAssertNotEqual(
            MessageBubbleValue(message: row(attachment: original).message),
            MessageBubbleValue(message: row(attachment: replaced).message)
        )
    }

    func testRecycledMessageRowsRetainOnlyTheirOwnDraft() {
        let drafts = MessageEditDrafts()
        let original = UUID()
        let fork = UUID()
        let message = UUID()
        drafts[original, message] = "Unsent edit"
        XCTAssertNil(drafts[original, UUID()])
        XCTAssertNil(drafts[fork, message])
        drafts[fork, message] = ""
        drafts[nil, message] = "Read-only"
        XCTAssertNil(drafts[nil, message])
        XCTAssertEqual(drafts[original, message], "Unsent edit")
        XCTAssertEqual(drafts[fork, message], "")
        drafts[original, message] = nil
        XCTAssertNil(drafts[original, message])
        XCTAssertEqual(drafts[fork, message], "")
    }

    func testRefusedEditRetainsOriginalMessagesAndRouting() async {
        let composition = await makeComposition(-9415)
        defer { composition.workspaceManager.prepareForWindowClose() }
        let oracle = composition.oracleViewModel
        let session = ChatSession(name: "Closing")
        let question = AIChatMessage(content: "Original", isUser: true, isFinalized: true)
        let answer = AIChatMessage(content: "Answer", isUser: false, isFinalized: true)
        oracle.sessions = [session]
        oracle.currentSessionID = session.id
        oracle.withSessionMessages(session.id) { $0 = [question, answer] }
        oracle.sessionIDByMessageId[question.id] = session.id
        let admission = OracleHistoryAdmission.shared
        let scope = OracleHistoryAdmission.Scope.session(nil, session.id)
        XCTAssertTrue(admission.close(scope))
        defer { admission.reopen(scope) }

        let edited = await oracle.editAndResendMessage(messageId: question.id, newContent: "Replacement", in: session.id)
        XCTAssertFalse(edited)
        XCTAssertEqual(oracle.messagesSnapshot(for: session.id).map(\.content), ["Original", "Answer"])
        XCTAssertEqual(oracle.sessionIDByMessageId[question.id], session.id)
        XCTAssertNil(admission.activeTurn(for: session.id))
    }

    func testForksSharingMessageIDsCannotMutateTheWrongTranscript() async {
        let composition = await makeComposition(-9414)
        defer { composition.workspaceManager.prepareForWindowClose() }
        let oracle = composition.oracleViewModel
        let original = ChatSession(name: "Original", messages: [])
        let fork = ChatSession(name: "Fork", messages: [])
        let message = AIChatMessage(content: "Shared history", isUser: true, isFinalized: true)
        oracle.sessions = [original, fork]
        oracle.currentSessionID = fork.id
        oracle.withSessionMessages(original.id) { $0 = [message] }
        oracle.withSessionMessages(fork.id) { $0 = [message] }
        oracle.sessionIDByMessageId[message.id] = original.id

        let policy = ChatTranscriptActionPolicy.standard
        XCTAssertNil(policy.mutationSessionID(rendered: original.id, current: fork.id))
        XCTAssertNil(ChatTranscriptActionPolicy.nonMutating.mutationSessionID(rendered: fork.id, current: fork.id))
        XCTAssertEqual(policy.mutationSessionID(rendered: fork.id, current: fork.id), fork.id)

        // An already-enqueued action can outlive the active session.
        await oracle.removeMessage(message.id, from: original.id)
        let edited = await oracle.editAndResendMessage(messageId: message.id, newContent: "Stale edit", in: original.id)
        let forked = await oracle.forkChatSession(from: message.id, in: original.id)
        XCTAssertFalse(edited)
        XCTAssertNil(forked)
        XCTAssertEqual(oracle.messagesSnapshot(for: fork.id), [message])
        XCTAssertEqual(oracle.messagesSnapshot(for: original.id), [message])

        oracle.setSessionSwitchInProgressID(original.id)
        await oracle.removeMessage(message.id, from: fork.id)
        XCTAssertEqual(oracle.messagesSnapshot(for: fork.id), [message])
        oracle.setSessionSwitchInProgressID(nil)

        await oracle.removeMessage(message.id, from: fork.id)
        XCTAssertTrue(oracle.messagesSnapshot(for: fork.id).isEmpty)
        XCTAssertEqual(oracle.messagesSnapshot(for: original.id), [message])
        XCTAssertEqual(oracle.sessionIDByMessageId[message.id], original.id)
    }
}
