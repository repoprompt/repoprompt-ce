import Foundation
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import XCTest

final class CodexStreamReducerTests: XCTestCase {
    func testStreamTextReducerKeysTitlesAndAssistantReconciliation() {
        let withItemAndIndex = CodexNativeSessionController.ReasoningDeltaPayload(
            text: "x", kind: .summary, itemID: "rs_1", groupID: "summary:g", index: 2, scope: nil
        )
        XCTAssertEqual(CodexStreamTextReducer.reasoningAggregationKey(for: withItemAndIndex), "reasoning:rs_1:2")

        let withGroupPrefix = CodexNativeSessionController.ReasoningDeltaPayload(
            text: "x", kind: .text, itemID: nil, groupID: "summary:abc", index: nil, scope: nil
        )
        XCTAssertEqual(CodexStreamTextReducer.reasoningAggregationKey(for: withGroupPrefix), "reasoning:abc")

        XCTAssertTrue(CodexStreamTextReducer.hasPendingReasoningTitle("**Inspecting"))
        XCTAssertFalse(CodexStreamTextReducer.hasPendingReasoningTitle("**Inspecting**"))
        XCTAssertEqual(
            CodexStreamTextReducer.latestReasoningSummaryTitle(from: "**Inspecting files**\nDetails"),
            "Inspecting files"
        )
        XCTAssertTrue(CodexStreamTextReducer.shouldUseReasoningSummaryAsStatus("Inspecting files"))
        XCTAssertFalse(CodexStreamTextReducer.shouldUseReasoningSummaryAsStatus("Summary of edits"))

        // Title-only summary suppresses transcript row until body text arrives.
        let titleOnly = AgentCodexReasoningSegmentState(summaryMarkdown: "**Checking tests**")
        XCTAssertNil(CodexStreamTextReducer.renderedReasoningMarkdown(for: titleOnly))
        let withBody = AgentCodexReasoningSegmentState(summaryMarkdown: "**Checking tests**", bodyMarkdown: "Running suite")
        XCTAssertEqual(
            CodexStreamTextReducer.renderedReasoningMarkdown(for: withBody),
            "**Checking tests**\n\nRunning suite"
        )

        // Assistant text reconciliation preserves exact prefix or replaces diverged output.
        XCTAssertEqual(
            CodexStreamTextReducer.reconciledAssistantText(existing: "Hello", completed: "Hello world"),
            "Hello world"
        )
        XCTAssertEqual(
            CodexStreamTextReducer.reconciledAssistantText(existing: "Draft", completed: "Final"),
            "Final"
        )
    }

    @MainActor
    func testCodexAssistantDeltaFlushAndCompletionReconciliation() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let scope = CodexItemScope(turnID: "turn-1", itemID: "msg-1")

        session.pendingCodexAssistantScope = scope
        session.enqueueCodexAssistantText("Hello", at: session.codexAssistantRowIndex(scope: scope))
        XCTAssertTrue(session.flushPendingCodexAssistantDeltaState())
        XCTAssertEqual(session.items.count, 1)
        XCTAssertEqual(session.items[0].text, "Hello")
        XCTAssertTrue(session.items[0].isStreaming)
        XCTAssertEqual(session.codexAssistantRowIDByScope[scope], session.items[0].id)

        // Completion extends streamed prefix and clears isStreaming.
        XCTAssertTrue(session.reconcileCodexAssistantCompletion(.init(scope: scope, text: "Hello world")))
        XCTAssertEqual(session.items[0].text, "Hello world")
        XCTAssertFalse(session.items[0].isStreaming)
        XCTAssertFalse(session.reconcileCodexAssistantCompletion(.init(scope: scope, text: "Hello world")))

        // Non-displayable completion removes previously tracked row.
        XCTAssertTrue(session.reconcileCodexAssistantCompletion(.init(scope: scope, text: "   ")))
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertNil(session.codexAssistantRowIDByScope[scope])
    }

    @MainActor
    func testSharedFlushKeepsCodexRowAcrossUserInterjection() throws {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let scope = CodexItemScope(turnID: "turn-1", itemID: "msg-1")
        session.pendingCodexAssistantScope = scope
        session.enqueueCodexAssistantText("Answer", at: nil)
        let generation = session.assistantDeltaFlushGeneration
        session.flushPendingAssistantDelta(in: nil, presentation: AgentSessionPresentationRuntime())
        let rowID = try XCTUnwrap(session.items.first?.id)
        XCTAssertEqual(session.codexAssistantRowIDByScope[scope], rowID)
        XCTAssertEqual(session.assistantDeltaFlushGeneration, generation + 1)
        XCTAssertTrue(session.pendingAssistantDelta.isEmpty)

        session.appendItem(.user("Steer", sequenceIndex: session.nextSequenceIndex))
        XCTAssertTrue(session.reconcileCodexAssistantCompletion(.init(scope: scope, text: "Answer complete")))
        XCTAssertEqual(session.items.map(\.text), ["Answer complete", "Steer"])
        XCTAssertEqual(session.items.first?.id, rowID)
        XCTAssertEqual(session.items.first?.isStreaming, false)
    }

    @MainActor
    func testCompletionPreservesRowsReassignedByTranscriptObservers() {
        let scope = CodexItemScope(turnID: "turn-1", itemID: "msg-1")
        for retract in [false, true] {
            let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
            if retract {
                XCTAssertTrue(session.reconcileCodexAssistantCompletion(.init(scope: scope, text: "original")))
            }
            session.onSourceItemsChanged = { changed, _ in
                changed.onSourceItemsChanged = nil
                let replacement = AgentChatItem.assistant("replacement", sequenceIndex: changed.nextSequenceIndex)
                changed.mutateItemsBatch { $0 = [replacement] }
                changed.codexAssistantRowIDByScope[scope] = replacement.id
            }

            XCTAssertTrue(session.reconcileCodexAssistantCompletion(.init(scope: scope, text: retract ? "  " : "original")))
            XCTAssertEqual(session.items.map(\.text), ["replacement"])
            XCTAssertEqual(session.codexAssistantRowIDByScope[scope], session.items.first?.id)
            XCTAssertFalse(session.reconcileCodexAssistantCompletion(.init(scope: scope, text: "replacement")))
            XCTAssertEqual(session.items.map(\.text), ["replacement"])
        }
    }

    @MainActor
    func testCodexReasoningDeltaCompletionOrderingAndTransientReset() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let scope = CodexItemScope(turnID: "turn-1", itemID: "rs-1")

        // Streaming title-only summary sets status without inserting an empty thinking row.
        let titleDelta = session.applyCodexReasoningDelta(.init(
            text: "**Investigating runtime**",
            kind: .summary,
            itemID: "rs-1",
            groupID: nil,
            index: 1,
            scope: scope
        ))
        XCTAssertFalse(titleDelta.didUpdateTranscript)
        XCTAssertEqual(titleDelta.statusTitle, "Investigating runtime")
        XCTAssertTrue(session.items.isEmpty)

        // Streaming body text materializes row for index 1.
        let bodyDelta = session.applyCodexReasoningDelta(.init(
            text: "Tracing reducer state",
            kind: .text,
            itemID: "rs-1",
            groupID: nil,
            index: 1,
            scope: scope
        ))
        XCTAssertTrue(bodyDelta.didUpdateTranscript)
        XCTAssertEqual(session.items.count, 1)
        XCTAssertTrue(session.items[0].isStreaming)

        // Authoritative completion inserts index 0 BEFORE index 1 with monotonic sequence indices.
        let completion = session.reconcileCodexReasoningCompletion(.init(
            scope: scope,
            summary: ["**Reading files**", "**Investigating runtime**"],
            content: ["Opened reducer", "Tracing reducer state"]
        ))
        XCTAssertTrue(completion.didChange)
        XCTAssertEqual(completion.latestStatusTitle, "Investigating runtime")
        XCTAssertEqual(session.items.count, 2)
        XCTAssertEqual(session.items[0].text, "**Reading files**\n\nOpened reducer")
        XCTAssertEqual(session.items[1].text, "**Investigating runtime**\n\nTracing reducer state")
        XCTAssertLessThan(session.items[0].sequenceIndex, session.items[1].sequenceIndex)
        XCTAssertFalse(session.items[0].isStreaming)
        XCTAssertFalse(session.items[1].isStreaming)

        let assistantScope = CodexItemScope(turnID: "turn-1", itemID: "msg-1")
        session.pendingCodexAssistantScope = assistantScope
        session.applyCodexAssistantDelta("reply", scope: assistantScope)
        session.activeReasoningItemID = session.items.first?.id
        session.reasoningItemIDsByGroupID["group"] = session.activeReasoningItemID
        session.codexReasoningSegmentsByKey["group"] = .init(summaryMarkdown: "pending")
        XCTAssertNotNil(session.codexAssistantRowIDByScope[assistantScope])
        let transcript = session.items
        session.resetCodexStreamingTransientState()
        XCTAssertEqual(session.items, transcript)
        XCTAssertNil(session.activeReasoningItemID)
        XCTAssertTrue(session.reasoningItemIDsByGroupID.isEmpty)
        XCTAssertTrue(session.codexReasoningSegmentsByKey.isEmpty)
        XCTAssertTrue(session.codexAssistantRowIDByScope.isEmpty)
        XCTAssertNil(session.pendingCodexAssistantScope)
    }

    @MainActor
    func testApplyCodexReasoningDeltaNormalizesSummaryOncePerDelta() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var normalizeCallCount = 0
        let payload = CodexNativeSessionController.ReasoningDeltaPayload(
            text: "**Inspecting files**\nChecking reducer",
            kind: .summary,
            itemID: "reason-1",
            groupID: nil,
            index: 0,
            scope: nil
        )

        let result = session.applyCodexReasoningDelta(payload) { text in
            normalizeCallCount += 1
            return text
        }

        XCTAssertEqual(normalizeCallCount, 1, "Summary markdown must be normalized once per delta, not twice")
        XCTAssertEqual(result.statusTitle, "Inspecting files")
        XCTAssertTrue(result.didUpdateTranscript)
    }
}
