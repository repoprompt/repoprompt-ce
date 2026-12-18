import Foundation
import os
import RepoPromptDomainRuntime

// Value model for one managed cross-session `steer`: the provider route it was classified onto
// before anything mutated, the one-shot outcome sink the ordinary submission paths resolve, and
// the context those paths receive in place of composer state.
//
// A steer reuses the target's own submission routing (`submitPreparedUserTurn`) so a running Codex,
// Claude, or ACP turn is steered exactly the way a local composer message steers it. What it never
// reuses is composer state: no draft, attachment, tagged file, workflow, or interview mode is read,
// cleared, or restored, and a withdrawn steer is never put back into the target user's composer,
// where an overseer's words would read as the user's own draft.

/// Provider route one managed steer takes, classified before the attributed row exists.
///
/// Deliberately short. An idle target is not a route: it goes through the durable send transaction.
/// The ACP route is a managed-aware serialized queue; only local draft text is recoverable into
/// the target user's composer.
package typealias AgentSessionLinkManagedSteerRoute = AgentSessionInputRouting.ManagedSteerRoute

/// Provider-level outcome of one managed steer after its attributed row was appended.
package enum AgentSessionLinkManagedSteerOutcome: Equatable {
    /// The provider path accepted it in the given state.
    case delivered(DomainAgentSessionLinkDeliveryState)
    /// RepoPrompt withdrew the row before any provider accepted it. Nothing was delivered.
    case notAccepted(message: String)
    /// RepoPrompt could not learn whether a provider accepted it. The row may still be in flight.
    case unconfirmed(message: String)
}

/// One-shot thread-safe sink every managed submission route resolves exactly once.
///
/// Later resolutions are ignored, so a route that resolves on both a fast path and a teardown path
/// reports whichever happened first. `awaitOutcome` is bounded: a route that never resolves reports
/// `unconfirmed` rather than parking the observer's tool call forever.
package final class AgentSessionLinkManagedSteerSink: Sendable {
    private struct State {
        var outcome: AgentSessionLinkManagedSteerOutcome?
        var appendedItemID: UUID?
        var observers: [CheckedContinuation<AgentSessionLinkManagedSteerOutcome, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package var outcome: AgentSessionLinkManagedSteerOutcome? {
        state.withLock(\.outcome)
    }

    /// The attributed row the submission appended, recorded synchronously at append time.
    package var appendedItemID: UUID? {
        state.withLock(\.appendedItemID)
    }

    package init() {}

    package func noteAppended(itemID: UUID) {
        state.withLock { state in
            guard state.appendedItemID == nil else { return }
            state.appendedItemID = itemID
        }
    }

    #if DEBUG
        var test_observerCount: Int {
            state.withLock { $0.observers.count }
        }
    #endif

    package func resolve(_ value: AgentSessionLinkManagedSteerOutcome) {
        let pending = state.withLock { state -> [CheckedContinuation<AgentSessionLinkManagedSteerOutcome, Never>] in
            guard state.outcome == nil else { return [] }
            state.outcome = value
            let observers = state.observers
            state.observers.removeAll()
            return observers
        }
        for observer in pending {
            observer.resume(returning: value)
        }
    }

    package func awaitOutcome(timeoutSeconds: TimeInterval?) async -> AgentSessionLinkManagedSteerOutcome {
        if let existing = outcome { return existing }
        let timeout = timeoutSeconds.map { seconds in
            Task { [weak self] in
                let bounded = min(max(0.1, seconds), Double(UInt64.max / 1_000_000_000))
                try? await Task.sleep(for: .seconds(bounded))
                guard !Task.isCancelled else { return }
                self?.resolve(.unconfirmed(
                    message: "RepoPrompt did not observe the provider accept the steer in time."
                ))
            }
        }
        defer { timeout?.cancel() }
        return await withCheckedContinuation { continuation in
            let immediate = state.withLock { state -> AgentSessionLinkManagedSteerOutcome? in
                if let outcome = state.outcome {
                    return outcome
                }
                state.observers.append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }
}

/// What a managed steer hands the ordinary submission path in place of composer state.
package struct AgentSessionLinkManagedTurn {
    /// The exact endpoint the grant covers. A deferred provider dispatch re-proves it, so an in-place
    /// rebind between submission and dispatch cannot receive direction meant for this incarnation.
    package let candidate: AgentSessionLinkEndpointCandidate
    /// The provider-only framed text: the management envelope around the overseer's words.
    package let providerText: String
    /// Attribution persisted on the transcript row, identical to a `send` row's badge.
    package let attribution: AgentCrossSessionAttribution
    package let sink: AgentSessionLinkManagedSteerSink
    /// Narrow read-only liveness witness captured at admission (never re-invokes `commitAuthorization`).
    package let liveness: AgentSessionLinkSendLivenessProbe?

    package init(
        candidate: AgentSessionLinkEndpointCandidate,
        providerText: String,
        attribution: AgentCrossSessionAttribution,
        sink: AgentSessionLinkManagedSteerSink,
        liveness: AgentSessionLinkSendLivenessProbe? = nil
    ) {
        self.candidate = candidate
        self.providerText = providerText
        self.attribution = attribution
        self.sink = sink
        self.liveness = liveness
    }
}

/// Pre-mutation admission for one managed steer, decided from live target facts alone.
package enum AgentSessionLinkSteerAdmission: Equatable {
    /// The target is fully idle and send-ready: deliver through the attributed send transaction,
    /// which persists the row durably before starting the run.
    case idleTurn
    /// The target can take the steer on this provider route right now.
    case steer(AgentSessionLinkManagedSteerRoute)
    /// Nothing may be delivered. Every case leaves the target byte-identical.
    case blocked(AgentSessionLinkSendFailure)
}

package extension AgentSessionLinkSteerAdmission {
    /// Pure admission over facts read from one exact live target.
    ///
    /// Ordering is the contract: identity and loading first, then an idle target goes to the strict
    /// send path, then a prompt anywhere blocks (a steer never routes around one), then transient
    /// between-state flags, and only then the provider route.
    static func evaluate(
        readiness: AgentSessionLinkDeliveryReadiness.Snapshot,
        runStateIsActive: Bool,
        pendingPromptExists: Bool,
        route: AgentSessionLinkManagedSteerRoute?
    ) -> AgentSessionLinkSteerAdmission {
        switch AgentSessionLinkDeliveryReadiness.evaluate(snapshot: readiness) {
        case .ready:
            return .idleTurn
        case .blocked(.endpointInvalidated):
            return .blocked(.endpointInvalidated)
        case .blocked(.targetLoading):
            return .blocked(.targetLoading)
        case .blocked(.targetRestoreUnavailable):
            return .blocked(.targetRestoreUnavailable)
        case .blocked(.targetCreationIncomplete):
            return .blocked(.targetCreationIncomplete)
        case .blocked(.targetSubscriptionReadOnly):
            return .blocked(.targetSubscriptionReadOnly)
        case .blocked(.providerSwitchUnconfirmed):
            return .blocked(.providerSwitchUnconfirmed)
        case .blocked(.providerHandoverNeedsReview):
            return .blocked(.providerHandoverNeedsReview)
        case .blocked(.targetNotIdle):
            break
        }
        if pendingPromptExists {
            return .blocked(.targetAwaitingInteraction)
        }
        if readiness.pendingSelfCompact || readiness.backgroundCompactionSettling {
            return .blocked(.targetNotIdle)
        }
        guard runStateIsActive else {
            // Idle but not yet send-ready: a last turn still committing, a queued instruction or
            // wake still draining, or a location change in progress. The strict send path is the
            // only idle path, so wait for it rather than racing it.
            return .blocked(.targetBusy)
        }
        if readiness.stopInProgress
            || readiness.terminalCommitInProgress
            || readiness.isComposerSubmissionInFlight
            || readiness.isPreparingInitialWorktree
            || readiness.isChangingExecutionLocation
        {
            return .blocked(.targetBusy)
        }
        guard let route else { return .blocked(.steerUnavailable) }
        return .steer(route)
    }
}

/// Immutable submission data shared by noncomposer callers. The exact endpoint is a dispatch
/// fence, not a grant: each caller proves its own authority before entering submission.
package struct AgentNoncomposerTurn {
    package let endpoint: DomainAgentSessionLinkEndpointIdentity
    package let providerText: String
    package let attribution: AgentCrossSessionAttribution?
    package let externalInputMetadata: AgentExternalInputMetadata?
    package let sink: AgentSessionLinkManagedSteerSink
    package let liveness: AgentSessionLinkSendLivenessProbe?

    package init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        providerText: String,
        attribution: AgentCrossSessionAttribution? = nil,
        externalInputMetadata: AgentExternalInputMetadata? = nil,
        sink: AgentSessionLinkManagedSteerSink,
        liveness: AgentSessionLinkSendLivenessProbe? = nil
    ) {
        self.endpoint = endpoint
        self.providerText = providerText
        self.attribution = attribution
        self.externalInputMetadata = externalInputMetadata
        self.sink = sink
        self.liveness = liveness
    }

    package init(managed turn: AgentSessionLinkManagedTurn) {
        endpoint = turn.candidate.domainEndpoint
        providerText = turn.providerText
        attribution = turn.attribution
        externalInputMetadata = nil
        sink = turn.sink
        liveness = turn.liveness
    }
}
