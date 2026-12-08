import Foundation
import RepoPromptDomainRuntime

// MARK: - Persistence copy & presentation

/// Deliberately free of session names, UUIDs, backup paths, and internal reasons: these strings are
/// rendered next to a control the user just used, and the only actionable content is what they can
/// do about it.
package enum AgentSessionOversightPersistenceCopy {
    package static let loading = "Saved oversight links are still loading."
    package static let suppressedLaunch = "Saved oversight links are unavailable in this launch mode."
    package static let autoRestoreDisabled = "Saved oversight links will remain dormant while window restoration is turned off."
    package static let futureSchema = "Saved continuity uses a newer format and was preserved. Current approved links still work; use a compatible version to recover those saved records."
    package static let unreadable = "Saved link continuity could not open. Existing data is preserved and current approved links still work. Check local storage permissions and disk space, then retry saving."
    package static let quarantined = "Legacy link data could not be decoded and remains preserved for recovery; no unknown authority was activated."
    package static let terminalRestorationSummary = "Some saved oversight links couldn’t be restored. They were kept for a later launch."
    package static let deletedRestorationSummary = "Saved oversight links for deleted sessions were removed."
    package static let duplicateWaiting = "Some saved oversight links are waiting because a session is open in more than one window. Close the extra window to let RepoPrompt reconsider restoration."
    package static let addWriteFailed = "Live oversight and continuity saving have separate results. This change is not saved; check disk space and storage permissions, then retry saving."
    package static let addCompensationFailed = "Oversight didn’t start, and RepoPrompt couldn’t clear its saved request. It won’t retry again this launch; check disk space and permissions before relaunching."
    package static let stopWriteFailed = "Saved link removal is pending or failed. The live unlink result is separate; check disk space and storage permissions, then retry saving."
    package static let automaticCleanupFailed = "Oversight ended, but RepoPrompt couldn’t update saved oversight links. It may be restored after relaunch."
    package static let shutdownBeforeInsert = "RepoPrompt is shutting down, so oversight wasn’t changed."
    package static let shutdownAfterInsert = "RepoPrompt is shutting down. Oversight wasn’t started, but its saved request can be reconsidered next launch."

    package static func message(for reason: AgentSessionOversightPersistenceBlockReason) -> String {
        switch reason {
        case .unsupportedFutureSchema:
            futureSchema
        // A preserved oversized or over-long file reads to the user exactly like an unreadable one:
        // RepoPrompt kept the file and refuses to change it. Naming the limit would be diagnostics,
        // not something they can act on.
        case .unreadable, .fileTooLarge, .tooManyRows:
            unreadable
        }
    }
}

/// One bounded, dismissible app-level warning about durable oversight state.
///
/// Identifiers are runtime-stable strings derived from the *kind* of warning, never from a session
/// name or UUID: these strings are rendered in every window, and the whole point of the aggregate
/// surface is that it says nothing about which sessions were involved.
package struct AgentSessionOversightWarning: Equatable, Identifiable {
    package let id: String
    package let message: String
    package var canRetrySessionSettlement: Bool

    package init(id: String, message: String, canRetrySessionSettlement: Bool = false) {
        self.id = id
        self.message = message
        self.canRetrySessionSettlement = canRetrySessionSettlement
    }
}

/// Process-wide durable-oversight state, overlaid onto every window's Oversee props.
///
/// The bridge owns exactly one of these and broadcasts it; a tab with no links at all still has to
/// render it, because "saved oversight links can’t be changed" is precisely the state in which the
/// user is about to try to create their first one.
package struct AgentSessionOversightPersistencePresentation: Equatable {
    package enum Availability: Equatable {
        /// The launch load has not settled yet.
        case loading
        /// The store is readable and writable, and automatic restore ran.
        case ready
        /// Readable and writable, but window restoration is off so saved intent stays dormant.
        case dormant
        /// Deterministic or persistence-suppressed launch: no production file I/O at all.
        case suppressed
        /// Live changes are usable while their continuity transactions are queued.
        case saving
        /// Continuity failed; live user decisions remain usable.
        case blocked(String)
    }

    /// Cap and dedupe are both deliberate: a repeated disk failure must not turn the popover into a
    /// log, and five is already more than a user can act on at once.
    package static let maxWarnings = 5

    package var availability: Availability
    package var warnings: [AgentSessionOversightWarning]
    /// A token-qualified cleanup that failed to write. Surfaces **Retry saving**, which is one of the
    /// few permitted retry triggers — ordinary topology events never retry disk cleanup.
    package var hasPendingCleanupRetry: Bool

    package init(
        availability: Availability = .loading,
        warnings: [AgentSessionOversightWarning] = [],
        hasPendingCleanupRetry: Bool = false
    ) {
        self.availability = availability
        self.warnings = warnings
        self.hasPendingCleanupRetry = hasPendingCleanupRetry
    }

    /// Neutral value for a process with no durable layer installed (focused tests, headless runs).
    ///
    /// Deliberately `.ready` rather than `.loading`: with no store there is nothing to wait for, and
    /// reporting “still loading” forever would disable Add in every context that never wanted
    /// persistence in the first place.
    package static let noDurableLayer = AgentSessionOversightPersistencePresentation(availability: .ready)

    /// Why Add must stay disabled for persistence reasons, or `nil`.
    ///
    /// Continuity diagnostics never override actual caller/endpoint eligibility.
    package var addBlockerMessage: String? {
        nil // Continuity cannot veto an explicit current-session user decision.
    }

    /// Informational line rendered even when Add is permitted.
    package var noticeMessage: String? {
        switch availability {
        case .loading: "Saved link continuity is opening; new explicit live links remain usable."
        case .ready: nil
        case .dormant: AgentSessionOversightPersistenceCopy.autoRestoreDisabled
        case .suppressed: "Continuity saving is disabled for this launch; live links are process-local."
        case .saving: "Live changes apply now; continuity saving is pending."
        case let .blocked(message): message + " New explicit live links remain usable; saving will retry."
        }
    }

    /// Appends a warning under the cap, collapsing an existing entry with the same identity.
    ///
    /// Returns `false` when nothing changed, so a caller can skip a broadcast that would repaint
    /// every window for an identical value.
    @discardableResult
    package mutating func appendWarning(id: String, message: String, canRetrySessionSettlement: Bool = false) -> Bool {
        let warning = AgentSessionOversightWarning(id: id, message: message, canRetrySessionSettlement: canRetrySessionSettlement)
        if warnings.contains(warning) {
            return false
        }
        warnings.removeAll { $0.id == id }
        warnings.append(warning)
        if warnings.count > Self.maxWarnings {
            // Oldest first: the newest failure is the one the user is currently reacting to.
            warnings.removeFirst(warnings.count - Self.maxWarnings)
        }
        return true
    }

    @discardableResult
    package mutating func dismissWarnings(ids: Set<String>) -> Bool {
        guard warnings.contains(where: { ids.contains($0.id) }) else { return false }
        warnings.removeAll { ids.contains($0.id) }
        return true
    }
}

/// Stable warning identities. Kept as an enum so the dedupe key can never drift from the copy.
package enum AgentSessionOversightWarningID {
    package static let quarantined = "oversight.persistence.quarantined"
    package static let terminalRestoration = "oversight.persistence.terminalRestoration"
    package static let deletedRestoration = "oversight.persistence.deletedRestoration"
    package static let duplicateWaiting = "oversight.persistence.duplicateWaiting"
    package static let cleanupFailed = "oversight.persistence.cleanupFailed"
    package static let compensationFailed = "oversight.persistence.compensationFailed"
}

/// Outcome of stopping one oversight row.
///
/// Distinguishes "the link is gone" from "it was already gone" from "nothing changed, and here is
/// why": a Stop that could not commit its durable removal must never render as success, because the
/// link is still live and will still be restored next launch.
package enum AgentMonitorStopOutcome: Equatable {
    case stopped
    case alreadyStopped
    case failed(message: String)

    package var failureMessage: String? {
        guard case let .failed(message) = self else { return nil }
        return message
    }
}

package enum AgentMonitorAddOutcome: Equatable {
    case added(linkID: UUID, targetSessionID: UUID)
    /// The exact endpoint pair already has an active link; no second generation is created.
    case alreadyLinked(linkID: UUID, targetSessionID: UUID)
    case failed(AgentSessionLinkResolveFailure)
    /// The authority refused the reservation or activation for a non-resolution reason.
    case rejected(message: String)

    package var failureMessage: String? {
        switch self {
        case .added, .alreadyLinked:
            nil
        case let .failed(failure):
            failure.uiMessage
        case let .rejected(message):
            message
        }
    }
}

/// What one fresh establishment attempt produced.
///
/// Richer than the popover outcome on purpose: the launch coordinator has to remember the exact
/// incarnations and grant reference it was activated against, or it can never audit an active
/// entry for a late duplicate, a permanent ineligibility, or observed binding drift.
package struct AgentSessionLinkEstablishmentResult {
    package let outcome: AgentMonitorAddOutcome
    package var observerEndpoint: DomainAgentSessionLinkEndpointIdentity?
    package var targetEndpoint: DomainAgentSessionLinkEndpointIdentity?
    package var reference: DomainAgentSessionLinkReference?
    /// An exact-endpoint inheritance attempt can discover a pre-existing grant owned by a
    /// different incarnation. That grant and its durable intent belong to earlier work, so the
    /// mismatch must fail without compensating or revoking either one.
    package var preservesDurableIntentOnFailure: Bool

    package init(
        outcome: AgentMonitorAddOutcome,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity? = nil,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity? = nil,
        reference: DomainAgentSessionLinkReference? = nil,
        preservesDurableIntentOnFailure: Bool = false
    ) {
        self.outcome = outcome
        self.observerEndpoint = observerEndpoint
        self.targetEndpoint = targetEndpoint
        self.reference = reference
        self.preservesDurableIntentOnFailure = preservesDurableIntentOnFailure
    }

    package var isAlreadyLinked: Bool {
        if case .alreadyLinked = outcome { return true }
        return false
    }
}

// MARK: - Restore topology & launch host

/// Why the window-restore gate became idle.
///
/// The gate's idle edge is ambiguous by construction: it can mean *every* restore entry was claimed
/// by a window, or that leftover entries were abandoned after the grace period because their windows
/// never re-registered. Only the first proves the expected window topology was actually observed, so
/// only the first lets an absent session be classified as permanently gone.
package enum AgentSessionOversightRestoreTopologyState: Equatable {
    /// Restore is still loading or applying.
    case pending
    /// Every restore entry was claimed. Absence after discovery settles is a fact.
    case completeAllEntriesConsumed
    /// Leftover entries were abandoned. Absence is uncertain and must not terminate an intent.
    case incompleteLeftoversAbandoned(count: Int)
    /// Window restoration is turned off. The manifest still loads; no automatic epoch starts.
    case dormantAutoRestoreDisabled
    /// Deterministic or persistence-suppressed launch.
    case suppressed

    /// Whether an automatic launch pass may run at all.
    package var admitsAutomaticRestore: Bool {
        switch self {
        case .completeAllEntriesConsumed, .incompleteLeftoversAbandoned:
            true
        case .pending, .dormantAutoRestoreDisabled, .suppressed:
            false
        }
    }

    /// Whether a missing descriptor is a *definitive* fact rather than a window that never came back.
    package var provesAbsence: Bool {
        self == .completeAllEntriesConsumed
    }

    /// Enum-like label for diagnostics. The abandoned count travels as its own numeric field.
    package var diagnosticLabel: String {
        switch self {
        case .pending: "pending"
        case .completeAllEntriesConsumed: "all_consumed"
        case .incompleteLeftoversAbandoned: "leftovers_abandoned"
        case .dormantAutoRestoreDisabled: "dormant"
        case .suppressed: "suppressed"
        }
    }

    /// How many restore entries the grace valve gave up on, for diagnostics only.
    package var abandonedEntryCount: Int {
        if case let .incompleteLeftoversAbandoned(count) = self { return count }
        return 0
    }
}

/// Why one automatic launch entry stopped being reauthorizable this launch.
///
/// Diagnostics only: these are enum-like outcome labels, never rendered with a session name or UUID.
package enum AgentSessionOversightLaunchTerminalReason: String, Equatable {
    /// A previously granted UUID resolves to multiple live incarnations; its exact grant is revoked.
    case ambiguousDuplicate = "ambiguous_duplicate"
    /// No descriptor and no candidate, under a topology that proves absence.
    case missing
    /// Binding-qualified hydration proof came back terminal.
    case hydrationFailed = "hydration_failed"
    /// Child session, closing endpoint, or permanent observer policy denial.
    case ineligible
    /// The endpoint incarnation this entry was granted against no longer exists.
    case bindingDrift = "binding_drift"
    /// A committed deletion tombstone covers one of the endpoints.
    case deleted
    /// Retained for diagnostics compatibility. Launch restoration no longer ends an entry with this
    /// reason: a refused establishment is never proof the saved pair is gone (see `establish`).
    case activationFailed = "activation_failed"
    /// Lifecycle revoked the restored grant; only exact captured window-close ownership may requeue.
    case lifecycleRevoked = "lifecycle_revoked"

    /// Whether ending the launch entry may also remove the saved row. Only a committed deletion is a
    /// proven-permanent fact; every other reason ends the entry for this launch and keeps the intent
    /// dormant for the next one (no data loss on transient or environmental conditions).
    package var removesDurableIntent: Bool {
        self == .deleted
    }
}

/// Minimal host surface consumed by `AgentSessionOversightLaunchCoordinator`.
@MainActor
package protocol AgentSessionOversightLaunchHost: AnyObject {
    func agentSessionLinkCandidates(includeLocation: Bool) -> [AgentSessionLinkEndpointCandidate]
    func agentSessionLinkCandidates(
        forSessionIDs sessionIDs: Set<UUID>, includeLocation: Bool
    ) -> [UUID: [AgentSessionLinkEndpointCandidate]]
    func agentSessionLinkComposeTabDescriptors() -> [AgentSessionLinkComposeTabDescriptor]
    func agentSessionLinkDiscoveryStates() -> [AgentSessionLinkDiscoveryState]
    func agentSessionLinkRestoreTopologyState() -> AgentSessionOversightRestoreTopologyState
    func agentSessionLinkRequestRestorationHydration(sessionIDs: Set<UUID>)
}

package extension AgentSessionOversightLaunchHost {
    /// Full choice discovery remains rich by default; cheap topology discovery is explicit.
    func agentSessionLinkCandidates() -> [AgentSessionLinkEndpointCandidate] {
        agentSessionLinkCandidates(includeLocation: true)
    }
}

package extension AgentSessionLinkDispatchContext {
    @MainActor
    init(session: AgentTabSession, dispatchID: AgentSessionLinkPromptDispatchID) {
        if var attempt = session.oversight.pendingAutoWake,
           attempt.phase.ownsTransportBoundary,
           !dispatchID.isAutoWakeFamily || dispatchID.autoWakeID == attempt.wakeID
        {
            self.init(dispatchID: .autoWake(wakeID: attempt.wakeID), isPeriodic: attempt.isPeriodic)
            if attempt.isPeriodic, attempt.phase == .preparingDispatch,
               attempt.periodicProducerDispatchID == nil, !dispatchID.isAutoWakeFamily
            {
                attempt.periodicProducerDispatchID = dispatchID
                session.oversight.pendingAutoWake = attempt
            }
        } else {
            self.init(dispatchID: dispatchID, isPeriodic: false)
        }
    }
}
