import Foundation
import RepoPromptDomainRuntime

package struct AgentSessionLinkModelReceipt: Equatable {
    package let modelID: String
    package let modelRaw: String
    package let reasoningEffortRaw: String?
    package let changed: Bool

    package init(
        modelID: String,
        modelRaw: String,
        reasoningEffortRaw: String?,
        changed: Bool
    ) {
        self.modelID = modelID
        self.modelRaw = modelRaw
        self.reasoningEffortRaw = reasoningEffortRaw
        self.changed = changed
    }
}

package enum AgentSessionLinkModelOutcome: Equatable {
    case accepted(AgentSessionLinkModelReceipt)
    case blocked(AgentSessionLinkSendFailure)
    case invalid(String)
    case refused(code: String, detail: String, alternatives: [String])
}

/// Counts only the parent's authority-active outbound inventory captured at the source snapshot.
/// Every child link is still minted by the ordinary durable Add transaction.
package struct AgentSessionLinkForkInheritanceSummary: Equatable {
    package let consideredCount: Int
    package let addedCount: Int
    package let alreadyLinkedCount: Int
    package let skippedCount: Int

    package init(
        consideredCount: Int,
        addedCount: Int,
        alreadyLinkedCount: Int,
        skippedCount: Int
    ) {
        self.consideredCount = consideredCount
        self.addedCount = addedCount
        self.alreadyLinkedCount = alreadyLinkedCount
        self.skippedCount = skippedCount
    }

    package static let empty = AgentSessionLinkForkInheritanceSummary(
        consideredCount: 0,
        addedCount: 0,
        alreadyLinkedCount: 0,
        skippedCount: 0
    )
}

/// What one revocation reason means for the *saved* relationship.
package enum AgentSessionLinkDurableIntentPolicy: Equatable {
    /// Quitting. The relationship is expected back next launch.
    case preserveIntent
    /// Default lifecycle cleanup; exact captured close ownership may override settlement.
    case removeIntent

    /// Exhaustive by design — deliberately no `default`.
    ///
    /// A new revocation reason must be classified explicitly: silently defaulting either way is the
    /// difference between losing a user's saved oversight and resurrecting one they ended.
    package static func policy(
        for reason: DomainAgentSessionLinkRevocationReason
    ) -> AgentSessionLinkDurableIntentPolicy {
        switch reason {
        case .runtimeShutdown, .appTerminating:
            .preserveIntent
        case .userRequested,
             .observerEndpointInvalidated,
             .targetEndpointInvalidated,
             .observerIdentityDrift,
             .observerNoLongerEligible,
             .targetIdentityDrift,
             .tabClosed,
             .windowClosed,
             .workspaceSwitched,
             .bindingChanged,
             .sessionDeleted,
             .activationSeedFailed:
            .removeIntent
        }
    }
}

package enum AgentSessionLinkAuthorizationFailure: Error, Equatable {
    /// Indistinguishable denial. Never reveals whether an ungranted UUID exists.
    case denied
    case shuttingDown
    /// The caller is the exact observer of a live grant to this target, but the user has not
    /// delegated management over it. Only a management operation can produce this, and only
    /// after a watch operation on the same target was authorized, so it discloses nothing about a
    /// session the caller does not already oversee.
    case managementNotGranted

    package init(_ error: DomainAgentSessionLinkError) {
        self = error == .runtimeShuttingDown ? .shuttingDown : .denied
    }
}

package struct AgentSessionLinkAttentionObserverCandidate: Equatable {
    package let sessionID: UUID
    package let displayName: String?

    package init(sessionID: UUID, displayName: String?) {
        self.sessionID = sessionID
        self.displayName = displayName
    }
}

package enum AgentSessionLinkAttentionRequestDisposition: Equatable {
    case accepted(hasWaitingOn: Bool)
    case atCapacity
    /// Candidate UUIDs are present only when the caller omitted `observer_session_id`.
    case ambiguous(candidates: [AgentSessionLinkAttentionObserverCandidate]?, omittedCandidateCount: Int)
    case denied
    case shuttingDown
}

/// Authority-ledger send rejections decided before target inspection or mutation.
package enum AgentSessionLinkSendRejection: String, Equatable {
    case idempotencyConflict = "idempotency_conflict"
    case sendAlreadyInProgress = "send_already_in_progress"
    /// Transient saturation of the in-flight send limit.
    case deliveryLedgerFull = "delivery_ledger_full"
    /// Exhaustion of the retained settled-outcome limit.
    case deliveryLedgerExhausted = "delivery_ledger_exhausted"
    case shuttingDown = "shutting_down"
    case denied
}

package enum AgentSessionLinkSendOutcome: Equatable {
    /// A durably accepted delivery, or the exact stored receipt for a duplicate retry.
    case receipt(DomainAgentSessionLinkSendReceipt)
    /// The transaction ran and refused without delivering.
    case blocked(AgentSessionLinkSendFailure)
    /// The ledger refused before the transaction started.
    case rejected(AgentSessionLinkSendRejection)
    /// The caller named a workflow nothing currently answers to.
    case workflowUnavailable(reference: String)
}

package enum AgentSessionLinkStopOutcome: Equatable {
    case receipt(DomainAgentSessionLinkStopReceipt)
    case blocked(AgentSessionLinkSendFailure)
    case indeterminate
    case rejected(AgentSessionLinkSendRejection)
}

/// What a queue admission or cancellation produced.
package enum AgentSessionLinkQueueOutcome: Equatable {
    /// The entry is now pending. `replaced` reports that it displaced a different key;
    /// `duplicate` reports an idempotent same-key, same-payload retry.
    case queued(replaced: Bool, duplicate: Bool)
    /// A queue-state result with no delivery attempt.
    case result(AgentSessionLinkQueueResult)
    /// The ordinary send path answered.
    case send(AgentSessionLinkSendOutcome)
}

package extension AgentSessionLinkPassiveStatusNotices.Status {
    /// The accepted private envelope carries domain status, not an independently rendered row.
    init(_ status: DomainAgentSessionLinkStatus) {
        switch status {
        case .idle: self = .idle
        case .running: self = .running
        case .awaitingUser: self = .waiting
        }
    }
}
