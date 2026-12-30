import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime

/// Off-`@MainActor` coalescing ingress for provider event streams.
///
/// A detached producer task drains the upstream provider stream on the cooperative thread pool and
/// merges consecutive compatible text/reasoning deltas in-place whenever the downstream consumer
/// (typically `@MainActor`) is busy or within an optional burst coalescing window. Structural,
/// tool, approval, usage, and terminal events are never merged and preserve exact arrival order.
package enum AgentStreamEventCoalescer {
    package static let defaultMaxBatchSize = 64

    /// Wraps a non-throwing `AsyncStream` in an off-`@MainActor` coalescing batch sequence.
    ///
    /// - Parameters:
    ///   - source: Upstream provider event stream.
    ///   - maxBatchSize: Upper bound on distinct events queued before forcing an immediate flush.
    ///   - coalesceWindowNanoseconds: Optional burst window (in nanoseconds) to hold a coalescable
    ///     delta while waiting for adjacent mergeable deltas. `0` delivers immediately whenever the
    ///     consumer is idle and coalesces only while the consumer is busy (zero added idle latency).
    ///   - isCoalescable: Returns `true` for delta events eligible to wait inside
    ///     `coalesceWindowNanoseconds`; returning `false` forces an immediate flush on arrival.
    ///   - merge: Pure merge predicate combining `rhs` into `lhs` in place and returning `true` when
    ///     merged. Must preserve downstream transcript and metadata semantics identically.
    package static func batches<Event>(
        of source: AsyncStream<Event>,
        maxBatchSize: Int = defaultMaxBatchSize,
        coalesceWindowNanoseconds: UInt64 = 0,
        isCoalescable: @escaping @Sendable (Event) -> Bool = { _ in true },
        merge: @escaping @Sendable (inout Event, Event) -> Bool
    ) -> CoalescedEventBatches<Event> {
        let channel = CoalescingBatchChannel<Event>(
            maxBatchSize: max(1, maxBatchSize),
            coalesceWindowNanoseconds: coalesceWindowNanoseconds,
            isCoalescable: isCoalescable,
            merge: merge
        )
        let boxedSource = UncheckedSendableBox(value: source)
        let producer = Task.detached(priority: .userInitiated) {
            for await event in boxedSource.value {
                if Task.isCancelled { break }
                channel.push(event)
            }
            channel.finish(error: nil)
        }
        channel.setProducerTask(producer)
        return CoalescedEventBatches(channel: channel)
    }

    /// Wraps a throwing `AsyncThrowingStream` in an off-`@MainActor` coalescing batch sequence.
    package static func throwingBatches<Event>(
        of source: AsyncThrowingStream<Event, Error>,
        maxBatchSize: Int = defaultMaxBatchSize,
        coalesceWindowNanoseconds: UInt64 = 0,
        isCoalescable: @escaping @Sendable (Event) -> Bool = { _ in true },
        merge: @escaping @Sendable (inout Event, Event) -> Bool
    ) -> CoalescedThrowingEventBatches<Event> {
        let channel = CoalescingBatchChannel<Event>(
            maxBatchSize: max(1, maxBatchSize),
            coalesceWindowNanoseconds: coalesceWindowNanoseconds,
            isCoalescable: isCoalescable,
            merge: merge
        )
        let boxedSource = UncheckedSendableBox(value: source)
        let producer = Task.detached(priority: .userInitiated) {
            do {
                for try await event in boxedSource.value {
                    if Task.isCancelled { break }
                    channel.push(event)
                }
                channel.finish(error: nil)
            } catch {
                channel.finish(error: error)
            }
        }
        channel.setProducerTask(producer)
        return CoalescedThrowingEventBatches(channel: channel)
    }

    // MARK: - Provider Merge Rules

    /// Returns `true` only for plain text/reasoning delta results carrying no auxiliary metadata.
    package static func isCoalescableAIStreamResult(_ result: AIStreamResult) -> Bool {
        guard hasNoAuxiliaryMetadata(result) else { return false }
        switch result.type {
        case "content":
            guard let text = result.text, !text.isEmpty, result.reasoning == nil else {
                return false
            }
            return true
        case "reasoning":
            let payload = result.reasoning ?? result.text
            guard let payload, !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            return true
        default:
            return false
        }
    }

    /// Merges two consecutive plain `"content"` or `"reasoning"` `AIStreamResult` deltas when
    /// neither carries auxiliary lifecycle, usage, tool, session, compact, or diagnostic metadata.
    package static func mergeAIStreamResult(_ lhs: inout AIStreamResult, _ rhs: AIStreamResult) -> Bool {
        guard lhs.type == rhs.type,
              lhs.contentMessageID == rhs.contentMessageID,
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

    package static func isCoalescableCodexEvent(_ event: CodexNativeSessionController.Event) -> Bool {
        switch event {
        case .assistantDelta, .canonicalAssistantDelta:
            true
        case let .reasoningDelta(payload):
            !payload.text.isEmpty && CodexStreamTextReducer.reasoningAggregationKey(for: payload) != nil
        default:
            false
        }
    }

    /// Merges consecutive Codex assistant or keyed reasoning deltas with identical scope/identity.
    package static func mergeCodexEvent(
        _ lhs: inout CodexNativeSessionController.Event,
        _ rhs: CodexNativeSessionController.Event
    ) -> Bool {
        switch (lhs, rhs) {
        case let (.assistantDelta(lhsText), .assistantDelta(rhsText)):
            guard canMergeCodexAssistantText(lhsText, rhsText) else { return false }
            lhs = .assistantDelta(lhsText + rhsText)
            return true

        case let (.canonicalAssistantDelta(lhsText, lhsScope), .canonicalAssistantDelta(rhsText, rhsScope)):
            guard lhsScope == rhsScope, canMergeCodexAssistantText(lhsText, rhsText) else {
                return false
            }
            lhs = .canonicalAssistantDelta(text: lhsText + rhsText, scope: lhsScope)
            return true

        case let (.reasoningDelta(lhsPayload), .reasoningDelta(rhsPayload)):
            guard !lhsPayload.text.isEmpty,
                  !rhsPayload.text.isEmpty,
                  lhsPayload.kind == rhsPayload.kind,
                  lhsPayload.itemID == rhsPayload.itemID,
                  lhsPayload.groupID == rhsPayload.groupID,
                  lhsPayload.index == rhsPayload.index,
                  lhsPayload.scope == rhsPayload.scope,
                  CodexStreamTextReducer.reasoningAggregationKey(for: lhsPayload) != nil
            else {
                return false
            }
            lhs = .reasoningDelta(
                CodexNativeSessionController.ReasoningDeltaPayload(
                    text: lhsPayload.text + rhsPayload.text,
                    kind: lhsPayload.kind,
                    itemID: lhsPayload.itemID,
                    groupID: lhsPayload.groupID,
                    index: lhsPayload.index,
                    scope: lhsPayload.scope
                )
            )
            return true

        default:
            return false
        }
    }

    package static func isCoalescableNativeClaudeEvent(_ event: NativeAgentRuntimeEvent) -> Bool {
        guard case let .stream(result) = event else { return false }
        return isCoalescableAIStreamResult(result)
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

    package static func isCoalescableNormalizedACPEvent(_ event: NormalizedAgentRuntimeEvent) -> Bool {
        guard case let .stream(result) = event else { return false }
        return isCoalescableAIStreamResult(result)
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

    // MARK: - Helpers

    /// Preserves leading whitespace-only drop semantics when no assistant row exists yet:
    /// a non-displayable delta must not be merged ahead of a displayable delta.
    private static func canMergeCodexAssistantText(_ lhs: String, _ rhs: String) -> Bool {
        AgentDisplayableText.hasDisplayableBody(lhs) || !AgentDisplayableText.hasDisplayableBody(rhs)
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

/// Non-throwing coalesced batch `AsyncSequence` that deterministically cancels its off-`@MainActor`
/// producer task when the iterator finishes, breaks early, or is cancelled.
package struct CoalescedEventBatches<Event>: AsyncSequence, @unchecked Sendable {
    package typealias Element = [Event]

    fileprivate let channel: CoalescingBatchChannel<Event>

    package func makeAsyncIterator() -> Iterator {
        Iterator(channel: channel)
    }

    package final class Iterator: AsyncIteratorProtocol {
        private let channel: CoalescingBatchChannel<Event>

        fileprivate init(channel: CoalescingBatchChannel<Event>) {
            self.channel = channel
        }

        deinit {
            channel.cancel()
        }

        package func next() async -> [Event]? {
            switch await channel.next() {
            case let .batch(batch):
                batch
            case .finished, .failed:
                nil
            }
        }
    }
}

/// Throwing coalesced batch `AsyncSequence` that deterministically cancels its off-`@MainActor`
/// producer task when the iterator finishes, throws, breaks early, or is cancelled.
package struct CoalescedThrowingEventBatches<Event>: AsyncSequence, @unchecked Sendable {
    package typealias Element = [Event]

    fileprivate let channel: CoalescingBatchChannel<Event>

    package func makeAsyncIterator() -> Iterator {
        Iterator(channel: channel)
    }

    package final class Iterator: AsyncIteratorProtocol {
        private let channel: CoalescingBatchChannel<Event>

        fileprivate init(channel: CoalescingBatchChannel<Event>) {
            self.channel = channel
        }

        deinit {
            channel.cancel()
        }

        package func next() async throws -> [Event]? {
            switch await channel.next() {
            case let .batch(batch):
                return batch
            case .finished:
                return nil
            case let .failed(error):
                throw error
            }
        }
    }
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

private final class CoalescingBatchChannel<Event>: @unchecked Sendable {
    enum NextOutcome: @unchecked Sendable {
        case batch([Event])
        case finished
        case failed(Error)
    }

    private struct State {
        var buffer: [Event] = []
        var waiter: CheckedContinuation<NextOutcome, Never>?
        var flushTask: Task<Void, Never>?
        var flushPending = false
        var flushGeneration: UInt64 = 0
        var isFinished = false
        var terminalError: Error?
        var isCancelled = false
        var producerTask: Task<Void, Never>?
    }

    private enum PushAction {
        case none
        case resume(CheckedContinuation<NextOutcome, Never>, [Event], cancelFlush: Task<Void, Never>?)
        case scheduleFlush(generation: UInt64)
    }

    private enum SuspendAction {
        case resumeImmediately(NextOutcome, cancelFlush: Task<Void, Never>?)
        case scheduleFlush(generation: UInt64)
        case wait
    }

    private let maxBatchSize: Int
    private let coalesceWindowNanoseconds: UInt64
    private let isCoalescable: @Sendable (Event) -> Bool
    private let merge: @Sendable (inout Event, Event) -> Bool
    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    init(
        maxBatchSize: Int,
        coalesceWindowNanoseconds: UInt64,
        isCoalescable: @escaping @Sendable (Event) -> Bool,
        merge: @escaping @Sendable (inout Event, Event) -> Bool
    ) {
        self.maxBatchSize = maxBatchSize
        self.coalesceWindowNanoseconds = coalesceWindowNanoseconds
        self.isCoalescable = isCoalescable
        self.merge = merge
    }

    func setProducerTask(_ task: Task<Void, Never>) {
        let shouldCancel = lock.withLockUnchecked { state -> Bool in
            if state.isCancelled {
                return true
            }
            state.producerTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func push(_ event: Event) {
        let action = lock.withLockUnchecked { state -> PushAction in
            guard !state.isCancelled, !state.isFinished else { return .none }

            if !state.buffer.isEmpty, merge(&state.buffer[state.buffer.count - 1], event) {
                return .none
            }

            state.buffer.append(event)

            guard let waiter = state.waiter else {
                return .none
            }

            let shouldFlushImmediately = coalesceWindowNanoseconds == 0
                || !isCoalescable(event)
                || state.buffer.count >= maxBatchSize

            if shouldFlushImmediately {
                state.waiter = nil
                state.flushPending = false
                state.flushGeneration &+= 1
                let cancelFlush = state.flushTask
                state.flushTask = nil
                let batch = state.buffer
                state.buffer.removeAll(keepingCapacity: true)
                return .resume(waiter, batch, cancelFlush: cancelFlush)
            }

            if !state.flushPending {
                state.flushPending = true
                state.flushGeneration &+= 1
                return .scheduleFlush(generation: state.flushGeneration)
            }

            return .none
        }

        switch action {
        case .none:
            break
        case let .resume(waiter, batch, cancelFlush):
            cancelFlush?.cancel()
            waiter.resume(returning: .batch(batch))
        case let .scheduleFlush(generation):
            scheduleFlushTimer(generation: generation)
        }
    }

    func finish(error: Error?) {
        let pending = lock.withLockUnchecked { state -> (CheckedContinuation<NextOutcome, Never>?, NextOutcome?, Task<Void, Never>?) in
            guard !state.isFinished else { return (nil, nil, nil) }
            state.isFinished = true
            state.terminalError = error
            state.flushPending = false
            state.flushGeneration &+= 1
            let cancelFlush = state.flushTask
            state.flushTask = nil

            guard let waiter = state.waiter else {
                return (nil, nil, cancelFlush)
            }
            state.waiter = nil

            if !state.buffer.isEmpty {
                let batch = state.buffer
                state.buffer.removeAll(keepingCapacity: false)
                return (waiter, .batch(batch), cancelFlush)
            }
            if let terminalError = state.terminalError {
                state.terminalError = nil
                return (waiter, .failed(terminalError), cancelFlush)
            }
            return (waiter, .finished, cancelFlush)
        }

        pending.2?.cancel()
        if let waiter = pending.0, let outcome = pending.1 {
            waiter.resume(returning: outcome)
        }
    }

    func cancel() {
        let cleanup = lock.withLockUnchecked { state -> (CheckedContinuation<NextOutcome, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
            guard !state.isCancelled else { return (nil, nil, nil) }
            state.isCancelled = true
            state.buffer.removeAll(keepingCapacity: false)
            state.terminalError = nil
            state.flushPending = false
            state.flushGeneration &+= 1
            let waiter = state.waiter
            state.waiter = nil
            let flushTask = state.flushTask
            state.flushTask = nil
            let producerTask = state.producerTask
            state.producerTask = nil
            return (waiter, flushTask, producerTask)
        }

        cleanup.1?.cancel()
        cleanup.2?.cancel()
        cleanup.0?.resume(returning: .finished)
    }

    func next() async -> NextOutcome {
        if Task.isCancelled {
            cancel()
            return .finished
        }

        return await withTaskCancellationHandler {
            let fastPath = lock.withLockUnchecked { state -> (NextOutcome?, Task<Void, Never>?) in
                if state.isCancelled {
                    return (.finished, nil)
                }
                if !state.buffer.isEmpty {
                    state.flushPending = false
                    state.flushGeneration &+= 1
                    let cancelFlush = state.flushTask
                    state.flushTask = nil
                    let batch = state.buffer
                    state.buffer.removeAll(keepingCapacity: true)
                    return (.batch(batch), cancelFlush)
                }
                if state.isFinished {
                    if let error = state.terminalError {
                        state.terminalError = nil
                        return (.failed(error), nil)
                    }
                    return (.finished, nil)
                }
                return (nil, nil)
            }
            fastPath.1?.cancel()
            if let outcome = fastPath.0 {
                return outcome
            }

            return await withCheckedContinuation { continuation in
                let action = lock.withLockUnchecked { state -> SuspendAction in
                    if state.isCancelled {
                        return .resumeImmediately(.finished, cancelFlush: nil)
                    }
                    if !state.buffer.isEmpty {
                        let shouldFlushImmediately = coalesceWindowNanoseconds == 0
                            || state.isFinished
                            || state.buffer.count >= maxBatchSize
                            || !isCoalescable(state.buffer[state.buffer.count - 1])
                        if shouldFlushImmediately {
                            state.flushPending = false
                            state.flushGeneration &+= 1
                            let cancelFlush = state.flushTask
                            state.flushTask = nil
                            let batch = state.buffer
                            state.buffer.removeAll(keepingCapacity: true)
                            return .resumeImmediately(.batch(batch), cancelFlush: cancelFlush)
                        }
                        state.waiter = continuation
                        if !state.flushPending {
                            state.flushPending = true
                            state.flushGeneration &+= 1
                            return .scheduleFlush(generation: state.flushGeneration)
                        }
                        return .wait
                    }
                    if state.isFinished {
                        if let error = state.terminalError {
                            state.terminalError = nil
                            return .resumeImmediately(.failed(error), cancelFlush: nil)
                        }
                        return .resumeImmediately(.finished, cancelFlush: nil)
                    }
                    state.waiter = continuation
                    return .wait
                }

                switch action {
                case let .resumeImmediately(outcome, cancelFlush):
                    cancelFlush?.cancel()
                    continuation.resume(returning: outcome)
                case let .scheduleFlush(generation):
                    scheduleFlushTimer(generation: generation)
                case .wait:
                    break
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func scheduleFlushTimer(generation: UInt64) {
        let window = coalesceWindowNanoseconds
        let timer = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await Task.sleep(nanoseconds: window)
            } catch {
                return
            }
            self?.flushTimerFired(generation: generation)
        }
        let shouldCancel = lock.withLockUnchecked { state -> Bool in
            guard !state.isCancelled,
                  state.flushPending,
                  state.flushGeneration == generation
            else {
                return true
            }
            state.flushTask = timer
            return false
        }
        if shouldCancel {
            timer.cancel()
        }
    }

    private func flushTimerFired(generation: UInt64) {
        let pending = lock.withLockUnchecked { state -> (CheckedContinuation<NextOutcome, Never>?, [Event]?) in
            guard !state.isCancelled, state.flushGeneration == generation else {
                return (nil, nil)
            }
            state.flushPending = false
            state.flushTask = nil
            guard let waiter = state.waiter, !state.buffer.isEmpty else {
                return (nil, nil)
            }
            state.waiter = nil
            let batch = state.buffer
            state.buffer.removeAll(keepingCapacity: true)
            return (waiter, batch)
        }
        if let waiter = pending.0, let batch = pending.1 {
            waiter.resume(returning: .batch(batch))
        }
    }
}
