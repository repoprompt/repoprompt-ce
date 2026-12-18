import Foundation
import os
import RepoPromptDomainRuntime

/// Immutable identity and attribution captured from the authorized link before routing.
package struct AgentSessionLinkStopRequest: Equatable {
    package let requestID: UUID
    package let linkID: UUID
    package let linkGeneration: UInt64
    package let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    package let observerDisplayName: String?

    package var attribution: AgentCrossSessionAttribution {
        AgentCrossSessionAttribution(
            sourceSessionID: observerEndpoint.sessionID,
            sourceName: observerDisplayName,
            linkID: linkID
        )
    }

    package init(
        requestID: UUID,
        linkID: UUID,
        linkGeneration: UInt64,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        observerDisplayName: String?
    ) {
        self.requestID = requestID
        self.linkID = linkID
        self.linkGeneration = linkGeneration
        self.observerEndpoint = observerEndpoint
        self.observerDisplayName = observerDisplayName
    }
}

package enum AgentSessionLinkStopTransactionOutcome: Equatable {
    /// Includes a retained no-op or a failure after cancellation admission.
    case settled(DomainAgentSessionLinkStopReceipt)
    /// No cancellation was admitted; the ledger reservation can be abandoned.
    case blocked(AgentSessionLinkSendFailure)
}

/// Pure classification; pending interactions do not block stopping an active run.
package enum AgentSessionLinkStopAdmission: Equatable {
    case activeRun
    case pendingStart
    case notRunning
    case blocked(AgentSessionLinkSendFailure)

    package static func classify(_ snapshot: AgentSessionLinkDeliveryReadiness.Snapshot) -> Self {
        if !snapshot.endpointMatchesGrant || snapshot.isClosing { return .blocked(.endpointInvalidated) }
        if snapshot.bindingTransitionInProgress {
            return .blocked(.targetLoading)
        }
        if let reason = AgentSessionLinkDeliveryReadiness.restorationBlockReason(snapshot.restorationReadiness) {
            return .blocked(AgentSessionLinkSendFailure(reason))
        }
        if !snapshot.hasLoadedPersistedState {
            return .blocked(.targetLoading)
        }
        if snapshot.terminalCommitInProgress || snapshot.isChangingExecutionLocation
            || snapshot.selfCompactBlocksManagedStop || snapshot.stopInProgress
        {
            return .blocked(.targetBusy)
        }
        if snapshot.isPreparingInitialWorktree || snapshot.isComposerSubmissionInFlight {
            if snapshot.hasCancellableComposerStart { return .pendingStart }
            if snapshot.composerStartHasLaunched, snapshot.runStateIsActive { return .activeRun }
            return .blocked(.targetBusy)
        }
        if snapshot.runStateIsActive { return .activeRun }
        if snapshot.hasCancellableComposerStart { return .pendingStart }
        // Queued instructions are cancellable work even if a failed scheduled start has
        // already cleared its own pending flag. Stop must own their withdrawal.
        if snapshot.mcpFollowUpRunPending || snapshot.pendingInstructionCount > 0 { return .pendingStart }
        return .notRunning
    }
}

/// App-owned completion signal. A timed-out MCP waiter never cancels the cleanup task.
/// Lock-backed so callers and timeout timers can finish or await off `@MainActor`.
package final class AgentSessionLinkStopSignal<Value>: @unchecked Sendable {
    private struct State {
        var result: Value?
        var continuations: [CheckedContinuation<Value, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    package func finish(_ value: Value) {
        let waiting: [CheckedContinuation<Value, Never>] = state.withLock { state in
            guard state.result == nil else { return [] }
            state.result = value
            let pending = state.continuations
            state.continuations.removeAll()
            return pending
        }
        for continuation in waiting {
            continuation.resume(returning: value)
        }
    }

    package func value() async -> Value {
        if let existing = state.withLock({ $0.result }) {
            return existing
        }
        return await withCheckedContinuation { continuation in
            let immediate: Value? = state.withLock { state in
                if let existing = state.result {
                    return existing
                }
                state.continuations.append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }
}
