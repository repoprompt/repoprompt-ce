import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime

/// A single consumer takes ordered batches assembled off the main actor. The first
/// event wakes an idle consumer immediately. A busy consumer permits at most one
/// batch of read-ahead before the producer has to wait for space.
package enum AgentStreamEventCoalescer {
    package static let defaultMaxBatchSize = 64
    private static let maximumMergedBytes = 8192

    package static func batches<Event: Sendable>(
        of source: AsyncStream<Event>,
        maxBatchSize: Int = defaultMaxBatchSize,
        merge: (@Sendable (inout Event, Event) -> Bool)? = nil
    ) -> CoalescedEventBatches<Event> {
        CoalescedEventBatches(source: BatchSource(limit: maxBatchSize, merge: merge) { buffer in
            for await event in source {
                guard !Task.isCancelled else { break }
                await buffer.push(event)
            }
            await buffer.finish()
        })
    }

    package static func throwingBatches<Event: Sendable>(
        of source: AsyncThrowingStream<Event, Error>,
        maxBatchSize: Int = defaultMaxBatchSize,
        merge: @escaping @Sendable (inout Event, Event) -> Bool
    ) -> CoalescedThrowingEventBatches<Event> {
        CoalescedThrowingEventBatches(source: BatchSource(limit: maxBatchSize, merge: merge) { buffer in
            do {
                for try await event in source {
                    guard !Task.isCancelled else { break }
                    await buffer.push(event)
                }
                await buffer.finish()
            } catch {
                await buffer.finish(error)
            }
        })
    }

    /// Merges two consecutive plain `"content"` or `"reasoning"` `AIStreamResult` deltas when
    /// neither carries auxiliary lifecycle, usage, tool, session, compact, or diagnostic metadata.
    package static func mergeAIStreamResult(_ lhs: inout AIStreamResult, _ rhs: AIStreamResult) -> Bool {
        guard lhs.type == rhs.type,
              lhs.contentMessageID == rhs.contentMessageID,
              (lhs.text ?? lhs.reasoning ?? "").utf8.count <= maximumMergedBytes,
              (rhs.text ?? rhs.reasoning ?? "").utf8.count <= maximumMergedBytes - (lhs.text ?? lhs.reasoning ?? "").utf8.count,
              hasNoAuxiliaryMetadata(lhs),
              hasNoAuxiliaryMetadata(rhs)
        else {
            return false
        }

        switch lhs.type {
        case "content":
            guard lhs.reasoning == nil,
                  rhs.reasoning == nil,
                  let lhsText = lhs.text, !lhsText.isEmpty,
                  let rhsText = rhs.text, !rhsText.isEmpty
            else {
                return false
            }
            lhs = AIStreamResult(
                type: "content",
                text: lhsText + rhsText,
                contentMessageID: lhs.contentMessageID
            )
            return true

        case "reasoning":
            if let lhsReasoning = lhs.reasoning, let rhsReasoning = rhs.reasoning,
               lhs.text == nil, rhs.text == nil,
               !lhsReasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !rhsReasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                lhs = AIStreamResult(
                    type: "reasoning",
                    text: nil,
                    reasoning: lhsReasoning + rhsReasoning,
                    contentMessageID: lhs.contentMessageID
                )
                return true
            }
            if lhs.reasoning == nil, rhs.reasoning == nil,
               let lhsText = lhs.text, let rhsText = rhs.text,
               !lhsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !rhsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                lhs = AIStreamResult(
                    type: "reasoning",
                    text: lhsText + rhsText,
                    contentMessageID: lhs.contentMessageID
                )
                return true
            }
            return false

        default:
            return false
        }
    }

    package static func mergeNativeClaudeEvent(
        _ lhs: inout NativeAgentRuntimeEvent,
        _ rhs: NativeAgentRuntimeEvent
    ) -> Bool {
        guard case var .stream(lhsResult) = lhs,
              case let .stream(rhsResult) = rhs,
              mergeAIStreamResult(&lhsResult, rhsResult)
        else {
            return false
        }
        lhs = .stream(lhsResult)
        return true
    }

    package static func mergeNormalizedACPEvent(
        _ lhs: inout NormalizedAgentRuntimeEvent,
        _ rhs: NormalizedAgentRuntimeEvent
    ) -> Bool {
        guard case var .stream(lhsResult) = lhs,
              case let .stream(rhsResult) = rhs,
              mergeAIStreamResult(&lhsResult, rhsResult)
        else {
            return false
        }
        lhs = .stream(lhsResult)
        return true
    }

    private static func hasNoAuxiliaryMetadata(_ result: AIStreamResult) -> Bool {
        result.promptTokens == nil
            && result.completionTokens == nil
            && result.cacheReadTokens == nil
            && result.cacheCreationTokens == nil
            && result.cost == nil
            && result.toolName == nil
            && result.toolArgs == nil
            && result.toolOutput == nil
            && result.toolInvocationID == nil
            && result.claudeToolUseID == nil
            && result.toolResultJSON == nil
            && result.toolArgsJSON == nil
            && result.toolIsError == nil
            && result.providerSessionID == nil
            && result.stopReason == nil
            && result.modelContextWindow == nil
            && result.contextUsedTokens == nil
            && result.nativeCompactInputID == nil
            && result.claudeCompactEvidence == nil
            && result.cleanupHandle == nil
            && result.streamEndDiagnostics == nil
    }
}

package struct CoalescedEventBatches<Event: Sendable>: AsyncSequence {
    package typealias Element = [Event]
    fileprivate let source: BatchSource<Event>

    package func makeAsyncIterator() -> Iterator {
        Iterator(reader: source.subscribe())
    }

    package struct Iterator: AsyncIteratorProtocol {
        fileprivate let reader: BatchReader<Event>?

        package mutating func next() async -> [Event]? {
            guard let reader else { return nil }
            switch await reader.next() {
            case let .batch(events): return events
            case .finished: return nil
            case .failure: preconditionFailure("A non-throwing source cannot fail")
            }
        }
    }
}

package struct CoalescedThrowingEventBatches<Event: Sendable>: AsyncSequence {
    package typealias Element = [Event]
    fileprivate let source: BatchSource<Event>

    package func makeAsyncIterator() -> Iterator {
        Iterator(reader: source.subscribe())
    }

    package struct Iterator: AsyncIteratorProtocol {
        fileprivate let reader: BatchReader<Event>?

        package mutating func next() async throws -> [Event]? {
            guard let reader else { return nil }
            switch await reader.next() {
            case let .batch(events): return events
            case .finished: return nil
            case let .failure(error): throw error
            }
        }
    }
}

private struct BatchSource<Event: Sendable> {
    private let subscribed = OSAllocatedUnfairLock(initialState: false)
    let limit: Int
    let merge: (@Sendable (inout Event, Event) -> Bool)?
    let pump: @Sendable (BatchBuffer<Event>) async -> Void

    func subscribe() -> BatchReader<Event>? {
        // A second iterator must never steal events or replace a suspended reader.
        let first = subscribed.withLock { claimed in
            guard !claimed else { return false }
            claimed = true
            return true
        }
        guard first else { return nil }
        let buffer = BatchBuffer<Event>(limit: max(1, limit), merge: merge)
        return BatchReader(buffer: buffer, pump: pump)
    }
}

private final class BatchReader<Event: Sendable>: Sendable {
    private let buffer: BatchBuffer<Event>
    private let producer: Task<Void, Never>

    init(buffer: BatchBuffer<Event>, pump: @escaping @Sendable (BatchBuffer<Event>) async -> Void) {
        self.buffer = buffer
        // Only the iterator retains the reader. Never capture it in the task it owns.
        producer = Task.detached(priority: .userInitiated) { await pump(buffer) }
    }

    deinit { cancel() }

    func next() async -> BatchBuffer<Event>.Outcome {
        await withTaskCancellationHandler {
            let result = await buffer.next()
            return Task.isCancelled ? .finished : result
        } onCancel: {
            self.cancel()
        }
    }

    private func cancel() {
        producer.cancel()
        Task { [buffer] in await buffer.cancel() }
    }
}

private actor BatchBuffer<Event: Sendable> {
    enum Outcome {
        case batch([Event])
        case finished
        case failure(Error)
    }

    private let limit: Int
    private let merge: (@Sendable (inout Event, Event) -> Bool)?
    private var events: [Event] = []
    private var received = 0
    private var reader: CheckedContinuation<Outcome, Never>?
    private var space: CheckedContinuation<Void, Never>?
    private var terminal: Outcome?

    init(limit: Int, merge: (@Sendable (inout Event, Event) -> Bool)?) {
        self.limit = limit
        self.merge = merge
    }

    func push(_ event: Event) async {
        guard terminal == nil, !Task.isCancelled else { return }
        if let reader {
            self.reader = nil
            reader.resume(returning: .batch([event]))
            return
        }
        // Even a merged delta consumes one slot in the read-ahead budget.
        if events.isEmpty || merge?(&events[events.count - 1], event) != true {
            events.append(event)
        }
        received += 1
        if received == limit {
            await withCheckedContinuation { space = $0 }
        }
    }

    func next() async -> Outcome {
        guard !Task.isCancelled, reader == nil else { return .finished }
        if !events.isEmpty {
            let batch = events
            events = []
            received = 0
            space?.resume()
            space = nil
            return .batch(batch)
        }
        if let terminal {
            self.terminal = .finished
            return terminal
        }
        return await withCheckedContinuation { reader = $0 }
    }

    func finish(_ error: Error? = nil) {
        guard terminal == nil else { return }
        let result: Outcome = error.map(Outcome.failure) ?? .finished
        if let reader {
            self.reader = nil
            terminal = .finished
            reader.resume(returning: result)
        } else {
            // The last partial batch must be observed before a provider error.
            terminal = result
        }
    }

    func cancel() {
        events = []
        terminal = .finished
        reader?.resume(returning: .finished)
        reader = nil
        space?.resume()
        space = nil
    }
}
