import Foundation
import RepoPromptDomainRuntime

/// Observer-local, process-memory coalescing for passive target status notices.
///
/// This is the canonical observer-local queue — one of the four deliberately disjoint owners of
/// the oversight subsystem. It coordinates with `AgentModeViewModel+SessionLinks` (which
/// reconciles authoritative samples into it), `AgentSessionLinkPromptContext` (which renders a
/// snapshot and applies the occurrence-qualified receipt back), and
/// `AgentModeViewModel+SessionLinkAutoWake` (which reads `wakeEligibilityFingerprint` and the
/// lanes to decide admission). Invariants: one coalesced first-to-final status interval per lane
/// with no event history, so the only honest summary of a snoozed lane is "the current coalesced
/// state"; attention occurrences are separate, non-lossy, hard-capped at enqueue, and never evict
/// or consume a status interval; and a receipt removes only what its own rendered batch named.
///
/// This reducer owns no authority and performs no delivery. Callers reconcile authoritative samples,
/// publish `snapshot`, and apply only receipts produced by an accepted provider dispatch.
package struct AgentSessionLinkPassiveStatusNotices {
    package static let maximumPendingTargetCount = 16
    /// Attention is accepted only while a free slot exists. Unlike status detail, it is never
    /// evicted into unattributed overflow after the target was told its request was accepted.
    package static let maximumPendingAttentionRequestCount = 16
    /// Bounded observer-local queue for substantive overseen-to-overseer messages.
    package static let maximumPendingOverseerMessageCount = 8
    package static let maximumPendingOverseerMessageRawBytes = 128_000
    package static let overseerMessageSpacingDuration: Duration = .seconds(10)

    package enum Status: String, CaseIterable, Hashable {
        case idle
        case running
        case waiting
        case unavailable
    }

    package struct AutoWakeLane: Hashable {
        package let reference: DomainAgentSessionLinkReference
        package let targetEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let targetSessionID: UUID
        /// The observer's routine status/overflow Auto-wake selection for this lane **as of
        /// publication**.
        ///
        /// A projection, not the authority: selection is live session state the user can flip at any
        /// time, and this snapshot is republished only on the next authoritative refresh. The
        /// auto-wake coordinator therefore reads the session's own selection for routine admission
        /// rather than this flag. Exact purposeful attention deliberately ignores routine selection;
        /// it still uses this lane's exact reference and target identity as hard authority gates.
        package let isEffectivelySelected: Bool

        package init(
            reference: DomainAgentSessionLinkReference,
            targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            isEffectivelySelected: Bool
        ) {
            self.reference = reference
            self.targetEndpoint = targetEndpoint
            self.targetSessionID = targetSessionID
            self.isEffectivelySelected = isEffectivelySelected
        }
    }

    /// Supplemental cached facts, not an occurrence, proof of liveness, or independently owed data.
    /// Nil on a row means unmanaged; nil fields inside this value mean explicitly unknown.
    package struct ManagedMetadata: Hashable {
        package let contextUsedPercent: Double?
        package let contextCountConfidence: DomainAgentSessionContextLoad.Confidence?
        package let runOutcome: DomainAgentSessionLaneBoard.RunOutcome
        package let hasPendingInteraction: Bool
        package let directHelperCount: Int?
        package let directRunningHelperCount: Int?

        package init(_ observation: DomainAgentSessionObservationSnapshot) {
            contextUsedPercent = observation.context?.usedPercent
            contextCountConfidence = observation.context?.confidence
            runOutcome = observation.board.runOutcome
            hasPendingInteraction = observation.hasPendingInteraction
            directRunningHelperCount = observation.board.directRunningHelperCount
            directHelperCount = observation.board.directRunningHelperCount.map { $0 + observation.board.subagentFinished }
        }
    }

    package struct Sample: Hashable {
        package let reference: DomainAgentSessionLinkReference
        package let targetEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let targetSessionID: UUID
        package let displayName: String?
        package let status: Status
        /// The target's readiness at this observation. A point-in-time fact, never a reservation.
        ///
        /// Forced false unless the sample is idle: a running or waiting target is not sendable, and
        /// letting an upstream projection assert otherwise would put a claim in the prompt that the
        /// send admission matrix would immediately refuse.
        package let idleForSend: Bool
        package let idleSince: Date?
        package let waitingOn: DomainAgentSessionWaitingOn?
        package let latestVisibleAssistantPreview: String?
        package let managedMetadata: ManagedMetadata?
        /// Wait evidence is separate from status identity.
        package var hasPendingInteraction: Bool
        package var supplementalNeedsUser: Bool?

        package var needsUser: Bool {
            hasPendingInteraction || supplementalNeedsUser == true
        }

        /// Supplemental values refresh presentation separately, never observation identity.
        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.reference == rhs.reference && lhs.targetEndpoint == rhs.targetEndpoint
                && lhs.targetSessionID == rhs.targetSessionID && lhs.displayName == rhs.displayName
                && lhs.status == rhs.status && lhs.idleForSend == rhs.idleForSend
                && lhs.idleSince == rhs.idleSince && lhs.waitingOn == rhs.waitingOn
                && lhs.latestVisibleAssistantPreview == rhs.latestVisibleAssistantPreview
        }

        package func hash(into hasher: inout Hasher) {
            hasher.combine(reference)
            hasher.combine(targetEndpoint)
            hasher.combine(targetSessionID)
            hasher.combine(displayName)
            hasher.combine(status)
            hasher.combine(idleForSend)
            hasher.combine(idleSince)
            hasher.combine(waitingOn)
            hasher.combine(latestVisibleAssistantPreview)
        }

        package init(
            reference: DomainAgentSessionLinkReference,
            targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            displayName: String?,
            status: Status,
            idleForSend: Bool = false,
            idleSince: Date? = nil,
            waitingOn: DomainAgentSessionWaitingOn? = nil,
            latestVisibleAssistantPreview: String? = nil,
            supplementalNeedsUser: Bool? = nil,
            managedMetadata: ManagedMetadata? = nil,
            hasPendingInteraction: Bool = false
        ) {
            self.managedMetadata = managedMetadata
            self.hasPendingInteraction = hasPendingInteraction
            self.supplementalNeedsUser = supplementalNeedsUser
            self.reference = reference
            self.targetEndpoint = targetEndpoint
            self.targetSessionID = targetSessionID
            self.displayName = DomainAgentSessionLinkTextBudget.normalized(
                displayName,
                maxBytes: DomainAgentSessionLinkTextBudget.displayNameMaxBytes
            )
            self.status = status
            self.idleForSend = status == .idle && idleForSend
            self.idleSince = status == .idle ? idleSince : nil
            self.waitingOn = waitingOn
            self.latestVisibleAssistantPreview = DomainAgentSessionLinkTextBudget.normalized(
                latestVisibleAssistantPreview,
                maxBytes: DomainAgentSessionLinkTextBudget.assistantPreviewMaxBytes
            )
        }
    }

    package struct PendingEntry: Hashable {
        package let reference: DomainAgentSessionLinkReference
        package let targetEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let targetSessionID: UUID
        package let displayName: String?
        /// First status of the still-pending interval, never overwritten by a later edge.
        package let fromStatus: Status
        /// Status at the newest authoritative observation.
        package let toStatus: Status
        /// When this reducer processed the newest sample represented by the line.
        ///
        /// Deliberately the reducer's own clock rather than the target's `lastActivityAt`: the agent
        /// is being told when RepoPrompt observed the status/readiness metadata it is about to use.
        /// A same-status metadata refresh updates this time without changing `edgeSequence`.
        package let observedAt: Date
        package let idleForSend: Bool
        package let idleSince: Date?
        package let waitingOn: DomainAgentSessionWaitingOn?
        package let latestVisibleAssistantPreview: String?
        /// Receipt-neutral decoration: refreshing it never advances either sequence or timestamp.
        package fileprivate(set) var managedMetadata: ManagedMetadata?
        package let changeSequence: UInt64
        /// Identity of the *status edge* that created or last advanced this entry.
        ///
        /// Distinct from `changeSequence`, which also advances for a metadata-only refresh. This one
        /// moves only when a status transition creates or advances the interval, so it answers the
        /// question failure suppression actually asks: "is this the same occurrence I already failed
        /// to deliver, or a genuinely new one that happens to have the same shape?"
        ///
        /// Without it, an acknowledged `running → idle` followed later by an independent
        /// `running → idle` for the same target produces a byte-identical structural fingerprint
        /// inside one queue epoch, and a single failed attempt would suppress every future identical
        /// transition for the life of the link.
        package let edgeSequence: UInt64

        package var isStatusEdge: Bool {
            Self.isStatusEdge(from: fromStatus, to: toStatus)
        }

        package var isRoutineWakeEligible: Bool {
            isStatusEdge
        }

        fileprivate static func isStatusEdge(from: Status, to: Status) -> Bool {
            from != to && (
                (from == .running && to == .idle)
                    || (to == .waiting && from != .unavailable)
                    || (from == .waiting && to == .idle)
            )
        }

        /// Explicit rather than memberwise so the enriched fields can default.
        ///
        /// The reducer always supplies all of them; the defaults exist so a caller that only cares
        /// about the transition — a renderer fixture, say — does not have to invent a timestamp and a
        /// readiness bit to state one. `edgeSequence` defaults to `changeSequence` because a freshly
        /// stated entry has had exactly one edge and no refresh.
        package init(
            reference: DomainAgentSessionLinkReference,
            targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            displayName: String?,
            fromStatus: Status,
            toStatus: Status,
            observedAt: Date = Date(),
            idleForSend: Bool = false,
            idleSince: Date? = nil,
            waitingOn: DomainAgentSessionWaitingOn? = nil,
            latestVisibleAssistantPreview: String? = nil,
            changeSequence: UInt64,
            edgeSequence: UInt64? = nil,
            managedMetadata: ManagedMetadata? = nil
        ) {
            self.managedMetadata = managedMetadata
            self.edgeSequence = edgeSequence ?? changeSequence
            self.reference = reference
            self.targetEndpoint = targetEndpoint
            self.targetSessionID = targetSessionID
            self.displayName = displayName
            self.fromStatus = fromStatus
            self.toStatus = toStatus
            self.observedAt = observedAt
            self.idleForSend = idleForSend
            self.idleSince = idleSince
            self.waitingOn = waitingOn
            self.latestVisibleAssistantPreview = latestVisibleAssistantPreview
            self.changeSequence = changeSequence
        }

        fileprivate func hasSameFinalMetadata(as sample: Sample) -> Bool {
            displayName == sample.displayName
                && idleForSend == sample.idleForSend
                && idleSince == sample.idleSince
                && waitingOn == sample.waitingOn
                && latestVisibleAssistantPreview == sample.latestVisibleAssistantPreview
        }
    }

    /// Immutable identity of one accepted attention occurrence.
    ///
    /// The queue epoch fences reducer replacement, the generation-qualified reference fences
    /// unlink/relink, and the sequence distinguishes a successor request on the same live grant from
    /// an older occurrence whose receipt may still arrive.
    package struct AttentionOccurrenceIdentity: Hashable {
        package let queueEpoch: UUID
        package let reference: DomainAgentSessionLinkReference
        package let attentionSequence: UInt64

        package init(
            queueEpoch: UUID,
            reference: DomainAgentSessionLinkReference,
            attentionSequence: UInt64
        ) {
            self.queueEpoch = queueEpoch
            self.reference = reference
            self.attentionSequence = attentionSequence
        }
    }

    /// One first-wins attention occurrence for this exact oversight lane.
    ///
    /// `occurrence`, `reason` and `requestedAt` never change. Everything else is current presentation context
    /// refreshed by authoritative status reconciliation, so a standalone request can become richer
    /// without becoming a new request or changing failure-suppression identity.
    package struct PendingAttentionRequest: Hashable {
        package enum Reason: Hashable {
            case requestedAttention
            case needsUser
        }

        package let reason: Reason
        package let occurrence: AttentionOccurrenceIdentity
        package let targetEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let targetSessionID: UUID
        package let requestedAt: Date
        package let displayName: String?
        package let status: Status
        package let observedAt: Date
        package let idleForSend: Bool
        package let idleSince: Date?
        package let waitingOn: DomainAgentSessionWaitingOn?
        package let latestVisibleAssistantPreview: String?
        package fileprivate(set) var managedMetadata: ManagedMetadata?

        package var reference: DomainAgentSessionLinkReference {
            occurrence.reference
        }

        package init(
            occurrence: AttentionOccurrenceIdentity,
            targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            requestedAt: Date,
            displayName: String? = nil,
            status: Status,
            observedAt: Date? = nil,
            idleForSend: Bool = false,
            idleSince: Date? = nil,
            waitingOn: DomainAgentSessionWaitingOn? = nil,
            latestVisibleAssistantPreview: String? = nil,
            managedMetadata: ManagedMetadata? = nil,
            reason: Reason = .requestedAttention
        ) {
            self.reason = reason
            self.managedMetadata = managedMetadata
            self.occurrence = occurrence
            self.targetEndpoint = targetEndpoint
            self.targetSessionID = targetSessionID
            self.requestedAt = requestedAt
            self.displayName = displayName
            self.status = status
            self.observedAt = observedAt ?? requestedAt
            self.idleForSend = status == .idle && idleForSend
            self.idleSince = status == .idle ? idleSince : nil
            self.waitingOn = waitingOn
            self.latestVisibleAssistantPreview = latestVisibleAssistantPreview
        }

        fileprivate func refreshed(from sample: Sample, observedAt: Date) -> PendingAttentionRequest {
            PendingAttentionRequest(
                occurrence: occurrence,
                targetEndpoint: targetEndpoint,
                targetSessionID: targetSessionID,
                requestedAt: requestedAt,
                displayName: sample.displayName,
                status: sample.status,
                observedAt: observedAt,
                idleForSend: sample.idleForSend,
                idleSince: sample.idleSince,
                waitingOn: sample.waitingOn,
                latestVisibleAssistantPreview: sample.latestVisibleAssistantPreview,
                managedMetadata: sample.managedMetadata,
                reason: reason
            )
        }

        fileprivate func hasSameCurrentMetadata(as sample: Sample) -> Bool {
            displayName == sample.displayName
                && status == sample.status
                && idleForSend == sample.idleForSend
                && idleSince == sample.idleSince
                && waitingOn == sample.waitingOn
                && latestVisibleAssistantPreview == sample.latestVisibleAssistantPreview
        }
    }

    package enum AttentionRequestResult: Equatable {
        /// Deliberately identical for a newly stored request and a duplicate already pending one.
        case accepted
        case atCapacity
        case unavailable
    }

    /// Immutable identity of one accepted overseen-session message occurrence.
    ///
    /// Carries zero payload text so failure fingerprints, receipts, and diagnostics never hold
    /// untrusted message bodies.
    package struct OverseerMessageOccurrenceIdentity: Hashable {
        package let queueEpoch: UUID
        package let reference: DomainAgentSessionLinkReference
        package let messageSequence: UInt64

        package init(
            queueEpoch: UUID,
            reference: DomainAgentSessionLinkReference,
            messageSequence: UInt64
        ) {
            self.queueEpoch = queueEpoch
            self.reference = reference
            self.messageSequence = messageSequence
        }
    }

    /// One immutable pending message from an overseen session to its exact linked observer.
    ///
    /// Never coalesced or overwritten; a second message on the same link is refused while this
    /// slot is occupied. Attribution comes solely from exact inverse authorization + this value.
    package struct PendingOverseerMessage: Hashable {
        package let occurrence: OverseerMessageOccurrenceIdentity
        package let sourceEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let queuedAt: Date
        package let body: String

        package var reference: DomainAgentSessionLinkReference {
            occurrence.reference
        }

        package var sourceSessionID: UUID {
            sourceEndpoint.sessionID
        }

        package var rawByteCount: Int {
            body.utf8.count
        }

        package init(
            occurrence: OverseerMessageOccurrenceIdentity,
            sourceEndpoint: DomainAgentSessionLinkEndpointIdentity,
            observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
            queuedAt: Date,
            body: String
        ) {
            self.occurrence = occurrence
            self.sourceEndpoint = sourceEndpoint
            self.observerEndpoint = observerEndpoint
            self.queuedAt = queuedAt
            self.body = body
        }
    }

    package enum OverseerMessageEnqueueResult: Equatable {
        case accepted
        case messagePending
        case queueFull
        case rateLimited
        case unavailable
    }

    /// The structural shape a failed auto-wake attempt is suppressed against.
    ///
    /// Deliberately excludes name, preview, timestamp, readiness, metadata sequence, and queue
    /// revision: a metadata refresh improves the payload a future dispatch would carry, but
    /// re-attempting a provider call that already failed for the same set of occurrences would be a
    /// failure loop. A structurally new edge or attention occurrence, a new link generation, or newly
    /// produced overflow is a different notice and may re-arm exactly one attempt.
    ///
    /// It deliberately *includes* `edgeSequence`, which is the difference between "the same failed
    /// notice, refreshed" and "this target did the same thing again". Excluding it made suppression
    /// permanent: once a `running → idle` failed, every later `running → idle` for that link inside
    /// the same queue epoch hashed identically and stayed suppressed for the life of the link.
    package struct WakeEligibilityFingerprint: Hashable {
        package struct Edge: Hashable {
            package let reference: DomainAgentSessionLinkReference
            package let targetEndpoint: DomainAgentSessionLinkEndpointIdentity
            package let fromStatus: Status
            package let toStatus: Status
            /// Occurrence identity of this exact transition. Stable across metadata refreshes,
            /// strictly advancing for a genuinely new transition.
            package let edgeSequence: UInt64

            package init(
                reference: DomainAgentSessionLinkReference,
                targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
                fromStatus: Status,
                toStatus: Status,
                edgeSequence: UInt64
            ) {
                self.reference = reference
                self.targetEndpoint = targetEndpoint
                self.fromStatus = fromStatus
                self.toStatus = toStatus
                self.edgeSequence = edgeSequence
            }
        }

        package let queueEpoch: UUID
        package let edges: [Edge]
        package let attentionOccurrences: [AttentionOccurrenceIdentity]
        package let overseerMessageOccurrences: [OverseerMessageOccurrenceIdentity]
        package let overflowProduced: UInt64

        package init(
            queueEpoch: UUID,
            edges: [Edge],
            attentionOccurrences: [AttentionOccurrenceIdentity] = [],
            overseerMessageOccurrences: [OverseerMessageOccurrenceIdentity] = [],
            overflowProduced: UInt64
        ) {
            self.queueEpoch = queueEpoch
            // One occurrence per exact reference; display metadata order is not failure identity.
            // Canonicalize only this fingerprint, never the rendered rows or receipt subset.
            self.edges = edges.sorted {
                ($0.reference.linkID.uuidString, $0.reference.generation)
                    < ($1.reference.linkID.uuidString, $1.reference.generation)
            }
            self.attentionOccurrences = attentionOccurrences
            self.overseerMessageOccurrences = overseerMessageOccurrences
            self.overflowProduced = overflowProduced
        }
    }

    package struct Snapshot: Hashable {
        package let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let queueEpoch: UUID
        package let queueRevision: UInt64
        package let linkSetRevision: UInt64
        package let isEnabled: Bool
        package let isDeliverable: Bool
        package let entries: [PendingEntry]
        package let attentionRequests: [PendingAttentionRequest]
        package let overseerMessages: [PendingOverseerMessage]
        /// What the envelope shows the agent: how many dropped changes are still unaccounted for.
        ///
        /// A *delta*, and therefore never an acknowledgement value. It falls back to zero as receipts
        /// land, so a receipt echoing it would acknowledge less overflow on every cycle than the queue
        /// has actually produced, and the shortfall would compound.
        package let unacknowledgedOverflowCount: UInt64
        /// What a receipt acknowledges: the producer-side absolute count of dropped changes at the
        /// moment this snapshot was taken.
        ///
        /// Monotonic for the life of the epoch, so acknowledging it is idempotent, order-independent,
        /// and safe to compare against overflow produced after the claim was reserved.
        package let overflowProduced: UInt64
        package let autoWakeLanes: [AutoWakeLane]

        package init(
            observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
            queueEpoch: UUID,
            queueRevision: UInt64,
            linkSetRevision: UInt64,
            isEnabled: Bool,
            isDeliverable: Bool,
            entries: [PendingEntry],
            attentionRequests: [PendingAttentionRequest] = [],
            overseerMessages: [PendingOverseerMessage] = [],
            unacknowledgedOverflowCount: UInt64,
            overflowProduced: UInt64,
            autoWakeLanes: [AutoWakeLane] = []
        ) {
            self.observerEndpoint = observerEndpoint
            self.queueEpoch = queueEpoch
            self.queueRevision = queueRevision
            self.linkSetRevision = linkSetRevision
            self.isEnabled = isEnabled
            self.isDeliverable = isDeliverable
            self.entries = entries
            self.attentionRequests = attentionRequests
            self.overseerMessages = overseerMessages
            self.unacknowledgedOverflowCount = unacknowledgedOverflowCount
            self.overflowProduced = overflowProduced
            self.autoWakeLanes = autoWakeLanes
        }

        /// The lanes this snapshot was published believing were selected, keyed for lookup.
        ///
        /// Reporting only. Routine status/overflow scheduling and acceptance must resolve selection
        /// against the live session instead; see `isEffectivelySelected`. Purposeful attention is not
        /// governed by routine selection.
        ///
        /// Built by reduction rather than `Dictionary(uniqueKeysWithValues:)` so a duplicated
        /// reference degrades to a last-wins lookup instead of trapping on the main actor.
        package var effectivelySelectedAutoWakeLanesByReference: [DomainAgentSessionLinkReference: AutoWakeLane] {
            autoWakeLanes.reduce(into: [:]) { lanes, lane in
                guard lane.isEffectivelySelected else { return }
                lanes[lane.reference] = lane
            }
        }

        /// Whether this snapshot has anything worth putting in front of the agent.
        ///
        /// Overflow alone qualifies: "changes happened that you will never see the detail of" is the
        /// one honest thing the queue can say once it has dropped entries, and withholding it until
        /// some unrelated entry arrives would leave the count permanently unacknowledged.
        package var hasDeliverableContent: Bool {
            !entries.isEmpty || !attentionRequests.isEmpty || !overseerMessages.isEmpty || unacknowledgedOverflowCount > 0
        }

        /// Structural identity of what this snapshot would ask a provider to be woken for.
        package var wakeEligibilityFingerprint: WakeEligibilityFingerprint {
            WakeEligibilityFingerprint(
                queueEpoch: queueEpoch,
                edges: entries.map {
                    WakeEligibilityFingerprint.Edge(
                        reference: $0.reference,
                        targetEndpoint: $0.targetEndpoint,
                        fromStatus: $0.fromStatus,
                        toStatus: $0.toStatus,
                        edgeSequence: $0.edgeSequence
                    )
                },
                attentionOccurrences: attentionRequests.map(\.occurrence),
                overseerMessageOccurrences: overseerMessages.map(\.occurrence),
                overflowProduced: overflowProduced
            )
        }
    }

    package struct DeliveredStatus: Hashable {
        package let reference: DomainAgentSessionLinkReference
        package let targetEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let toStatus: Status
        package let changeSequence: UInt64
        package let isRoutineWakeEligible: Bool

        package init(entry: PendingEntry) {
            targetEndpoint = entry.targetEndpoint
            reference = entry.reference
            toStatus = entry.toStatus
            changeSequence = entry.changeSequence
            isRoutineWakeEligible = entry.isRoutineWakeEligible
        }
    }

    package struct Receipt: Hashable {
        package let queueEpoch: UUID
        package let queueRevision: UInt64
        package let deliveredStatuses: [DeliveredStatus]
        package let deliveredAttentionOccurrences: [AttentionOccurrenceIdentity]
        package let deliveredOverseerMessageOccurrences: [OverseerMessageOccurrenceIdentity]
        /// The absolute `overflowProduced` watermark the delivered envelope accounted for.
        ///
        /// Absolute rather than incremental so a duplicate, delayed, or out-of-order receipt can only
        /// ever re-state a position the queue has already passed.
        package let overflowProducedThrough: UInt64

        package init(
            queueEpoch: UUID,
            queueRevision: UInt64,
            deliveredStatuses: [DeliveredStatus],
            deliveredAttentionOccurrences: [AttentionOccurrenceIdentity] = [],
            deliveredOverseerMessageOccurrences: [OverseerMessageOccurrenceIdentity] = [],
            overflowProducedThrough: UInt64
        ) {
            self.queueEpoch = queueEpoch
            self.queueRevision = queueRevision
            self.deliveredStatuses = deliveredStatuses
            self.deliveredAttentionOccurrences = deliveredAttentionOccurrences
            self.deliveredOverseerMessageOccurrences = deliveredOverseerMessageOccurrences
            self.overflowProducedThrough = overflowProducedThrough
        }

        package init(
            snapshot: Snapshot,
            deliveredEntries: [PendingEntry]? = nil,
            deliveredAttentionRequests: [PendingAttentionRequest]? = nil,
            deliveredOverseerMessages: [PendingOverseerMessage]? = nil,
            overflowProducedThrough: UInt64? = nil
        ) {
            self.init(
                queueEpoch: snapshot.queueEpoch,
                queueRevision: snapshot.queueRevision,
                deliveredStatuses: (deliveredEntries ?? snapshot.entries).map(DeliveredStatus.init),
                deliveredAttentionOccurrences: (deliveredAttentionRequests ?? snapshot.attentionRequests)
                    .map(\.occurrence),
                deliveredOverseerMessageOccurrences: (deliveredOverseerMessages ?? snapshot.overseerMessages)
                    .map(\.occurrence),
                overflowProducedThrough: overflowProducedThrough ?? snapshot.overflowProduced
            )
        }
    }

    private struct Observation: Hashable {
        let sample: Sample
        let observedAt: Date

        var targetEndpoint: DomainAgentSessionLinkEndpointIdentity {
            sample.targetEndpoint
        }

        var targetSessionID: UUID {
            sample.targetSessionID
        }

        var status: Status {
            sample.status
        }

        init(sample: Sample, observedAt: Date) {
            self.sample = sample
            self.observedAt = observedAt
        }

        /// The latest sample time enriches a future attention occurrence but is not itself queue
        /// content. Re-observing byte-identical state must not advance the reducer revision.
        static func == (lhs: Observation, rhs: Observation) -> Bool {
            lhs.sample == rhs.sample
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(sample)
        }
    }

    package let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    package let queueEpoch: UUID

    package private(set) var isEnabled = false
    package private(set) var isDeliverable = false
    package private(set) var linkSetRevision: UInt64 = 0
    package private(set) var queueRevision: UInt64 = 0
    package private(set) var lastAcceptedReceiptRevision: UInt64 = 0
    package private(set) var overflowProduced: UInt64 = 0
    package private(set) var overflowAcknowledged: UInt64 = 0
    /// Current Auto-wake membership for this observer, held on the reducer rather than applied at
    /// each publish.
    ///
    /// Every published snapshot is an input to the Auto-wake acceptance fence, including the one a
    /// receipt produces. Decorating only the authoritative pass would let a receipt publish a
    /// lane-less snapshot, which the fence would read as "no lane is selected any more" and use to
    /// retract a live attempt and reset every consumed-epoch watermark.
    package private(set) var autoWakeLanes: [AutoWakeLane] = []

    package struct LocalInputFrontier {
        package let target: DomainAgentSessionLinkEndpointIdentity
        package let indexEpoch: UUID?
        package var consumedThrough: UInt64

        package init(
            target: DomainAgentSessionLinkEndpointIdentity,
            indexEpoch: UUID?,
            consumedThrough: UInt64
        ) {
            self.target = target
            self.indexEpoch = indexEpoch
            self.consumedThrough = consumedThrough
        }
    }

    /// Disclosure-only frontiers. Never included in snapshots, receipts, revisions or wake identity.
    package var localInputFrontiers: [DomainAgentSessionLinkReference: LocalInputFrontier] = [:]

    private var nextChangeSequence: UInt64 = 0
    private var nextAttentionSequence: UInt64 = 0
    private var nextOverseerMessageSequence: UInt64 = 0
    private var lastObservedStatus: [DomainAgentSessionLinkReference: Observation] = [:]
    private var pendingByReference: [DomainAgentSessionLinkReference: PendingEntry] = [:]
    private var pendingAttentionByReference:
        [DomainAgentSessionLinkReference: PendingAttentionRequest] = [:]
    private var pendingOverseerMessagesByReference:
        [DomainAgentSessionLinkReference: PendingOverseerMessage] = [:]
    package private(set) var pendingOverseerMessageRawBytes: Int = 0
    private var lastAcceptedOverseerMessageMonotonicByReference:
        [DomainAgentSessionLinkReference: ContinuousClock.Instant] = [:]

    package init(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        queueEpoch: UUID = UUID()
    ) {
        self.observerEndpoint = observerEndpoint
        self.queueEpoch = queueEpoch
    }

    /// Same inclusion as attentionRequests, without sorting or acknowledging any occurrence.
    package var pendingAttentionOccurrenceCount: Int {
        pendingAttentionByReference.count
    }

    package func hasRunningBaseline(_ reference: DomainAgentSessionLinkReference, target: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard let sample = lastObservedStatus[reference]?.sample else { return false }
        return isEnabled && isDeliverable && sample.targetEndpoint == target && sample.status == .running && !sample.needsUser
    }

    package var pendingOverseerMessageCount: Int {
        pendingOverseerMessagesByReference.count
    }

    package var snapshot: Snapshot {
        Snapshot(
            observerEndpoint: observerEndpoint,
            queueEpoch: queueEpoch,
            queueRevision: queueRevision,
            linkSetRevision: linkSetRevision,
            isEnabled: isEnabled,
            isDeliverable: isEnabled && isDeliverable,
            entries: orderedPendingEntries,
            attentionRequests: orderedPendingAttentionRequests,
            overseerMessages: orderedPendingOverseerMessages,
            unacknowledgedOverflowCount: overflowProduced - overflowAcknowledged,
            overflowProduced: overflowProduced,
            autoWakeLanes: autoWakeLanes
        )
    }

    /// Replaces the Auto-wake membership carried by every subsequent snapshot of this reducer.
    package mutating func setAutoWakeLanes(_ lanes: [AutoWakeLane]) {
        autoWakeLanes = lanes
    }

    /// Starts collecting and silently baselines the current authoritative target states.
    ///
    /// `isEnabled` is an internal "this exact endpoint currently has collectable direct links"
    /// invariant, not a user preference: collection is an always-on property of a live, eligible
    /// direct oversight relationship.
    package mutating func enable(
        samples: [Sample],
        linkSetRevision: UInt64,
        deliverable: Bool = true,
        observedAt: Date = Date()
    ) {
        guard !samples.isEmpty else {
            invalidateLastLink(linkSetRevision: linkSetRevision)
            return
        }

        if isEnabled {
            reconcile(
                samples: samples,
                linkSetRevision: linkSetRevision,
                deliverable: deliverable,
                observedAt: observedAt
            )
            return
        }

        localInputFrontiers.removeAll()
        isEnabled = true
        isDeliverable = deliverable
        self.linkSetRevision = linkSetRevision
        pendingByReference.removeAll()
        pendingAttentionByReference.removeAll()
        clearOverseerMessages()
        lastObservedStatus = baselines(from: samples, observedAt: observedAt)
        advanceQueueRevision()
    }

    /// Disables delivery immediately and discards all observer-local queue state.
    package mutating func disable(linkSetRevision: UInt64) {
        let changed = isEnabled
            || isDeliverable
            || self.linkSetRevision != linkSetRevision
            || !lastObservedStatus.isEmpty
            || !pendingByReference.isEmpty
            || !pendingAttentionByReference.isEmpty
            || !pendingOverseerMessagesByReference.isEmpty
            || overflowProduced != overflowAcknowledged

        localInputFrontiers.removeAll()
        isEnabled = false
        isDeliverable = false
        self.linkSetRevision = linkSetRevision
        lastObservedStatus.removeAll()
        pendingByReference.removeAll()
        pendingAttentionByReference.removeAll()
        clearOverseerMessages()
        overflowAcknowledged = overflowProduced

        if changed {
            advanceQueueRevision()
        }
    }

    /// Reconciles one full authoritative target sample set.
    ///
    /// New references and references returning from `unavailable` are baselined. When delivery is
    /// temporarily unavailable, all current targets are continuously rebaselined and no history is
    /// accumulated.
    package mutating func reconcile(
        samples: [Sample],
        linkSetRevision: UInt64,
        deliverable: Bool,
        observedAt: Date = Date()
    ) {
        guard isEnabled else {
            if self.linkSetRevision != linkSetRevision {
                self.linkSetRevision = linkSetRevision
                advanceQueueRevision()
            }
            return
        }
        guard !samples.isEmpty else {
            invalidateLastLink(linkSetRevision: linkSetRevision)
            return
        }

        if !deliverable || !isDeliverable {
            let newBaselines = baselines(from: samples, observedAt: observedAt)
            let changed = self.linkSetRevision != linkSetRevision
                || isDeliverable != deliverable
                || lastObservedStatus != newBaselines
                || !pendingByReference.isEmpty
                || !pendingAttentionByReference.isEmpty
                || !pendingOverseerMessagesByReference.isEmpty
                || overflowProduced != overflowAcknowledged
            self.linkSetRevision = linkSetRevision
            localInputFrontiers.removeAll()
            isDeliverable = deliverable
            lastObservedStatus = newBaselines
            pendingByReference.removeAll()
            pendingAttentionByReference.removeAll()
            clearOverseerMessages()
            overflowAcknowledged = overflowProduced
            if changed {
                advanceQueueRevision()
            }
            return
        }

        var changed = self.linkSetRevision != linkSetRevision
        self.linkSetRevision = linkSetRevision

        let currentByReference = samplesByReference(samples)
        changed = retireInactiveAttention(samples: currentByReference) || changed
        let currentReferences = Set(currentByReference.keys)
        let removedReferences = Set(lastObservedStatus.keys).subtracting(currentReferences)
            .union(Set(pendingByReference.keys).subtracting(currentReferences))
            .union(Set(pendingAttentionByReference.keys).subtracting(currentReferences))
            .union(Set(pendingOverseerMessagesByReference.keys).subtracting(currentReferences))
            .union(Set(lastAcceptedOverseerMessageMonotonicByReference.keys).subtracting(currentReferences))
        if !removedReferences.isEmpty {
            changed = true
            for reference in removedReferences {
                lastObservedStatus.removeValue(forKey: reference)
                pendingByReference.removeValue(forKey: reference)
                pendingAttentionByReference.removeValue(forKey: reference)
                removePendingOverseerMessage(for: reference)
                lastAcceptedOverseerMessageMonotonicByReference.removeValue(forKey: reference)
            }
        }

        for sample in sortedSamples(currentByReference.values) {
            let reference = sample.reference
            let targetEndpointChanged =
                (lastObservedStatus[reference].map { $0.targetEndpoint != sample.targetEndpoint } ?? false)
                    || (pendingByReference[reference].map { $0.targetEndpoint != sample.targetEndpoint } ?? false)
                    || (pendingAttentionByReference[reference].map { $0.targetEndpoint != sample.targetEndpoint } ?? false)
                    || (pendingOverseerMessagesByReference[reference].map { $0.sourceEndpoint != sample.targetEndpoint } ?? false)
            if targetEndpointChanged {
                lastObservedStatus.removeValue(forKey: reference)
                pendingByReference.removeValue(forKey: reference)
                pendingAttentionByReference.removeValue(forKey: reference)
                removePendingOverseerMessage(for: reference)
                lastAcceptedOverseerMessageMonotonicByReference.removeValue(forKey: reference)
                changed = true
            }
            if sample.status == .unavailable {
                changed = lastObservedStatus.removeValue(forKey: reference) != nil || changed
                changed = pendingByReference.removeValue(forKey: reference) != nil || changed
                changed = pendingAttentionByReference.removeValue(forKey: reference) != nil || changed
                // A source status gap doesn't revoke the exact link or reset its message spacing.
                continue
            }

            let preceding = lastObservedStatus[reference]
            changed = noteNeedsUserEntry(sample: sample, preceding: preceding, observedAt: observedAt) || changed
            // Decoration is not status debt. Preserve occurrence/receipt identity and the status
            // timestamp even when a provider already holds a frozen claim with older cached facts.
            if let entry = pendingByReference[reference], entry.managedMetadata != sample.managedMetadata {
                pendingByReference[reference]?.managedMetadata = sample.managedMetadata
                changed = true
            }
            lastObservedStatus[reference] = Observation(sample: sample, observedAt: observedAt)
            if let attention = pendingAttentionByReference[reference], !attention.hasSameCurrentMetadata(as: sample) {
                pendingAttentionByReference[reference] = attention.refreshed(from: sample, observedAt: observedAt)
                changed = true
            } else if let attention = pendingAttentionByReference[reference], attention.managedMetadata != sample.managedMetadata {
                pendingAttentionByReference[reference]?.managedMetadata = sample.managedMetadata
                changed = true
            }

            guard let preceding else {
                changed = true
                continue
            }

            let priorStatus = preceding.status
            let statusChanged = priorStatus != sample.status
            let oldEntry = pendingByReference[reference]
            if statusChanged {
                changed = true
                let origin = oldEntry?.fromStatus ?? priorStatus
                if PendingEntry.isStatusEdge(from: origin, to: sample.status) {
                    nextChangeSequence += 1
                    pendingByReference[reference] = PendingEntry(
                        reference: reference,
                        targetEndpoint: sample.targetEndpoint,
                        targetSessionID: sample.targetSessionID,
                        displayName: sample.displayName,
                        fromStatus: origin,
                        toStatus: sample.status,
                        observedAt: observedAt,
                        idleForSend: sample.idleForSend,
                        idleSince: sample.idleSince,
                        waitingOn: sample.waitingOn,
                        latestVisibleAssistantPreview: sample.latestVisibleAssistantPreview,
                        changeSequence: nextChangeSequence,
                        edgeSequence: nextChangeSequence,
                        managedMetadata: sample.managedMetadata
                    )
                } else if oldEntry != nil {
                    pendingByReference.removeValue(forKey: reference)
                }
            } else if let oldEntry, !oldEntry.hasSameFinalMetadata(as: sample) {
                nextChangeSequence += 1
                pendingByReference[reference] = PendingEntry(
                    reference: reference,
                    targetEndpoint: sample.targetEndpoint,
                    targetSessionID: sample.targetSessionID,
                    displayName: sample.displayName,
                    fromStatus: oldEntry.fromStatus,
                    toStatus: sample.status,
                    observedAt: observedAt,
                    idleForSend: sample.idleForSend,
                    idleSince: sample.idleSince,
                    waitingOn: sample.waitingOn,
                    latestVisibleAssistantPreview: sample.latestVisibleAssistantPreview,
                    changeSequence: nextChangeSequence,
                    edgeSequence: oldEntry.edgeSequence,
                    managedMetadata: sample.managedMetadata
                )
                changed = true
            }
        }

        let overflowCount = enforcePendingBound()
        if overflowCount > 0 {
            overflowProduced += UInt64(overflowCount)
            changed = true
        }

        if changed {
            advanceQueueRevision()
        }
    }

    /// Stores one target-originated request under the already-baselined exact observer queue.
    ///
    /// This method never enables or rebaselines a reducer. The bridge must first prove that the
    /// reducer exists for the current exact grant and link-set revision; otherwise success here would
    /// be erased by the next `enable` and the target would have been lied to.
    package mutating func requestAttention(
        reference: DomainAgentSessionLinkReference,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        linkSetRevision: UInt64,
        requestedAt: Date = Date()
    ) -> AttentionRequestResult {
        guard isEnabled,
              isDeliverable,
              self.linkSetRevision == linkSetRevision,
              let observation = lastObservedStatus[reference],
              observation.targetEndpoint == targetEndpoint,
              observation.targetSessionID == targetSessionID,
              observation.status != .unavailable
        else {
            return .unavailable
        }
        switch insertAttention(observation: observation, reason: .requestedAttention, requestedAt: requestedAt) {
        case .inserted:
            advanceQueueRevision()
            return .accepted
        case .alreadyPending: return .accepted
        case .atCapacity: return .atCapacity
        }
    }

    /// Stores one immutable target-originated message under the already-baselined exact observer queue.
    ///
    /// Enforces one pending message per exact link (never overwrites or coalesces), ten-second
    /// monotonic producer spacing per exact link (refusal does not extend; expiry schedules no wake),
    /// and observer-wide caps of eight messages and 128,000 raw UTF-8 bytes.
    package mutating func enqueueOverseerMessage(
        reference: DomainAgentSessionLinkReference,
        sourceEndpoint: DomainAgentSessionLinkEndpointIdentity,
        linkSetRevision: UInt64,
        body: String,
        queuedAt: Date = Date(),
        nowMonotonic: ContinuousClock.Instant = ContinuousClock.now
    ) -> OverseerMessageEnqueueResult {
        guard isEnabled,
              isDeliverable,
              self.linkSetRevision == linkSetRevision,
              let observation = lastObservedStatus[reference],
              observation.targetEndpoint == sourceEndpoint,
              observation.targetSessionID == sourceEndpoint.sessionID,
              observation.status != .unavailable
        else {
            return .unavailable
        }
        guard pendingOverseerMessagesByReference[reference] == nil else {
            return .messagePending
        }
        if let lastAccepted = lastAcceptedOverseerMessageMonotonicByReference[reference],
           nowMonotonic < lastAccepted.advanced(by: Self.overseerMessageSpacingDuration)
        {
            return .rateLimited
        }
        let byteCount = body.utf8.count
        guard pendingOverseerMessagesByReference.count < Self.maximumPendingOverseerMessageCount,
              pendingOverseerMessageRawBytes + byteCount <= Self.maximumPendingOverseerMessageRawBytes
        else {
            return .queueFull
        }
        nextOverseerMessageSequence &+= 1
        let occurrence = OverseerMessageOccurrenceIdentity(
            queueEpoch: queueEpoch,
            reference: reference,
            messageSequence: nextOverseerMessageSequence
        )
        pendingOverseerMessagesByReference[reference] = PendingOverseerMessage(
            occurrence: occurrence,
            sourceEndpoint: sourceEndpoint,
            observerEndpoint: observerEndpoint,
            queuedAt: queuedAt,
            body: body
        )
        pendingOverseerMessageRawBytes += byteCount
        lastAcceptedOverseerMessageMonotonicByReference[reference] = nowMonotonic
        advanceQueueRevision()
        return .accepted
    }

    private mutating func removePendingOverseerMessage(for reference: DomainAgentSessionLinkReference) {
        if let removed = pendingOverseerMessagesByReference.removeValue(forKey: reference) {
            pendingOverseerMessageRawBytes = max(0, pendingOverseerMessageRawBytes - removed.rawByteCount)
        }
    }

    private mutating func clearOverseerMessages() {
        pendingOverseerMessagesByReference.removeAll()
        pendingOverseerMessageRawBytes = 0
        lastAcceptedOverseerMessageMonotonicByReference.removeAll()
    }

    private enum AttentionInsertion: Equatable {
        case inserted, alreadyPending, atCapacity
    }

    private mutating func insertAttention(
        observation: Observation,
        reason: PendingAttentionRequest.Reason,
        requestedAt: Date
    ) -> AttentionInsertion {
        let reference = observation.sample.reference
        guard pendingAttentionByReference[reference] == nil else { return .alreadyPending }
        guard pendingAttentionByReference.count < Self.maximumPendingAttentionRequestCount else { return .atCapacity }
        nextAttentionSequence &+= 1
        let occurrence = AttentionOccurrenceIdentity(
            queueEpoch: queueEpoch,
            reference: reference,
            attentionSequence: nextAttentionSequence
        )
        pendingAttentionByReference[reference] = PendingAttentionRequest(
            occurrence: occurrence,
            targetEndpoint: observation.targetEndpoint,
            targetSessionID: observation.targetSessionID,
            requestedAt: requestedAt,
            displayName: observation.sample.displayName,
            status: observation.status,
            observedAt: observation.observedAt,
            idleForSend: observation.sample.idleForSend,
            idleSince: observation.sample.idleSince,
            waitingOn: observation.sample.waitingOn,
            latestVisibleAssistantPreview: observation.sample.latestVisibleAssistantPreview,
            managedMetadata: observation.sample.managedMetadata,
            reason: reason
        )
        return .inserted
    }

    /// Retire invalid lanes and ended waits before offering entries, regardless of target ordering.
    private mutating func retireInactiveAttention(samples: [DomainAgentSessionLinkReference: Sample]) -> Bool {
        let retired = pendingAttentionByReference.values.filter { attention in
            guard let sample = samples[attention.reference], sample.status != .unavailable,
                  sample.targetEndpoint == attention.targetEndpoint,
                  sample.targetSessionID == attention.targetSessionID else { return true }
            return attention.reason == .needsUser && !sample.needsUser
        }
        for attention in retired {
            pendingAttentionByReference.removeValue(forKey: attention.reference)
        }
        return !retired.isEmpty
    }

    private mutating func noteNeedsUserEntry(sample: Sample, preceding: Observation?, observedAt: Date) -> Bool {
        guard let preceding, preceding.status != .unavailable,
              preceding.targetEndpoint == sample.targetEndpoint,
              preceding.targetSessionID == sample.targetSessionID,
              !preceding.sample.needsUser, sample.needsUser,
              (!preceding.sample.hasPendingInteraction && sample.hasPendingInteraction)
              || (preceding.sample.supplementalNeedsUser == false && sample.supplementalNeedsUser == true)
        else { return false }
        return insertAttention(
            observation: Observation(sample: sample, observedAt: observedAt),
            reason: .needsUser, requestedAt: observedAt
        ) == .inserted
    }

    /// Applies an accepted provider receipt monotonically within this reducer's queue epoch.
    package mutating func apply(_ receipt: Receipt) {
        guard receipt.queueEpoch == queueEpoch,
              receipt.queueRevision <= queueRevision
        else { return }

        var changed = false

        // Attention is occurrence-qualified and settles independently of the aggregate
        // receipt watermark. An older claim may physically arrive after a newer receipt that did
        // not render this occurrence; refusing it solely for age would leave accepted attention owed.
        for occurrence in receipt.deliveredAttentionOccurrences {
            guard let current = pendingAttentionByReference[occurrence.reference],
                  current.occurrence == occurrence
            else { continue }
            pendingAttentionByReference.removeValue(forKey: occurrence.reference)
            changed = true
        }

        // Overseer messages are occurrence-qualified too: a stale receipt can never clear a
        // successor occurrence, and an unaccepted dispatch leaves the message pending.
        for occurrence in receipt.deliveredOverseerMessageOccurrences {
            guard let current = pendingOverseerMessagesByReference[occurrence.reference],
                  current.occurrence == occurrence
            else { continue }
            removePendingOverseerMessage(for: occurrence.reference)
            changed = true
        }

        // Each receipt names only rendered rows; a newer partial receipt may omit these statuses.
        for delivered in receipt.deliveredStatuses {
            guard let current = pendingByReference[delivered.reference],
                  current.targetEndpoint == delivered.targetEndpoint,
                  current.toStatus == delivered.toStatus,
                  current.changeSequence <= delivered.changeSequence
            else { continue }
            pendingByReference.removeValue(forKey: delivered.reference)
            changed = true
        }

        if receipt.queueRevision > lastAcceptedReceiptRevision {
            lastAcceptedReceiptRevision = receipt.queueRevision

            overflowAcknowledged = max(
                overflowAcknowledged,
                min(receipt.overflowProducedThrough, overflowProduced)
            )
            changed = true
        }

        if changed {
            advanceQueueRevision()
        }
    }

    private var orderedPendingEntries: [PendingEntry] {
        pendingByReference.values.sorted(by: Self.entryPrecedes)
    }

    private var orderedPendingAttentionRequests: [PendingAttentionRequest] {
        pendingAttentionByReference.values.sorted(by: Self.attentionRequestPrecedes)
    }

    private var orderedPendingOverseerMessages: [PendingOverseerMessage] {
        pendingOverseerMessagesByReference.values.sorted(by: Self.overseerMessagePrecedes)
    }

    private mutating func invalidateLastLink(linkSetRevision: UInt64) {
        disable(linkSetRevision: linkSetRevision)
    }

    private mutating func advanceQueueRevision() {
        queueRevision += 1
    }

    private func baselines(
        from samples: [Sample],
        observedAt: Date
    ) -> [DomainAgentSessionLinkReference: Observation] {
        var result: [DomainAgentSessionLinkReference: Observation] = [:]
        for sample in sortedSamples(samples) where sample.status != .unavailable {
            result[sample.reference] = Observation(sample: sample, observedAt: observedAt)
        }
        return result
    }

    private func samplesByReference(
        _ samples: [Sample]
    ) -> [DomainAgentSessionLinkReference: Sample] {
        var result: [DomainAgentSessionLinkReference: Sample] = [:]
        for sample in sortedSamples(samples) {
            result[sample.reference] = sample
        }
        return result
    }

    private func sortedSamples(_ samples: some Sequence<Sample>) -> [Sample] {
        samples.sorted {
            let leftTarget = $0.targetSessionID.uuidString
            let rightTarget = $1.targetSessionID.uuidString
            if leftTarget != rightTarget {
                return leftTarget < rightTarget
            }
            let leftLink = $0.reference.linkID.uuidString
            let rightLink = $1.reference.linkID.uuidString
            if leftLink != rightLink {
                return leftLink < rightLink
            }
            if $0.reference.generation != $1.reference.generation {
                return $0.reference.generation < $1.reference.generation
            }
            return $0.status.rawValue < $1.status.rawValue
        }
    }

    private mutating func enforcePendingBound() -> Int {
        let overflowCount = max(0, pendingByReference.count - Self.maximumPendingTargetCount)
        guard overflowCount > 0 else { return 0 }
        for entry in orderedPendingEntries.prefix(overflowCount) {
            pendingByReference.removeValue(forKey: entry.reference)
        }
        return overflowCount
    }

    private static func entryPrecedes(_ lhs: PendingEntry, _ rhs: PendingEntry) -> Bool {
        if lhs.changeSequence != rhs.changeSequence {
            return lhs.changeSequence < rhs.changeSequence
        }
        return lhs.targetSessionID.uuidString < rhs.targetSessionID.uuidString
    }

    private static func attentionRequestPrecedes(
        _ lhs: PendingAttentionRequest,
        _ rhs: PendingAttentionRequest
    ) -> Bool {
        if lhs.occurrence.attentionSequence != rhs.occurrence.attentionSequence {
            return lhs.occurrence.attentionSequence < rhs.occurrence.attentionSequence
        }
        if lhs.targetSessionID != rhs.targetSessionID {
            return lhs.targetSessionID.uuidString < rhs.targetSessionID.uuidString
        }
        if lhs.reference.linkID != rhs.reference.linkID {
            return lhs.reference.linkID.uuidString < rhs.reference.linkID.uuidString
        }
        return lhs.reference.generation < rhs.reference.generation
    }

    private static func overseerMessagePrecedes(
        _ lhs: PendingOverseerMessage,
        _ rhs: PendingOverseerMessage
    ) -> Bool {
        if lhs.occurrence.messageSequence != rhs.occurrence.messageSequence {
            return lhs.occurrence.messageSequence < rhs.occurrence.messageSequence
        }
        if lhs.sourceSessionID != rhs.sourceSessionID {
            return lhs.sourceSessionID.uuidString < rhs.sourceSessionID.uuidString
        }
        if lhs.reference.linkID != rhs.reference.linkID {
            return lhs.reference.linkID.uuidString < rhs.reference.linkID.uuidString
        }
        return lhs.reference.generation < rhs.reference.generation
    }
}
