import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import XCTest

final class AgentStreamEventCoalescerTests: XCTestCase {
    private enum SampleError: Error, Equatable {
        case boom
    }

    func testCoalescesBurstDeltasOffMainActorWhileConsumerIsBusy() async {
        let sawOffMainMerge = OSAllocatedUnfairLock(initialState: false)
        let (boundarySignal, boundaryContinuation) = AsyncStream<Void>.makeStream()
        let (upstream, continuation) = AsyncStream<CodexNativeSessionController.Event>.makeStream()

        let coalesced = AgentStreamEventCoalescer.batches(
            of: upstream,
            isCoalescable: AgentStreamEventCoalescer.isCoalescableCodexEvent,
            merge: { lhs, rhs in
                if !Thread.isMainThread {
                    sawOffMainMerge.withLock { $0 = true }
                }
                let merged = AgentStreamEventCoalescer.mergeCodexEvent(&lhs, rhs)
                if case .turnCompleted = rhs {
                    boundaryContinuation.yield()
                    boundaryContinuation.finish()
                }
                return merged
            }
        )

        var iterator = coalesced.makeAsyncIterator()

        // First delta wakes the idle consumer immediately with zero delay.
        continuation.yield(.assistantDelta("start:"))
        let firstBatch = await iterator.next()
        guard let firstBatch, firstBatch.count == 1,
              case let .assistantDelta(firstText) = firstBatch[0]
        else {
            return XCTFail("Expected initial assistantDelta batch")
        }
        XCTAssertEqual(firstText, "start:")

        // While the consumer is not awaiting next(), flood 100 consecutive deltas followed by
        // a structural turnCompleted event. All 100 deltas must coalesce off-MainActor into one.
        let expectedTokens = (0 ..< 100).map { "t\($0) " }
        for token in expectedTokens {
            continuation.yield(.assistantDelta(token))
        }
        continuation.yield(.turnCompleted(turnID: "turn-1", status: .completed))
        continuation.finish()

        // Wait deterministically until the detached producer has merged all 100 deltas and
        // reached the structural boundary (while holding the channel lock until append completes).
        var signalIterator = boundarySignal.makeAsyncIterator()
        _ = await signalIterator.next()

        var collected: [CodexNativeSessionController.Event] = []
        var batchCount = 0
        while let batch = await iterator.next() {
            batchCount += 1
            collected.append(contentsOf: batch)
        }

        XCTAssertTrue(sawOffMainMerge.withLock { $0 }, "Expected merge to execute off the main thread")
        XCTAssertEqual(batchCount, 1, "Expected entire buffered burst to arrive in one batch")
        XCTAssertEqual(collected.count, 2, "Expected 1 merged assistantDelta + 1 turnCompleted")

        guard case let .assistantDelta(mergedText) = collected[0] else {
            return XCTFail("Expected merged assistantDelta first")
        }
        XCTAssertEqual(mergedText, expectedTokens.joined())

        guard case let .turnCompleted(turnID, status, _) = collected[1] else {
            return XCTFail("Expected turnCompleted second")
        }
        XCTAssertEqual(turnID, "turn-1")
        XCTAssertEqual(status, .completed)
    }

    func testCodexMergeRespectsScopeReasoningIdentityAndLeadingWhitespace() {
        let scopeA = CodexItemScope(turnID: "u1", itemID: "i1")
        let scopeB = CodexItemScope(turnID: "u1", itemID: "i2")

        // Same canonical scope merges; different scopes do not.
        var canonical = CodexNativeSessionController.Event.canonicalAssistantDelta(text: "Hello", scope: scopeA)
        XCTAssertTrue(AgentStreamEventCoalescer.mergeCodexEvent(&canonical, .canonicalAssistantDelta(text: " ", scope: scopeA)))
        XCTAssertTrue(AgentStreamEventCoalescer.mergeCodexEvent(&canonical, .canonicalAssistantDelta(text: "world", scope: scopeA)))
        XCTAssertFalse(AgentStreamEventCoalescer.mergeCodexEvent(&canonical, .canonicalAssistantDelta(text: "!", scope: scopeB)))
        if case let .canonicalAssistantDelta(text, scope) = canonical {
            XCTAssertEqual(text, "Hello world")
            XCTAssertEqual(scope, scopeA)
        } else {
            XCTFail("Expected canonicalAssistantDelta")
        }

        // Leading whitespace-only delta must not merge ahead of a displayable delta.
        var leadingWhitespace = CodexNativeSessionController.Event.assistantDelta("\n")
        XCTAssertFalse(AgentStreamEventCoalescer.mergeCodexEvent(&leadingWhitespace, .assistantDelta("Hello")))
        XCTAssertTrue(AgentStreamEventCoalescer.mergeCodexEvent(&leadingWhitespace, .assistantDelta("  ")))
        if case let .assistantDelta(text) = leadingWhitespace {
            XCTAssertEqual(text, "\n  ")
        } else {
            XCTFail("Expected assistantDelta")
        }

        // Keyed reasoning deltas merge only when all identity fields match.
        let r1 = CodexNativeSessionController.ReasoningDeltaPayload(
            text: "**Inspecting**",
            kind: .summary,
            itemID: "item-1",
            groupID: nil,
            index: 0,
            scope: scopeA
        )
        let r2 = CodexNativeSessionController.ReasoningDeltaPayload(
            text: "\nReading files",
            kind: .summary,
            itemID: "item-1",
            groupID: nil,
            index: 0,
            scope: scopeA
        )
        let rDifferentIndex = CodexNativeSessionController.ReasoningDeltaPayload(
            text: "other",
            kind: .summary,
            itemID: "item-1",
            groupID: nil,
            index: 1,
            scope: scopeA
        )
        let rUnkeyed = CodexNativeSessionController.ReasoningDeltaPayload(
            text: "orphan",
            kind: .summary,
            itemID: nil,
            groupID: nil,
            index: nil,
            scope: nil
        )
        var reasoningEvent = CodexNativeSessionController.Event.reasoningDelta(r1)
        XCTAssertTrue(AgentStreamEventCoalescer.mergeCodexEvent(&reasoningEvent, .reasoningDelta(r2)))
        XCTAssertFalse(AgentStreamEventCoalescer.mergeCodexEvent(&reasoningEvent, .reasoningDelta(rDifferentIndex)))
        if case let .reasoningDelta(merged) = reasoningEvent {
            XCTAssertEqual(merged.text, "**Inspecting**\nReading files")
        } else {
            XCTFail("Expected reasoningDelta")
        }

        var unkeyedEvent = CodexNativeSessionController.Event.reasoningDelta(rUnkeyed)
        XCTAssertFalse(AgentStreamEventCoalescer.mergeCodexEvent(&unkeyedEvent, .reasoningDelta(rUnkeyed)))
        XCTAssertFalse(AgentStreamEventCoalescer.isCoalescableCodexEvent(.reasoningDelta(rUnkeyed)))
    }

    func testAIStreamResultMergePreservesMetadataAndStructuralBoundaries() {
        var content = AIStreamResult(type: "content", text: "Hello", contentMessageID: "msg-1")
        XCTAssertTrue(AgentStreamEventCoalescer.mergeAIStreamResult(&content, AIStreamResult(type: "content", text: " world", contentMessageID: "msg-1")))
        XCTAssertEqual(content.text, "Hello world")

        // Different contentMessageID must not merge.
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&content, AIStreamResult(type: "content", text: "!", contentMessageID: "msg-2")))

        // Any auxiliary metadata prevents merging.
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&content, AIStreamResult(type: "content", text: "!", promptTokens: 10, contentMessageID: "msg-1")))
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&content, AIStreamResult(type: "content", text: "!", providerSessionID: "sess-1", contentMessageID: "msg-1")))
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&content, AIStreamResult(type: "content", text: "!", toolName: "read_file", contentMessageID: "msg-1")))

        var withCompact = AIStreamResult(type: "content", text: "part", contentMessageID: "msg-1")
        withCompact.nativeCompactInputID = UUID()
        XCTAssertFalse(AgentStreamEventCoalescer.isCoalescableAIStreamResult(withCompact))
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&content, withCompact))

        // Structural types are never coalescable or merged.
        var taskProgress = AIStreamResult(type: "task_progress", text: "step 1")
        XCTAssertFalse(AgentStreamEventCoalescer.isCoalescableAIStreamResult(taskProgress))
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&taskProgress, AIStreamResult(type: "task_progress", text: "step 2")))

        var finalContent = AIStreamResult(type: "final_content", text: "done")
        XCTAssertFalse(AgentStreamEventCoalescer.isCoalescableAIStreamResult(finalContent))
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&finalContent, AIStreamResult(type: "final_content", text: "done2")))

        // Plain reasoning deltas merge; whitespace-only deltas do not.
        var reasoning = AIStreamResult(type: "reasoning", text: nil, reasoning: "Checking ")
        XCTAssertTrue(AgentStreamEventCoalescer.mergeAIStreamResult(&reasoning, AIStreamResult(type: "reasoning", text: nil, reasoning: "types")))
        XCTAssertEqual(reasoning.reasoning, "Checking types")
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&reasoning, AIStreamResult(type: "reasoning", text: nil, reasoning: "   ")))
    }

    func testTimedWindowFlushesImmediatelyOnStructuralEvent() async {
        let (upstream, continuation) = AsyncStream<AIStreamResult>.makeStream()

        // Use a long 2-second window so a structural event proves immediate flush without waiting.
        let coalesced = AgentStreamEventCoalescer.batches(
            of: upstream,
            coalesceWindowNanoseconds: 2_000_000_000,
            isCoalescable: AgentStreamEventCoalescer.isCoalescableAIStreamResult,
            merge: AgentStreamEventCoalescer.mergeAIStreamResult
        )

        let start = ContinuousClock.now
        let nextTask = Task {
            var iterator = coalesced.makeAsyncIterator()
            return await iterator.next()
        }

        continuation.yield(AIStreamResult(type: "content", text: "A"))
        continuation.yield(AIStreamResult(type: "content", text: "B"))
        continuation.yield(AIStreamResult(type: "message_stop", text: nil))
        continuation.finish()

        let batch = await nextTask.value
        let elapsed = start.duration(to: .now)
        XCTAssertLessThan(elapsed, .milliseconds(500), "Structural message_stop event must bypass coalesce window")
        guard let batch, batch.count == 2 else {
            return XCTFail("Expected [merged content, message_stop], got \(String(describing: batch?.count))")
        }
        XCTAssertEqual(batch[0].type, "content")
        XCTAssertEqual(batch[0].text, "AB")
        XCTAssertEqual(batch[1].type, "message_stop")
    }

    func testThrowingBatchesDeliversBufferedEventsBeforePropagatingError() async {
        let (upstream, continuation) = AsyncThrowingStream<AIStreamResult, Error>.makeStream()

        let coalesced = AgentStreamEventCoalescer.throwingBatches(
            of: upstream,
            isCoalescable: AgentStreamEventCoalescer.isCoalescableAIStreamResult,
            merge: AgentStreamEventCoalescer.mergeAIStreamResult
        )

        continuation.yield(AIStreamResult(type: "content", text: "Hel"))
        continuation.yield(AIStreamResult(type: "content", text: "lo"))
        continuation.finish(throwing: SampleError.boom)

        var texts: [String] = []
        var caughtError: Error?
        do {
            for try await batch in coalesced {
                for item in batch {
                    if let text = item.text {
                        texts.append(text)
                    }
                }
            }
        } catch {
            caughtError = error
        }

        XCTAssertEqual(texts.joined(), "Hello")
        XCTAssertEqual(caughtError as? SampleError, .boom)
    }

    func testEarlyConsumerBreakCancelsUpstreamProducer() async {
        let (terminatedStream, terminatedContinuation) = AsyncStream<Void>.makeStream()
        let upstream = AsyncStream<NativeAgentRuntimeEvent> { continuation in
            continuation.onTermination = { _ in
                terminatedContinuation.yield()
                terminatedContinuation.finish()
            }
            continuation.yield(.stream(AIStreamResult(type: "content", text: "first")))
        }

        let coalesced = AgentStreamEventCoalescer.batches(
            of: upstream,
            isCoalescable: AgentStreamEventCoalescer.isCoalescableNativeClaudeEvent,
            merge: AgentStreamEventCoalescer.mergeNativeClaudeEvent
        )

        for await batch in coalesced {
            XCTAssertEqual(batch.count, 1)
            break
        }

        let didTerminate = await waitForSignal(terminatedStream)
        XCTAssertTrue(didTerminate, "Expected upstream AsyncStream to terminate on early consumer break")
    }

    func testEarlyThrowingConsumerBreakCancelsUpstreamProducer() async throws {
        let (terminatedStream, terminatedContinuation) = AsyncStream<Void>.makeStream()
        let upstream = AsyncThrowingStream<AIStreamResult, Error> { continuation in
            continuation.onTermination = { _ in
                terminatedContinuation.yield()
                terminatedContinuation.finish()
            }
            continuation.yield(AIStreamResult(type: "content", text: "first"))
        }

        let coalesced = AgentStreamEventCoalescer.throwingBatches(
            of: upstream,
            isCoalescable: AgentStreamEventCoalescer.isCoalescableAIStreamResult,
            merge: AgentStreamEventCoalescer.mergeAIStreamResult
        )

        for try await batch in coalesced {
            XCTAssertEqual(batch.count, 1)
            break
        }

        let didTerminate = await waitForSignal(terminatedStream)
        XCTAssertTrue(didTerminate, "Expected upstream AsyncThrowingStream to terminate on early consumer break")
    }

    private func waitForSignal(
        _ stream: AsyncStream<Void>,
        timeoutNanoseconds: UInt64 = 2_000_000_000
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}
