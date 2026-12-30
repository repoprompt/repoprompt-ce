import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionStreamMutationsTests: XCTestCase {
    @MainActor
    private final class Presenter: AgentSessionPresenter {
        var revisions: [Int] = []
        var generations: [UInt64] = []
        var derivedChanges = 0

        func assistantDelta(_: AgentTabSession, sourceItemsRevision: Int, flushGeneration: UInt64) {
            revisions.append(sourceItemsRevision)
            generations.append(flushGeneration)
        }

        func derivedTranscript(_: AgentTabSession) {
            derivedChanges += 1
        }
    }

    func testClaudeReasoningPreviewFormatterStripsDecorationAndStatusSuffix() {
        XCTAssertEqual(
            AgentClaudeReasoningPreviewFormatter.debugSnippet(" line 1\nline 2\r "),
            "line 1\\nline 2\\r"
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
    func testEnqueueAndFlushAssistantDeltaCoalescesAndGuardsIncarnation() async throws {
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        scope.installSession(session)
        let presenter = Presenter()
        let attachment = scope.presentation.attach(session, presenter: presenter)
        defer { scope.presentation.detach(attachment) }

        // Both enqueues and the task capture occur on the main actor before its first suspension.
        scope.enqueueAssistantDelta("Hello", for: session, delay: {})
        scope.enqueueAssistantDelta(" world", for: session, delay: { XCTFail("Unexpected second flush") })
        let first = try XCTUnwrap(session.assistantDeltaFlushTask)
        XCTAssertEqual(session.pendingAssistantDelta, "Hello world")
        XCTAssertTrue(session.items.isEmpty)
        await first.value
        XCTAssertEqual(session.pendingAssistantDelta, "")
        XCTAssertEqual(session.items.map(\.text), ["Hello world"])
        XCTAssertEqual(session.items.first?.isStreaming, true)
        XCTAssertEqual(presenter.revisions, [session.sourceItemsRevision])
        XCTAssertEqual(presenter.generations, [1])

        scope.enqueueAssistantDelta(" dropped", for: session, delay: {})
        let removed = try XCTUnwrap(session.assistantDeltaFlushTask)
        scope.removeSession(tabID: session.tabID)
        await removed.value
        XCTAssertEqual(session.pendingAssistantDelta, "")
        XCTAssertEqual(session.items.map(\.text), ["Hello world"])
        XCTAssertEqual(presenter.generations, [1])
    }

    @MainActor
    func testReinstalledObjectRejectsThePreviousBatchAndKeepsItsOwnDelta() async throws {
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        scope.installSession(session)
        scope.enqueueAssistantDelta("stale", for: session, delay: {})
        let previous = try XCTUnwrap(session.assistantDeltaFlushTask)
        scope.removeSession(tabID: session.tabID)
        scope.installSession(session)
        session.flushPendingAssistantDelta(in: scope, presentation: scope.presentation)
        XCTAssertTrue(session.items.isEmpty)
        scope.enqueueAssistantDelta("current", for: session, delay: {})
        let current = try XCTUnwrap(session.assistantDeltaFlushTask)
        XCTAssertEqual(session.pendingAssistantDelta, "current")
        await previous.value
        await current.value
        XCTAssertEqual(session.items.map(\.text), ["current"])
        XCTAssertEqual(session.assistantDeltaFlushGeneration, 1)
    }

    @MainActor
    func testSynchronousFlushDuringDelaySelectionDoesNotLeaveACompletedTaskInstalled() async throws {
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        scope.installSession(session)
        func selectDelay() -> @Sendable () async throws -> Void {
            session.flushPendingAssistantDelta(in: scope, presentation: scope.presentation)
            return { XCTFail("Synchronous delivery already finished this batch") }
        }

        scope.enqueueAssistantDelta("first", for: session, delay: selectDelay())
        XCTAssertNil(session.assistantDeltaFlushTask)
        scope.enqueueAssistantDelta(" second", for: session, delay: {})
        let task = try XCTUnwrap(session.assistantDeltaFlushTask)
        await task.value
        XCTAssertEqual(session.items.map(\.text), ["first second"])
        XCTAssertEqual(session.assistantDeltaFlushGeneration, 2)
    }

    @MainActor
    func testTerminalSealCannotReviveTextAfterReinstallationAndASecondRemoval() async throws {
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        scope.installSession(session)
        scope.enqueueAssistantDelta("stale", for: session, delay: {})
        let task = try XCTUnwrap(session.assistantDeltaFlushTask)
        scope.removeSession(tabID: session.tabID)
        scope.installSession(session)
        session.appendItem(.user("new question", sequenceIndex: session.nextSequenceIndex))
        scope.removeSession(tabID: session.tabID)
        session.flushPendingAssistantDelta(in: scope, presentation: scope.presentation)
        await task.value
        XCTAssertEqual(session.items.map(\.text), ["new question"])
        XCTAssertTrue(session.pendingAssistantDelta.isEmpty)
        XCTAssertEqual(session.assistantDeltaFlushGeneration, 0)
    }

    @MainActor
    func testTerminalSealCanFinishTheRemovedObjectWithoutWritingToItsReplacement() async throws {
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let replacement = AgentTabSession(tabID: session.tabID, reconcileContextWindow: { _ in })
        scope.installSession(session)
        scope.enqueueAssistantDelta("accepted", for: session, delay: {})
        let task = try XCTUnwrap(session.assistantDeltaFlushTask)
        scope.replaceSessions([replacement.tabID: replacement])
        session.flushPendingAssistantDelta(in: scope, presentation: scope.presentation)
        await task.value
        XCTAssertEqual(session.items.map(\.text), ["accepted"])
        XCTAssertTrue(replacement.items.isEmpty)
        XCTAssertTrue(session.pendingAssistantDelta.isEmpty)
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

        let other = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        XCTAssertTrue(other.applyFinalAssistantContent("Previous", outputStart: 0))
        let nextTurnStart = other.nextSequenceIndex
        other.appendItem(.system("Rate limit notice", sequenceIndex: nextTurnStart))
        XCTAssertTrue(other.applyFinalAssistantContent("Next turn reply", outputStart: nextTurnStart))
        XCTAssertEqual(other.items.map(\.text), ["Previous", "Rate limit notice", "Next turn reply"])
        XCTAssertEqual(other.items.last?.isStreaming, false)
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
            isError: nil,
            outputStart: currentTurnStart
        )
        XCTAssertEqual(session.items[0].kind, .toolCall)
        XCTAssertEqual(session.items[1].kind, .toolResult)
        XCTAssertEqual(session.items[1].toolInvocationID, arrivingID)
        XCTAssertEqual(session.items[1].toolResultJSON, "{\"ok\":true}")

        XCTAssertNil(session.items[1].toolIsError)
        let presenter = Presenter()
        let attachment = scope.presentation.attach(session, presenter: presenter)
        defer { scope.presentation.detach(attachment) }

        let finalized = session.finalizePendingToolCalls(
            terminalState: .cancelled,
            includeExplicitRepoPromptToolCalls: true,
            presentation: scope.presentation
        )
        XCTAssertEqual(finalized, 2)
        XCTAssertEqual(presenter.derivedChanges, 1)
    }

    @MainActor
    func testDetachedToolFinalizationUpdatesCanonicalHistoryWithoutDisplayWork() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        session.appendItem(.user("Check files", sequenceIndex: 0))
        session.appendItem(.toolCall(name: "read_file", invocationID: UUID(), argsJSON: "{}", sequenceIndex: 1))
        let finalized = session.finalizePendingToolCalls(
            terminalState: .cancelled,
            includeExplicitRepoPromptToolCalls: true,
            presentation: AgentSessionPresentationRuntime()
        )
        XCTAssertEqual(finalized, 1)
        XCTAssertEqual(session.items.last?.kind, .toolResult)
        XCTAssertFalse(session.transcript.turns.isEmpty)
        XCTAssertNil(session.displayProjectionSyncState)
        XCTAssertTrue(session.workingTranscriptProjection.workingRows.isEmpty)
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
