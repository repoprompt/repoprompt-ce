import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionStreamMutationsTests: XCTestCase {
    func testClaudeReasoningPreviewFormatterStripsDecorationAndStatusSuffix() {
        XCTAssertEqual(
            AgentClaudeReasoningPreviewFormatter.debugSnippet(" line 1\nline 2\r "),
            "line 1\\nline 2"
        )
        XCTAssertEqual(
            AgentClaudeReasoningPreviewFormatter.preview(from: "## **Inspecting runtime**"),
            "Inspecting runtime"
        )
        XCTAssertEqual(
            AgentClaudeReasoningPreviewFormatter.preview(from: "First line\n-   Checking   whitespace  "),
            "Checking whitespace"
        )
        XCTAssertNil(AgentClaudeReasoningPreviewFormatter.preview(from: "   \n  "))

        let longText = Array(repeating: "segment", count: 30).joined(separator: " ")
        let truncated = AgentClaudeReasoningPreviewFormatter.preview(from: longText)
        XCTAssertNotNil(truncated)
        XCTAssertTrue(truncated?.hasPrefix("…") == true)
        XCTAssertLessThanOrEqual(truncated?.count ?? Int.max, AgentClaudeReasoningPreviewFormatter.previewCharacterLimit)

        XCTAssertEqual(
            AgentClaudeReasoningPreviewFormatter.displayableStatusText("Working — Permission mode: bypassPermissions"),
            "Working"
        )
        XCTAssertNil(
            AgentClaudeReasoningPreviewFormatter.displayableStatusText("Permission mode: default")
        )
    }

    @MainActor
    func testEnqueueAndFlushAssistantDeltaCoalescesAndGuardsIncarnation() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        scope.replaceSessions([session.tabID: session])

        var flushNotifications: [(Int, UInt64)] = []
        let attachment = scope.presentation.attach(session, presenter: TestAgentSessionPresenter(
            assistantDelta: { _, revision, generation in
                flushNotifications.append((revision, generation))
            }
        ))
        defer { scope.presentation.detach(attachment) }

        var releaseFlush: CheckedContinuation<Void, Never>?
        scope.enqueueAssistantDelta("Hello", for: session) {
            await withCheckedContinuation { releaseFlush = $0 }
        }
        scope.enqueueAssistantDelta(" world", for: session) {
            XCTFail("Second coalesced delta must reuse the active flush task")
        }
        XCTAssertEqual(session.pendingAssistantDelta, "Hello world")
        XCTAssertTrue(session.items.isEmpty)

        await Task.yield()
        releaseFlush?.resume()
        if let task = session.assistantDeltaFlushTask {
            await task.value
        }

        XCTAssertEqual(session.pendingAssistantDelta, "")
        XCTAssertEqual(session.items.count, 1)
        XCTAssertEqual(session.items[0].text, "Hello world")
        XCTAssertTrue(session.items[0].isStreaming)
        XCTAssertEqual(flushNotifications.count, 1)
        XCTAssertEqual(flushNotifications[0].1, 1)

        // Removing the session from scope before flush fires discards the pending delta cleanly.
        var releaseRemoved: CheckedContinuation<Void, Never>?
        scope.enqueueAssistantDelta(" dropped", for: session) {
            await withCheckedContinuation { releaseRemoved = $0 }
        }
        await Task.yield()
        scope.replaceSessions([:])
        let removedTask = session.assistantDeltaFlushTask
        releaseRemoved?.resume()
        if let removedTask {
            await removedTask.value
        }
        XCTAssertEqual(session.pendingAssistantDelta, "")
        XCTAssertEqual(session.items[0].text, "Hello world")
    }

    @MainActor
    func testAssistantDeltaAndFinalContentSpanTrailingUserInterjectionsAndRespectOutputStart() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        XCTAssertFalse(session.applyAssistantDelta("   \n  "))
        XCTAssertTrue(session.items.isEmpty)

        XCTAssertTrue(session.applyAssistantDelta("Part 1"))
        session.appendItem(.user("Quick steer", sequenceIndex: session.nextSequenceIndex))
        XCTAssertTrue(session.applyAssistantDelta(" + Part 2"))
        XCTAssertEqual(session.items.count, 2)
        XCTAssertEqual(session.items[0].text, "Part 1 + Part 2")
        XCTAssertTrue(session.items[0].isStreaming)

        XCTAssertTrue(session.applyFinalAssistantContent("Authoritative final", outputStart: 0))
        XCTAssertEqual(session.items[0].text, "Authoritative final")
        XCTAssertFalse(session.items[0].isStreaming)

        // When outputStart excludes the previous turn's assistant row, final content appends a new row.
        let nextTurnStart = session.nextSequenceIndex
        session.appendItem(.system("Rate limit notice", sequenceIndex: nextTurnStart))
        XCTAssertTrue(session.applyFinalAssistantContent("Next turn reply", outputStart: nextTurnStart))
        XCTAssertEqual(session.items.count, 4)
        XCTAssertEqual(session.items.last?.text, "Next turn reply")
        XCTAssertFalse(session.items.last?.isStreaming ?? true)
    }

    @MainActor
    func testToolResultCorrelationAndPendingToolFinalization() {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        scope.replaceSessions([session.tabID: session])

        let priorInvocation = UUID()
        session.appendItem(.toolCall(name: "read_file", invocationID: priorInvocation, argsJSON: "{}", sequenceIndex: 0))
        let currentTurnStart = session.nextSequenceIndex
        session.appendItem(.toolCall(name: "read_file", invocationID: nil, argsJSON: "{\"path\":\"a.swift\"}", sequenceIndex: currentTurnStart))
        let pendingOther = UUID()
        session.appendItem(.toolCall(name: "grep", invocationID: pendingOther, argsJSON: "{}", sequenceIndex: session.nextSequenceIndex))

        // First-seen invocationID matches the nil-ID call in the current turn, never the prior turn.
        let arrivingID = UUID()
        session.applyToolResultPayload(
            name: "read_file",
            invocationID: arrivingID,
            argsJSON: nil,
            outputJSON: "{\"ok\":true}",
            isError: false,
            outputStart: currentTurnStart
        )
        XCTAssertEqual(session.items[0].kind, .toolCall)
        XCTAssertEqual(session.items[1].kind, .toolResult)
        XCTAssertEqual(session.items[1].toolInvocationID, arrivingID)
        XCTAssertEqual(session.items[1].toolResultJSON, "{\"ok\":true}")

        var derivedChangedCount = 0
        let attachment = scope.presentation.attach(session, presenter: TestAgentSessionPresenter(
            derivedTranscript: { _ in derivedChangedCount += 1 }
        ))
        defer { scope.presentation.detach(attachment) }

        let finalized = scope.finalizePendingToolCalls(
            in: session,
            terminalState: .cancelled,
            includeExplicitRepoPromptToolCalls: true
        )
        XCTAssertEqual(finalized, 2)
        XCTAssertEqual(derivedChangedCount, 1)
    }

    @MainActor
    func testReasoningSegmentsFinalizeAndTransportStatusRespectsReasoningLock() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        session.applyReasoningDelta("Step 1", groupID: "g1")
        session.applyReasoningDelta(" -> Step 2", groupID: "g1")
        session.applyReasoningDelta("Group 2", groupID: "g2")
        session.applyReasoningDelta(" + tail", groupID: nil)
        XCTAssertEqual(session.items.count, 2)
        XCTAssertEqual(session.items[0].text, "Step 1 -> Step 2")
        XCTAssertEqual(session.items[1].text, "Group 2 + tail")
        XCTAssertTrue(session.items[0].isStreaming)
        XCTAssertTrue(session.items[1].isStreaming)

        session.endActiveReasoningSegment()
        XCTAssertFalse(session.items[0].isStreaming)
        XCTAssertFalse(session.items[1].isStreaming)

        XCTAssertTrue(session.setRunningStatus("Thinking…", source: .reasoning))
        XCTAssertFalse(session.setTransportRunningStatus("Running tool", allowOverrideReasoning: false))
        XCTAssertEqual(session.runningStatusText, "Thinking…")
        XCTAssertTrue(session.setTransportRunningStatus("Auth required", allowOverrideReasoning: true))
        XCTAssertEqual(session.runningStatusText, "Auth required")
        XCTAssertEqual(session.runningStatusSource, .transport)
    }
}
