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

    @MainActor
    func testBusyConsumerBoundsRawReadAheadEvenWhenEveryDeltaMerges() async {
        let (signal, reachedLimit) = AsyncStream<Void>.makeStream()
        let pulled = OSAllocatedUnfairLock(initialState: 0)
        let text = AsyncStream<String>(unfolding: {
            let index = pulled.withLock { value in
                value += 1
                return value
            }
            return index <= 20 ? String(index) : nil
        })
        let batches = AgentStreamEventCoalescer.batches(of: text, maxBatchSize: 4) { accumulated, token in
            XCTAssertFalse(Thread.isMainThread)
            accumulated += token
            if token == "4" { reachedLimit.yield() }
            return true
        }
        var iterator = batches.makeAsyncIterator()
        // Hold the consumer until the fourth event actually reaches the merge.
        guard await Self.waitForSignal(signal) else { return XCTFail("Producer failed to fill the bounded batch") }
        XCTAssertEqual(pulled.withLock { $0 }, 4)
        let first = await iterator.next()
        XCTAssertEqual(first, ["1234"])
        var all = first ?? []
        while let batch = await iterator.next() {
            all += batch
        }
        XCTAssertEqual(all.joined(), (1 ... 20).map(String.init).joined())
    }

    func testCodexBatchingPreservesReducerSensitiveTokenBoundaries() async {
        let scope = CodexItemScope(turnID: "u1", itemID: "i1")
        let (stream, continuation) = AsyncStream<CodexNativeSessionController.Event>.makeStream()
        // Sentence normalization and summary parsing both depend on each input
        // boundary. The same scope and item are insufficient permission to join.
        for part in ["done.", "Next", "!"] {
            continuation.yield(.assistantDelta(part))
        }
        for part in ["\n", "done.", "Next"] {
            continuation.yield(.canonicalAssistantDelta(text: part, scope: scope))
        }
        for part in ["**Reviewing****Writing", "\nmore**"] {
            continuation.yield(.reasoningDelta(.init(
                text: part, kind: .summary, itemID: "i1", groupID: nil, index: 0, scope: scope
            )))
        }
        continuation.yield(.turnCompleted(turnID: "u1", status: .completed))
        continuation.finish()
        var received: [String] = []
        for await batch in AgentStreamEventCoalescer.batches(of: stream, maxBatchSize: 3) {
            XCTAssertLessThanOrEqual(batch.count, 3)
            for event in batch {
                switch event {
                case let .assistantDelta(text): received.append("legacy:" + text)
                case let .canonicalAssistantDelta(text, identity):
                    XCTAssertEqual(identity, scope)
                    received.append("canonical:" + text)
                case let .reasoningDelta(delta):
                    XCTAssertEqual(delta.scope, scope)
                    XCTAssertEqual(delta.index, 0)
                    received.append("summary:" + delta.text)
                case let .turnCompleted(id, _, _):
                    XCTAssertEqual(id, "u1")
                    received.append("end")
                default: XCTFail("Unexpected stream event")
                }
            }
        }
        XCTAssertEqual(received, [
            "legacy:done.", "legacy:Next", "legacy:!", "canonical:\n", "canonical:done.", "canonical:Next",
            "summary:**Reviewing****Writing", "summary:\nmore**", "end"
        ])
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
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&content, withCompact))

        // Structural types are never coalescable or merged.
        var taskProgress = AIStreamResult(type: "task_progress", text: "step 1")
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&taskProgress, AIStreamResult(type: "task_progress", text: "step 2")))

        var finalContent = AIStreamResult(type: "final_content", text: "done")
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&finalContent, AIStreamResult(type: "final_content", text: "done2")))

        // Plain reasoning deltas merge; whitespace-only deltas do not.
        var reasoning = AIStreamResult(type: "reasoning", text: nil, reasoning: "Checking ")
        XCTAssertTrue(AgentStreamEventCoalescer.mergeAIStreamResult(&reasoning, AIStreamResult(type: "reasoning", text: nil, reasoning: "types")))
        XCTAssertEqual(reasoning.reasoning, "Checking types")
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&reasoning, AIStreamResult(type: "reasoning", text: nil, reasoning: "   ")))
    }

    func testStructuralBurstIsOrderedBoundedAndHasOneConsumer() async {
        let (stream, input) = AsyncStream<Int>.makeStream()
        for index in 0 ..< 1000 {
            input.yield(index)
        }
        input.finish()
        let batches = AgentStreamEventCoalescer.batches(of: stream, maxBatchSize: 8)
        var first = batches.makeAsyncIterator()
        var second = batches.makeAsyncIterator()
        let duplicate = await second.next()
        XCTAssertNil(duplicate)
        var received: [Int] = []
        while let batch = await first.next() {
            XCTAssertTrue((1 ... 8).contains(batch.count))
            received += batch
        }
        XCTAssertEqual(received, Array(0 ..< 1000))
    }

    func testCancellationReleasesAnIdleUpstreamAndSuspendedConsumer() async {
        let (signal, terminated) = AsyncStream<Void>.makeStream()
        let (stream, input) = AsyncStream<Int>.makeStream()
        input.onTermination = { _ in terminated.yield() }
        let (started, ready) = AsyncStream<Void>.makeStream()
        let task = Task {
            var reader = AgentStreamEventCoalescer.batches(of: stream).makeAsyncIterator()
            let initial = await reader.next()
            ready.yield()
            let next = await reader.next()
            return (initial, next)
        }
        input.yield(7)
        guard await Self.waitForSignal(started) else {
            task.cancel()
            return XCTFail("The first event must wake an idle consumer with no timer")
        }
        task.cancel()
        let ended = await Self.waitForSignal(signal)
        XCTAssertTrue(ended)
        input.finish()
        let (first, second) = await task.value
        XCTAssertEqual(first, [7])
        XCTAssertNil(second)
    }

    func testLargeUnicodeDeltasStaySeparateWithoutDroppingBytes() {
        let text = String(repeating: "🌏", count: 2048)
        var content = AIStreamResult(type: "content", text: text)
        XCTAssertFalse(AgentStreamEventCoalescer.mergeAIStreamResult(&content, .init(type: "content", text: "!")))
        XCTAssertEqual(content.text, text)
    }

    func testThrowingBatchesDeliversBufferedEventsBeforePropagatingError() async {
        let (upstream, continuation) = AsyncThrowingStream<AIStreamResult, Error>.makeStream()

        let coalesced = AgentStreamEventCoalescer.throwingBatches(
            of: upstream,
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
            merge: AgentStreamEventCoalescer.mergeNativeClaudeEvent
        )

        for await batch in coalesced {
            XCTAssertEqual(batch.count, 1)
            break
        }

        let didTerminate = await Self.waitForSignal(terminatedStream)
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
            merge: AgentStreamEventCoalescer.mergeAIStreamResult
        )

        for try await batch in coalesced {
            XCTAssertEqual(batch.count, 1)
            break
        }

        let didTerminate = await Self.waitForSignal(terminatedStream)
        XCTAssertTrue(didTerminate, "Expected upstream AsyncThrowingStream to terminate on early consumer break")
    }

    private static func waitForSignal(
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
