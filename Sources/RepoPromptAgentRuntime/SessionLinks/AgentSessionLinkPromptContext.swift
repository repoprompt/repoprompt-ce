import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

// The claim/receipt owner of the oversight subsystem.
//
// This file owns what a provider was actually sent: the agent-facing link inventory, the prompt
// epoch and eligibility that decide whether a supplement may ride on a dispatch, the immutable
// outbound claim with its passive-batch receipt (exact status rows and attention occurrence
// identities), and the store that reserves, accepts, or abandons those claims. It authors no prompt
// text. Every string and every byte-budget decision comes from `AgentSessionLinkPrompts.rendered(_:)`,
// which this file calls exactly once per claim; `AgentSessionLinkPromptComposer` only appends the
// finished fragment. Coordinates with `AgentModeViewModel+SessionLinkPrompt` (the window-local seam
// that builds render requests from live state) and `AgentSessionLinkPassiveStatusNotices` (whose
// snapshot is the input and whose receipt application is the output). Invariant: acceptance is
// occurrence-qualified — a receipt removes only what its own rendered batch named, so a stale or
// out-of-order receipt can never clear a successor occurrence.

// MARK: - Prompt inventory

/// One overseen target as the agent-facing prompt sees it.
///
/// Deliberately narrower than `DomainAgentSessionLinkInventoryItem`: link IDs, generations, and the
/// observer's own session ID are authority bookkeeping the model never needs, and only the target
/// workspace UUID is needed to build its navigation address.
package struct AgentSessionLinkPromptInventoryItem: Hashable {
    package let targetWorkspaceID: UUID?
    package let targetSessionID: UUID
    package let displayName: String?
    package let capabilityNames: [String]
    package let createdByYou: Bool
    /// Hidden exact-grant identity used only to fence passive attention delivery.
    ///
    /// It is never rendered. Fixtures may omit it, but an attention request then fails closed rather
    /// than falling back to the target UUID and accidentally surviving unlink/relink.
    package let reference: DomainAgentSessionLinkReference?

    package init(
        targetSessionID: UUID,
        displayName: String?,
        capabilityNames: [String],
        reference: DomainAgentSessionLinkReference? = nil,
        createdByYou: Bool = false,
        targetWorkspaceID: UUID? = nil
    ) {
        self.targetWorkspaceID = targetWorkspaceID
        self.targetSessionID = targetSessionID
        // Re-normalized here rather than trusted from the authority: the renderer's byte budget is
        // only meaningful if the caps hold at the exact value it renders.
        self.displayName = DomainAgentSessionLinkTextBudget.normalized(
            displayName,
            maxBytes: DomainAgentSessionLinkTextBudget.displayNameMaxBytes
        )
        self.capabilityNames = capabilityNames.sorted()
        self.reference = reference
        self.createdByYou = createdByYou
    }
}

/// The observer-scoped inventory an oversight supplement renders from.
///
/// `linkSetRevision` advances **only** when this observer's grant membership changes. Target status
/// transitions and display-name refreshes advance the authority revision instead, so they can never
/// re-inject a supplement.
package struct AgentSessionLinkPromptInventory: Hashable {
    package let observerSessionID: UUID
    package let linkSetRevision: UInt64
    /// Sorted by target UUID so two renders of the same membership are byte-identical.
    package let items: [AgentSessionLinkPromptInventoryItem]

    package init(
        observerSessionID: UUID,
        linkSetRevision: UInt64,
        items: [AgentSessionLinkPromptInventoryItem]
    ) {
        self.observerSessionID = observerSessionID
        self.linkSetRevision = linkSetRevision
        self.items = items.sorted { $0.targetSessionID.uuidString < $1.targetSessionID.uuidString }
    }

    package init(
        _ inventory: DomainAgentSessionLinkInventory,
        createdByYou: (UUID) -> Bool = { _ in false }
    ) {
        self.init(
            observerSessionID: inventory.sessionID,
            linkSetRevision: inventory.linkSetRevision,
            items: inventory.items.map { item in
                AgentSessionLinkPromptInventoryItem(
                    targetSessionID: item.targetSessionID,
                    displayName: item.displayName,
                    capabilityNames: item.capabilityNames,
                    reference: DomainAgentSessionLinkReference(
                        linkID: item.linkID,
                        generation: item.generation
                    ),
                    createdByYou: createdByYou(item.targetSessionID),
                    targetWorkspaceID: item.targetWorkspaceID
                )
            }
        )
    }

    /// An observer that has never held a link. Rendering never happens from this value; it exists so
    /// a session with no published inventory has a well-defined revision to compare against.
    package static func empty(observerSessionID: UUID) -> AgentSessionLinkPromptInventory {
        AgentSessionLinkPromptInventory(
            observerSessionID: observerSessionID,
            linkSetRevision: 0,
            items: []
        )
    }

    package var isEmpty: Bool {
        items.isEmpty
    }
}

// MARK: - Claim epoch

/// Opaque, never-reused identifier for one epoch of one observer's claim state.
///
/// Deliberately not a counter and not the `AgentSessionLinkPromptEpoch` identity: both are reusable
/// after the store forgets an observer — a counter restarts, and an identity repeats whenever the
/// same incarnation is republished to. Only a fresh value per epoch makes a stale claim from a
/// forgotten incarnation unmatchable by construction.
package struct AgentSessionLinkPromptEpochToken: Hashable {
    private let rawValue: UUID

    package init() {
        rawValue = UUID()
    }
}

package enum AgentQuietCheckInMode: Hashable {
    case selfNoopTool
    case exactZeroToolToken

    package static let exactToken = "[rp:noop]"

    package static func isTokenBoundaryWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 13 || byte == 10
    }
}

/// Exhaustive, nonlocalized identity of the **provider context** a supplement is rendered for.
///
/// Deliberately one case per `AgentProviderKind` rather than a collapsed "renders the same today"
/// grouping, and deliberately not derived from a provider's localized display name. Two things ride
/// on it: the model-visible tool reference the fragment names, and the fact that switching providers
/// rebuilds the conversation the fragment was rendered into. Both are cheaper to over-report — one
/// redundant supplement — than to miss, and the exhaustive switch below forces a new provider kind
/// to state its own answer instead of inheriting one.
package enum AgentSessionLinkPromptProviderContext: String, Hashable, CaseIterable {
    package var quietMode: AgentQuietCheckInMode? {
        switch self {
        case .antigravity: .exactZeroToolToken
        case .claudeCode, .codexExec: .selfNoopTool
        // Devin remains unsupported until its raw negative-evidence qualification closes.
        case .unselected, .claudeCodeGLM, .kimiCode, .customClaudeCompatible, .openCode, .cursor, .grokBuild, .devin: nil
        }
    }

    /// No provider has been selected for this session yet.
    case unselected
    case codexExec
    case claudeCode
    case claudeCodeGLM
    case kimiCode
    case customClaudeCompatible
    case openCode
    case cursor
    case grokBuild
    case antigravity
    case devin

    package init(agentKind: AgentProviderKind?) {
        guard let agentKind else {
            self = .unselected
            return
        }
        switch agentKind {
        case .codexExec: self = .codexExec
        case .claudeCode: self = .claudeCode
        case .claudeCodeGLM: self = .claudeCodeGLM
        case .kimiCode: self = .kimiCode
        case .customClaudeCompatible: self = .customClaudeCompatible
        case .openCode: self = .openCode
        case .cursor: self = .cursor
        case .grokBuild: self = .grokBuild
        case .antigravity: self = .antigravity
        case .devin: self = .devin
        }
    }
}

/// Identity of one observer *incarnation, provider context, and eligibility state*.
///
/// Acknowledgement bookkeeping keyed by session UUID alone is wrong three times over. An in-place
/// rebind or a reopened tab reusing the same UUID is a different agent that must be taught oversight
/// from scratch; a provider change hands the same agent a differently named tool inside a
/// reconstructed context; and an eligibility flip changes what the observer is allowed to be told at
/// an unchanged membership revision. Every one of those transitions mints a new epoch, and a claim
/// rendered in a prior epoch can never be acknowledged.
package struct AgentSessionLinkPromptEpoch: Hashable {
    /// The exact live incarnation this claim state belongs to.
    package let endpoint: DomainAgentSessionLinkEndpointIdentity
    /// Whether this incarnation may currently be told about its links at all.
    package let allowsSupplement: Bool
    /// Which provider runtime this incarnation is currently bound to.
    package let providerContext: AgentSessionLinkPromptProviderContext
    /// The model-visible oversight tool name for `providerContext`.
    ///
    /// Carried on the epoch rather than recomputed at render time so the reference a fragment names
    /// and the reference its cache is keyed by cannot disagree.
    package let toolReference: String

    /// The defaults are the exact pair `agentKind: nil` produces, so an epoch built without provider
    /// context is self-consistent rather than a mismatched discriminator/reference combination.
    package init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        allowsSupplement: Bool,
        providerContext: AgentSessionLinkPromptProviderContext = .unselected,
        toolReference: String = MCPWindowToolName.agentSessionLink
    ) {
        self.endpoint = endpoint
        self.allowsSupplement = allowsSupplement
        self.providerContext = providerContext
        self.toolReference = toolReference
    }

    /// Derives both provider-context fields from one agent kind, which is the only supported way to
    /// build them in production.
    package init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        allowsSupplement: Bool,
        agentKind: AgentProviderKind?
    ) {
        self.init(
            endpoint: endpoint,
            allowsSupplement: allowsSupplement,
            providerContext: AgentSessionLinkPromptProviderContext(agentKind: agentKind),
            toolReference: AgentSessionLinkPrompts.toolReference(agentKind: agentKind)
        )
    }

    /// Whether `other` names the same agent *and* the same provider context, differing at most in the
    /// reversible eligibility bit.
    ///
    /// This is the line between a reset that clears acknowledgement bookkeeping and one that only
    /// retires rendered fragments: eligibility flips back, an incarnation or provider change does not.
    package func hasSameProviderIncarnation(as other: AgentSessionLinkPromptEpoch) -> Bool {
        endpoint == other.endpoint
            && providerContext == other.providerContext
            && toolReference == other.toolReference
    }
}

// MARK: - Supplement decision

/// What, if anything, the next accepted logical dispatch owes this observer **about its membership**.
///
/// Deliberately not extended with a passive-status case. Membership context and a coalesced status
/// batch can both be owed on one dispatch, so they are separate optional components of a single
/// claim rather than mutually exclusive kinds.
package enum AgentSessionLinkPromptSupplementKind: String, Hashable {
    /// The current overseen-session inventory and its usage guidance.
    case inventory
    /// The closing notice for an observer that is allowed to see its inventory and has none left:
    /// membership is genuinely empty, so the end is real and the notice may say so.
    case revocation
    /// The closing notice for an observer that is currently barred from being told about its links,
    /// with or without a membership change behind that suppressed window. Deliberately says nothing
    /// about membership: the grants behind the retracted list may or may not still exist.
    case suspension
}

/// Pure decision over membership revisions and current eligibility.
///
/// Kept free of view-model, authority, and provider types so the whole injection policy — including
/// the "settled membership and guidance go quiet" and "at most one final revocation" rules —
/// is a truth table rather than an integration behaviour.
///
/// Every input is a fact the caller states outright. Nothing here reconstructs *why* an inventory is
/// empty from the shape of the other arguments: the one time it did, it inferred a terminal
/// revocation from revision movement and announced the end of oversight to an observer whose
/// remaining links were live.
package enum AgentSessionLinkPromptSupplementDecision {
    /// - Parameters:
    ///   - currentRevision: this observer's live link-set membership revision.
    ///   - hasLinks: whether the **effective** inventory — what this observer may be told about — is
    ///     non-empty.
    ///   - isEligibilitySuppressed: whether this observer is currently barred from being told about
    ///     its links at all, which is the one reason an effective inventory can be empty while
    ///     authoritative membership is not. Deliberately has no default: it is the fact whose loss at
    ///     this boundary produced a terminal notice for a reversible state, and a caller that cannot
    ///     say which kind of empty it holds has no business classifying the closing notice.
    ///   - lastAcceptedRevision: the membership revision most recently acknowledged by an accepted
    ///     dispatch, or `nil` when this observer has never accepted a supplement.
    ///   - lastAcceptedHadLinks: whether that acknowledged supplement named at least one target.
    ///   - possiblyDeliveredLinkRevision: the newest revision whose link-naming fragment was handed
    ///     to a dispatch and never acknowledged, or `nil` when no such ambiguity exists. Defaults to
    ///     `nil` so a caller reasoning purely about acknowledged state reads the same truth table it
    ///     always did.
    package static func decide(
        currentRevision: UInt64,
        hasLinks: Bool,
        isEligibilitySuppressed: Bool,
        lastAcceptedRevision: UInt64?,
        lastAcceptedHadLinks: Bool,
        possiblyDeliveredLinkRevision: UInt64? = nil,
        acceptedInventoryGuidanceRevision: UInt64? = AgentSessionLinkPrompts.currentInventoryGuidanceRevision,
        currentInventoryGuidanceRevision: UInt64 = AgentSessionLinkPrompts.currentInventoryGuidanceRevision
    ) -> AgentSessionLinkPromptSupplementKind? {
        // Already acknowledged for this exact membership and inventory-guidance state: later turns
        // are quiet. Status changes and renames do not advance either revision.
        //
        // The acknowledged state is `(revision, hadLinks)` rather than the revision alone. Eligibility
        // loss empties the effective inventory while deliberately preserving the revision
        // (`AgentSessionLinkPromptEligibility.effectiveInventory`), so a revision-only comparison
        // would silence the one closing notice that contract promises and leave the model believing
        // it can still oversee.
        //
        // An acknowledged *empty* state settles only while nothing naming a target may have reached
        // the model since. Same-revision eligibility can flip repeatedly, so an acknowledged
        // suspension followed by a restored inventory whose acceptance signal was lost lands back on
        // this identical pair: the state matches, yet the model may now hold an inventory that
        // postdates the notice. `possiblyDeliveredLinkRevision` is the only witness to that, and an
        // acknowledged closing notice is what clears it — so requiring it to be absent keeps the
        // empty state settled after exactly one notice while still erring toward over-notifying.
        if let lastAcceptedRevision,
           lastAcceptedRevision == currentRevision,
           lastAcceptedHadLinks == hasLinks,
           !hasLinks || (acceptedInventoryGuidanceRevision ?? 0) >= currentInventoryGuidanceRevision,
           hasLinks || possiblyDeliveredLinkRevision == nil
        {
            return nil
        }
        if hasLinks { return .inventory }
        // No links now. A closing notice is only meaningful to an agent that was actually told it was
        // overseeing something: an add-then-revoke that never reached a dispatch leaves the model with
        // no oversight context to retract, and announcing one would be pure noise.
        //
        // "Told" deliberately includes *may have been told*. An acknowledgement proves a fragment
        // landed, but its absence proves nothing: a dispatch the provider accepted whose acceptance
        // signal never made it back leaves no acknowledged state at all, and the membership change
        // that retires its pending claim erases the last trace of it. Closing on the union of the two
        // costs an agent that never saw the inventory one stray sentence; closing on the
        // acknowledgement alone strands an agent that did see it believing it still oversees a
        // session it can no longer reach.
        guard hasExposedLinkInventory(
            lastAcceptedRevision: lastAcceptedRevision,
            lastAcceptedHadLinks: lastAcceptedHadLinks,
            possiblyDeliveredLinkRevision: possiblyDeliveredLinkRevision
        ) else { return nil }
        // Two different empties reach this point and the model must not be told the same thing about
        // them. Which one this is, is *stated* rather than inferred: `isEligibilitySuppressed` is the
        // same eligibility bit that emptied the effective inventory in the first place
        // (`AgentSessionLinkPromptEligibility.effectiveInventory`), carried down instead of being
        // reconstructed here.
        //
        // It used to be reconstructed as `exposedRevision == currentRevision`, on the theory that a
        // real revocation always arrives at a newer revision than the inventory the model holds. That
        // premise is true but not sufficient: the authority advances this observer's revision on
        // *every* membership mutation, including revoking one target while others remain
        // (`DomainAgentSessionLinkAuthority`, revoke path). A partial change during a suppressed
        // window was therefore indistinguishable from "your last link is gone", and the observer was
        // handed the terminal "re-add it through the Oversee control" wording while the rest of its
        // links were live and about to reappear.
        //
        // The replacement rule has no arithmetic in it: **while an observer is suppressed, no notice
        // may be terminal**, because eligibility can return at any moment and re-teach whatever
        // membership is authoritative then. Terminal revocation is reserved for an observer that is
        // allowed to see its inventory and whose inventory is genuinely empty — the only state in
        // which "you are no longer overseeing any session" is both true and complete.
        //
        // Where the two coincide — suppressed *and* authoritatively empty — the notice is
        // deliberately still the suspension. The terminal wording names re-adding through Oversee as
        // the remedy, which would restore nothing while this session remains ineligible, so it is the
        // overclaiming half of the pair.
        //
        // What that costs is stated rather than hidden, because the state machine does not guarantee
        // a terminal notice ever follows. If that suspension is acknowledged and eligibility later
        // returns to empty membership, the restoration re-owe
        // (`ObserverState.reoweInventoryOnRestoredEligibility`) clears the acknowledgement, but the
        // acknowledged closing notice already cleared the exposure mark — so `hasExposedLinkInventory`
        // finds nothing to close out and the observer is never told oversight ended for good. That is
        // survivable only because the suspension wording is true in that state too: it retracts the
        // list and forbids every use of oversight without claiming the grants survived, so the model
        // is left conservative rather than misinformed.
        //
        // Consequence worth naming: the closing kind is now a function of the *epoch*, and an
        // eligibility flip already mints a new epoch. Within one epoch it can no longer change under a
        // pending claim's feet — which is exactly the drift the revision-derived version allowed, and
        // why `kind` still does not need to be part of the acknowledged state.
        return isEligibilitySuppressed ? .suspension : .revocation
    }

    /// Whether this observer holds, or may hold, an inventory that names a target.
    ///
    /// `false` means nothing naming a target has ever reached a dispatch, so there is nothing to
    /// close out. The two inputs are unioned rather than ranked: an acknowledged inventory and an
    /// unacknowledged one can coexist at different revisions, and either one is enough to owe the
    /// model a closing notice.
    ///
    /// Deliberately a `Bool` and not the newest exposed revision. It *was* the revision, and
    /// comparing that number against the current one is precisely how a reversible suspension came to
    /// be announced as a terminal revocation. Nothing needs the number, so nothing is offered it.
    private static func hasExposedLinkInventory(
        lastAcceptedRevision: UInt64?,
        lastAcceptedHadLinks: Bool,
        possiblyDeliveredLinkRevision: UInt64?
    ) -> Bool {
        let acknowledged = lastAcceptedHadLinks ? lastAcceptedRevision : nil
        return acknowledged != nil || possiblyDeliveredLinkRevision != nil
    }

    /// Whether acknowledging `claim` moves the accepted *membership* state forward. Inventory
    /// guidance has its own monotone acknowledgement in `accept(_:)` before this gate.
    ///
    /// A strictly newer revision always does. At an unchanged revision, either direction of the
    /// `hadLinks` flip does, because those are exactly the supplements `decide` newly emits for an
    /// unchanged revision: `true → false` is the eligibility-loss suspension — an unchanged revision
    /// can only empty by way of suppression, so it is never the terminal notice — and `false → true`
    /// is the restoration that follows when eligibility returns before membership changes again.
    /// Leaving either unacknowledged re-emits it on every subsequent accepted dispatch forever.
    ///
    /// This function deliberately does **not** try to distinguish a legitimate restoration from a
    /// late in-flight retry carrying pre-loss state — at a fixed revision and epoch the two are
    /// identical values. That distinction is the epoch's job:
    /// `AgentSessionLinkOutboundPromptClaimStore.accept(_:)` refuses any claim minted in a prior
    /// incarnation/eligibility epoch before it ever reaches this rule.
    package static func isForwardAcknowledgement(
        lastAcceptedRevision: UInt64?,
        lastAcceptedHadLinks: Bool,
        claimRevision: UInt64,
        claimHasLinks: Bool
    ) -> Bool {
        guard let lastAcceptedRevision else { return true }
        if claimRevision > lastAcceptedRevision { return true }
        guard claimRevision == lastAcceptedRevision else { return false }
        return lastAcceptedHadLinks != claimHasLinks
    }
}

// MARK: - Outbound claim

/// What one render was asked to produce for a single logical dispatch.
///
/// Membership context and a passive status batch can both be owed on one dispatch, so this is a pair
/// of optionals rather than a single mutually exclusive kind. At least one is always present: the
/// store never calls a renderer for a dispatch that owes nothing.
package struct AgentSessionLinkPromptRenderRequest {
    /// The membership supplement owed, or `nil` when only passive status is owed.
    package let membershipKind: AgentSessionLinkPromptSupplementKind?
    /// The membership this render may name. Always the *effective* inventory.
    package let inventory: AgentSessionLinkPromptInventory
    /// The deliverable passive batch offered to this render, or `nil` when none is owed. Already
    /// fenced by the store against endpoint, eligibility, revision, and grant membership.
    package let passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot?
    /// The model-visible tool name this fragment must use, taken from the epoch that keys its cache.
    ///
    /// Handed to the renderer rather than resolved by it, so the reference a fragment names and the
    /// provider context that decides when that fragment goes stale are the same value by construction.
    package let toolReference: String
    /// How much lane-update trust guidance this render owes, decided by the store from the last
    /// revision this observer physically accepted in this provider context.
    package let laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode
    /// Initial idle-follow-up routine qualification, never a copy-emission switch on its own.
    package let routineQuietMode: AgentQuietCheckInMode?
    package let providerContext: AgentSessionLinkPromptProviderContext
    /// Exact overseer message occurrence required by a message-admitted wake, or `nil` to select
    /// the oldest eligible pending message deterministically.
    package let requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity?

    package init(
        membershipKind: AgentSessionLinkPromptSupplementKind?,
        inventory: AgentSessionLinkPromptInventory,
        passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot?,
        toolReference: String = MCPWindowToolName.agentSessionLink,
        laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode = .full,
        routineQuietMode: AgentQuietCheckInMode? = nil,
        providerContext: AgentSessionLinkPromptProviderContext = .unselected,
        requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? = nil
    ) {
        self.membershipKind = membershipKind
        self.inventory = inventory
        self.passiveNotices = passiveNotices
        self.toolReference = toolReference
        self.laneGuidanceMode = laneGuidanceMode
        self.routineQuietMode = routineQuietMode
        self.providerContext = providerContext
        self.requiredOverseerMessageOccurrence = requiredOverseerMessageOccurrence
    }
}

/// One rendered fragment plus a truthful account of what of the passive batch it actually contains.
///
/// The renderer, not the store, owns the shared byte budget, so only the renderer can identify the
/// deterministic passive subset the fragment actually contains. A receipt is minted from exactly
/// that subset; any offered rows absent from it remain queued for a later accepted delivery.
package struct AgentSessionLinkPromptRenderResult {
    /// What one render actually put in front of the model for the batch it was offered.
    ///
    /// Empty `entries` with a non-`nil` value is a real, deliverable state — the overflow-only
    /// envelope — which is why presence is modelled by the optional rather than by the entry count.
    package struct RenderedPassiveBatch: Equatable {
        /// Entries actually rendered into `fragment`, in the order they appear.
        package let entries: [AgentSessionLinkPassiveStatusNotices.PendingEntry]
        /// Attention requests actually rendered into `fragment`, including immutable occurrences.
        package let attentionRequests: [AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest]
        /// At most one overseen-session message actually rendered into `fragment`.
        package let overseerMessage: AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage?
        /// The absolute producer-side overflow watermark the rendered envelope accounted for. Never
        /// the displayed omitted delta, which cannot be acknowledged without under-counting.
        package let overflowProducedThrough: UInt64
        /// Whether the rendered envelope actually disclosed dropped, unattributed changes.
        ///
        /// Separate from `overflowProducedThrough`, and not derivable from it: the watermark is an
        /// absolute producer position that stays nonzero forever once any overflow has been
        /// acknowledged, while this says whether *this* envelope showed a nonzero omitted count.
        /// Only the renderer knows that, and only the local display sentence consumes it.
        package let includesUnattributedOverflow: Bool
        /// Whether the `<repoprompt_session_oversight_status_changes>` envelope (and its lane
        /// guidance) was actually rendered. False for a message-only render.
        package let renderedStatusEnvelope: Bool

        package init(
            entries: [AgentSessionLinkPassiveStatusNotices.PendingEntry],
            attentionRequests: [AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest] = [],
            overseerMessage: AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage? = nil,
            overflowProducedThrough: UInt64,
            includesUnattributedOverflow: Bool,
            renderedStatusEnvelope: Bool = true
        ) {
            self.entries = entries
            self.attentionRequests = attentionRequests
            self.overseerMessage = overseerMessage
            self.overflowProducedThrough = overflowProducedThrough
            self.includesUnattributedOverflow = includesUnattributedOverflow
            self.renderedStatusEnvelope = renderedStatusEnvelope
        }
    }

    package let fragment: String
    /// Typed fragment without the independent overseer message block (or `nil` if no overseer
    /// message was rendered or if the fragment had only the overseer message).
    package let fragmentWithoutOverseerMessage: String?
    /// The passive component of `fragment`, or `nil` when the render carried none at all.
    package let passiveBatch: RenderedPassiveBatch?
    package let routineQuietMode: AgentQuietCheckInMode?

    package init(
        fragment: String,
        fragmentWithoutOverseerMessage: String? = nil,
        passiveBatch: RenderedPassiveBatch? = nil,
        routineQuietMode: AgentQuietCheckInMode? = nil
    ) {
        self.fragment = fragment
        self.fragmentWithoutOverseerMessage = fragmentWithoutOverseerMessage
        self.passiveBatch = passiveBatch
        self.routineQuietMode = routineQuietMode
    }
}

/// A rendered supplement reserved for one logical dispatch.
///
/// The claim is provider-neutral: adapters differ only in *when* they compose and *what signal*
/// counts as acceptance, never in what the fragment says.
///
/// One claim can carry a membership component, a passive status component, or both, because both can
/// be owed on the same dispatch. They are acknowledged independently and by different owners: the
/// claim store settles membership, while the bridge-owned queue settles the passive receipt.
package struct AgentSessionLinkOutboundPromptClaim: Hashable {
    /// The membership half: what this fragment told the model about its overseen-session list.
    package struct MembershipComponent: Hashable {
        package let linkSetRevision: UInt64
        package let kind: AgentSessionLinkPromptSupplementKind
        package let hasLinks: Bool

        package init(
            linkSetRevision: UInt64,
            kind: AgentSessionLinkPromptSupplementKind,
            hasLinks: Bool
        ) {
            self.linkSetRevision = linkSetRevision
            self.kind = kind
            self.hasLinks = hasLinks
        }
    }

    /// Identity of the passive queue state one fragment was rendered *against*.
    ///
    /// Recorded even when the batch did not fit the byte budget, because it is what decides whether a
    /// retry of the same dispatch may reuse this fragment: the fragment is only current while the
    /// queue it was rendered against still is.
    package struct PassiveQueueFingerprint: Hashable {
        package let queueEpoch: UUID
        package let queueRevision: UInt64

        package init(queueEpoch: UUID, queueRevision: UInt64) {
            self.queueEpoch = queueEpoch
            self.queueRevision = queueRevision
        }
    }

    /// The acknowledgement owed to the passive queue once the provider accepts this dispatch.
    ///
    /// Present only when the batch was actually rendered into `fragment`. It names the exact observer
    /// incarnation whose queue produced it, so a receipt can never be applied to a replacement.
    package struct PassiveStatusComponent: Hashable {
        package let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let receipt: AgentSessionLinkPassiveStatusNotices.Receipt
        /// Whether this immutable rendered batch actually disclosed unattributed overflow.
        ///
        /// Kept beside the receipt because the absolute overflow watermark alone cannot distinguish
        /// an overflow-bearing envelope from a later batch rendered after that watermark was already
        /// acknowledged. Auto-wake acquisition consumes this authority bit; display attribution does
        /// not become load-bearing.
        package let includesUnattributedOverflow: Bool
        /// The lane-guidance revision this fragment actually rendered.
        ///
        /// Travels in the lane component rather than in its own store so it advances at exactly the
        /// same physical-acceptance boundary as the queue receipt: a batch that failed, was
        /// abandoned, or was omitted by the byte budget acknowledges neither.
        package let guidanceRevision: UInt64
        /// Bounded local-display provenance for the transcript row an acceptance will append.
        ///
        /// Beside the receipt rather than inside it, and read-only: `Receipt` is queue authority and
        /// must keep carrying nothing but what the reducer needs to settle. Captured here, at claim
        /// construction, because this is the last point where the exact delivered batch is still
        /// immutable — by acceptance time a rename, unlink, or rebind could rewrite what any live
        /// lookup would say the turn had delivered.
        package let displayAttribution: AgentLaneUpdateDisplayAttribution?
        package var deliveredAttentionLinks: [DeliveredAttentionLink] = []
        package var deliveredOverseerMessageLinks: [DeliveredAttentionLink] = []
        package var renderedStatusEnvelope: Bool = true

        package init(
            observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
            receipt: AgentSessionLinkPassiveStatusNotices.Receipt,
            includesUnattributedOverflow: Bool,
            guidanceRevision: UInt64,
            displayAttribution: AgentLaneUpdateDisplayAttribution?,
            deliveredAttentionLinks: [DeliveredAttentionLink] = [],
            deliveredOverseerMessageLinks: [DeliveredAttentionLink] = [],
            renderedStatusEnvelope: Bool = true
        ) {
            self.observerEndpoint = observerEndpoint
            self.receipt = receipt
            self.includesUnattributedOverflow = includesUnattributedOverflow
            self.guidanceRevision = guidanceRevision
            self.displayAttribution = displayAttribution
            self.deliveredAttentionLinks = deliveredAttentionLinks
            self.deliveredOverseerMessageLinks = deliveredOverseerMessageLinks
            self.renderedStatusEnvelope = renderedStatusEnvelope
        }
    }

    package struct OverseerMessageComponent: Hashable {
        package let occurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity
        package let sourceEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let renderedBytes: Int

        package var reference: DomainAgentSessionLinkReference {
            occurrence.reference
        }

        package init(
            occurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity,
            sourceEndpoint: DomainAgentSessionLinkEndpointIdentity,
            observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
            renderedBytes: Int
        ) {
            self.occurrence = occurrence
            self.sourceEndpoint = sourceEndpoint
            self.observerEndpoint = observerEndpoint
            self.renderedBytes = renderedBytes
        }
    }

    package struct DeliveredAttentionLink: Hashable {
        package let reference: DomainAgentSessionLinkReference
        package let targetSessionID: UUID

        package init(
            reference: DomainAgentSessionLinkReference,
            targetSessionID: UUID
        ) {
            self.reference = reference
            self.targetSessionID = targetSessionID
        }
    }

    package let observerSessionID: UUID
    package let dispatchID: AgentSessionLinkPromptDispatchID
    /// Store-minted, never-reused token for the incarnation/provider/eligibility epoch this fragment
    /// was rendered in. Any membership acknowledgement or abandonment carrying a superseded token is
    /// refused.
    ///
    /// A freshly minted `UUID` rather than a counter: `forget`/`retainOnly` delete an observer's whole
    /// state, so a counter would restart at the same value for the next incarnation of that session
    /// UUID and a late claim from the previous one would compare equal again.
    package let epochToken: AgentSessionLinkPromptEpochToken
    /// `nil` for a passive-only claim: nothing about membership was said, so nothing about membership
    /// may be acknowledged.
    package let membership: MembershipComponent?
    /// Present whenever a deliverable batch was offered to the renderer, even if the budget omitted
    /// it.
    package let passiveQueue: PassiveQueueFingerprint?
    /// Present only when the batch was actually rendered into `fragment`.
    package let passive: PassiveStatusComponent?
    /// The guidance mode this fragment was rendered with, or `nil` when it carried no lane batch.
    ///
    /// Recorded even when the byte budget dropped the batch, for the same reason `passiveQueue` is:
    /// it is part of what decides whether a retry of the same dispatch may reuse this fragment.
    package let laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode?
    /// Inventory wording actually rendered; nil for closing notices and passive-only claims.
    package let inventoryGuidanceRevision: UInt64?
    package let fragment: String
    /// Typed fragment without the independent overseer message block, retained so release/replay
    /// fences can strip an ineligible overseer message without string parsing or losing ordinary
    /// membership/status/attention content.
    package let fragmentWithoutOverseerMessage: String?
    /// Exact overseer message rendered in `fragment`, if any.
    package let overseerMessage: OverseerMessageComponent?
    package var localInput: AgentSessionLinkLocalInputDecoration?
    /// Exact rendered subset only; deferred rows impose no disclosure requirement.
    package var managedMetadataRequirements: [DomainAgentSessionManagedObservationRequirement] = []

    /// Whether final provider-input release (including accepted replay) requires an async proof pass.
    package var requiresProviderInputProof: Bool {
        !managedMetadataRequirements.isEmpty || overseerMessage != nil
    }

    /// Internal recovery is baseline-only even when the original handoff disclosed optional data.
    package var baselineOnly: Self {
        var copy = self
        copy.localInput = nil
        return copy
    }

    /// Removes the rendered overseer message and its receipt while preserving any remaining
    /// membership or passive status/attention content. Returns `nil` when nothing remains.
    package var strippingOverseerMessage: Self? {
        guard overseerMessage != nil else { return self }
        let strippedPassive: PassiveStatusComponent? = passive.flatMap { current in
            let remainingReceipt = AgentSessionLinkPassiveStatusNotices.Receipt(
                queueEpoch: current.receipt.queueEpoch,
                queueRevision: current.receipt.queueRevision,
                deliveredStatuses: current.receipt.deliveredStatuses,
                deliveredAttentionOccurrences: current.receipt.deliveredAttentionOccurrences,
                deliveredOverseerMessageOccurrences: [],
                overflowProducedThrough: current.receipt.overflowProducedThrough
            )
            let hasRemaining = !remainingReceipt.deliveredStatuses.isEmpty
                || !remainingReceipt.deliveredAttentionOccurrences.isEmpty
                || current.includesUnattributedOverflow
            guard hasRemaining else { return nil }
            return PassiveStatusComponent(
                observerEndpoint: current.observerEndpoint,
                receipt: remainingReceipt,
                includesUnattributedOverflow: current.includesUnattributedOverflow,
                guidanceRevision: current.guidanceRevision,
                displayAttribution: current.displayAttribution,
                deliveredAttentionLinks: current.deliveredAttentionLinks,
                deliveredOverseerMessageLinks: [],
                renderedStatusEnvelope: current.renderedStatusEnvelope
            )
        }
        guard membership != nil || strippedPassive != nil,
              let strippedFragment = fragmentWithoutOverseerMessage,
              !strippedFragment.isEmpty
        else {
            return nil
        }
        var copy = Self(
            observerSessionID: observerSessionID,
            dispatchID: dispatchID,
            epochToken: epochToken,
            membership: membership,
            passiveQueue: passiveQueue,
            passive: strippedPassive,
            laneGuidanceMode: laneGuidanceMode,
            inventoryGuidanceRevision: inventoryGuidanceRevision,
            fragment: strippedFragment,
            fragmentWithoutOverseerMessage: nil,
            overseerMessage: nil,
            observerEndpoint: observerEndpoint,
            routineQuietMode: routineQuietMode
        )
        copy.managedMetadataRequirements = managedMetadataRequirements
        return copy
    }

    /// The exact observer incarnation this claim was rendered for. Acceptance never transfers its
    /// inventory or passive receipt to a successor incarnation.
    package var observerEndpoint: DomainAgentSessionLinkEndpointIdentity?
    /// Upgraded only before acquisition from current-route proof; removable until release.
    package let routineQuietMode: AgentQuietCheckInMode?

    package init(
        observerSessionID: UUID,
        dispatchID: AgentSessionLinkPromptDispatchID,
        epochToken: AgentSessionLinkPromptEpochToken,
        membership: MembershipComponent? = nil,
        passiveQueue: PassiveQueueFingerprint? = nil,
        passive: PassiveStatusComponent? = nil,
        laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode? = nil,
        inventoryGuidanceRevision: UInt64? = nil,
        fragment: String,
        fragmentWithoutOverseerMessage: String? = nil,
        overseerMessage: OverseerMessageComponent? = nil,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity? = nil,
        routineQuietMode: AgentQuietCheckInMode? = nil
    ) {
        self.observerSessionID = observerSessionID
        self.dispatchID = dispatchID
        self.epochToken = epochToken
        self.membership = membership
        self.passiveQueue = passiveQueue
        self.passive = passive
        self.laneGuidanceMode = laneGuidanceMode
        self.inventoryGuidanceRevision = inventoryGuidanceRevision
        self.fragment = fragment
        self.fragmentWithoutOverseerMessage = fragmentWithoutOverseerMessage
        self.overseerMessage = overseerMessage
        self.observerEndpoint = observerEndpoint
        self.routineQuietMode = routineQuietMode
    }

    // MARK: Membership readers

    /// The membership supplement this claim carries, or `nil` for a passive-only claim.
    package var kind: AgentSessionLinkPromptSupplementKind? {
        membership?.kind
    }

    /// The membership revision this claim was rendered against, or `nil` for a passive-only claim.
    package var linkSetRevision: UInt64? {
        membership?.linkSetRevision
    }

    /// Whether this claim's membership component named at least one target.
    ///
    /// `false` for a passive-only claim: it names sessions, but it does not hand the model an
    /// inventory, so it is not what a closing notice would be closing out.
    package var hasLinks: Bool {
        membership?.hasLinks ?? false
    }
}

// MARK: - Claim outcome

/// What the store could do for one logical dispatch.
///
/// Three cases rather than an optional because two of them are refusals that demand opposite
/// behaviour: `nothingOwed` says "send the text you already had", `requiredLaneBatchUnavailable`
/// says "make no provider call at all". A dispatch whose entire justification is the lane batch has
/// nothing to say without it, and an optional cannot express that difference.
package enum AgentSessionLinkPromptClaimOutcome: Equatable {
    case claimed(AgentSessionLinkOutboundPromptClaim)
    /// Neither component is owed. The caller dispatches its own undecorated text.
    case nothingOwed
    /// The dispatch required a lane batch the store could not hand it — revoked, already
    /// acknowledged, revision-mismatched, or dropped by the shared byte budget.
    ///
    /// Callers must abort before their physical provider call: no call, no transcript row, no error.
    /// The batch stays owed to a later dispatch.
    case requiredLaneBatchUnavailable

    package var claim: AgentSessionLinkOutboundPromptClaim? {
        guard case let .claimed(claim) = self else { return nil }
        return claim
    }

    /// Whether the caller must not make a physical provider call.
    package var mustAbortDispatch: Bool {
        self == .requiredLaneBatchUnavailable
    }
}

/// One composed provider-bound string plus what the caller owes and may do with it.
///
/// A named type rather than a tuple so `mustAbortDispatch` cannot be dropped by a call site that only
/// destructures the two fields it already knew about: adding a third tuple element would compile
/// everywhere it was ignored, which is exactly the failure this exists to prevent.
/// Captured before transport; a late callback must never infer origin from a successor slot.
package struct AgentSessionLinkDispatchContext: Equatable {
    package let dispatchID: AgentSessionLinkPromptDispatchID
    package let isPeriodic: Bool
    package var markerPlacement: AgentSessionLinkHostMarkerPlacement?

    package init(dispatchID: AgentSessionLinkPromptDispatchID, isPeriodic: Bool) {
        self.dispatchID = dispatchID
        self.isPeriodic = isPeriodic
    }
}

package struct AgentSessionLinkDecoratedProviderText {
    package var quietMarkerProducerLifetime: AgentQuietMarkerProducerLifetime?
    package var dispatchContext: AgentSessionLinkDispatchContext?
    package let text: String
    /// Acknowledge at this dispatch's own physical-acceptance signal, and only then.
    package let claim: AgentSessionLinkOutboundPromptClaim?
    /// The dispatch required a lane batch it could not be given. Make no physical provider call.
    package let mustAbortDispatch: Bool

    package init(
        quietMarkerProducerLifetime: AgentQuietMarkerProducerLifetime? = nil,
        dispatchContext: AgentSessionLinkDispatchContext? = nil,
        text: String,
        claim: AgentSessionLinkOutboundPromptClaim?,
        mustAbortDispatch: Bool
    ) {
        self.quietMarkerProducerLifetime = quietMarkerProducerLifetime
        self.dispatchContext = dispatchContext
        self.text = text
        self.claim = claim
        self.mustAbortDispatch = mustAbortDispatch
    }
}

// MARK: - Claim store

/// Ephemeral, observer-scoped claim bookkeeping for the oversight supplement.
///
/// Responsibilities, in the order the plan defines them:
/// 1. Queues persist undecorated provider text; only this store ever holds a rendered fragment.
/// 2. A retry of the same logical dispatch at an unchanged membership revision reuses its claim, so
///    the fragment is byte-equivalent across transport retries.
/// 3. A membership change before any acceptance abandons the stale unaccepted claim and renders the
///    current revision instead — a queued turn never ships enqueue-time inventory.
/// 4. Acceptance consumes the claim exactly once and acknowledges its revision.
/// 5. A failed pre-acceptance attempt leaves the still-current claim pending.
/// 6. A claim may also carry a passive status batch, whose acknowledgement this store deliberately
///    does not own — the bridge-owned queue fences its receipt on its own epoch and revision.
///
/// The pending table is explicitly bounded. A logical dispatch that fails before acceptance and is
/// never retried under the same ID leaves its claim behind, and acceptance-driven pruning only runs
/// when some *other* dispatch is eventually accepted — so without a bound and a terminal-abandon
/// rule an observer that never completes a turn could retain one rendered fragment per attempt.
///
/// Nothing here is persisted: links do not survive a restart, so neither may an owed supplement.
@MainActor
package final class AgentSessionLinkOutboundPromptClaimStore {
    /// Hard per-observer ceiling on unaccepted claims. Eviction is oldest-first: a claim that has sat
    /// unaccepted through this many later dispatches is not coming back, and the current dispatch's
    /// claim is always the one worth keeping.
    package nonisolated static let pendingClaimsPerObserverLimit = 16

    private struct ObserverState {
        var pending: [AgentSessionLinkPromptDispatchID: AgentSessionLinkOutboundPromptClaim] = [:]
        /// Insertion order of `pending`, oldest first, so the bound evicts deterministically.
        var pendingOrder: [AgentSessionLinkPromptDispatchID] = []
        var lastAcceptedRevision: UInt64?
        var lastAcceptedHadLinks = false
        var lastAcceptedInventoryGuidanceRevision: UInt64?
        /// Newest lane-guidance revision this observer physically accepted in the current epoch.
        ///
        /// Kept here rather than in a second acknowledgement store so it is reset by exactly the
        /// transitions that already invalidate acknowledged context — incarnation change, provider
        /// change, `forget`, `retainOnly`, `invalidateAcknowledgedContext` — and by nothing else. A
        /// temporary eligibility flip on the same resumable provider context deliberately keeps it:
        /// the model still holds the wording.
        var lastAcceptedLaneGuidanceRevision: UInt64?
        /// Newest revision whose link-naming fragment was handed to a dispatch without ever being
        /// acknowledged.
        ///
        /// Handing the fragment out is the last instant at which RepoPrompt can prove nothing was
        /// delivered. After it, a provider may accept the turn and lose the acceptance signal, and the
        /// membership change that retires the pending claim erases every other trace of the attempt.
        /// Recording the ambiguity is what lets `decide` still close out an observer whose inventory
        /// was dispatched but never acknowledged.
        var possiblyDeliveredLinkRevision: UInt64?
        /// Token for the current epoch. Fresh on creation and on every transition, so it is never
        /// reused — including by the next incarnation created after this state is forgotten.
        var epochToken = AgentSessionLinkPromptEpochToken()
        /// The incarnation/eligibility pair `epochToken` currently stands for.
        var epochIdentity: AgentSessionLinkPromptEpoch?
        /// The single rendered result for the current claim fingerprint.
        ///
        /// Every claim with that fingerprint stores this exact `String` instance, so N concurrent
        /// dispatches share one buffer instead of duplicating a fragment that may approach the
        /// renderer's byte budget. The fingerprint now includes the passive queue identity, so a queue
        /// revision change invalidates the cache exactly as a membership revision change does.
        var renderedFingerprint: ClaimFingerprint?
        var renderedResult: AgentSessionLinkPromptRenderResult?

        mutating func removePending(_ dispatchID: AgentSessionLinkPromptDispatchID) {
            guard pending.removeValue(forKey: dispatchID) != nil else { return }
            pendingOrder.removeAll { $0 == dispatchID }
        }

        mutating func setPending(_ claim: AgentSessionLinkOutboundPromptClaim) {
            if pending.updateValue(claim, forKey: claim.dispatchID) == nil {
                pendingOrder.append(claim.dispatchID)
            }
            while pendingOrder.count > AgentSessionLinkOutboundPromptClaimStore
                .pendingClaimsPerObserverLimit
            {
                let evicted = pendingOrder.removeFirst()
                pending.removeValue(forKey: evicted)
            }
        }

        /// Moves this observer's state onto `identity`, minting a new epoch token when anything
        /// changed.
        ///
        /// Two different resets are deliberately distinguished:
        ///
        /// - **Any** transition retires every pending claim and the cached fragment: they were
        ///   rendered for a state that no longer exists and can never ship.
        /// - Only an **incarnation** change clears the acknowledgement *and* the possibly-delivered
        ///   mark. A new incarnation is a new agent and must be taught oversight from scratch,
        ///   whereas an eligibility flip on the same incarnation must keep the possibly-delivered
        ///   mark so the single closing notice that `decide` promises still fires instead of being
        ///   swallowed as "never acknowledged".
        /// - An eligibility **restoration** on the same incarnation clears the acknowledgement only.
        ///   See `reoweInventoryOnRestoredEligibility()`.
        mutating func rebase(to identity: AgentSessionLinkPromptEpoch) {
            guard epochIdentity != identity else { return }
            let previous = epochIdentity
            epochToken = AgentSessionLinkPromptEpochToken()
            epochIdentity = identity
            pending.removeAll()
            pendingOrder.removeAll()
            renderedFingerprint = nil
            renderedResult = nil
            guard let previous else { return }
            // A provider change is treated exactly like an incarnation change, and deliberately so.
            // The fragment names a provider-specific tool reference, and the turn that carries it is
            // assembled into a context the previous provider's history never entered — so nothing the
            // old context acknowledged is evidence about the new one. The bridge-owned passive queue
            // is untouched by this: it lives outside the store and is simply re-rendered against the
            // new epoch.
            guard previous.hasSameProviderIncarnation(as: identity) else {
                lastAcceptedRevision = nil
                lastAcceptedHadLinks = false
                lastAcceptedInventoryGuidanceRevision = nil
                // The replacement context never saw the guidance, so it is owed in full again. The
                // bridge-owned queue receipt is untouched: what the model was *told* and what the
                // queue considers *delivered* are independent facts.
                lastAcceptedLaneGuidanceRevision = nil
                // Cleared on exactly the condition that clears the acknowledgement, and for the same
                // reason: a new incarnation is a new agent, so nothing was ever delivered to *it* and
                // it has no oversight context to close out.
                possiblyDeliveredLinkRevision = nil
                return
            }
            if !previous.allowsSupplement, identity.allowsSupplement {
                reoweInventoryOnRestoredEligibility()
            }
        }

        /// Re-owes whatever the live membership says, because a suspension notice may have reached
        /// the model while this observer was ineligible.
        ///
        /// This is the mirror of the ambiguity `possiblyDeliveredLinkRevision` resolves, and it does
        /// not fall out of that mark: `recordPossibleDelivery(of:)` only tracks *link-naming*
        /// fragments, so a handed-out suspension leaves no trace at all. Without one, an inventory
        /// acknowledged at revision R, a suspension dispatched at R whose acceptance signal was lost,
        /// and eligibility returning at that same R land back on the acknowledged pair
        /// `(R, hadLinks: true)` — `decide`'s exact-state early return then stays silent forever and
        /// the model keeps the last thing it was told: that oversight is unavailable and its list is
        /// stale.
        ///
        /// Clearing the acknowledgement rather than widening the recorded state is the deliberate
        /// choice. An empty effective inventory can only become non-empty at an unchanged revision by
        /// way of eligibility returning, so this transition is exactly co-extensive with the hole;
        /// and the store only ever observes the ineligible epoch when a dispatch was actually claimed
        /// during it, which is the only way a suspension could have been rendered. The residual cost
        /// is one redundant inventory when that suspension provably never landed — the harmless
        /// direction for a mechanism whose whole purpose is to over-notify rather than under-notify.
        ///
        /// The possibly-delivered mark is deliberately kept: the model may still hold the inventory,
        /// so a later revocation must still close it out.
        private mutating func reoweInventoryOnRestoredEligibility() {
            lastAcceptedRevision = nil
            lastAcceptedHadLinks = false
        }

        /// Records that `claim`'s fragment has been handed to a dispatch and may reach the model.
        ///
        /// Monotone: an older revision never lowers the mark, so a late retry of a superseded
        /// dispatch cannot rewind what the model may already hold.
        ///
        /// A passive-only claim deliberately records nothing here. The mark tracks *link-naming*
        /// membership fragments, and a status envelope hands the model no inventory to retract. In
        /// practice the distinction never fires: a dispatch that owes the inventory renders it in the
        /// same claim, so a passive-only claim can only exist once membership was already settled.
        mutating func recordPossibleDelivery(of claim: AgentSessionLinkOutboundPromptClaim) {
            guard let membership = claim.membership, membership.hasLinks else { return }
            possiblyDeliveredLinkRevision = max(
                possiblyDeliveredLinkRevision ?? membership.linkSetRevision,
                membership.linkSetRevision
            )
        }

        /// Retires pending claims that can never be shipped again.
        ///
        /// `claim(_:)` only reuses an existing entry when its revision matches the current one, so a
        /// pending claim rendered against a superseded revision is definitively terminal: even its
        /// own dispatch would re-render on retry.
        ///
        /// A passive-only claim is deliberately kept: it carries no membership revision, so membership
        /// movement alone cannot make it stale. Its own passive fingerprint decides whether a retry
        /// may reuse it, and the pending bound is what collects it if that retry never comes.
        mutating func retirePending(olderThan revision: UInt64) {
            guard pendingOrder.contains(where: { Self.isStale(pending[$0], olderThan: revision) })
            else { return }
            pendingOrder.removeAll { dispatchID in
                guard let claim = pending[dispatchID] else { return true }
                guard Self.isStale(claim, olderThan: revision) else { return false }
                pending.removeValue(forKey: dispatchID)
                return true
            }
        }

        /// `static` so the predicate touches no other stored property while `pendingOrder` is being
        /// mutated exclusively.
        private static func isStale(
            _ claim: AgentSessionLinkOutboundPromptClaim?,
            olderThan revision: UInt64
        ) -> Bool {
            guard let membershipRevision = claim?.membership?.linkSetRevision else { return false }
            return membershipRevision < revision
        }
    }

    /// Everything that decides whether an already-rendered fragment is still the current one.
    ///
    /// Both halves are optional and both participate: a membership change, a queue change, or either
    /// component appearing or disappearing all make a cached fragment stale.
    private struct ClaimFingerprint: Hashable {
        let membershipRevision: UInt64?
        let membershipKind: AgentSessionLinkPromptSupplementKind?
        let passiveQueue: AgentSessionLinkOutboundPromptClaim.PassiveQueueFingerprint?
        /// Participates so a cached fragment rendered with the reminder cannot be reused after the
        /// guidance is re-owed in full, and vice versa.
        let laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode?
        let inventoryGuidanceRevision: UInt64?
        let routineQuietMode: AgentQuietCheckInMode?
        let requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity?
        let allowsOverseerMessages: Bool

        init(
            membershipKind: AgentSessionLinkPromptSupplementKind?,
            inventory: AgentSessionLinkPromptInventory,
            passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot?,
            laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode?,
            inventoryGuidanceRevision: UInt64?,
            routineQuietMode: AgentQuietCheckInMode?,
            requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? = nil,
            allowsOverseerMessages: Bool = true
        ) {
            membershipRevision = membershipKind == nil ? nil : inventory.linkSetRevision
            self.membershipKind = membershipKind
            passiveQueue = passiveNotices.map {
                AgentSessionLinkOutboundPromptClaim.PassiveQueueFingerprint(
                    queueEpoch: $0.queueEpoch,
                    queueRevision: $0.queueRevision
                )
            }
            self.laneGuidanceMode = laneGuidanceMode
            self.inventoryGuidanceRevision = inventoryGuidanceRevision
            self.routineQuietMode = routineQuietMode
            self.requiredOverseerMessageOccurrence = requiredOverseerMessageOccurrence
            self.allowsOverseerMessages = allowsOverseerMessages
        }

        init(
            _ claim: AgentSessionLinkOutboundPromptClaim,
            requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? = nil,
            allowsOverseerMessages: Bool = true
        ) {
            membershipRevision = claim.membership?.linkSetRevision
            membershipKind = claim.membership?.kind
            passiveQueue = claim.passiveQueue
            laneGuidanceMode = claim.laneGuidanceMode
            inventoryGuidanceRevision = claim.inventoryGuidanceRevision
            routineQuietMode = claim.routineQuietMode
            self.requiredOverseerMessageOccurrence = requiredOverseerMessageOccurrence
            self.allowsOverseerMessages = allowsOverseerMessages
        }
    }

    private var states: [UUID: ObserverState] = [:]

    package init() {}

    /// Reserves (or reuses) the supplement owed to `epoch.endpoint` for one logical dispatch.
    ///
    /// - Parameters:
    ///   - epoch: the caller's exact incarnation, provider context, and current eligibility. A
    ///     transition in any of them mints a new epoch, which retires every fragment rendered for the
    ///     previous one.
    ///   - passiveNotices: the observer's latest published passive queue, if any. Fenced here rather
    ///     than at the call site so every condition that may join a status batch to a dispatch is one
    ///     truth table.
    ///   - locationLabelsByReference: a transient local-display snapshot from the exact observer
    ///     endpoint. It may decorate accepted attribution but never participates in rendering, claim
    ///     identity, provider content, or the passive receipt.
    /// - Returns: `.nothingOwed` when neither component is owed — callers send undecorated text —
    ///   or `.requiredLaneBatchUnavailable` when an auto-wake dispatch could not be given its lane
    ///   batch, which callers must never turn into a physical provider call.
    ///
    /// An auto-wake dispatch — identified by its reserved dispatch-ID family, not by a caller-supplied
    /// flag — *requires* the lane batch, because that content is the entire justification for the
    /// turn. The requirement is therefore a property of the dispatch identity itself and travels with
    /// the claim through every retry and every provider family.
    ///
    /// Classification is by family rather than by "carries a parsed wake ID" so a malformed
    /// reserved-family value fails closed. Testing for a parsed ID would let such a value present
    /// itself as an ordinary dispatch and be granted a claim with no lane batch at all — which is the
    /// empty system-only turn this fence exists to prevent.
    ///
    /// The two refusals are separate cases rather than one `nil` precisely because they demand
    /// opposite behaviour from the caller: one means "send the text you already had", the other means
    /// "send nothing at all". Collapsing them is what let a budget omission or a queue race start an
    /// empty system-only turn.
    package func claimOutcome(
        dispatchID: AgentSessionLinkPromptDispatchID,
        epoch: AgentSessionLinkPromptEpoch,
        inventory: AgentSessionLinkPromptInventory,
        passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot? = nil,
        locationLabelsByReference: [DomainAgentSessionLinkReference: String] = [:],
        allowsClaimlessAutoWake: Bool = false,
        routineQuietMode: AgentQuietCheckInMode? = nil,
        requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? = nil,
        allowsOverseerMessages: Bool = true,
        decorateLocalInputs: (AgentSessionLinkPromptRenderResult) -> AgentSessionLinkLocalInputDecoration? = { _ in nil },
        inventoryGuidanceRevision: UInt64 = AgentSessionLinkPrompts.currentInventoryGuidanceRevision,
        render: (AgentSessionLinkPromptRenderRequest) -> AgentSessionLinkPromptRenderResult
    ) -> AgentSessionLinkPromptClaimOutcome {
        let requiresLaneBatch = dispatchID.isAutoWakeFamily && !(allowsClaimlessAutoWake && dispatchID.autoWakeID != nil)
        // Every refusal below means "send undecorated" for an ordinary dispatch and "do not dispatch"
        // for a wake, so the mapping is decided once here instead of being restated — and possibly
        // forgotten — at each exit.
        let refused: AgentSessionLinkPromptClaimOutcome = requiresLaneBatch
            ? .requiredLaneBatchUnavailable
            : .nothingOwed
        let observerSessionID = inventory.observerSessionID
        // Fail closed on a mismatched pairing rather than filing one incarnation's claim under
        // another session's state.
        guard epoch.endpoint.sessionID == observerSessionID else { return refused }
        var state = states[observerSessionID] ?? ObserverState()
        defer { states[observerSessionID] = state }

        state.rebase(to: epoch)
        // Every pending claim rendered against a superseded revision is terminal by construction, so
        // retire the whole cohort rather than waiting for an unrelated acceptance to prune it.
        state.retirePending(olderThan: inventory.linkSetRevision)

        // `epoch.allowsSupplement` is why the fix for the misclassified closing notice needed no new
        // plumbing: the bit was already here, one line above the call that had to reconstruct it. The
        // caller builds the epoch flag and the effective inventory from a single eligibility
        // evaluation (`AgentModeViewModel.agentSessionLinkPromptContext`), so "suppressed" and
        // "collapsed to empty" cannot disagree.
        let membershipKind = AgentSessionLinkPromptSupplementDecision.decide(
            currentRevision: inventory.linkSetRevision,
            hasLinks: !inventory.isEmpty,
            isEligibilitySuppressed: !epoch.allowsSupplement,
            lastAcceptedRevision: state.lastAcceptedRevision,
            lastAcceptedHadLinks: state.lastAcceptedHadLinks,
            possiblyDeliveredLinkRevision: state.possiblyDeliveredLinkRevision,
            acceptedInventoryGuidanceRevision: state.lastAcceptedInventoryGuidanceRevision,
            currentInventoryGuidanceRevision: inventoryGuidanceRevision
        )
        let passiveBatch = Self.deliverablePassiveBatch(
            passiveNotices,
            epoch: epoch,
            inventory: inventory,
            allowsOverseerMessages: allowsOverseerMessages
        )
        guard membershipKind != nil || passiveBatch != nil else {
            // Nothing owed: drop any claim still parked against this dispatch so a superseded
            // fragment can never be picked up by a later attempt.
            state.removePending(dispatchID)
            return refused
        }
        guard !requiresLaneBatch || passiveBatch != nil else {
            // The lane content a wake exists to deliver was revoked, already acknowledged, or fenced
            // out between scheduling and dispatch. Park nothing and record nothing: any still-valid
            // membership stays owed to a natural future turn.
            state.removePending(dispatchID)
            return .requiredLaneBatchUnavailable
        }

        let laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode? = passiveBatch.map { _ in
            state.lastAcceptedLaneGuidanceRevision == AgentSessionLinkPrompts
                .currentLaneGuidanceRevision ? .reminder : .full
        }
        let routineQuietMode = dispatchID.autoWakeID != nil && routineQuietMode == epoch.providerContext.quietMode
            ? routineQuietMode : nil
        let fingerprint = ClaimFingerprint(
            membershipKind: membershipKind,
            inventory: inventory,
            passiveNotices: passiveBatch,
            laneGuidanceMode: laneGuidanceMode,
            inventoryGuidanceRevision: membershipKind == .inventory ? inventoryGuidanceRevision : nil,
            routineQuietMode: routineQuietMode,
            requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
            allowsOverseerMessages: allowsOverseerMessages
        )

        if let existing = state.pending[dispatchID],
           ClaimFingerprint(
               existing,
               requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
               allowsOverseerMessages: allowsOverseerMessages
           ) == fingerprint,
           allowsOverseerMessages || existing.overseerMessage == nil,
           requiredOverseerMessageOccurrence == nil || existing.overseerMessage?.occurrence == requiredOverseerMessageOccurrence
        {
            state.recordPossibleDelivery(of: existing)
            return .claimed(existing)
        }

        // One rendered result per fingerprint, shared by reference across every dispatch that owes
        // it, so the pending table's cost is its entry count rather than its entry count times the
        // fragment size.
        let rendered: AgentSessionLinkPromptRenderResult
        if state.renderedFingerprint == fingerprint, let cached = state.renderedResult {
            rendered = cached
        } else {
            rendered = render(AgentSessionLinkPromptRenderRequest(
                membershipKind: membershipKind,
                inventory: inventory,
                passiveNotices: passiveBatch,
                toolReference: epoch.toolReference,
                laneGuidanceMode: laneGuidanceMode ?? .full,
                routineQuietMode: routineQuietMode,
                providerContext: epoch.providerContext,
                requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence
            ))
            state.renderedFingerprint = fingerprint
            state.renderedResult = rendered
        }
        guard !requiresLaneBatch || rendered.passiveBatch != nil else {
            if routineQuietMode != nil, let reserved = state.pending[dispatchID],
               ClaimFingerprint(
                   reserved,
                   requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
                   allowsOverseerMessages: allowsOverseerMessages
               ) == ClaimFingerprint(
                   membershipKind: membershipKind, inventory: inventory, passiveNotices: passiveBatch,
                   laneGuidanceMode: laneGuidanceMode, inventoryGuidanceRevision: fingerprint.inventoryGuidanceRevision,
                   routineQuietMode: nil,
                   requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
                   allowsOverseerMessages: allowsOverseerMessages
               )
            {
                // An optional hint cannot destroy the same valid ordinary reservation.
                state.recordPossibleDelivery(of: reserved)
                return .claimed(reserved)
            }
            // Membership consumed the shared byte budget. Starting a wake on a membership-only turn
            // would spend the observer's one automatic follow-up on content it did not need, so abort
            // and leave the lane batch owed.
            state.removePending(dispatchID)
            return .requiredLaneBatchUnavailable
        }

        let effectiveRoutineQuietCheckIn = rendered.passiveBatch?.attentionRequests.isEmpty == true
            && rendered.passiveBatch?.overseerMessage == nil
            && rendered.routineQuietMode == routineQuietMode ? routineQuietMode : nil
        let reuseFingerprint = ClaimFingerprint(
            membershipKind: membershipKind, inventory: inventory, passiveNotices: passiveBatch,
            laneGuidanceMode: laneGuidanceMode,
            inventoryGuidanceRevision: fingerprint.inventoryGuidanceRevision,
            routineQuietMode: effectiveRoutineQuietCheckIn,
            requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
            allowsOverseerMessages: allowsOverseerMessages
        )
        if let existing = state.pending[dispatchID],
           ClaimFingerprint(
               existing,
               requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
               allowsOverseerMessages: allowsOverseerMessages
           ) == reuseFingerprint,
           allowsOverseerMessages || existing.overseerMessage == nil,
           requiredOverseerMessageOccurrence == nil || existing.overseerMessage?.occurrence == requiredOverseerMessageOccurrence
        {
            state.recordPossibleDelivery(of: existing)
            return .claimed(existing)
        }

        // The renderer is the authority on visible membership: the receipt names exactly its chosen
        // subset, so deferred offered rows stay queued while accepted visible rows can make progress.
        var passiveComponent: AgentSessionLinkOutboundPromptClaim.PassiveStatusComponent?
        var overseerMessageComponent: AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent?
        if let passiveBatch, let renderedPassive = rendered.passiveBatch {
            let deliveredMessages = renderedPassive.overseerMessage.map { [$0] } ?? []
            if let message = renderedPassive.overseerMessage {
                overseerMessageComponent = AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent(
                    occurrence: message.occurrence,
                    sourceEndpoint: message.sourceEndpoint,
                    observerEndpoint: message.observerEndpoint,
                    renderedBytes: AgentSessionLinkPrompts.overseerMessageBlock(message).utf8.count
                )
            }
            passiveComponent = AgentSessionLinkOutboundPromptClaim.PassiveStatusComponent(
                observerEndpoint: epoch.endpoint,
                receipt: AgentSessionLinkPassiveStatusNotices.Receipt(
                    queueEpoch: passiveBatch.queueEpoch,
                    queueRevision: passiveBatch.queueRevision,
                    deliveredStatuses: renderedPassive.entries.map(
                        AgentSessionLinkPassiveStatusNotices.DeliveredStatus.init
                    ),
                    deliveredAttentionOccurrences: renderedPassive.attentionRequests.map(\.occurrence),
                    deliveredOverseerMessageOccurrences: deliveredMessages.map(\.occurrence),
                    overflowProducedThrough: renderedPassive.overflowProducedThrough
                ),
                includesUnattributedOverflow: renderedPassive.includesUnattributedOverflow,
                guidanceRevision: AgentSessionLinkPrompts.currentLaneGuidanceRevision,
                // Reference, order, and task come from the rendered entries, so this names the lanes
                // actually delivered — snoozed and unselected hitchhikers included. The optional
                // location prefix is the exact-reference UI snapshot captured for this claim only.
                displayAttribution: AgentLaneUpdateDisplayAttribution.make(
                    renderedEntries: renderedPassive.entries,
                    includesUnattributedOverflow: renderedPassive.includesUnattributedOverflow,
                    locationLabelsByReference: locationLabelsByReference
                ),
                deliveredAttentionLinks: renderedPassive.attentionRequests.map {
                    .init(reference: $0.reference, targetSessionID: $0.targetSessionID)
                },
                deliveredOverseerMessageLinks: deliveredMessages.map {
                    .init(reference: $0.reference, targetSessionID: $0.sourceSessionID)
                },
                renderedStatusEnvelope: renderedPassive.renderedStatusEnvelope
            )
        }

        var claim = AgentSessionLinkOutboundPromptClaim(
            observerSessionID: observerSessionID,
            dispatchID: dispatchID,
            epochToken: state.epochToken,
            membership: membershipKind.map {
                AgentSessionLinkOutboundPromptClaim.MembershipComponent(
                    linkSetRevision: inventory.linkSetRevision,
                    kind: $0,
                    hasLinks: !inventory.isEmpty
                )
            },
            passiveQueue: fingerprint.passiveQueue,
            passive: passiveComponent,
            laneGuidanceMode: laneGuidanceMode,
            inventoryGuidanceRevision: fingerprint.inventoryGuidanceRevision,
            fragment: rendered.fragment,
            fragmentWithoutOverseerMessage: rendered.fragmentWithoutOverseerMessage,
            overseerMessage: overseerMessageComponent,
            observerEndpoint: epoch.endpoint,
            routineQuietMode: effectiveRoutineQuietCheckIn
        )
        if let reserved = state.pending[dispatchID], reserved.routineQuietMode == nil,
           claim.routineQuietMode != nil, reserved.passiveQueue == claim.passiveQueue,
           reserved.membership == claim.membership, reserved.passive != claim.passive
        {
            // The hint may spend spare budget, never replace an already reserved receipt.
            state.recordPossibleDelivery(of: reserved)
            return .claimed(reserved)
        }
        if let batch = rendered.passiveBatch {
            var seen: Set<DomainAgentSessionManagedObservationRequirement> = []
            let offered = batch.entries.filter { $0.managedMetadata != nil }.map {
                DomainAgentSessionManagedObservationRequirement(reference: $0.reference, target: $0.targetEndpoint)
            } + batch.attentionRequests.filter { $0.managedMetadata != nil }.map {
                DomainAgentSessionManagedObservationRequirement(reference: $0.reference, target: $0.targetEndpoint)
            }
            claim.managedMetadataRequirements = offered.filter { seen.insert($0).inserted }
        }
        claim.localInput = decorateLocalInputs(rendered)
        state.setPending(claim)
        // Recorded at hand-off, not at dispatch: the store never learns whether the caller's transport
        // succeeded, so this is the only point where the possibility is knowable at all.
        state.recordPossibleDelivery(of: claim)
        return .claimed(claim)
    }

    package func isPending(_ claim: AgentSessionLinkOutboundPromptClaim) -> Bool {
        states[claim.observerSessionID]?.pending[claim.dispatchID] == claim
    }

    /// A refused write has no acceptance revision. Only its original pending baseline is eligible.
    package func canRetryPendingClaim(_ claim: AgentSessionLinkOutboundPromptClaim, context: AgentSessionLinkPromptContext) -> Bool {
        guard let state = states[claim.observerSessionID], state.epochIdentity == context.epoch,
              state.epochToken == claim.epochToken, isPending(claim),
              context.inventory.observerSessionID == claim.observerSessionID else { return false }
        if let membership = claim.membership,
           membership.linkSetRevision != context.inventory.linkSetRevision || membership.hasLinks != !context.inventory.isEmpty
        { return false }
        guard let queue = claim.passiveQueue else { return true }
        guard let snapshot = Self.deliverablePassiveBatch(context.passiveNotices, epoch: context.epoch, inventory: context.inventory),
              snapshot.queueEpoch == queue.queueEpoch else { return false }
        if snapshot.queueRevision == queue.queueRevision { return true }
        // A newer correction can advance an existing status. Keep only the old receipt and
        // only while the same links and target incarnations are still pending.
        guard let passive = claim.passive, !passive.includesUnattributedOverflow,
              passive.receipt.deliveredAttentionOccurrences.isEmpty else { return false }
        return passive.receipt.deliveredStatuses.allSatisfy { delivered in
            snapshot.entries.contains { $0.reference == delivered.reference && $0.targetEndpoint == delivered.targetEndpoint }
        }
    }

    /// Optional-returning form for the dispatches that cannot fail closed.
    ///
    /// Every ordinary provider dispatch treats "nothing owed" and "could not render" identically, so
    /// keeping this wrapper stops the typed outcome from leaking into call sites that have no
    /// decision to make with it. A wake never uses it: its refusal is exactly the case this erases.
    package func claim(
        dispatchID: AgentSessionLinkPromptDispatchID,
        epoch: AgentSessionLinkPromptEpoch,
        inventory: AgentSessionLinkPromptInventory,
        passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot? = nil,
        locationLabelsByReference: [DomainAgentSessionLinkReference: String] = [:],
        inventoryGuidanceRevision: UInt64 = AgentSessionLinkPrompts.currentInventoryGuidanceRevision,
        routineQuietMode: AgentQuietCheckInMode? = nil,
        render: (AgentSessionLinkPromptRenderRequest) -> AgentSessionLinkPromptRenderResult
    ) -> AgentSessionLinkOutboundPromptClaim? {
        claimOutcome(
            dispatchID: dispatchID,
            epoch: epoch,
            inventory: inventory,
            passiveNotices: passiveNotices,
            locationLabelsByReference: locationLabelsByReference,
            routineQuietMode: routineQuietMode,
            inventoryGuidanceRevision: inventoryGuidanceRevision,
            render: render
        ).claim
    }

    /// Whether an already-accepted claim is still safe to reattach to the same physical dispatch.
    ///
    /// Managed-auth recovery is the only caller: it must replay byte-identical provider input when the
    /// accepted membership is unchanged, but must not resurrect a fragment after the live prompt
    /// context was withheld or moved. This is a predicate over existing authority only — it neither
    /// reserves a claim nor advances acknowledgement state.
    package func canReuseAcceptedClaim(
        _ claim: AgentSessionLinkOutboundPromptClaim,
        dispatchID: AgentSessionLinkPromptDispatchID,
        epoch: AgentSessionLinkPromptEpoch,
        inventory: AgentSessionLinkPromptInventory
    ) -> Bool {
        let observerSessionID = inventory.observerSessionID
        let hasLinks = !inventory.isEmpty
        guard epoch.endpoint.sessionID == observerSessionID,
              claim.observerSessionID == observerSessionID,
              claim.dispatchID == dispatchID,
              let state = states[observerSessionID],
              state.epochIdentity == epoch,
              state.epochToken == claim.epochToken,
              state.lastAcceptedRevision == inventory.linkSetRevision,
              state.lastAcceptedHadLinks == hasLinks
        else {
            return false
        }
        guard let membership = claim.membership else { return true }
        if membership.kind == .inventory,
           state.lastAcceptedInventoryGuidanceRevision != claim.inventoryGuidanceRevision
           || claim.inventoryGuidanceRevision != AgentSessionLinkPrompts.currentInventoryGuidanceRevision
        {
            return false
        }
        let expectedKind: AgentSessionLinkPromptSupplementKind = if hasLinks {
            .inventory
        } else if epoch.allowsSupplement {
            .revocation
        } else {
            .suspension
        }
        return membership == AgentSessionLinkOutboundPromptClaim.MembershipComponent(
            linkSetRevision: inventory.linkSetRevision,
            kind: expectedKind,
            hasLinks: hasLinks
        )
    }

    /// The passive batch, if any, that may ride along with this exact dispatch.
    ///
    /// Every condition fails closed and none of them relaxes authorization. In order: the observer
    /// must currently be allowed a supplement at all; the snapshot must have been reduced for *this*
    /// exact incarnation; passive updates must be on and currently deliverable; there must be
    /// something to say — entries, or unacknowledged overflow on its own, which is how a dropped-change
    /// count reaches the agent and gets acknowledged even when no entry survives to carry it; and the
    /// queue's membership revision must equal the effective inventory's, so
    /// a batch reduced across a membership change waits for the bridge to republish rather than
    /// shipping against a list that has moved. The final grant check is belt-and-braces on top of that
    /// revision match: a status notice may only ever name a session this dispatch is also allowed to
    /// be told it oversees.
    private static func deliverablePassiveBatch(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot?,
        epoch: AgentSessionLinkPromptEpoch,
        inventory: AgentSessionLinkPromptInventory,
        allowsOverseerMessages: Bool = true
    ) -> AgentSessionLinkPassiveStatusNotices.Snapshot? {
        guard let snapshot,
              epoch.allowsSupplement,
              snapshot.observerEndpoint == epoch.endpoint,
              snapshot.isEnabled,
              snapshot.isDeliverable,
              !inventory.isEmpty,
              snapshot.linkSetRevision == inventory.linkSetRevision
        else { return nil }
        let filteredMessages = allowsOverseerMessages ? snapshot.overseerMessages : []
        let effectiveSnapshot = filteredMessages.count == snapshot.overseerMessages.count
            ? snapshot
            : AgentSessionLinkPassiveStatusNotices.Snapshot(
                observerEndpoint: snapshot.observerEndpoint,
                queueEpoch: snapshot.queueEpoch,
                queueRevision: snapshot.queueRevision,
                linkSetRevision: snapshot.linkSetRevision,
                isEnabled: snapshot.isEnabled,
                isDeliverable: snapshot.isDeliverable,
                entries: snapshot.entries,
                attentionRequests: snapshot.attentionRequests,
                overseerMessages: filteredMessages,
                unacknowledgedOverflowCount: snapshot.unacknowledgedOverflowCount,
                overflowProduced: snapshot.overflowProduced,
                autoWakeLanes: snapshot.autoWakeLanes
            )
        guard effectiveSnapshot.hasDeliverableContent else { return nil }
        /// A stale managed-bearing snapshot cannot ride a downgraded grant even before proof.
        func permitsMetadata(_ metadata: AgentSessionLinkPassiveStatusNotices.ManagedMetadata?, reference: DomainAgentSessionLinkReference, sessionID: UUID) -> Bool {
            metadata == nil || inventory.items.contains {
                $0.reference == reference && $0.targetSessionID == sessionID && $0.capabilityNames.contains("manage")
            }
        }
        guard effectiveSnapshot.entries.allSatisfy({ permitsMetadata($0.managedMetadata, reference: $0.reference, sessionID: $0.targetSessionID) }),
              effectiveSnapshot.attentionRequests.allSatisfy({ permitsMetadata($0.managedMetadata, reference: $0.reference, sessionID: $0.targetSessionID) }) else { return nil }
        let granted = Set(inventory.items.map(\.targetSessionID))
        guard effectiveSnapshot.entries.allSatisfy({ granted.contains($0.targetSessionID) }) else { return nil }
        guard effectiveSnapshot.attentionRequests.allSatisfy({ request in
            request.occurrence.queueEpoch == effectiveSnapshot.queueEpoch
                && inventory.items.contains(where: {
                    $0.targetSessionID == request.targetSessionID
                        && $0.reference == request.reference
                })
        }) else { return nil }
        guard effectiveSnapshot.overseerMessages.allSatisfy({ message in
            message.occurrence.queueEpoch == effectiveSnapshot.queueEpoch
                && message.observerEndpoint == epoch.endpoint
                && inventory.items.contains(where: {
                    $0.targetSessionID == message.sourceSessionID
                        && $0.reference == message.reference
                })
        }) else { return nil }
        return effectiveSnapshot
    }

    /// Releases the claim parked against a definitively terminal logical dispatch.
    ///
    /// Use this when a dispatch will never be retried under the same ID (a cancelled turn, a dropped
    /// queue entry, a run that failed terminally). Not acknowledging it: the supplement stays owed to
    /// the next dispatch, which is exactly the pre-acceptance failure contract.
    ///
    /// Epoch-token-gated for the same reason `accept` is. A dispatch ID is only unique within an
    /// epoch, so a late abandonment from a superseded incarnation would otherwise delete the *current*
    /// incarnation's pending claim under the same ID — silently re-rendering a fragment that was
    /// already reserved, or dropping one that a retry was about to reuse.
    package func abandon(_ claim: AgentSessionLinkOutboundPromptClaim) {
        guard var state = states[claim.observerSessionID] else { return }
        guard state.epochToken == claim.epochToken else { return }
        state.removePending(claim.dispatchID)
        states[claim.observerSessionID] = state
    }

    /// Acknowledges one accepted dispatch.
    ///
    /// Consumption is exactly-once and revision-monotonic: a late acceptance carrying an older
    /// revision (an in-flight retry that lands after a membership change already shipped) clears its
    /// own claim without regressing the acknowledged revision, so the newer supplement stays owed.
    ///
    /// Two things make it incarnation-safe. It never *creates* state, so an acceptance arriving after
    /// the observer's binding disappeared cannot repopulate an acknowledgement that would silence the
    /// next incarnation reusing that UUID. And it refuses any claim minted in a superseded epoch, so
    /// a retry rendered before an incarnation or eligibility transition can neither be consumed nor
    /// resurrect the state it was rendered against.
    ///
    /// Acceptance also retires every other pending claim at or below the acknowledged revision. That
    /// is what bounds the table: a dispatch that failed, was superseded, or was requeued under a
    /// different logical ID leaves a claim behind, and nothing else would ever collect it.
    package func accept(_ claim: AgentSessionLinkOutboundPromptClaim) {
        guard var state = states[claim.observerSessionID] else { return }
        guard state.epochToken == claim.epochToken else { return }
        state.removePending(claim.dispatchID)
        // The guidance the model was physically handed. Monotone, and advanced only for a batch that
        // actually reached the provider, so a failed or budget-omitted render leaves the full block
        // owed. Two claims rendered before the first acceptance may both carry it — harmless
        // duplication, deliberately preferred over a lease.
        if let passive = claim.passive, passive.renderedStatusEnvelope {
            let laneRevision = passive.guidanceRevision
            state.lastAcceptedLaneGuidanceRevision = max(
                state.lastAcceptedLaneGuidanceRevision ?? laneRevision,
                laneRevision
            )
        }
        if let inventoryRevision = claim.inventoryGuidanceRevision {
            state.lastAcceptedInventoryGuidanceRevision = max(
                state.lastAcceptedInventoryGuidanceRevision ?? inventoryRevision,
                inventoryRevision
            )
        }
        // A passive-only claim settles nothing further here. Its receipt belongs to the bridge-owned
        // queue, which fences it on its own epoch and revision, so this store neither applies nor
        // blocks it.
        // That separation is what keeps a stale passive receipt from suppressing a valid membership
        // acknowledgement and vice versa.
        guard let membership = claim.membership else {
            states[claim.observerSessionID] = state
            return
        }
        // Resolving the ambiguity `claim(_:)` recorded cannot wait for the forward-acknowledgement
        // gate below. A closing notice acknowledged at an already-acknowledged empty state is not a
        // forward move — its `(revision, hadLinks)` pair is unchanged — yet that is exactly the
        // notice owed for an inventory that was restored and possibly delivered at the same
        // revision. Leaving the mark set there would re-emit that notice on every later dispatch
        // instead of settling after one.
        //
        // A confirmed closing notice only covers exposure at or below its own revision, so a newer
        // unacknowledged inventory keeps its mark and still earns its own notice.
        if !membership.hasLinks,
           let exposedRevision = state.possiblyDeliveredLinkRevision,
           exposedRevision <= membership.linkSetRevision
        {
            state.possiblyDeliveredLinkRevision = nil
        }
        guard AgentSessionLinkPromptSupplementDecision.isForwardAcknowledgement(
            lastAcceptedRevision: state.lastAcceptedRevision,
            lastAcceptedHadLinks: state.lastAcceptedHadLinks,
            claimRevision: membership.linkSetRevision,
            claimHasLinks: membership.hasLinks
        ) else {
            states[claim.observerSessionID] = state
            return
        }
        state.lastAcceptedRevision = membership.linkSetRevision
        state.lastAcceptedHadLinks = membership.hasLinks
        // A confirmed inventory pins the exposure at its own revision. The closing-notice half of
        // this rule ran above, before the gate, because it must also apply to an acknowledgement
        // that moves nothing else.
        if membership.hasLinks {
            state.possiblyDeliveredLinkRevision = membership.linkSetRevision
        }
        // Retires every other pending claim at or below the acknowledged revision, including the
        // superseded inventory claims of a same-revision eligibility loss. Passive-only claims carry
        // no membership revision and are deliberately left alone: their dispatches are still live.
        for dispatchID in state.pendingOrder
            where (state.pending[dispatchID]?.membership?.linkSetRevision)
            .map({ $0 <= membership.linkSetRevision }) == true
        {
            state.removePending(dispatchID)
        }
        states[claim.observerSessionID] = state
    }

    /// Re-owes the supplement to an observer whose **provider context** was rebuilt from scratch.
    ///
    /// A non-resuming turn reconstructs its entire history from the app transcript, and the transcript
    /// deliberately never contains the supplement — it is a provider-only envelope. Everything the
    /// previous context was taught is therefore gone, even though the incarnation, the endpoint, and
    /// the epoch are all unchanged and the store still reads "acknowledged".
    ///
    /// This is the acknowledgement half of what an incarnation change resets, without minting a new
    /// epoch: the agent is the same and its in-flight claims remain valid, but it must be taught
    /// oversight again. The possibly-delivered mark clears with it — a context that was never taught
    /// the inventory has nothing to close out, so a later empty revision must stay quiet rather than
    /// announce the end of oversight the model never heard about.
    ///
    /// The accepted lane-guidance revision clears with it, and for the same reason: the rebuilt
    /// context never saw the trust wording, so the next lane batch owes it in full.
    ///
    /// Pending claims are deliberately left alone. They belong to dispatches that are still live and
    /// will be acknowledged or abandoned on their own terms.
    package func invalidateAcknowledgedContext(observerSessionID: UUID) {
        guard var state = states[observerSessionID] else { return }
        guard state.lastAcceptedRevision != nil
            || state.possiblyDeliveredLinkRevision != nil
            || state.lastAcceptedInventoryGuidanceRevision != nil
            || state.lastAcceptedLaneGuidanceRevision != nil
        else {
            return
        }
        state.lastAcceptedRevision = nil
        state.lastAcceptedHadLinks = false
        state.lastAcceptedInventoryGuidanceRevision = nil
        state.possiblyDeliveredLinkRevision = nil
        state.lastAcceptedLaneGuidanceRevision = nil
        states[observerSessionID] = state
    }

    /// Forgets an endpoint entirely. Called when a session's live binding disappears: a new
    /// incarnation of the same UUID must start from "never acknowledged".
    ///
    /// Dropping the whole state is safe precisely because the epoch token is never reused: claims
    /// still in flight for the forgotten incarnation can never match the state a later incarnation
    /// of the same session UUID creates.
    package func forget(observerSessionID: UUID) {
        states.removeValue(forKey: observerSessionID)
    }

    package func retainOnly(observerSessionIDs: Set<UUID>) {
        for sessionID in states.keys where !observerSessionIDs.contains(sessionID) {
            states.removeValue(forKey: sessionID)
        }
    }

    /// The immutable claim currently reserved for one exact logical dispatch, if it is still live.
    ///
    /// Read-only and side-effect free. Auto-wake's shared physical-acquisition fence uses this to
    /// bind its attempted attention component to what was actually rendered, rather than to mutable
    /// queue state absorbed after composition.
    package func pendingClaim(
        dispatchID: AgentSessionLinkPromptDispatchID,
        observerSessionID: UUID
    ) -> AgentSessionLinkOutboundPromptClaim? {
        states[observerSessionID]?.pending[dispatchID]
    }

    // MARK: Test support

    package func test_pendingClaim(
        dispatchID: AgentSessionLinkPromptDispatchID,
        observerSessionID: UUID
    ) -> AgentSessionLinkOutboundPromptClaim? {
        pendingClaim(dispatchID: dispatchID, observerSessionID: observerSessionID)
    }

    package func test_lastAcceptedLaneGuidanceRevision(observerSessionID: UUID) -> UInt64? {
        states[observerSessionID]?.lastAcceptedLaneGuidanceRevision
    }

    package func test_lastAcceptedRevision(observerSessionID: UUID) -> UInt64? {
        states[observerSessionID]?.lastAcceptedRevision
    }

    package func test_lastAcceptedInventoryGuidanceRevision(observerSessionID: UUID) -> UInt64? {
        states[observerSessionID]?.lastAcceptedInventoryGuidanceRevision
    }

    package func test_lastAcceptedHadLinks(observerSessionID: UUID) -> Bool? {
        states[observerSessionID]?.lastAcceptedHadLinks
    }

    package func test_possiblyDeliveredLinkRevision(observerSessionID: UUID) -> UInt64? {
        states[observerSessionID]?.possiblyDeliveredLinkRevision
    }

    package func test_pendingClaimCount(observerSessionID: UUID) -> Int {
        states[observerSessionID]?.pending.count ?? 0
    }

    package func test_epochToken(observerSessionID: UUID) -> AgentSessionLinkPromptEpochToken? {
        states[observerSessionID]?.epochToken
    }

    package func test_hasState(observerSessionID: UUID) -> Bool {
        states[observerSessionID] != nil
    }
}

// MARK: - Supplement eligibility

/// Whether one observing session may be told about its links at all.
///
/// Mirrors Oversee's Add eligibility so a session that could never perform outbound observer
/// operations is never handed an outbound inventory supplement. Catalog visibility is independently
/// retained by an inbound link. Pure and value-based so the whole matrix is testable without a view
/// model.
package enum AgentSessionLinkPromptEligibility {
    package struct Input: Equatable {
        package var isChildSession: Bool
        package var isMCPControlled: Bool
        package var isMCPOriginated: Bool
        package var roleAllowsOutboundMonitoring: Bool

        package init(
            isChildSession: Bool,
            isMCPControlled: Bool,
            isMCPOriginated: Bool,
            roleAllowsOutboundMonitoring: Bool
        ) {
            self.isChildSession = isChildSession
            self.isMCPControlled = isMCPControlled
            self.isMCPOriginated = isMCPOriginated
            self.roleAllowsOutboundMonitoring = roleAllowsOutboundMonitoring
        }
    }

    package static func allowsSupplement(_ input: Input) -> Bool {
        !input.isChildSession
            && !input.isMCPControlled
            && !input.isMCPOriginated
            && input.roleAllowsOutboundMonitoring
    }

    /// The inventory an ineligible observer is allowed to see.
    ///
    /// Membership is emptied but the revision is preserved, which keeps the closing path intact: an
    /// observer that already accepted a real inventory and then lost eligibility still receives
    /// exactly one *suspension* notice rather than being left believing it can still oversee.
    ///
    /// The preserved revision is bookkeeping, not evidence. It is what lets the acknowledged state,
    /// the pending-claim retirement, and the possibly-delivered mark line up across the flip so the
    /// notice settles after exactly one. It deliberately does **not** tell `decide` whether this
    /// emptiness is reversible — the eligibility bit carried on the epoch does, because a partial
    /// membership change during a suppressed window moves the revision without ending oversight.
    package static func effectiveInventory(
        _ inventory: AgentSessionLinkPromptInventory,
        input: Input
    ) -> AgentSessionLinkPromptInventory {
        guard !allowsSupplement(input) else { return inventory }
        return AgentSessionLinkPromptInventory(
            observerSessionID: inventory.observerSessionID,
            linkSetRevision: inventory.linkSetRevision,
            items: []
        )
    }
}

// MARK: - Composition

/// Appends the supplement as a distinct, final RepoPrompt envelope.
///
/// It is applied **after** user-controlled attachments, workflow, skill, and file-map composition and
/// never mutates an `AgentChatItem`, the local user-authored text, or persisted pending-instruction
/// text. The provider sees it; the transcript never does.
package enum AgentSessionLinkPromptComposer {
    package static func decorated(_ providerText: String, with claim: AgentSessionLinkOutboundPromptClaim?) -> String {
        guard let claim else { return providerText }
        return decorated(providerText, fragment: claim.fragment)
    }

    /// Headless and ACP variant.
    ///
    /// `systemPrompt` is deliberately untouched: resumed ACP and headless providers omit it entirely,
    /// so the base instructions are not a valid channel for a changing inventory.
    package static func decorated(
        _ message: AgentMessage,
        with claim: AgentSessionLinkOutboundPromptClaim?
    ) -> AgentMessage {
        guard let claim else { return message }
        var decorated = message
        decorated.userMessage = self.decorated(message.userMessage, with: claim)
        return decorated
    }

    package static func decorated(_ providerText: String, fragment: String) -> String {
        let trimmedFragment = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFragment.isEmpty else { return providerText }
        guard !providerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return trimmedFragment
        }
        return "\(providerText)\n\n\(trimmedFragment)"
    }
}
