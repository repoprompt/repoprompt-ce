import AppKit
import Combine
import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptSettingsCore

// The process-wide runtime bridge between the MCP tool surface, the domain link authority, and
// every window's live sessions.
//
// Owns the exact-endpoint host protocol, per-target Combine observations and their explicit
// teardown, the pending-send queue, purposeful-attention enqueue, and the operation bodies behind
// `agent_session_link` (list, poll, wait, read, send, cancel, set_waiting_on, snooze,
// request_attention). It resolves endpoints through `AgentSessionLinkEndpointResolver`, authorizes
// through `DomainAgentSessionLinkAuthority`, and executes target-side work through the owning
// `AgentModeViewModel` extensions. Invariants: both live endpoint incarnations are revalidated
// around every suspension point; nothing here authorizes anything the authority did not lease; and
// unlink/revocation is the hard gate with no attention exception.

extension DomainAgentSessionLinkLease {
    nonisolated var activityLink: AgentSessionLinkActivityRecorder.Link {
        .init(id: linkID, generation: linkGeneration, observer: observer.sessionID, target: target.sessionID)
    }
}

struct AgentSessionLinkModelReceipt {
    let modelID: String
    let modelRaw: String
    let reasoningEffortRaw: String?
    let changed: Bool
}

enum AgentSessionLinkModelOutcome {
    case accepted(AgentSessionLinkModelReceipt)
    case blocked(AgentSessionLinkSendFailure)
    case invalid(String)
    case refused(code: String, detail: String, alternatives: [String])
}

extension AgentSessionLinkEndpointHost {
    func agentSessionLinkLocalInputSnapshot(for endpoint: DomainAgentSessionLinkEndpointIdentity, includeRecords: Bool) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
        nil
    }

    var preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)? {
        nil
    }

    func agentSessionLinkRunFacts(
        for _: AgentSessionLinkEndpointCandidate, capturedStatus _: DomainAgentSessionLinkStatus
    ) -> AgentRunQuietFacts? {
        nil
    }

    func agentSessionLinkBootstrapState(for _: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionOverseerBootstrapState? {
        nil
    }

    func agentSessionLinkBootstrapRefusal(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionOverseerBootstrapRefusal? {
        guard agentSessionLinkBootstrapState(for: endpoint) == nil else { return nil }
        return .classify(candidate: agentSessionLinkModelCandidate(for: endpoint), isOverseerLane: false)
    }

    func agentSessionLinkActivateOverseer(
        for _: DomainAgentSessionLinkEndpointIdentity, expected _: AgentSessionOverseerBootstrapState
    ) -> Bool {
        false
    }

    func agentSessionLinkModelAvailability(windowID _: Int) -> AgentModelCatalog.AvailabilityContext {
        .none
    }

    func agentSessionLinkModelCandidate(
        for _: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkEndpointCandidate? {
        nil
    }

    func agentSessionLinkPerformSetModel(
        to _: AgentSessionLinkEndpointCandidate,
        modelID _: String,
        liveness _: @escaping AgentSessionLinkSendLivenessProbe,
        reauthorize _: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkModelOutcome {
        .blocked(.endpointHost)
    }
}

// MARK: - Observation token

/// Retains one target-scoped Combine observation. Teardown is always explicit: an implicit `deinit`
/// hop would let a torn-down window's observation outlive the link it belongs to.
@MainActor
final class AgentSessionLinkObservationToken {
    private var cancel: (() -> Void)?

    init(cancel: @escaping () -> Void) {
        self.cancel = cancel
    }

    func invalidate() {
        let cancel = cancel
        self.cancel = nil
        cancel?()
    }
}

// MARK: - Status projection

/// The only fields Oversee's UI rows actually render for a target.
///
/// Deliberately separate from `DomainAgentSessionObservationSnapshot`: that value carries the
/// agent-facing assistant preview, which now costs a scan of the transcript items plus a pass of the
/// oversight-scoped redaction regexes. Rendering a status pill must not pay for text an observer never
/// sees, once per outbound row, on every status refresh of a streaming target.
struct AgentSessionLinkStatusProjection: Equatable {
    let status: DomainAgentSessionLinkStatus
    let pendingInteractionKind: DomainAgentSessionLinkPendingInteractionKind?
    let lastActivityAt: Date?

    init(
        status: DomainAgentSessionLinkStatus,
        pendingInteractionKind: DomainAgentSessionLinkPendingInteractionKind?,
        lastActivityAt: Date? = nil
    ) {
        self.status = status
        self.pendingInteractionKind = pendingInteractionKind
        self.lastActivityAt = lastActivityAt
    }
}

/// Diagnostic result of best-effort one-level Handoff/Fork link inheritance.
///
/// Counts only the parent's authority-active outbound inventory captured at the source snapshot.
/// Every child link is still minted by the ordinary durable Add transaction.
struct AgentSessionLinkForkInheritanceSummary: Equatable {
    let consideredCount: Int
    let addedCount: Int
    let alreadyLinkedCount: Int
    let skippedCount: Int

    static let empty = AgentSessionLinkForkInheritanceSummary(
        consideredCount: 0,
        addedCount: 0,
        alreadyLinkedCount: 0,
        skippedCount: 0
    )
}

// MARK: - Endpoint host

/// The narrow app-side surface the bridge needs. Keeping it a protocol means the bridge never
/// imports `WindowState`/`AgentModeViewModel`, and the whole lifecycle can be exercised in tests
/// without constructing windows.
///
/// Every method must be side-effect free with respect to focus: resolving, snapshotting, and
/// observing a target must never switch, activate, or focus its window.
@MainActor
protocol PreparedAgentSessionRuntimeRegistry: AnyObject {
    func addingPreparedRuntimeCarriers(to snapshot: AgentSessionCarrierResolver.Snapshot, sessionIDs: Set<UUID>?, windowIDs: Set<Int>) -> AgentSessionCarrierResolver.Snapshot
    func hasPreparedRuntime(_ sessionID: UUID) -> Bool
    func claimPreparedRuntimeVisit(_ sessionID: UUID) -> Bool
    func finishPreparedRuntimeVisit(_ sessionID: UUID)
    func releasePreparedOversightOwnerForVisit(sessionID: UUID, preparingReplacement: Bool) async -> Bool
    func queuePreparedRuntimeVisit(_ sessionID: UUID, resume: @escaping @MainActor () async -> Void)
    func beginRuntimeVisitIntent(_ sessionID: UUID) -> UUID?
    func isRuntimeVisitIntentCurrent(_ sessionID: UUID, intent: UUID?) -> Bool
    func queuePreparedRuntimeVisit(_ sessionID: UUID, intent: UUID?, resume: @escaping @MainActor () async -> Void)
    func beginPreparedOversightPreparation(_ id: UUID)
    func endPreparedOversightPreparation(_ id: UUID)
    func prepareScopedSavedTarget(_ sessionID: UUID, isStillAuthorized: @escaping @MainActor () -> Bool) async -> Bool
}

extension PreparedAgentSessionRuntimeRegistry {
    func beginRuntimeVisitIntent(_ sessionID: UUID) -> UUID? {
        nil
    }

    func isRuntimeVisitIntentCurrent(_ sessionID: UUID, intent: UUID?) -> Bool {
        true
    }

    func queuePreparedRuntimeVisit(_ sessionID: UUID, intent: UUID?, resume: @escaping @MainActor () async -> Void) {
        queuePreparedRuntimeVisit(sessionID, resume: resume)
    }
}

@MainActor
protocol AgentSessionLinkEndpointHost: AnyObject {
    func retryRetainedAgentHostDrain(warningID: String) async

    /// Exact bounded retained-input lookup. Metadata-only lifecycle calls never copy text.
    func agentSessionLinkLocalInputSnapshot(for endpoint: DomainAgentSessionLinkEndpointIdentity, includeRecords: Bool) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot?

    var preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)? { get }
    /// All live compose-tab/session bindings across every non-closing window.
    func agentSessionLinkCandidates(includeLocation: Bool) -> [AgentSessionLinkEndpointCandidate]

    /// The `NSWindow` hosting a logical window ID, for alerts that should present as a sheet.
    /// Lets Feature-layer UI reach a concrete window without touching App-layer types directly.
    /// Default `nil` — hosts that do not own real windows present app-modally instead.
    func agentSessionLinkSheetWindow(windowID: Int) -> NSWindow?

    /// Fresh MainActor reads, without hydration, focus changes, or full candidate discovery.
    func agentSessionLinkCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, includeLocation: Bool
    ) -> AgentSessionLinkEndpointCandidate?

    /// Retains every live incarnation and includes an empty array for each known-absent UUID.
    func agentSessionLinkCandidates(
        forSessionIDs sessionIDs: Set<UUID>, includeLocation: Bool
    ) -> [UUID: [AgentSessionLinkEndpointCandidate]]

    func agentSessionLinkModelAvailability(windowID: Int) -> AgentModelCatalog.AvailabilityContext

    /// Exact memory-only lookup; must not sweep sessions or resolve execution locations.
    func agentSessionLinkModelCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkEndpointCandidate?

    func agentSessionLinkPerformSetModel(
        to candidate: AgentSessionLinkEndpointCandidate,
        modelID: String,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        reauthorize: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkModelOutcome

    /// Exact session-incarnation opt-in; default hosts fail closed. Neither method creates grants.
    func agentSessionLinkBootstrapState(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionOverseerBootstrapState?
    /// nil when bootstrap would admit the endpoint now; otherwise a classified, actionable refusal.
    func agentSessionLinkBootstrapRefusal(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionOverseerBootstrapRefusal?
    func agentSessionLinkActivateOverseer(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, expected: AgentSessionOverseerBootstrapState
    ) -> Bool

    /// Count independent compose-tab bindings without hydration.
    func agentSessionLinkBindingCount(sessionID: UUID) -> Int

    func agentSessionLinkRetirementBindingIsUnique(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool
    func agentSessionLinkHasBlockingLiveLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool
    func agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) async -> Bool

    /// Fence workspace activation while an exact lane retirement may stash its binding.
    func agentSessionLinkClaimLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity) -> UUID?
    func agentSessionLinkReleaseLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity, claimID: UUID)

    func agentSessionLinkCreateLane(
        destinationWindowID: Int,
        workspaceID: UUID,
        creatorSessionID: UUID,
        sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition?
    ) async throws -> AgentSessionLaneHostCreationOutcome

    func agentSessionLinkCreateLane(
        destinationWindowID: Int,
        workspaceID: UUID,
        creatorSessionID: UUID,
        sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition?,
        authorizesPublication: @escaping @MainActor () async -> Bool
    ) async throws -> AgentSessionLaneHostCreationOutcome

    /// `commit: false` runs the full non-mutating retirement preflight (required flush, stash
    /// cascade claims, save admission); `true` stashes under the supplied CAS fence.
    func agentSessionLinkRetireLane(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        commit: Bool,
        isStillRetirable: @escaping @MainActor () -> Bool
    ) async -> Bool

    /// The synchronous slice of retirement readiness run immediately before unlinking: endpoint
    /// currentness, target quiescence, live subtree settlement, and save admission.
    func agentSessionLinkRetirementReadiness(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool

    func agentSessionLinkLaneProvenance(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> UUID?

    func agentSessionLinkWasCreatedBy(sessionID: UUID, creatorSessionID: UUID) -> Bool

    func agentSessionLinkHasActiveChildSessions(parentSessionID: UUID) -> Bool

    /// Active descendants across all workspace scopes; uncertain disk state blocks retirement.
    func agentSessionLinkHasPersistedActiveChildSessions(parentSessionID: UUID) async -> Bool

    /// Publishes settled UI names, independently of exact endpoint props and authority events.
    func agentSessionLinkPublishCreatorNames(_ names: [UUID: String])

    /// Non-enumerating owner-valid local-index/compact-ID fallback only.
    func agentSessionLinkLaneCreatorLabel(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> String?

    /// Pure exact-binding lookup paired synchronously with the snapshot's own captured status.
    func agentSessionLinkRunFacts(
        for candidate: AgentSessionLinkEndpointCandidate, capturedStatus: DomainAgentSessionLinkStatus
    ) -> AgentRunQuietFacts?

    /// Sanitized agent-facing snapshot. Preview redaction belongs to target publication and poll,
    /// not to UI status rendering; run facts are sampled separately without repeating this read.
    func agentSessionLinkObservationSnapshot(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> DomainAgentSessionObservationSnapshot

    /// Batch-refreshes durable child metadata without doing a registry scan for each target.
    func agentSessionLinkRefreshSubagentCensus(
        for candidates: [AgentSessionLinkEndpointCandidate]
    ) async

    /// Removes one committed deletion from every live board cache before tab teardown finishes.
    func agentSessionLinkForgetDeletedSubagent(_ sessionID: UUID)

    /// Status/activity-only projection for one exact live candidate.
    ///
    /// Reads only the run-state, pending-interaction, and canonical activity fields. It must never materialize, scan, or
    /// redact transcript text. `nil` means the endpoint has no live session to report on.
    func agentSessionLinkStatusProjection(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> AgentSessionLinkStatusProjection?

    /// The exact observer session's persisted **Auto-wake on updates** setting.
    ///
    /// Session configuration, not runtime state: it survives relaunch with the session, and it is
    /// read here rather than mirrored into the bridge so a rebind or session switch cannot leave the
    /// dashboard rendering a value the session no longer holds.
    func agentSessionLinkAutoWakeOnUpdatesEnabled(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> Bool

    func agentSessionLinkAutoWakeTargetSessionIDs(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> Set<UUID>

    /// Writes that setting to one exact observer incarnation, returning `false` when the endpoint no
    /// longer resolves to a live hydrated session.
    @discardableResult
    func agentSessionLinkSetAutoWakeOnUpdatesEnabled(
        _ enabled: Bool,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool

    @discardableResult
    func agentSessionLinkSetAutoWakeTargetSessionIDs(
        _ targetSessionIDs: Set<UUID>,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool

    /// Writes this observer's minimum routine wake interval to one exact incarnation.
    ///
    /// Observer configuration, like the Auto-wake selection: it polls no target, mints no capability,
    /// moves no authority, and starts no turn.
    @discardableResult
    func agentSessionLinkSetRoutineWakeInterval(
        enabled: Bool,
        seconds: Int,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool

    @discardableResult
    func agentSessionLinkSetPeriodicIdleWake(
        enabled: Bool,
        seconds: Int,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool

    /// Reserves one manual wake for pending updates on one exact incarnation, or explains why not.
    ///
    /// A conforming host must not change any preference from it: selection, snoozes, the routine
    /// interval, and failure suppression are read-only for this operation.
    @discardableResult
    func agentSessionLinkRequestManualWakeNow(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentMonitorWakeNowOutcome

    @discardableResult
    func agentSessionLinkSetWaitingOn(
        _ waitingOn: DomainAgentSessionWaitingOn?,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool

    /// Pure Auto-wake snooze read for one exact observer incarnation and link generation.
    ///
    /// Observational only: a conforming host must not remove records, arm or cancel tasks, publish
    /// monitor changes, or re-enter the wake pipeline from it. An elapsed record reports
    /// `success(nil)` rather than being cleaned up by the read.
    func agentSessionLinkAutoWakeSnoozeProjection(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference
    ) -> Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure>

    /// Applies one Auto-wake snooze set/extend/clear to the exact live observer incarnation.
    ///
    /// Observer-local policy only. It must not apply a receipt, mutate durable selection, touch link
    /// authority or target state, or start a turn; the coordinator owns the single reevaluation each
    /// accepted command performs.
    func agentSessionLinkMutateAutoWakeSnooze(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference,
        command: AgentSessionLinkAutoWakeSnoozeCommand,
        origin: AgentSessionLinkAutoWakeSnoozeOrigin
    ) -> Result<AgentSessionLinkAutoWakeSnoozeMutationOutcome, AgentSessionLinkAutoWakeSnoozeFailure>

    /// Installs the target-state observation for one endpoint, returning `nil` when the endpoint is
    /// no longer live. `onChange` fires on MainActor for every observation input, including the
    /// non-`@Published` readiness inputs that publish through an explicit revision counter.
    func agentSessionLinkInstallObservation(
        for candidate: AgentSessionLinkEndpointCandidate,
        onChange: @escaping @MainActor () -> Void
    ) -> AgentSessionLinkObservationToken?

    /// Publishes a refreshed Oversee projection to one exact endpoint incarnation.
    ///
    /// Addressed by endpoint rather than by session UUID: a duplicate live incarnation of the same
    /// UUID in another window must never be handed the granted incarnation's rows.
    func agentSessionLinkPublishProjection(
        _ props: AgentMonitorPillProps,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    )

    /// Publishes the authoritative outbound link inventory to one exact endpoint incarnation.
    ///
    /// This is the *ordinary* publication path, emitted from the same pass that rebuilds the UI
    /// projection. It is not the only one: a membership write fences this endpoint and publishes the
    /// post-write inventory from its own disposition, ahead of the refresh that rebuilds the pill, so
    /// the two projections can briefly describe different membership. Only the observer link-set
    /// revision inside it gates prompt injection; status churn republishes an equal value and is
    /// therefore a no-op.
    ///
    /// Refused while the endpoint is fenced — see `agentSessionLinkWithholdPromptInventory(for:)`.
    func agentSessionLinkPublishPromptInventory(
        _ inventory: AgentSessionLinkPromptInventory,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    )

    /// Publishes one exact observer incarnation's passive status-notice queue.
    ///
    /// Typed and routed separately from the prompt inventory on purpose: membership is authority
    /// state that decides what the agent may be *told*, while this is observer-local delivery state
    /// that decides what is currently *owed*. The two are joined only at dispatch, and only while
    /// their link-set revisions still match, so a queue reduced against a superseded membership can
    /// never be delivered against the current one.
    ///
    /// Emitted only from the ordinary authoritative projection pass and from an explicit preference
    /// change, and only for an observer that has switched passive notices on at least once. A host
    /// that cannot route it to that exact incarnation must drop it rather than hand it to a session
    /// that merely shares the UUID.
    func agentSessionLinkPublishPassiveStatusNotices(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    )

    /// Waits for an already-retiring controller without revoking local Computer Use consent.
    func agentSessionLinkWillActivate(_ endpoint: DomainAgentSessionLinkEndpointIdentity) async

    /// Fences one incarnation's published inventory, so nothing can be claimed against a membership
    /// snapshot that is about to stop being true, and returns the fence's token.
    ///
    /// The fence exists because a membership write commits inside the authority actor while this
    /// caller is still suspended on the hop — no publication made after the call returns, however
    /// synchronous, is early enough to cover that. It has to be state the *host* holds rather than a
    /// local of the writing function: an already-running projection refresh can be suspended on its
    /// own authority hop holding an inventory it read before the fence went up, and it would
    /// otherwise republish that value into the window.
    ///
    /// Concurrent raises for the same endpoint join one shared fence rather than superseding each
    /// other, and it stays up until the last of them is released — so a caller may assume only that
    /// *its own* release settles *its own* participation, never that the release publishes.
    ///
    /// Returns `nil` when no incarnation could be fenced, in which case the matching release is a
    /// no-op. Every raise must be paired with exactly one
    /// `agentSessionLinkReleasePromptInventoryHold(_:for:publishing:)` on every exit.
    func agentSessionLinkWithholdPromptInventory(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> UInt64?

    /// Settles `token`'s participation in the fence and reports this write's outcome: the post-write
    /// inventory the write itself observed, or `nil` because the write did not commit.
    ///
    /// Not necessarily a publication. Overlapping writes share one fence, so this lowers it only when
    /// the last participant settles, and what it then publishes is the highest-revision inventory any
    /// of them committed — or the pre-fence value if none did. A rejection is therefore never able to
    /// restore a stale inventory over a sibling that committed, in either release order.
    func agentSessionLinkReleasePromptInventoryHold(
        _ token: UInt64?,
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        publishing inventory: AgentSessionLinkPromptInventory?
    )

    /// Sanitized, bounded transcript page for one exact live candidate.
    ///
    /// Reading must never focus, activate, or switch the target window, and must never expose the
    /// target window's presentation/reveal state as the history boundary.
    ///
    /// `async` because the implementation materializes the canonical projection off the `@MainActor`
    /// and re-proves the exact endpoint incarnation afterwards; a conforming host must keep that
    /// revalidation rather than treating the suspension point as free.
    func agentSessionLinkTranscriptPage(
        for candidate: AgentSessionLinkEndpointCandidate,
        anchor: AgentSessionLinkTranscriptAnchor?,
        direction: AgentSessionLinkReadDirectionInput,
        maxItems: Int,
        maxOutputBytes: Int,
        readerSessionID: UUID?
    ) async -> Result<AgentSessionLinkTranscriptPage, AgentSessionLinkReadUnavailableReason>

    /// Synchronous liveness of both endpoint incarnations of one send, plus the target window's
    /// teardown state, answered in a single MainActor pass.
    ///
    /// The host supplies observer liveness and target closing state to the target writer.
    /// Reading these facts must never focus, activate, or switch a window.
    func agentSessionLinkSendLiveness(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkSendLiveness

    /// Checks the exact target's workflow eligibility before changing its pending send.
    func agentSessionLinkAdmitsWorkflow(_ workflow: AgentWorkflowDefinition, for candidate: AgentSessionLinkEndpointCandidate) -> Bool
    func agentSessionLinkStartStopFence(for candidate: AgentSessionLinkEndpointCandidate) -> AgentRunStartStopFence?

    /// Runs the whole cross-session send transaction on the target's MainActor.
    ///
    /// The host owns every step that must not be split across an actor hop: readiness admission, the
    /// local composer claim, the authorization commit fence, durable persistence, and provider
    /// dispatch. Returning a value outcome keeps the bridge free of view-model types.
    ///
    /// - Parameter liveness: host-backed probe re-read at every fence the transaction crosses.
    func agentSessionLinkPerformSend(
        to candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkSendRequest,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome

    /// Runs the durable-before-dispatch native compaction transaction on the target's MainActor.
    func agentSessionLinkPerformCompact(
        to candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkCompactRequest,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome

    // MARK: Management delegation

    /// Runs one managed `steer` on the target's MainActor.
    ///
    /// An idle target is delivered through the send transaction (framed as managed direction); a
    /// running target, or one waiting for its next instruction, is steered through its own provider
    /// routing after `commitAuthorization` — which re-proves the grant and the management delegation
    /// — returns `.committed`. A conforming host never reads, clears, or restores composer state.
    func agentSessionLinkPerformSteer(
        to candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkSendRequest,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome

    /// Stops the exact selected run or pending start under a Manage lease.
    func agentSessionLinkPerformStop(
        to candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkStopRequest,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        queueHasCommittedDrain: @escaping @MainActor () -> Bool,
        withdrawInbound: @escaping @MainActor () -> Bool,
        commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkStopTransactionOutcome

    /// Redacted, observer-restricted view of one exact live target's current pending interaction.
    ///
    /// Read-only: it must never focus, activate, or switch the target window, and never resolve,
    /// dismiss, or reorder the interaction.
    func agentSessionLinkPendingInteraction(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> AgentSessionLinkPendingInteractionInspection

    /// Validates and submits one observer answer to the exact live target's current interaction.
    ///
    /// A conforming host compares `request.interactionID` against the current interaction, rejects
    /// kinds and decisions an observer may not choose, awaits `authorize` as its final suspension
    /// point, re-compares, and then submits without suspending again.
    func agentSessionLinkRespondToPendingInteraction(
        for candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkInteractionResponseRequest,
        authorize: @escaping @MainActor @Sendable () async -> Bool
    ) async -> AgentSessionLinkInteractionResponseOutcome

    // MARK: Launch restoration inputs

    /// Identity-only descriptors for every compose-tab binding in every active workspace.
    ///
    /// This is what lets a launch-loaded intent tell "that session is present but its background tab
    /// has not been visited" apart from "that session is not open anywhere". Reading it must hydrate
    /// nothing.
    func agentSessionLinkComposeTabDescriptors() -> [AgentSessionLinkComposeTabDescriptor]

    /// Current discovery level of every registered window.
    ///
    /// An empty result means no window has described its bindings yet, which is "not described" —
    /// never "nothing to describe".
    func agentSessionLinkDiscoveryStates() -> [AgentSessionLinkDiscoveryState]

    /// Why the outer window-restore gate became idle.
    func agentSessionLinkRestoreTopologyState() -> AgentSessionOversightRestoreTopologyState

    /// Broadcasts the process-wide durable-oversight level to every non-closing window, including
    /// tabs that hold no links at all.
    func agentSessionLinkPublishPersistencePresentation(
        _ presentation: AgentSessionOversightPersistencePresentation
    )

    /// Passively loads the persisted state of the described compose tabs bound to these sessions.
    ///
    /// Used only by launch restoration for the endpoints of saved oversight pairs. A conforming host
    /// must load in the background without selecting, focusing, or activating any tab or window, and
    /// without starting or reconnecting any provider; readiness then re-enters restoration through
    /// the ordinary candidate-readiness signal.
    func agentSessionLinkRequestRestorationHydration(sessionIDs: Set<UUID>)
}

/// Defaults for the launch-restoration surface.
///
/// Declared in the protocol body (so a real host's overrides dispatch dynamically) but defaulted
/// here, because the focused bridge tests build hosts that model endpoints only and have no window
/// topology at all. The defaults are the conservative ones: no descriptors, no discovery level, and a
/// pending topology, which together mean automatic restoration never runs against such a host.
extension AgentSessionLinkEndpointHost {
    func retryRetainedAgentHostDrain(warningID _: String) async {}

    func agentSessionLinkWillActivate(_: DomainAgentSessionLinkEndpointIdentity) async {}

    /// Full choice discovery remains rich by default; cheap topology discovery is explicit.
    func agentSessionLinkCandidates() -> [AgentSessionLinkEndpointCandidate] {
        agentSessionLinkCandidates(includeLocation: true)
    }

    func agentSessionLinkRetirementBindingIsUnique(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        agentSessionLinkBindingCount(sessionID: endpoint.sessionID) == 1
    }

    func agentSessionLinkHasBlockingLiveLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        agentSessionLinkHasActiveChildSessions(parentSessionID: endpoint.sessionID)
    }

    func agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) async -> Bool {
        await agentSessionLinkHasPersistedActiveChildSessions(parentSessionID: endpoint.sessionID)
    }

    func agentSessionLinkClaimLaneRetirement(endpoint _: DomainAgentSessionLinkEndpointIdentity) -> UUID? {
        nil
    }

    func agentSessionLinkReleaseLaneRetirement(endpoint _: DomainAgentSessionLinkEndpointIdentity, claimID _: UUID) {}

    func agentSessionLinkCreateLane(
        destinationWindowID _: Int, workspaceID _: UUID, creatorSessionID _: UUID,
        sessionName _: String?, selection _: AgentSessionLanePolicy.RoleSelection,
        workflow _: AgentWorkflowDefinition? = nil
    ) async throws -> AgentSessionLaneHostCreationOutcome {
        throw AgentSessionLaneHostUnavailable.unavailable
    }

    func agentSessionLinkCreateLane(
        destinationWindowID: Int, workspaceID: UUID, creatorSessionID: UUID,
        sessionName: String?, selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition?,
        authorizesPublication: @escaping @MainActor () async -> Bool
    ) async throws -> AgentSessionLaneHostCreationOutcome {
        guard await authorizesPublication() else { throw AgentSessionLaneHostUnavailable.unavailable }
        return try await agentSessionLinkCreateLane(
            destinationWindowID: destinationWindowID, workspaceID: workspaceID, creatorSessionID: creatorSessionID,
            sessionName: sessionName, selection: selection, workflow: workflow
        )
    }

    func agentSessionLinkRetireLane(
        endpoint _: DomainAgentSessionLinkEndpointIdentity, commit _: Bool,
        isStillRetirable _: @escaping @MainActor () -> Bool
    ) async -> Bool {
        false
    }

    func agentSessionLinkRetirementReadiness(endpoint _: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        false
    }

    func agentSessionLinkLaneProvenance(
        for _: DomainAgentSessionLinkEndpointIdentity
    ) -> UUID? {
        nil
    }

    func agentSessionLinkWasCreatedBy(sessionID _: UUID, creatorSessionID _: UUID) -> Bool {
        false
    }

    func agentSessionLinkHasActiveChildSessions(parentSessionID _: UUID) -> Bool {
        true
    }

    func agentSessionLinkHasPersistedActiveChildSessions(parentSessionID _: UUID) async -> Bool {
        true
    }

    func agentSessionLinkPublishCreatorNames(_: [UUID: String]) {}

    func agentSessionLinkLaneCreatorLabel(
        for _: DomainAgentSessionLinkEndpointIdentity
    ) -> String? {
        nil
    }

    func agentSessionLinkSheetWindow(windowID _: Int) -> NSWindow? {
        nil
    }

    func agentSessionLinkBindingCount(sessionID _: UUID) -> Int {
        .max
    }

    /// Hosts without a native command path refuse rather than sending prose.
    func agentSessionLinkPerformCompact(
        to _: AgentSessionLinkEndpointCandidate,
        request _: AgentSessionLinkCompactRequest,
        liveness _: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization _: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        .blocked(.notSupported)
    }

    func agentSessionLinkRefreshSubagentCensus(
        for _: [AgentSessionLinkEndpointCandidate]
    ) async {}

    func agentSessionLinkForgetDeletedSubagent(_: UUID) {}

    func agentSessionLinkAdmitsWorkflow(_ workflow: AgentWorkflowDefinition, for _: AgentSessionLinkEndpointCandidate) -> Bool {
        workflow.builtInWorkflow == nil
    }

    func agentSessionLinkStartStopFence(for _: AgentSessionLinkEndpointCandidate) -> AgentRunStartStopFence? {
        // A host without a live session cannot admit a queued send; reject before enqueuing.
        nil
    }

    /// Fail-closed management defaults: a host that does not model interactions or steering exposes
    /// none, answers none, and steers nothing.
    func agentSessionLinkPerformSteer(
        to _: AgentSessionLinkEndpointCandidate,
        request _: AgentSessionLinkSendRequest,
        liveness _: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization _: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        .blocked(.endpointInvalidated)
    }

    func agentSessionLinkPerformStop(
        to _: AgentSessionLinkEndpointCandidate,
        request _: AgentSessionLinkStopRequest,
        liveness _: @escaping AgentSessionLinkSendLivenessProbe,
        queueHasCommittedDrain _: @escaping @MainActor () -> Bool,
        withdrawInbound _: @escaping @MainActor () -> Bool,
        commitAuthorization _: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkStopTransactionOutcome {
        .blocked(.endpointInvalidated)
    }

    func agentSessionLinkPendingInteraction(
        for _: AgentSessionLinkEndpointCandidate
    ) -> AgentSessionLinkPendingInteractionInspection {
        .none
    }

    func agentSessionLinkRespondToPendingInteraction(
        for _: AgentSessionLinkEndpointCandidate,
        request _: AgentSessionLinkInteractionResponseRequest,
        authorize _: @escaping @MainActor @Sendable () async -> Bool
    ) async -> AgentSessionLinkInteractionResponseOutcome {
        .unavailable
    }

    func agentSessionLinkSetWaitingOn(
        _: DomainAgentSessionWaitingOn?,
        for _: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        false
    }

    func agentSessionLinkComposeTabDescriptors() -> [AgentSessionLinkComposeTabDescriptor] {
        []
    }

    func agentSessionLinkDiscoveryStates() -> [AgentSessionLinkDiscoveryState] {
        []
    }

    func agentSessionLinkRestoreTopologyState() -> AgentSessionOversightRestoreTopologyState {
        .pending
    }

    func agentSessionLinkPublishPersistencePresentation(
        _: AgentSessionOversightPersistencePresentation
    ) {}

    func agentSessionLinkRequestRestorationHydration(sessionIDs _: Set<UUID>) {}

    /// Fail-closed defaults for the auto-wake setting.
    ///
    /// A host that does not model per-session settings reports it as off and refuses to write it,
    /// which is the conservative answer in both directions: no host can opt a session into automatic
    /// turns by omission.
    func agentSessionLinkAutoWakeOnUpdatesEnabled(
        for _: AgentSessionLinkEndpointCandidate
    ) -> Bool {
        false
    }

    func agentSessionLinkAutoWakeTargetSessionIDs(
        for _: AgentSessionLinkEndpointCandidate
    ) -> Set<UUID> {
        []
    }

    @discardableResult
    func agentSessionLinkSetAutoWakeOnUpdatesEnabled(
        _: Bool,
        for _: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        false
    }

    @discardableResult
    func agentSessionLinkSetAutoWakeTargetSessionIDs(
        _: Set<UUID>,
        for _: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        false
    }

    /// Fail-closed defaults for the routine wake interval and `Wake now`.
    ///
    /// A host that models no live view model owns no observer policy and can start no turn, so it
    /// refuses both rather than reporting a success nothing performed.
    @discardableResult
    func agentSessionLinkSetRoutineWakeInterval(
        enabled _: Bool,
        seconds _: Int,
        for _: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        false
    }

    @discardableResult
    func agentSessionLinkSetPeriodicIdleWake(
        enabled _: Bool,
        seconds _: Int,
        for _: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        false
    }

    @discardableResult
    func agentSessionLinkRequestManualWakeNow(
        for _: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentMonitorWakeNowOutcome {
        .refused(.observerUnavailable)
    }

    /// Fail-closed defaults for snooze routing.
    ///
    /// A host that models no live view model cannot own observer-local policy, so it reports the
    /// endpoint as unavailable in both directions rather than inventing an empty projection.
    func agentSessionLinkAutoWakeSnoozeProjection(
        for _: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID _: UUID,
        expectedReference _: DomainAgentSessionLinkReference
    ) -> Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure> {
        .failure(.observerUnavailable)
    }

    func agentSessionLinkMutateAutoWakeSnooze(
        for _: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID _: UUID,
        expectedReference _: DomainAgentSessionLinkReference,
        command _: AgentSessionLinkAutoWakeSnoozeCommand,
        origin _: AgentSessionLinkAutoWakeSnoozeOrigin
    ) -> Result<AgentSessionLinkAutoWakeSnoozeMutationOutcome, AgentSessionLinkAutoWakeSnoozeFailure> {
        .failure(.observerUnavailable)
    }
}

// MARK: - Candidate readiness signal

/// Process-wide seam for "an oversight eligibility input changed without any authority event".
///
/// Hydration finishing, a binding transition completing, MCP control attaching, a task-label policy
/// change, and a deletion transition all change whether a session may be granted — or may keep — an
/// oversight link, and none of them produces a `DomainAgentSessionLinkChangeEvent`. Without this the
/// launch coordinator would have to poll, which is exactly what the design forbids.
///
/// Deliberately payload-free: it is a wake-up, never authority. Every consumer rereads current state.
@MainActor
enum AgentSessionLinkCandidateReadinessSignal {
    static var onChange: (() -> Void)?

    static func didChange() {
        ServerNetworkManager.catalogAdvertisementDidChange()
        onChange?()
    }
}

// MARK: - Location invalidation sink

/// Process-wide seam for "an authoritative execution-location input changed for endpoints someone
/// may be rendering an Oversee row for".
///
/// Presentation only, in both directions. Nothing here is authority: the handler repaints outbound
/// rows and does nothing else, and the mutation sites that fire it neither know nor care whether a
/// link exists. The closures stay `nil` until a bridge attaches to a live host, so a workspace rename
/// or a global worktree-label edit in a headless context — or in a focused test — never forces
/// domain-runtime composition just to repaint a label.
@MainActor
enum AgentSessionLinkLocationInvalidationSink {
    /// Exact target incarnations whose effective location label just changed.
    static var refreshExactTargets: ((Set<DomainAgentSessionLinkEndpointIdentity>) -> Void)?
    /// Conservative scan for the label inputs that carry no tab identity — a workspace rename or a
    /// global worktree label. `nil` means every observed target incarnation.
    static var refreshObservedTargets: ((UUID?) -> Void)?

    static func locationChanged(
        forExactTargetEndpoints endpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) {
        refreshExactTargets?(endpoints)
    }

    static func locationLabelsChanged(inWorkspace workspaceID: UUID?) {
        refreshObservedTargets?(workspaceID)
    }
}

// MARK: - Invalidation sink

/// Process-wide seam that lets low-level lifecycle code revoke links without importing the bridge.
///
/// It stays `nil` until a bridge attaches to a live host, so unit tests and headless contexts that
/// tear down compose tabs never force domain-runtime composition just to fire a revocation.
///
/// The seam is deliberately `(window, tab)`-scoped rather than session-UUID-scoped. A session UUID
/// can be live in more than one window at once, so escalating one removed tab to a UUID-wide
/// invalidation would revoke a different window's still-valid grants.
@MainActor
enum AgentSessionLinkInvalidationSink {
    static var invalidateBinding: ((Int, UUID, DomainAgentSessionLinkRevocationReason) -> Void)?
    /// Advertisement only — never revocation or a grant. Carries the retired session UUID captured
    /// at the clear, so an in-place replacement cannot redirect it.
    static var overseerActivationRetired: ((UUID) -> Void)?

    /// Revokes only the endpoint incarnations of one exact `(window, tab)` that are no longer live.
    static func bindingEnded(
        windowID: Int,
        tabID: UUID,
        reason: DomainAgentSessionLinkRevocationReason
    ) {
        invalidateBinding?(windowID, tabID, reason)
    }
}

// MARK: - Delegated Add authority

/// The live delegated-scope authority behind one `session_admin link` Add.
///
/// A caller-side check before `addMonitorLink` cannot cover the Add's own suspensions (persistence
/// admission, the pair lanes, the durable insert, reservation, activation), so the predicate travels
/// with the transaction and is re-proved synchronously at each commit point, after the preceding hop:
/// before the durable insert, before and after reservation, immediately before `activateLink`, after
/// activation, and in the caller-side completion fence. A failed proof fails closed through the
/// transaction's existing rollback: an unactivated reservation is abandoned, only this transaction's
/// own grant reference is revoked, and only a durable row this transaction freshly inserted is
/// compensated (expected token and assertion generation). A pre-existing or concurrently reasserted
/// row or grant is never removed. Ordinary user Add and launch restoration never carry one.
///
/// Compared by identity so a delegated Add never joins another caller's establishment.
@MainActor
final class AgentSessionLinkDelegatedAddAuthorization: Hashable {
    let sourceScopeID: UUID?
    private let isCurrentPredicate: @MainActor () -> Bool

    init(sourceScopeID: UUID? = nil, isCurrent: @escaping @MainActor () -> Bool) {
        self.sourceScopeID = sourceScopeID
        isCurrentPredicate = isCurrent
    }

    var isCurrent: Bool {
        isCurrentPredicate()
    }

    nonisolated static func == (
        lhs: AgentSessionLinkDelegatedAddAuthorization,
        rhs: AgentSessionLinkDelegatedAddAuthorization
    ) -> Bool {
        lhs === rhs
    }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}

// MARK: - Bridge

/// MainActor bridge between live window/tab/session bindings and the process-wide
/// `DomainAgentSessionLinkAuthority`.
///
/// Responsibilities:
/// - Map live bindings to exact domain endpoint identities.
/// - Seed the first inbound link **synchronously** before activation returns, so `poll` can never
///   race an uninitialized active link.
/// - Own one retained serial publication chain per observed target with a monotonically increasing
///   source publication sequence, so a late MainActor task can never regress status.
/// - Revoke eagerly on every lifecycle seam and lazily on every identity revalidation.
/// - Refetch and publish both endpoints' UI projections from authority change events.
@MainActor
final class AgentSessionLinkRuntimeBridge {
    /// The same immutable authority reference used to construct `shared`. Pure membership
    /// queries can reach its actor directly without a presentation/MainActor forwarding hop.
    nonisolated static let sharedLinkAuthority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
    static let shared = AgentSessionLinkRuntimeBridge(
        authority: sharedLinkAuthority
    )

    /// Explicit UI-only opt-in, exact-incarnation scoped and intentionally not persisted.
    private var readOnlyApprovalTokens: [DomainAgentSessionLinkEndpointIdentity: UUID] = [:]
    private var readOnlyApprovalTasks: Set<DomainAgentSessionLinkEndpointIdentity> = []

    private var restorePerfRecorder: any WorkspaceRestorePerfRecording

    func installRestorePerfRecorder(_ recorder: any WorkspaceRestorePerfRecording) {
        restorePerfRecorder = recorder
        launchCoordinator?.installRestorePerfRecorder(recorder)
    }

    /// One observed target: its exact endpoint incarnation, its retained observation, and the tail of
    /// its serial publication chain.
    /// How much of the projection tree one refresh pass has to rebuild.
    ///
    /// Status churn on a busy target is by far the highest-frequency event, and it can only change
    /// the outbound rows of that target's observers. Rebuilding every projection in every window for
    /// each token of streamed output would be quadratic in windows × candidates.
    private enum ProjectionRefreshScope {
        case full
        case sessions(Set<UUID>)

        func merged(with other: ProjectionRefreshScope) -> ProjectionRefreshScope {
            switch (self, other) {
            case (.full, _), (_, .full):
                .full
            case let (.sessions(lhs), .sessions(rhs)):
                .sessions(lhs.union(rhs))
            }
        }

        var isFull: Bool {
            if case .full = self { return true }
            return false
        }
    }

    private struct TargetPublicationFrame {
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let sourceSequence: UInt64
        let snapshot: DomainAgentSessionObservationSnapshot
        let runFacts: AgentRunQuietFacts?
    }

    private final class TargetPublicationChain {
        var scheduledFrame: TargetPublicationFrame?

        let endpoint: DomainAgentSessionLinkEndpointIdentity
        var token: AgentSessionLinkObservationToken?
        var tail: Task<Void, Never>?
        /// Monotonic canonical activity for this exact target incarnation.
        var activityHighWater: Date?

        init(endpoint: DomainAgentSessionLinkEndpointIdentity, activityHighWater: Date? = nil) {
            self.endpoint = endpoint
            self.activityHighWater = activityHighWater
        }

        @discardableResult
        func noteActivity(_ date: Date?) -> Date? {
            guard let date else { return activityHighWater }
            if let activityHighWater {
                if date > activityHighWater { self.activityHighWater = date }
            } else {
                activityHighWater = date
            }
            return activityHighWater
        }
    }

    /// One observer's acknowledgement watermark for one generation-qualified link.
    /// `activityWatermark` is optional because a link can be granted before its target has any valid
    /// activity at all. That baseline renders read — there is nothing to have missed — and the first
    /// later valid activity is what becomes unread.
    private struct MonitorSeenRecord: Equatable {
        let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
        let targetEndpoint: DomainAgentSessionLinkEndpointIdentity
        let activityWatermark: Date?
    }

    /// Optional exact-incarnation constraints used by Handoff/Fork inheritance and sidebar Add.
    ///
    /// Pasted-ID Add and launch restoration pass no constraints and retain their existing UUID
    /// resolution semantics. Exact callers supply both endpoints so duplicate UUID incarnations do
    /// not introduce ambiguity and a stale presentation can never mint against a replacement.
    /// Only the creator can construct this proof, after the exact new lane's durable first save.
    private struct LaneCreationActivationBasis: Hashable {
        let activation: AgentSessionOverseerActivation
        let target: DomainAgentSessionLinkEndpointIdentity
        let bindingToken: AgentSessionRestorationBindingToken
    }

    private enum LaneCreationCallerBasis {
        case linked
        case activated(AgentSessionOverseerActivation)
    }

    private struct AddEndpointExpectations: Equatable, Hashable {
        let observer: DomainAgentSessionLinkEndpointIdentity?
        let target: DomainAgentSessionLinkEndpointIdentity?
        /// Sidebar target-management may only extend authority already held by this exact observer.
        /// Other Add callers leave this false so they can still create an observer's first link.
        let requiresExistingOutboundLink: Bool
        /// Only lane creation needs an exact direct relationship, in either direction.
        let requiresExistingDirectLink: Bool
        let laneCreationActivation: LaneCreationActivationBasis?
        /// Delegated (`session_admin`) Adds carry the caller's live scope authority through the
        /// transaction; see `AgentSessionLinkDelegatedAddAuthorization`.
        let delegatedAuthorization: AgentSessionLinkDelegatedAddAuthorization?

        init(
            observer: DomainAgentSessionLinkEndpointIdentity?,
            target: DomainAgentSessionLinkEndpointIdentity?,
            requiresExistingOutboundLink: Bool = false,
            requiresExistingDirectLink: Bool = false,
            laneCreationActivation: LaneCreationActivationBasis? = nil,
            delegatedAuthorization: AgentSessionLinkDelegatedAddAuthorization? = nil
        ) {
            self.observer = observer
            self.target = target
            self.requiresExistingOutboundLink = requiresExistingOutboundLink
            self.requiresExistingDirectLink = requiresExistingDirectLink
            self.laneCreationActivation = laneCreationActivation
            self.delegatedAuthorization = delegatedAuthorization
        }

        var isEmpty: Bool {
            observer == nil && target == nil
        }

        /// Caller authority that can end while the transaction is suspended, and so is re-proved at
        /// the durable insert, around reservation, and around activation — not only up front.
        var requiresLiveRecheck: Bool {
            laneCreationActivation != nil || delegatedAuthorization != nil
        }

        func matches(
            observer actualObserver: DomainAgentSessionLinkEndpointIdentity,
            target actualTarget: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            (observer == nil || observer == actualObserver)
                && (target == nil || target == actualTarget)
        }
    }

    /// Identifies one attempt to establish a durable pair under one durable token.
    ///
    /// Keyed by token, not by pair: a Stop followed immediately by a re-add produces token A and
    /// token B for the same pair, and a task table keyed by pair alone would let the re-add join —
    /// and then be settled or compensated by — the retiring attempt.
    private struct EstablishmentKey: Hashable {
        let pair: AgentSessionOversightIntent
        /// `nil` when no durable layer is installed. Concurrent callers with the same exact endpoint
        /// constraints still join, which is the same linearization pair keying would give, without
        /// pretending a token exists. A constrained inheritance attempt never joins an unconstrained
        /// manual/restoration attempt whose valid incarnation could differ.
        let token: AgentSessionOversightIntentToken?
        let expectedEndpoints: AddEndpointExpectations
    }

    /// What one reservation or grant reference belongs to.
    ///
    /// Bookkeeping only: it never authorizes anything. Its purpose is to let a Stop, compensation, or
    /// lifecycle owner identify *its own* token before removing durable state, so a stale owner
    /// cannot delete an intent a newer token reasserted.
    private struct ReferenceBookkeeping: Equatable {
        let pair: AgentSessionOversightIntent
        let token: AgentSessionOversightIntentToken?
        /// The pair's assertion generation this reference belongs to.
        ///
        /// The token alone is not enough. An idempotent re-add of an existing pair deliberately
        /// *reuses* it, so a lifecycle owner suspended on an authority hop would resume holding a
        /// token that is still current and delete the intent the user reasserted in the meantime.
        /// The generation is what makes that owner compare out.
        let assertionGeneration: UInt64?
        let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
        let targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    }

    private enum IntentContinuityLookup {
        /// No durable layer is installed in this process.
        case noDurableLayer
        case available(AgentSessionOversightIntentStore)
    }

    /// What one fresh establishment attempt produced.
    ///
    /// Richer than the popover outcome on purpose: the launch coordinator has to remember the exact
    /// incarnations and grant reference it was activated against, or it can never audit an active
    /// entry for a late duplicate, a permanent ineligibility, or observed binding drift.
    struct EstablishmentResult {
        let outcome: AgentMonitorAddOutcome
        var observerEndpoint: DomainAgentSessionLinkEndpointIdentity?
        var targetEndpoint: DomainAgentSessionLinkEndpointIdentity?
        var reference: DomainAgentSessionLinkReference?
        /// An exact-endpoint inheritance attempt can discover a pre-existing grant owned by a
        /// different incarnation. That grant and its durable intent belong to earlier work, so the
        /// mismatch must fail without compensating or revoking either one.
        var preservesDurableIntentOnFailure: Bool

        init(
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

        var isAlreadyLinked: Bool {
            if case .alreadyLinked = outcome { return true }
            return false
        }
    }

    /// One pair-exclusive durable retirement in flight.
    ///
    /// Identified so the lane can release itself *before* its task finishes: a waiter that resumes to
    /// find its own lane still installed would otherwise have no way to tell "the release is queued
    /// behind me" from "a newer lane took over", which is what made the old bounded spin necessary.
    private struct PairRetirementLane {
        let id: UUID
        let task: Task<Void, Never>
    }

    /// One complete Add or restoration transaction for a semantic UUID pair.
    ///
    /// Durable intent is pair-keyed, while authority grants are exact-endpoint-keyed. Serializing the
    /// complete transaction prevents two incarnations of the same UUID pair from
    /// activating sibling grants against one durable token.
    private struct PairEstablishmentLane {
        let id: UUID
        let task: Task<Void, Never>
    }

    /// One-shot gate shared by transaction settlement and its cancellation/deadline branch.
    ///
    /// MainActor-confined, so the single-resume guarantee is a plain flag rather than a lock, and the
    /// losing branch is abandoned rather than awaited.
    @MainActor
    private final class TransactionSettlementGate {
        private var continuation: CheckedContinuation<Bool, Never>?
        private var result: Bool?

        init(_ continuation: CheckedContinuation<Bool, Never>? = nil) {
            self.continuation = continuation
        }

        func wait() async -> Bool {
            await withCheckedContinuation { continuation in
                if let result {
                    continuation.resume(returning: result)
                } else {
                    self.continuation = continuation
                }
            }
        }

        func finish(_ completed: Bool) {
            guard result == nil else { return }
            result = completed
            let continuation = continuation
            self.continuation = nil
            continuation?.resume(returning: completed)
        }
    }

    /// `NSWindow` for a logical window ID through the installed host — nil when absent or no host.
    func agentSessionLinkSheetWindow(windowID: Int?) -> NSWindow? {
        guard let windowID else { return nil }
        return host?.agentSessionLinkSheetWindow(windowID: windowID)
    }

    private let authority: DomainAgentSessionLinkAuthority
    private var localInputGenerations: [DomainAgentSessionLinkEndpointIdentity: UInt64] = [:]
    private var localInputReleaseTasks: [DomainAgentSessionLinkEndpointIdentity: Task<Void, Never>] = [:]
    private weak var host: AgentSessionLinkEndpointHost?
    private var creatorNames = AgentSessionCreatorNames()

    /// Settles UI-only name changes at the source owner; no authority or candidate sweep on rename.
    func noteCreatorNameSourceChanged(windowID: Int, sources: [UUID: AgentSessionCreatorNames.Source]) {
        guard !isFrozenForTermination else { return }
        let previous = creatorNames.snapshot
        creatorNames.update(windowID: windowID, sources: sources)
        guard previous != creatorNames.snapshot else { return }
        host?.agentSessionLinkPublishCreatorNames(creatorNames.snapshot)
        // Every live target menu can include this name among linked/available peers. Repaint from
        // cached membership in the existing coalesced UI-only lane, never the authoritative lane.
        requestMonitorProjectionRefresh(forExactObserverEndpoints: creatorNames.liveEndpoints.intersection(menuCatalog?.endpoints ?? []))
        notifyCandidateAvailabilityChanged()
    }

    /// Titles already belong to the observation snapshot. Reuse its exact publication chain so
    /// the next passive batch can name the lane without rewriting any existing transcript row.
    func noteCanonicalOversightTitlesChanged(_ endpoints: Set<DomainAgentSessionLinkEndpointIdentity>) {
        guard !isFrozenForTermination, let host else { return }
        for endpoint in endpoints {
            guard let chain = chains[endpoint.sessionID], chain.endpoint == endpoint,
                  let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false) else { continue }
            publishTargetSnapshot(endpoint: endpoint, originatingChain: chain, lookup: .resolved(candidate))
        }
    }

    private func settleCreatorNames(_ candidates: [AgentSessionLinkEndpointCandidate]) {
        creatorNames.replaceLive(candidates.filter {
            !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: $0.sessionID)
        })
        host?.agentSessionLinkPublishCreatorNames(creatorNames.snapshot)
    }

    /// Delegation-scope state (an authority *input* to oversight; it owns none of the four owners'
    /// responsibilities). Like `intentStore`, its durable store is installed by app composition.
    let delegationScopes: DelegationScopeRuntime
    private var scopedLinkConsentInstalled = false

    func ensureScopedLinkConsent() async -> Bool {
        if !scopedLinkConsentInstalled {
            scopedLinkConsentInstalled = true
            delegationScopes.liveScopesDidChange = { [weak self] in self?.noteTopologyMayHaveChanged() }
            delegationScopes.scopesDidInvalidate = { [weak self] ids in
                Task { @MainActor [weak self] in
                    guard let self, !isFrozenForTermination else { return }
                    let captured = bookkeepingByReference
                    let notices = await authority.revokeLinks(sourceScopeIDs: ids)
                    await reconcile(after: notices, capturedBookkeeping: captured)
                }
            }
        }
        await authority.installCapabilityElevation(delegationScopes.authorization.linkCapabilityElevation)
        return await authority.installScopeConsent(delegationScopes.linkConsent)
    }

    /// Durable worktree ownership for delegated worktree creation/release; installed at launch.
    let worktreeOwnership = WorktreeOwnershipStore()
    /// The single shared administration service behind `session_admin` and future UI dispatchers.
    private(set) lazy var sessionAdministration = AgentSessionAdministrationCore.makeProduction(
        scopes: delegationScopes,
        worktreeOwnership: worktreeOwnership
    )
    /// `session_admin`'s entry point: filters, preview, idempotency, undo, and apply-on-approval over
    /// `sessionAdministration`, which keeps the single authority check. Registers the organizing ops
    /// and the structure/lifecycle/worktree ops.
    private(set) lazy var sessionAdministrationFrontDoor: AgentSessionAdministrationFrontDoor = {
        let frontDoor = AgentSessionAdministrationFrontDoor.production(
            core: sessionAdministration,
            scopes: delegationScopes,
            workspaceLocations: HistoryWorkspaceLocationResolver(workspaceStore: {
                AppDomainRuntimeComposition.shared.runtime.workspaceStore
            })
        )
        frontDoor.registerStructureHandlers(
            scopes: delegationScopes, worktreeOwnership: worktreeOwnership,
            structureHost: SessionAdminWindowsStructureHost(bridge: { [unowned self] in self })
        )
        return frontDoor
    }()

    /// Read-only oversight inventory for `session_admin links`/`tree`: every live link plus every
    /// durable intent. Authority over any of them is decided elsewhere; unlinking still goes through
    /// `stopMonitorLink`, so the link authority stays the sole owner of link lifecycle.
    func oversightInventory(includeLocation: Bool = true) async -> (
        live: [DomainAgentSessionLinkInventoryItem],
        persisted: [AgentSessionOversightIntent]
    ) {
        // Every live link's observer is a tracked observer endpoint or a current candidate.
        let observers = Set(knownObserverEndpoints.map(\.sessionID))
            .union(host?.agentSessionLinkCandidates(includeLocation: includeLocation).map(\.sessionID) ?? [])
        let live = await authority.linkItems(forObservers: observers)
        let persisted = await intentStore?.allIntents() ?? []
        return (live, persisted)
    }

    /// Durable oversight intent, installed by app composition.
    ///
    /// Deliberately not constructed here. The bridge is a process singleton, so a self-bootstrapping
    /// store would perform production Application Support I/O inside every focused test that builds a
    /// bridge. Until one is installed, Add and Stop still linearize by pair but persist nothing.
    private var intentStore: AgentSessionOversightIntentStore?
    private var didFinishInitialIntentLoad = false
    private var didSeedLaunchEntries = false
    /// Bounded automatic reauthorization of the launch snapshot. Created lazily so a bridge with no
    /// durable layer never allocates one.
    private var launchCoordinator: AgentSessionOversightLaunchCoordinator?
    private var launchPreparedTargetIDs: Set<UUID> = []
    private weak var launchPreparationWindowHost: (any PreparedAgentSessionRuntimeRegistry)?
    var overseeWatchNow: @MainActor () -> Date = Date.init
    #if DEBUG
        var test_activeOverseeWatches = 0
    #endif
    /// The single process-wide durable-oversight level every window renders.
    private var persistencePresentation = AgentSessionOversightPersistencePresentation.noDurableLayer
    /// Termination freeze. Set synchronously, before any async shutdown work, and never cleared:
    /// after it, no Add/Stop/cleanup is admitted and no teardown callback may delete durable intent.
    private var isFrozenForTermination = false
    /// Bridge-registered pre-freeze transactions. Bounded settlement waits only for these.
    private var registeredTransactionIDs: Set<UUID> = []
    /// Resumed by whichever of "last transaction finished" and "deadline elapsed" happens first.
    /// Both branches run on MainActor, so nilling it here is a sufficient one-shot guard.
    private var intentSettlementContinuation: CheckedContinuation<Bool, Never>?
    /// In-flight fresh establishments. Same-key callers join rather than racing a second reservation.
    private var establishmentTasks: [EstablishmentKey: Task<EstablishmentResult, Never>] = [:]
    private struct LaneCreationKey: Hashable {
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let idempotencyKey: String
    }

    private struct LaneCreationEntry {
        let id: UUID
        let digest: String
        let task: Task<AgentSessionLaneCreateReceipt, Never>
    }

    private var laneCreationTasks: [LaneCreationKey: LaneCreationEntry] = [:]
    /// Only successfully linked creations have replayable terminal receipts.
    private var laneCreationReceipts: [LaneCreationKey: (digest: String, receipt: AgentSessionLaneCreateReceipt)] = [:]
    /// An allocated but unlinked lane spends its key permanently; retrying must not allocate again.
    /// A user may recover the retained ordinary session through the normal link flow.
    private var laneCreationTombstones: [LaneCreationKey: (digest: String, receipt: AgentSessionLaneCreateReceipt)] = [:]
    /// Creator-scoped admission tickets. A settled target is the same slot as its active grant.
    private enum LaneCreationReservation { case pending, session(UUID) }
    private var laneCreationCapReservations: [UUID: [UUID: LaneCreationReservation]] = [:]
    /// Versions reservations and exact activation-backed task membership, including outer compensation gaps.
    private var laneCreationCapGeneration: [UUID: UInt64] = [:]
    private var retiringTargets: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// One retirement lane per pair. Every durable removal for a pair — user Stop, launch
    /// retirement, and cleanup retry alike — runs in it, and an Add holds it across its own insert,
    /// so a stale cleanup can never commit between the reassertion and the state change that would
    /// have retired it.
    private var pairRetirementBarriers: [AgentSessionOversightIntent: PairRetirementLane] = [:]
    /// Adds and restoration are serialized by semantic UUID pair across preflight, durable assertion,
    /// establishment, and compensation. This is distinct from the retirement lane so Stop can still
    /// settle an in-flight establishment without deadlocking its rollback.
    private var pairEstablishmentBarriers: [AgentSessionOversightIntent: PairEstablishmentLane] = [:]
    private var bookkeepingByReference: [DomainAgentSessionLinkReference: ReferenceBookkeeping] = [:]
    /// Process-memory, observer-local unread baselines. Never persisted and never agent-visible.
    private var monitorSeenByReference: [DomainAgentSessionLinkReference: MonitorSeenRecord] = [:]

    /// Lane status-change queues, one per **exact observer incarnation**.
    ///
    /// Created automatically for any observer that resolves at least one direct outbound target, and
    /// dropped again after one terminal empty snapshot when its last link goes away. Keyed by
    /// endpoint rather than session UUID so a rebound or re-added observer baselines fresh instead
    /// of resuming a backlog its previous incarnation collected under authority it no longer holds.
    private var passiveNoticesByObserver:
        [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPassiveStatusNotices] = [:]
    /// Read-only exact-incarnation count. No reducer, publication or receipt is created by a read.
    func pendingAttentionOccurrenceCount(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Int {
        passiveNoticesByObserver[endpoint]?.pendingAttentionOccurrenceCount ?? 0
    }

    private var chains: [UUID: TargetPublicationChain] = [:]
    /// Never reset per target record. A re-installed chain therefore continues above any high-water
    /// mark a previous incarnation left behind, so its first publication is never rejected as stale.
    private var nextSourcePublicationSequenceBySession: [UUID: UInt64] = [:]
    /// Endpoint incarnations this bridge has activated links for, split by the role they played.
    ///
    /// Eager lifecycle hooks can always be missed, so every projection refresh sweeps these against
    /// the live candidate set and revokes anything that no longer exists byte-for-byte. Splitting the
    /// sets keeps the revocation reason accurate at each end of the link.
    private var knownObserverEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    private var knownTargetEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// Last snapshot accepted for each observed target.
    ///
    /// `@Published` inputs replay their current value to every new subscriber, so installing an
    /// observation immediately produces a burst of identical rebuilds. Publishing those would advance
    /// the authority's `change_sequence` and wake waiters for a state that never changed.
    private var lastPublishedSnapshotBySession: [UUID: DomainAgentSessionObservationSnapshot] = [:]
    /// At most one pre-authorized send per **current link generation**.
    ///
    /// Deliberately a plain main-actor dictionary rather than a queue subsystem: there is no
    /// persistence, no history, no priority, no second message, and no timer. Every entry is keyed by
    /// the exact generation it was admitted under, so a revoked or re-added link starts empty rather
    /// than inheriting work the user granted under authority they have since removed.
    private var pendingSendsByReference: [DomainAgentSessionLinkReference: AgentSessionLinkPendingSend] = [:]
    /// The single terminal outcome each link retains for its observer's `poll`.
    ///
    /// Overwritten by the next queue mutation and dropped with the link. It exists so a queued
    /// delivery that settled between two polls is still observable without a notification subsystem.
    private var pendingSendResultsByReference:
        [DomainAgentSessionLinkReference: AgentSessionLinkPendingSendResult] = [:]
    /// Injected so the bridge never imports the MCP connection actor in tests.
    private let toolAdvertisementInvalidator: @Sendable (UUID) async -> Void
    /// Reconciliation clock for status-edge timestamps. Injected so a test can assert that the
    /// stamped time is the status edge rather than render time.
    private let now: @Sendable () -> Date
    private var changeFeedTask: Task<Void, Never>?
    private var inboundAdvertisementCountByTargetSession: [UUID: Int] = [:]
    private var refreshTask: Task<Void, Never>?
    /// Derived UI inputs only. The coalesced authoritative refresh lane is the sole installer.
    private var menuCatalog: DomainAgentSessionLinkPresentationSnapshot?
    /// UI-only observer census shared by closed rows, never consulted by authority or Add.
    /// Invalidation contract: every eligibility OR existence input must synchronously emit a
    /// candidate-readiness change after mutation, or advance the authority revision. This includes
    /// durable binding/incarnation, hydration, parentage, MCP control/origin, role policy, binding
    /// transitions, deletion, closing windows and live-session removal. An async teardown hop or
    /// a pre-mutation notification cannot substitute for the post-mutation presentation fence.
    private struct SidebarObserverIndex {
        let authorityRevision: UInt64
        let eligibleEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>
        let eligibleCountBySession: [UUID: Int]
    }

    private var sidebarObserverIndex: SidebarObserverIndex?
    private var projectedEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    private var candidateAvailabilityNotificationPending = false
    /// Collapses readiness bursts into one queued settle.
    private var candidatePresentationRefreshPending = false
    private var pendingRefreshScope: ProjectionRefreshScope?
    /// Exact target incarnations whose effective location label changed and whose observers still
    /// have to be repainted. Coalesced: a burst of worktree/branch/workspace edits costs one pass.
    private var pendingMonitorTargetEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// Exact observers already known to need a presentation-only projection repaint for location,
    /// Seen, settings, sidebar-menu eligibility, or observer-role presentation.
    private var pendingMonitorObserverEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    private var monitorProjectionRefreshTask: Task<Void, Never>?
    private var bindingChangeCancellable: AnyCancellable?
    private var continuityChangeCancellable: AnyCancellable?

    #if DEBUG
        var test_afterPresentationSnapshot: (@MainActor () async -> Void)?
        var test_beforePassiveObservationSnapshot: (@MainActor (DomainAgentSessionLinkEndpointIdentity) async -> Void)?
        var test_afterPassiveObservationSnapshot: (@MainActor (DomainAgentSessionLinkEndpointIdentity) async -> Void)?
        var test_onPassiveSample: (@MainActor (AgentSessionLinkPassiveStatusNotices.Sample) -> Void)?

        func test_pairedRunStatus(for endpoint: DomainAgentSessionLinkEndpointIdentity) async -> AgentSessionLinkPassiveStatusNotices.Status? {
            guard let envelope = await authority.observationSnapshot(forTargetEndpoint: endpoint) else { return nil }
            return .init(envelope.snapshot.status)
        }

        func test_pairedRunFacts(for endpoint: DomainAgentSessionLinkEndpointIdentity) async -> AgentRunQuietFacts? {
            await authority.observationSnapshot(forTargetEndpoint: endpoint)?.runFacts
        }

        /// Deterministic completion supersession; no production suspension is added.
        var test_afterTargetPublicationAcceptance: (@MainActor (UInt64) async -> Void)?
        /// Opt-in whole facts-only fanout wall duration, including actor hops and coalescer wait.
        var test_onFactsFanout: (@MainActor (Duration) -> Void)?

        var test_afterMonitorProjection: (@MainActor () async -> Void)?
        /// Fault injection for native tracking tests: hide coherent UI inputs without installing
        /// another catalog or blocking AppKit's nested run loop on an async authority turn.
        var test_menuCatalogUnavailable = false

        /// True while any candidate-presentation work is queued or a sibling task (monitor
        /// repaint, availability notification) is still outstanding.
        private var test_presentationRefreshUnsettled: Bool {
            candidatePresentationRefreshPending
                || monitorProjectionRefreshTask != nil || candidateAvailabilityNotificationPending
        }

        /// Polls until presentation work is quiescent; returns false once `maxYields` polls are
        /// spent. Polls also elapse while the monitor lane awaits the authority actor, so a bounded
        /// call measures scheduling opportunities, not progress — keep budgets generous.
        private func test_drainPresentationPipelines(maxYields: Int) async -> Bool {
            var remainingYields = maxYields
            while test_presentationRefreshUnsettled {
                guard remainingYields > 0 else { return false }
                remainingYields -= 1
                await Task.yield()
            }
            return true
        }

        @discardableResult
        func test_settleCandidateAvailabilityNotifications(maxYields: Int = .max) async -> Bool {
            await test_drainPresentationPipelines(maxYields: maxYields)
        }

        func test_enqueueProjectionRefresh(sessionIDs: Set<UUID>) {
            let scope = ProjectionRefreshScope.sessions(sessionIDs)
            pendingRefreshScope = pendingRefreshScope?.merged(with: scope) ?? scope
        }

        /// Runs after the terminal survivor authority hop, before release to the observer.
        var test_afterTerminalWaitSurvivorAuthorityValidation: (@MainActor () -> Void)?
        /// Parks managed prompt projection after authority validation and before release.
        var test_afterManagedObservationAuthorityValidation: (@MainActor () async -> Void)?
        /// Deterministic interleaving seam after authority revocation and before durable cleanup enters
        /// the pair lane. Tests use it to reassert the same token in the exact stale-owner window.
        var test_beforeSynchronousSeed: (@MainActor () -> Void)?

        var test_beforeDurableIntentSettlement: (@MainActor (AgentSessionOversightIntent) async -> Void)?
        var test_beforeLaunchAuditRevocation: (@MainActor () async -> Void)?
        var test_afterDurableIntentRemoval: (@MainActor () async -> Void)?
        var test_afterStopAdmission: (@MainActor () async -> Void)?
        /// Deterministic interleaving seam after activation is live and bookkeeping is installed, but
        /// before the post-activation deletion/token fence.
        var test_afterActivationBeforeDeletionFence: (@MainActor (AgentSessionOversightIntent) async -> Void)?
        /// Deterministic interleaving seam after a fresh authority reservation is owned by this
        /// transaction, but before its final live-candidate checks and activation.
        var test_afterReservationBeforeActivation:
            (@MainActor (AgentSessionOversightIntent) async -> Void)?
        /// Pauses retirement after its fenced relationship snapshot but before Stop.
        var test_afterRetireRelationshipPrecheck: (@MainActor () async -> Void)?
        /// Pauses after authorization but before the target fence and relationship snapshot.
        var test_afterRetireAuthorizationBeforeFence: (@MainActor () async -> Void)?
        /// Holds a claimed key before its first admission hop; replays must join this task.
        var test_afterLaneCreationClaim: (@MainActor () async -> Void)?
        /// Parks bootstrap after route success, before its terminal no-link authority sample.
        var test_afterBootstrapRouteValidation: (@MainActor () async -> Void)?
        var test_afterTargetedLink: (@MainActor () async -> Void)?
        var test_afterTargetedDelivery: (@MainActor () async -> Void)?
        var test_beforeIntentBootstrap: (@MainActor () -> Void)?
        /// Signals a linked-basis creation waiting for an exact bootstrap establishment to settle.
        var test_beforeLaneCreationBootstrapSettlement: (@MainActor () -> Void)?
        /// Emulates scheduling delay before the independent-grant actor hop and before its returned
        /// value is consumed. Tests retain the real authority sample; neither seam replaces it.
        var test_beforeLaneCreationIndependentGrantSample: (@MainActor (Set<DomainAgentSessionLinkEndpointIdentity>) async -> Void)?
        var test_afterLaneCreationIndependentGrantSample: (@MainActor (DomainAgentSessionLinkGrant?) async -> Void)?
        var test_afterLaneCapInventoryBeforeRevision: (@MainActor () async -> Void)?
        /// Emulates scheduling delay at the final cap-admission caller authorization hop.
        var test_beforeLaneCapCallerValidation: (@MainActor () async -> Void)?
        var test_afterAddInsertionBeforeEstablishment: (@MainActor (AgentSessionOversightIntent) async -> Void)?
        /// Deterministic interleaving seam inside the pair retirement lane, after persistence admission
        /// and the Add's own precondition hops, immediately before the final pre-insert fence.
        var test_beforeDurableAddInsert: (@MainActor (AgentSessionOversightIntent) async -> Void)?
        /// Parks the exact entry owner after its mutation, before outer compensation/cap release.
        var test_afterActivationBackedEstablishmentMutation: (@MainActor (AgentSessionOversightIntent, Bool) async -> Void)?
        /// Signals that an Add is waiting behind another complete establishment for the same
        /// semantic UUID pair. Tests use it instead of timing assumptions.
        var test_beforePairEstablishmentWait:
            (@MainActor (AgentSessionOversightIntent) async -> Void)?
        /// Suspends Seen's final lease validation so tests can advance live endpoint state before the
        /// post-validation synchronous commit.
        var test_duringFinalSeenLeaseValidation: (@MainActor () async -> Void)?
        /// Observes only the domain operation selected for Seen authorization.
        var test_observeSeenAuthorizationOperation:
            (@MainActor (DomainAgentSessionTargetOperation) -> Void)?
    #endif

    init(
        authority: DomainAgentSessionLinkAuthority,
        host: AgentSessionLinkEndpointHost? = nil,
        toolAdvertisementInvalidator: @escaping @Sendable (UUID) async -> Void = { sessionID in
            await ServerNetworkManager.shared.notifyToolListChangedForAgentSession(sessionID)
        },
        now: @escaping @Sendable () -> Date = { Date() },
        restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
        delegationScopes: DelegationScopeRuntime? = nil
    ) {
        self.delegationScopes = delegationScopes ?? DelegationScopeRuntime(
            persistenceMode: AppLaunchConfiguration.isUnitTestProcess ? .ephemeral : .requiresStore
        )
        self.restorePerfRecorder = restorePerfRecorder
        self.authority = authority
        self.host = host
        self.toolAdvertisementInvalidator = toolAdvertisementInvalidator
        self.now = now
        continuityChangeCancellable = NotificationCenter.default.publisher(for: .agentOverseerContinuityDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in await self?.refreshContinuityDiagnostics() }
            }
    }

    /// Continuity notifications also observe a recovered initial read. Only the first ready snapshot
    /// seeds the ordinary launch coordinator; later save notifications repaint diagnostics only.
    private func refreshContinuityDiagnostics() async {
        guard let intentStore, !isFrozenForTermination else { return }
        if didFinishInitialIntentLoad, !didSeedLaunchEntries,
           let load = await intentStore.readyLaunchLoad
        {
            let mode = await intentStore.persistenceMode
            guard self.intentStore === intentStore, !isFrozenForTermination else { return }
            seedLaunchEntriesIfNeeded(load, mode: mode, recovered: true)
        }
        let state = await intentStore.saveState
        let detail = await intentStore.diagnostic
        if state == "saved" {
            persistencePresentation.availability = await intentStore.persistenceMode == .enabled ? .ready : .dormant
            persistencePresentation.dismissWarnings(ids: ["oversight.continuity.save"])
            if let detail { persistencePresentation.appendWarning(id: "oversight.continuity.recovery", message: detail) }
        } else if state == "pending" {
            persistencePresentation.availability = .saving
        } else if state == "not_persisted" {
            persistencePresentation.availability = .suppressed
        } else {
            persistencePresentation.availability = .blocked(detail ?? "Live links apply now; continuity saving is \(state), not durable or shared.")
        }
        publishPersistencePresentation()
    }

    // MARK: - Attachment

    func attach(host: AgentSessionLinkEndpointHost) {
        if self.host !== host { invalidateMenuCatalog() }
        self.host = host
        AgentSessionLinkInvalidationSink.invalidateBinding = { [weak self] windowID, tabID, reason in
            guard let self else { return }
            Task { @MainActor in
                await self.invalidateBinding(windowID: windowID, tabID: tabID, reason: reason)
            }
        }
        AgentSessionLinkInvalidationSink.overseerActivationRetired = { [weak self] sessionID in
            Task { @MainActor in
                guard let self, !self.isFrozenForTermination else { return }
                await self.invalidateToolAdvertisement(forObserverSession: sessionID)
            }
        }
        AgentSessionLinkCandidateReadinessSignal.onChange = { [weak self] in
            self?.noteCandidateReadinessChanged()
        }
        AgentSessionLinkLocationInvalidationSink.refreshExactTargets = { [weak self] endpoints in
            self?.requestMonitorLocationRefresh(forExactTargetEndpoints: endpoints)
        }
        AgentSessionLinkLocationInvalidationSink.refreshObservedTargets = { [weak self] workspaceID in
            self?.requestMonitorLocationRefreshForObservedTargets(inWorkspace: workspaceID)
        }
        // Session removal cannot race unopened/restoring/blocked scope persistence. Before the
        // first attach the production registry is closed; this predicate follows the existing scope
        // runtime rather than duplicating its readiness state. Explicit ephemeral test bridges own
        // no saved authority and must not leave a dead weak predicate in the process-global fixture.
        // Suppressed production still has a requiresStore owner and remains fenced.
        if delegationScopes.persistenceMode == .requiresStore {
            AgentSessionDeletionRegistry.shared.installScopePersistenceAdmission(for: delegationScopes)
        }
        // Awaited by the registry rather than spawned: the deleting caller must not proceed to
        // metadata cleanup, the next batch file, or view-model teardown while this UUID's grants are
        // still live and its saved rows still on disk.
        AgentSessionDeletionRegistry.shared.commitObserver = { [weak self] sessionID, origin, fileRemoved in
            guard let self else { return }
            await handleCommittedSessionDeletion(sessionID, origin: origin, fileRemoved: fileRemoved)
            self.host?.agentSessionLinkForgetDeletedSubagent(sessionID)
        }
        AgentSessionDeletionRegistry.shared.changeObserver = { [weak self] in
            self?.noteCandidateReadinessChanged()
        }
        observeBindingChangesIfNeeded()
        startChangeFeedIfNeeded()
        // An attach can arrive *after* the store load, the restore gate, or a discovery level already
        // settled. Republishing the current level and marking reconciliation dirty is what keeps a
        // late window from losing all three; attach itself still restores nothing.
        host.agentSessionLinkPublishPersistencePresentation(persistencePresentation)
        noteTopologyMayHaveChanged()
        Task { @MainActor [weak self] in
            await self?.requestProjectionRefresh()
        }
    }

    /// Qualifies passive row preparation without inventing an endpoint or accepting duplicate claims.
    func canPrepareSidebarSession(_ descriptor: AgentSessionLinkComposeTabDescriptor) -> Bool {
        guard !isFrozenForTermination, let host else { return false }
        let claims = host.agentSessionLinkComposeTabDescriptors().filter { $0.sessionID == descriptor.sessionID }
        return claims == [descriptor]
    }

    /// Subscribes to the authoritative persistent-binding seam.
    ///
    /// `sessions.didSet` only sees a tab appearing or disappearing; it cannot see a tab that stays
    /// alive while its binding is replaced in place. `installPersistentSessionBinding` is the single
    /// mutation point for that, and it posts `.agentSessionBindingDidChange` for unbind, rebind, and
    /// delete alike. Observing it reads no window state and changes no focus.
    private func observeBindingChangesIfNeeded() {
        guard bindingChangeCancellable == nil else { return }
        bindingChangeCancellable = NotificationCenter.default
            .publisher(for: .agentSessionBindingDidChange)
            .compactMap { note -> (Int, UUID)? in
                guard let windowID = (note.userInfo?["routeID"] as? Int) ?? (note.userInfo?["windowID"] as? Int),
                      let tabID = note.userInfo?["tabID"] as? UUID
                else { return nil }
                return (windowID, tabID)
            }
            .sink { [weak self] windowID, tabID in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.invalidateBinding(windowID: windowID, tabID: tabID) }
                }
            }
    }

    private func startChangeFeedIfNeeded() {
        guard changeFeedTask == nil else { return }
        changeFeedTask = Task { [weak self, authority] in
            let events = await authority.changeEvents()
            for await event in events {
                guard let self else { return }
                // Activation retracts catalog readiness before active inventory can publish; revocation
                // publishes the reduced inventory before retracting the obsolete catalog observation.
                switch event.kind {
                case .activated:
                    await invalidateToolAdvertisement(for: event)
                    await requestProjectionRefresh(scope(for: event))
                case .revoked, .targetStateChanged, .draining, .shutdown:
                    if event.kind == .targetStateChanged, let target = event.targetSessionID {
                        // Preserve producer completion ordering before the ordinary event refresh.
                        // The accepted snapshot and facts themselves already live atomically in authority.
                        await chains[target]?.tail?.value
                    }
                    await requestProjectionRefresh(scope(for: event))
                    await invalidateToolAdvertisement(for: event)
                }
            }
        }
    }

    /// Narrowest projection scope that can possibly have changed for one authority event.
    private func scope(for event: DomainAgentSessionLinkChangeEvent) async -> ProjectionRefreshScope {
        switch event.kind {
        case .targetStateChanged:
            // Status-only: link membership did not change, so only the *observers* of this target can
            // render differently — their outbound rows carry its status. The target's own projection
            // lists inbound observers and is unaffected by its own status.
            guard let targetSessionID = event.targetSessionID else { return .full }
            let observers = await authority.links(forTarget: targetSessionID).items.map(\.observerSessionID)
            return .sessions(Set(observers))
        case .activated, .revoked:
            // Unlinked rows derive choices at opening. Only this pair needs authoritative writes;
            // catalog-key removals (including unrelated notice eviction) are reconciled by the pass.
            return .sessions(Set([event.observerSessionID, event.targetSessionID].compactMap(\.self)))
        case .draining, .shutdown:
            return .full
        }
    }

    /// Re-advertises `agent_session_link` for either endpoint whose any-link catalog state changed.
    ///
    /// Outbound membership still decides observer operations, while any exact inbound or outbound
    /// grant decides catalog visibility. Advertisement is never authority, so a lost or late
    /// notification only costs one stale `tools/list`; execution recomputes the exact live grant.
    private func invalidateToolAdvertisement(for event: DomainAgentSessionLinkChangeEvent) async {
        switch event.kind {
        case .activated, .revoked:
            if event.observerLinkSetRevision != nil,
               let observerSessionID = event.observerSessionID
            {
                await toolAdvertisementInvalidator(observerSessionID)
            }
            if let targetSessionID = event.targetSessionID {
                switch event.kind {
                case .activated:
                    let previous = inboundAdvertisementCountByTargetSession[targetSessionID] ?? 0
                    inboundAdvertisementCountByTargetSession[targetSessionID] = previous + 1
                    if previous == 0 {
                        await toolAdvertisementInvalidator(targetSessionID)
                    }
                case .revoked:
                    let previous = inboundAdvertisementCountByTargetSession[targetSessionID] ?? 1
                    let remaining = max(0, previous - 1)
                    inboundAdvertisementCountByTargetSession[targetSessionID] = remaining
                    if remaining == 0 {
                        inboundAdvertisementCountByTargetSession.removeValue(forKey: targetSessionID)
                        await toolAdvertisementInvalidator(targetSessionID)
                    }
                case .targetStateChanged, .draining, .shutdown:
                    break
                }
            }
        case .targetStateChanged, .draining, .shutdown:
            return
        }
    }

    /// Invalidates one observer's advertisement directly, without routing through the change feed.
    ///
    /// The feed is `bufferingNewest`, so a burst of authority events can drop the very event that
    /// would have refreshed `tools/list`. Every membership mutation already refreshes its projections
    /// inline; advertisement rides the same call so a dropped event cannot leave an observer
    /// permanently advertising the wrong tool set. Both paths are idempotent — the duplicate
    /// notification a delivered event produces is one redundant `tools/list`, whereas a lost one is
    /// stale until the next unrelated membership change.
    private func invalidateToolAdvertisement(forObserverSession sessionID: UUID) async {
        await toolAdvertisementInvalidator(sessionID)
    }

    #if DEBUG
        /// Test seam: drains any queued projection refresh so assertions observe settled state.
        func test_settleProjections() async {
            await requestProjectionRefresh()
        }

        func test_settleTargetPublications() async {
            for chain in Array(chains.values) {
                await chain.tail?.value
            }
            // Tests that inspect projected rows or passive notices join the downstream work
            // explicitly. Agent reads join the target publication alone.
            await refreshTask?.value
        }

        func test_refreshStatus(sessionIDs: Set<UUID>) async {
            await requestProjectionRefresh(.sessions(sessionIDs))
        }

        func test_reinstallObservation(for candidate: AgentSessionLinkEndpointCandidate) {
            installObservation(for: candidate, initialActivity: nil)
        }

        func test_sourcePublicationSequence(for sessionID: UUID) -> UInt64? {
            nextSourcePublicationSequenceBySession[sessionID]
        }

        /// Test seam: starts the authority change feed alone.
        ///
        /// `attach(host:)` also installs the process-wide invalidation sink and a Combine binding
        /// subscription, neither of which a focused bridge test wants. Starting just the feed lets a
        /// test exercise the real event dispatch path — scope selection and tool-advertisement
        /// invalidation — instead of reimplementing that routing in the test.
        func test_startChangeFeed() {
            startChangeFeedIfNeeded()
        }
    #endif

    // MARK: - Durable intent store

    private(set) var activityRecorder: AgentSessionLinkActivityRecorder?

    func installActivityRecorder(_ recorder: AgentSessionLinkActivityRecorder) {
        activityRecorder = recorder
    }

    func recordAcceptedWake(_ claim: AgentSessionLinkOutboundPromptClaim, at acceptedAt: Date) {
        guard let activityRecorder, let passive = claim.passive else { return }
        let links = passive.receipt.deliveredStatuses.map {
            AgentSessionLinkActivityRecorder.Link(
                id: $0.reference.linkID, generation: $0.reference.generation,
                observer: claim.observerSessionID, target: $0.targetEndpoint.sessionID
            )
        } + passive.deliveredAttentionLinks.map {
            AgentSessionLinkActivityRecorder.Link(
                id: $0.reference.linkID, generation: $0.reference.generation,
                observer: claim.observerSessionID, target: $0.targetSessionID
            )
        }
        activityRecorder.record(.wake, links: links, at: acceptedAt)
    }

    private func recordInstruction(_ lease: DomainAgentSessionLinkLease, at acceptedAt: Date) {
        activityRecorder?.record(.instruction, links: [lease.activityLink], at: acceptedAt)
    }

    /// Installs (or clears) the durable intent store this process uses.
    ///
    /// Idempotent and explicit. Called by app composition once the launch policy is known.
    func installIntentStore(_ store: AgentSessionOversightIntentStore?) {
        intentStore = store
        guard store == nil else { return }
        persistencePresentation = .noDurableLayer
        publishPersistencePresentation()
    }

    /// Bootstraps durable oversight for this launch: install the store, perform the one launch read,
    /// publish the resulting level, and seed the bounded automatic worklist.
    ///
    /// Deliberately independent of window-session restore. The manifest is loaded even when
    /// auto-restore is off — dormant intent must survive, not be silently discarded because the user
    /// turned window restoration off for one launch.
    /// Restore consent continuity before any derived intent can attempt establishment.
    func bootstrapContinuity(scopeStore: DelegationScopeStore, intentStore: AgentSessionOversightIntentStore) async {
        await delegationScopes.bootstrap(store: scopeStore)
        await bootstrapIntentStore(intentStore)
    }

    func bootstrapIntentStore(_ store: AgentSessionOversightIntentStore) async {
        guard !isFrozenForTermination else { return }
        #if DEBUG
            test_beforeIntentBootstrap?()
        #endif
        _ = await ensureScopedLinkConsent()
        guard !isFrozenForTermination else { return }
        intentStore = store
        let mode = await store.persistenceMode
        // Rechecked after every hop. A bootstrap suspended on the store actor can resume *after* the
        // freeze, and resuming would otherwise install a fresh, unfrozen coordinator and seed it with
        // a launch worklist during shutdown.
        guard !isFrozenForTermination else { return }
        let result = await store.loadForLaunch()
        guard intentStore === store, !isFrozenForTermination else { return }
        didFinishInitialIntentLoad = true
        let outcome = switch result {
        case .suppressed: 0
        case .blocked: 1
        case .ready: 2
        }
        var loadFields = ["recovered": 0, "outcome": outcome]
        if case let .ready(load) = result {
            loadFields["entries"] = load.tokenByPair.count
            loadFields["repository_rows"] = load.repositoryRowCount
            loadFields["invalid_rows"] = load.invalidRowCount
        }
        restorePerfRecorder.startupPhase(.oversightIntentLoad, fields: loadFields)
        restorePerfRecorder.startupPhase(.oversightRestoreAdmission, fields: [
            "persistence_enabled": mode.allowsAutomaticRestore ? 1 : 0,
            "performs_io": mode.performsProductionFileIO ? 1 : 0,
            "outer_admitted": host?.agentSessionLinkRestoreTopologyState().admitsAutomaticRestore == true ? 1 : 0
        ])
        switch result {
        case .suppressed:
            persistencePresentation.availability = .suppressed
        case let .blocked(reason):
            persistencePresentation.availability = .blocked(
                AgentSessionOversightPersistenceCopy.message(for: reason)
            )
        case let .ready(load):
            persistencePresentation.availability = mode.allowsAutomaticRestore ? .ready : .dormant
            if load.source == .quarantined {
                persistencePresentation.appendWarning(
                    id: AgentSessionOversightWarningID.quarantined,
                    message: AgentSessionOversightPersistenceCopy.quarantined
                )
            }
            seedLaunchEntriesIfNeeded(load, mode: mode, recovered: false)
        }
        publishPersistencePresentation()
        noteTopologyMayHaveChanged()
    }

    private func seedLaunchEntriesIfNeeded(
        _ load: AgentSessionOversightIntentReadyLoad,
        mode: AgentSessionOversightPersistenceMode,
        recovered: Bool
    ) {
        guard !didSeedLaunchEntries, !isFrozenForTermination else { return }
        didSeedLaunchEntries = true
        if recovered {
            restorePerfRecorder.startupPhase(.oversightIntentLoad, fields: ["recovered": 1, "outcome": 2, "entries": load.tokenByPair.count, "repository_rows": load.repositoryRowCount, "invalid_rows": load.invalidRowCount])
        }
        let topology = host?.agentSessionLinkRestoreTopologyState()
        restorePerfRecorder.startupPhase(.oversightRestoreAdmission, fields: [
            "persistence_enabled": mode.allowsAutomaticRestore ? 1 : 0,
            "performs_io": mode.performsProductionFileIO ? 1 : 0,
            "outer_admitted": topology?.admitsAutomaticRestore == true ? 1 : 0
        ])
        launchCoordinatorIfNeeded().loadLaunchEntries(load, automaticRestoreEnabled: mode.allowsAutomaticRestore)
        noteTopologyMayHaveChanged()
    }

    private func launchCoordinatorIfNeeded() -> AgentSessionOversightLaunchCoordinator {
        if let launchCoordinator { return launchCoordinator }
        let coordinator = AgentSessionOversightLaunchCoordinator(delegate: self, restorePerfRecorder: restorePerfRecorder)
        // Born frozen when the process already is. The freeze is a one-way latch on the bridge, so a
        // coordinator created afterwards has to inherit it rather than start a reconciliation drain
        // that quitting has no way to stop.
        if isFrozenForTermination { coordinator.freeze() }
        launchCoordinator = coordinator
        return coordinator
    }

    // MARK: - Persistence presentation

    /// Current durable-oversight level. Read by the owning window when it rebuilds Oversee props.
    var currentPersistencePresentation: AgentSessionOversightPersistencePresentation {
        persistencePresentation
    }

    private func publishPersistencePresentation() {
        persistencePresentation.hasPendingCleanupRetry = launchCoordinator?.hasPendingCleanup ?? false
        host?.agentSessionLinkPublishPersistencePresentation(persistencePresentation)
    }

    /// Records a bounded, identifier-free warning and repaints every window.
    func reportPersistenceWarning(id: String, message: String, canRetrySessionSettlement: Bool = false) {
        guard persistencePresentation.appendWarning(id: id, message: message, canRetrySessionSettlement: canRetrySessionSettlement) else {
            publishPersistencePresentation()
            return
        }
        publishPersistencePresentation()
    }

    /// Dismisses the app-level warnings the user is currently looking at.
    ///
    /// It never discards pending cleanup: the disk work is still owed, and **Retry saving** is how the
    /// user asks for it. Clearing the message must not clear the obligation.
    func dismissPersistenceWarnings(ids: Set<String>) {
        guard persistencePresentation.dismissWarnings(ids: ids) else { return }
        publishPersistencePresentation()
    }

    func retrySessionSettlement(warningID: String) async {
        guard !isFrozenForTermination,
              persistencePresentation.warnings.contains(where: { $0.id == warningID && $0.canRetrySessionSettlement }) else { return }
        await host?.retryRetainedAgentHostDrain(warningID: warningID)
    }

    /// One of the few permitted cleanup retry triggers.
    func retryPendingIntentCleanup() async {
        guard !isFrozenForTermination else { return }
        await launchCoordinator?.retryPendingCleanup()
        publishPersistencePresentation()
    }

    // MARK: - Reconciliation triggers

    /// Re-reads the outer restore topology and marks launch reconciliation dirty.
    ///
    /// Called on attach, window registration/unregistration, restore-gate transitions, and discovery
    /// completion. The event never carries state; the coordinator always rereads the level snapshot.
    func noteTopologyMayHaveChanged() {
        guard !isFrozenForTermination else { return }
        requestCandidatePresentationRefresh()
        guard let launchCoordinator else { return }
        if let host {
            launchCoordinator.updateTopologyState(host.agentSessionLinkRestoreTopologyState())
        }
        launchCoordinator.markDirty()
    }

    /// An eligibility input changed with no authority event behind it.
    ///
    /// Two consumers: launch reconciliation (a waiting intent may now be establishable), and an eager
    /// re-audit of *existing* grants. The second matters because a session can lose the capability to
    /// oversee — MCP control attaching, the effective task-label role changing — without its endpoint
    /// identity changing at all, so neither the stale-endpoint sweep nor identity revalidation would
    /// ever notice.
    func noteCandidateReadinessChanged() {
        guard !isFrozenForTermination else { return }
        launchCoordinator?.markDirty()
        requestCandidatePresentationRefresh()
        guard !knownObserverEndpoints.isEmpty else { return }
        Task { @MainActor [weak self] in
            await self?.auditObserverEligibility()
        }
    }

    /// Revokes the outbound grants of every known observer that permanently lost the capability.
    ///
    /// Transient states (hydrating, rebinding) are deliberately left alone: revoking a healthy link
    /// every time the user reloads a thread would destroy exactly the relationship this feature
    /// exists to keep.
    private func auditObserverEligibility() async {
        guard !isFrozenForTermination, let host else { return }
        for endpoint in knownObserverEndpoints {
            guard let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false) else { continue }
            guard AgentSessionLinkEndpointEligibility.observerOperationEligibility(
                candidate.eligibilityInput,
                roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
            ) == .disqualified else {
                continue
            }
            await revokeOutboundLinks(
                observerEndpoint: candidate.domainEndpoint,
                reason: .observerNoLongerEligible
            )
        }
    }

    #if DEBUG
        /// Test seam: drains the launch coordinator's queued reconciliation.
        func test_settleLaunchReconciliation() async {
            await launchCoordinator?.settle()
        }

        func test_launchEntryState(
            for pair: AgentSessionOversightIntent
        ) -> AgentSessionOversightLaunchCoordinator.EntryState? {
            launchCoordinator?.state(for: pair)
        }

        func test_launchReservationStartCount() -> Int {
            launchCoordinator?.reservationStartCount ?? 0
        }

        func test_launchRefusedEstablishmentCount(for pair: AgentSessionOversightIntent) -> Int {
            launchCoordinator?.refusedEstablishmentCount(for: pair) ?? 0
        }

        /// Test seam: runs the eager observer-eligibility audit synchronously.
        ///
        /// `noteCandidateReadinessChanged()` fires it from a detached task because its callers are
        /// synchronous `didSet` hooks; a test needs it settled before asserting.
        func test_auditObserverEligibility() async {
            await auditObserverEligibility()
        }
    #endif

    /// Live admission never opens or awaits the continuity database. Bootstrap/background save
    /// notifications own diagnostics; a stalled file cannot delay a real user-approved task.
    private func intentContinuityLookup() -> IntentContinuityLookup {
        guard let intentStore else { return .noDurableLayer }
        return .available(intentStore)
    }

    /// Whether this establishment's durable token is still the current one for its pair.
    ///
    /// Re-read at every authority hop. A token that stopped being current means a Stop, a lifecycle
    /// cleanup, or a deletion already retired this attempt, and it must not go on to reserve,
    /// activate, or keep a grant.
    private func tokenIsCurrent(_ token: AgentSessionOversightIntentToken?) async -> Bool {
        guard let token else { return true }
        guard let intentStore else { return false }
        return await intentStore.isCurrent(token)
    }

    /// Linearization fence between establishment and durable deletion.
    ///
    /// An attempt already in progress when establishment reaches a hop is reversible, so the same
    /// establishment waits for it rather than retiring intent. Failure resumes ordinary eligibility;
    /// commit returns `false`. The final state recheck is synchronous on MainActor, so a new attempt
    /// cannot begin between that check and this method returning.
    private func deletionFenceAllowsEstablishment(_ pair: AgentSessionOversightIntent) async -> Bool {
        let registry = AgentSessionDeletionRegistry.shared
        let sessionIDs = [pair.observerSessionID, pair.targetSessionID]
        while true {
            for sessionID in sessionIDs {
                if registry.isDeletionInProgress(sessionID: sessionID) {
                    _ = await registry.waitForDeletionAttemptToSettle(sessionID: sessionID)
                }
                if registry.isPermanentlyDeleted(sessionID: sessionID) { return false }
            }
            // An attempt can begin while the other endpoint's waiter was suspended. Loop until both
            // endpoints are simultaneously stable in one MainActor turn.
            if sessionIDs.contains(where: { registry.isDeletionInProgress(sessionID: $0) }) {
                continue
            }
            return !sessionIDs.contains(where: { registry.isPermanentlyDeleted(sessionID: $0) })
        }
    }

    // MARK: - Termination freeze and bounded settlement

    /// Whether the process has entered its synchronous termination freeze.
    var isFrozenForShutdown: Bool {
        isFrozenForTermination
    }

    /// One named, injectable total deadline for intent settlement. A shutdown bound, not a poll.
    ///
    /// `nonisolated` so it can serve as a default argument: a MainActor-isolated constant cannot be
    /// evaluated in the nonisolated context a default argument expression lives in.
    nonisolated static let defaultIntentSettlementSeconds: TimeInterval = 2

    /// Synchronous freeze. Idempotent, and safe to call from `applicationWillTerminate`.
    ///
    /// After this, no Add/Stop/cleanup is admitted, launch reconciliation stops, and every teardown
    /// callback is barred from deleting durable intent — quitting must preserve the user's saved
    /// oversight, not tear it down one window-close notification at a time.
    func freezeForTermination() {
        guard !isFrozenForTermination else { return }
        ServerNetworkManager.catalogAdvertisementDidChange()
        isFrozenForTermination = true
        // The deletion registry owns reported per-session removals. Closing its admission and
        // checking both disk attempts and commit callbacks in this same MainActor turn proves that
        // no later reported removal can invalidate a clean scope seal. If anything is pending, leave the
        // scope document open and require fresh approval next launch. Ephemeral fixtures have no
        // scope document to seal and must not freeze the process-global deletion fixture.
        let mayRestoreScopes = delegationScopes.availability == .ready
            && AgentSessionDeletionRegistry.shared.freezeNewDeletionAdmissionForTermination()
        delegationScopes.freezeForTermination(allowRestoration: mayRestoreScopes)
        // Presentation-only work is dropped rather than drained: a queued projection repaint has no
        // durable or agent-visible consequence, so nothing about quitting has to wait for it.
        pendingMonitorTargetEndpoints.removeAll()
        pendingMonitorObserverEndpoints.removeAll()
        monitorSeenByReference.removeAll()
        menuCatalog = nil
        sidebarObserverIndex = nil
        projectedEndpoints.removeAll()
        // Queued sends die with the process by design. They are pre-authorization for a delivery the
        // user is not present for, and quitting ends the turn that authorized them; nothing about a
        // queued message is expected back next launch.
        pendingSendsByReference.removeAll()
        pendingSendResultsByReference.removeAll()
        // Queued notices die with the process by design: they were only ever owed to a *future*
        // naturally started turn, and quitting means there is none.
        passiveNoticesByObserver.removeAll()
        monitorProjectionRefreshTask?.cancel()
        launchCoordinator?.freeze()
        // In-flight establishment is marked shutting-down. Cancellation is only the wake-up: none of
        // the authority or store calls below check it, so the fence that actually holds is the
        // freeze recheck every phase of `performFreshEstablishment` performs before it reserves,
        // activates, or reports success.
        for task in establishmentTasks.values {
            task.cancel()
        }
        for entry in laneCreationTasks.values {
            entry.task.cancel()
        }
        laneCreationTasks.removeAll()
    }

    /// Waits, within one total deadline, for pre-freeze Add/Stop transactions to reach a settled
    /// durable state, then confirms the store's ordering.
    ///
    /// The deadline is total and the losing branch is never awaited: a transaction stuck behind a
    /// hung filesystem must not hold up quit. Anything unsettled is logged as a count and abandoned;
    /// live action results and continuity-save acknowledgement are reported separately.
    func settleIntentTransactions(
        deadlineSeconds: TimeInterval = AgentSessionLinkRuntimeBridge.defaultIntentSettlementSeconds
    ) async {
        freezeForTermination()
        // One absolute deadline for the whole sequence, not one per phase. A non-registered store
        // operation — a launch cleanup, a deletion cleanup, a bootstrap load, or a writer already
        // occupying the store actor — could otherwise hold termination open indefinitely inside the
        // barrier, which is the one phase that has no work of its own to abandon.
        let deadline = Date().addingTimeInterval(max(0, deadlineSeconds))
        var reachedDeadline = false

        if !registeredTransactionIDs.isEmpty {
            let transactionsSettled = await awaitRegisteredTransactions(deadline: deadline)
            reachedDeadline = !transactionsSettled
        }
        if !reachedDeadline {
            // Exactly one retry of cleanup that was already queued before the freeze. Nothing new is
            // admitted here: `retryPendingCleanup` only walks entries that already owe a write.
            let cleanupSettled = await withinDeadline(deadline) { [weak self] in
                await self?.launchCoordinator?.retryPendingCleanup(ignoringFreeze: true)
            }
            reachedDeadline = !cleanupSettled
        }
        if !reachedDeadline {
            // Await the current outbox attempt. A failed save remains observable and is not
            // represented as durable; do not hold quit open for an unbounded retry loop.
            let barrierSettled = await withinDeadline(deadline) { [weak self] in
                await self?.intentStore?.serializationBarrier()
            }
            reachedDeadline = !barrierSettled
        }
        #if DEBUG
            restorePerfRecorder.event(
                "oversight.termination",
                fields: [
                    "outcome": reachedDeadline ? "deadline_reached" : "settled",
                    "unsettledTransactions": String(registeredTransactionIDs.count),
                    "pendingCleanup": String(launchCoordinator?.hasPendingCleanup == true ? 1 : 0)
                ]
            )
        #endif
    }

    /// Waits for every pre-freeze Add/Stop transaction, or gives up at the total deadline.
    ///
    /// - Returns: `false` when the deadline elapsed first.
    private func awaitRegisteredTransactions(deadline: Date) async -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return false }
        let timeout = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            } catch {
                return
            }
            self?.resumeIntentSettlement(timedOut: true)
        }
        let timedOut = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            // Runs synchronously on MainActor before suspension, so this cannot miss a transaction
            // that finished between the check above and the store below.
            if registeredTransactionIDs.isEmpty {
                continuation.resume(returning: false)
            } else {
                intentSettlementContinuation = continuation
            }
        }
        timeout.cancel()
        return !timedOut
    }

    /// Runs one shutdown phase, abandoning it when the total deadline elapses first.
    ///
    /// The losing branch is never awaited and never structurally joined: a phase stuck behind a hung
    /// filesystem must not hold up quit. Only acknowledged row commits are durable; a successful
    /// live decision by itself is not a continuity-save acknowledgement.
    ///
    /// - Returns: `false` when the deadline elapsed before the phase completed.
    private func withinDeadline(
        _ deadline: Date,
        _ operation: @escaping @MainActor () async -> Void
    ) async -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return false }
        var timeout: Task<Void, Never>?
        let completed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let gate = TransactionSettlementGate(continuation)
            timeout = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                } catch {
                    return
                }
                gate.finish(false)
            }
            Task { @MainActor in
                await operation()
                gate.finish(true)
            }
        }
        timeout?.cancel()
        return completed
    }

    /// Registers one user-facing durable transaction for bounded shutdown settlement.
    private func registerTransaction() -> UUID {
        let id = UUID()
        registeredTransactionIDs.insert(id)
        return id
    }

    private func finishTransaction(_ id: UUID) {
        registeredTransactionIDs.remove(id)
        guard registeredTransactionIDs.isEmpty else { return }
        resumeIntentSettlement(timedOut: false)
    }

    /// One-shot, MainActor-guarded resume shared by the completion and deadline branches.
    private func resumeIntentSettlement(timedOut: Bool) {
        guard let continuation = intentSettlementContinuation else { return }
        intentSettlementContinuation = nil
        continuation.resume(returning: timedOut)
    }

    // MARK: - Durable-intent lifetime policy

    /// What one revocation reason means for the *saved* relationship.
    enum DurableIntentPolicy: Equatable {
        /// Quitting. The relationship is expected back next launch.
        case preserveIntent
        /// Default lifecycle cleanup; exact captured close ownership may override settlement.
        case removeIntent
    }

    /// Exhaustive by design — deliberately no `default`.
    ///
    /// A new revocation reason must be classified explicitly: silently defaulting either way is the
    /// difference between losing a user's saved oversight and resurrecting one they ended.
    static func durableIntentPolicy(
        for reason: DomainAgentSessionLinkRevocationReason
    ) -> DurableIntentPolicy {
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

    /// Applies the durable-intent policy for a batch of revocations.
    ///
    /// Ordering is the security contract: the authority revocation already happened before this runs,
    /// so a disk failure here can never leave a live grant behind. Removal is always expected-token,
    /// captured with the reference before the authority call, so a stale owner cannot delete an intent
    /// a newer token reasserted.
    private func settleDurableIntent(
        after notices: [DomainAgentSessionLinkRevocationNotice],
        capturedBookkeeping: [DomainAgentSessionLinkReference: ReferenceBookkeeping]
    ) async {
        guard !notices.isEmpty else { return }
        for notice in notices {
            let reference = DomainAgentSessionLinkReference(
                linkID: notice.linkID,
                generation: notice.generation
            )
            let activityLink = AgentSessionLinkActivityRecorder.Link(
                id: notice.linkID, generation: notice.generation,
                observer: notice.observerSessionID, target: notice.targetSessionID
            )
            // Read from the caller's *pre-hop* capture, never from the mutable table. Every
            // invalidation entry point crosses at least one reentrant actor hop before it gets here,
            // and a concurrent Stop, re-add, or rebind can remove or replace this reference's
            // bookkeeping in that window — leaving this owner to either skip its own removal or act
            // on a mapping newer work installed.
            let bookkeeping = capturedBookkeeping[reference]
            defer {
                if let bookkeeping, bookkeepingByReference[reference] == bookkeeping {
                    bookkeepingByReference.removeValue(forKey: reference)
                }
            }
            guard let bookkeeping else { continue }
            guard Self.durableIntentPolicy(for: notice.reason) == .removeIntent else { continue }
            // Termination freeze overrides later teardown callbacks: quitting tears every window down,
            // and honouring those notices would erase exactly the state quit is meant to preserve.
            guard !isFrozenForTermination else { continue }
            guard let token = bookkeeping.token, let intentStore else {
                launchCoordinator?.noteRevocation(
                    pair: bookkeeping.pair,
                    assertedAt: bookkeeping.assertionGeneration,
                    preservesIntent: false
                )
                continue
            }

            #if DEBUG
                await test_beforeDurableIntentSettlement?(bookkeeping.pair)
            #endif
            // The authority hop happened before this method. Entering the same pair lane Add holds
            // prevents a later reassertion from interleaving with the write; the assertion generation
            // compares out a reassertion that already completed during that authority hop.
            let receipt: AgentSessionOversightIntentMutationReceipt? = await withPairRetirementLane(bookkeeping.pair) {
                guard !self.preservesClose(reference, bookkeeping: bookkeeping, reason: notice.reason) else { return nil }
                // Submitted removal cannot be retracted: end close-capture eligibility before the hop.
                if self.bookkeepingByReference[reference] == bookkeeping {
                    self.bookkeepingByReference.removeValue(forKey: reference)
                }
                let receipt = await intentStore.remove(
                    bookkeeping.pair,
                    ifCurrent: token,
                    assertedAt: bookkeeping.assertionGeneration
                )
                switch receipt.outcome {
                case .applied, .unchanged, .absent:
                    self.activityRecorder?.retire(activityLink)
                case .tokenMismatch, .writeFailed, .blocked:
                    break
                }
                #if DEBUG
                    await self.test_afterDurableIntentRemoval?()
                #endif
                return receipt
            }
            guard let receipt,
                  !preservesClose(reference, bookkeeping: bookkeeping, reason: notice.reason)
            else { continue }
            switch receipt.outcome {
            case .applied, .unchanged, .absent:
                launchCoordinator?.noteRevocation(
                    pair: bookkeeping.pair,
                    assertedAt: bookkeeping.assertionGeneration,
                    preservesIntent: false
                )
            case .tokenMismatch:
                // Same-token explicit reassertion won. It owns both the durable row and any replacement
                // grant; stale lifecycle work must not terminalize either one.
                continue
            case .writeFailed, .blocked:
                // Authority stays revoked. The saved row survives and may be restored next launch, so
                // the user is told rather than left with a silent inconsistency.
                queueFailedIntentCleanup(bookkeeping)
            }
        }
    }

    private func queueFailedIntentCleanup(_ bookkeeping: ReferenceBookkeeping) {
        guard let token = bookkeeping.token else { return }
        launchCoordinatorIfNeeded().noteCleanupPending(
            pair: bookkeeping.pair, token: token, assertedAt: bookkeeping.assertionGeneration
        )
        reportPersistenceWarning(
            id: AgentSessionOversightWarningID.cleanupFailed,
            message: AgentSessionOversightPersistenceCopy.automaticCleanupFailed
        )
    }

    func noteOversightWindowClosing(windowID: Int) {
        guard !isFrozenForTermination else { return }
        for (reference, bookkeeping) in bookkeepingByReference {
            let closing = [bookkeeping.observerEndpoint, bookkeeping.targetEndpoint]
                .filter { $0.windowID == windowID }
            guard !closing.isEmpty, let token = bookkeeping.token,
                  let generation = bookkeeping.assertionGeneration
            else { continue }
            launchCoordinatorIfNeeded().noteWindowClose(
                pair: bookkeeping.pair, token: token, assertedAt: generation,
                reference: reference
            )
        }
    }

    private func preservesClose(
        _ reference: DomainAgentSessionLinkReference,
        bookkeeping: ReferenceBookkeeping,
        reason: DomainAgentSessionLinkRevocationReason
    ) -> Bool {
        reason != .userRequested && reason != .sessionDeleted
            && launchCoordinator?.preservesClosedReference(
                reference, pair: bookkeeping.pair, token: bookkeeping.token,
                assertedAt: bookkeeping.assertionGeneration
            ) == true
    }

    // MARK: - Durable deletion fence

    /// A session's durable deletion committed. Irreversible, so this never reports failure upward.
    ///
    /// Runtime authority is invalidated first and UUID-wide: the transcript is gone, so no incarnation
    /// of that UUID in any window may still be read through a grant. Only then is durable intent
    /// removed, and a disk failure there is recorded as a warning rather than pretending the deletion
    /// rolled back.
    private func handleCommittedSessionDeletion(_ sessionID: UUID, origin: AgentSessionDeletionOrigin, fileRemoved: Bool?) async {
        creatorNames.remove(sessionID)
        host?.agentSessionLinkPublishCreatorNames(creatorNames.snapshot)
        // Revoke synchronously before the first suspension. The deletion registry retains its
        // commit task through this callback, so an overlapping quit cannot seal stale scope intent.
        delegationScopes.revokeAll(involving: sessionID, origin: origin, fileRemoved: fileRemoved)
        await invalidateSession(sessionID, reason: .sessionDeleted)
        guard !isFrozenForTermination, let intentStore else { return }
        // `removeAll` snapshots every attempted current token and assertion generation in the same
        // actor turn as the write. A separate read would leave a hop where an intervening row could be
        // missed by both the failed mutation and retry bookkeeping.
        let receipt = await intentStore.removeAll(containing: sessionID)
        for transition in receipt.transitions {
            // Committed deletion is process-lifetime authority, so it terminalizes unconditionally.
            launchCoordinator?.noteRevocation(
                pair: transition.pair,
                assertedAt: nil,
                preservesIntent: false
            )
        }
        switch receipt.outcome {
        case .writeFailed, .blocked:
            let coordinator = launchCoordinatorIfNeeded()
            for (pair, attempted) in receipt.attemptedCurrentByPair {
                coordinator.noteCleanupPending(
                    pair: pair,
                    token: attempted.token,
                    assertedAt: attempted.assertionGeneration
                )
            }
            reportPersistenceWarning(
                id: AgentSessionOversightWarningID.cleanupFailed,
                message: AgentSessionOversightPersistenceCopy.automaticCleanupFailed
            )
            publishPersistencePresentation()
        case .applied, .unchanged, .absent, .tokenMismatch:
            break
        }
    }

    /// Refuses both endpoints of a pair whose session is being, or has been, durably deleted.
    private static func deletionRefusal(for pair: AgentSessionOversightIntent) -> AgentMonitorAddOutcome? {
        let registry = AgentSessionDeletionRegistry.shared
        // Admission, not retirement: a running attempt refuses new oversight without implying the
        // session is gone, and only a committed tombstone ever ends a saved relationship.
        if registry.blocksNewOversight(sessionID: pair.observerSessionID) {
            return .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason)
        }
        if registry.blocksNewOversight(sessionID: pair.targetSessionID) {
            return .failed(.closing)
        }
        return nil
    }

    // MARK: - Pair lanes

    #if DEBUG
        /// Debug-only, opt-in `(pair, token)` lane transitions, shared with window/workspace restore
        /// instrumentation.
        ///
        /// Only the lane outcome and truncated endpoint prefixes are emitted. Full session UUIDs,
        /// session names, transcript content, delivered messages, and worktree/backup paths are never
        /// written here — this is the surface that carries another session's transcript, so its
        /// diagnostics stay strictly structural.
        private func logPairLane(pair: AgentSessionOversightIntent, outcome: String) {
            restorePerfRecorder.event(
                "oversight.pairLane",
                fields: [
                    "outcome": outcome,
                    "observer": restorePerfRecorder.shortID(pair.observerSessionID),
                    "target": restorePerfRecorder.shortID(pair.targetSessionID)
                ]
            )
        }
    #endif

    /// Blocks until this pair has no in-flight retirement.
    ///
    /// Unbounded, because every durable removal for a pair now runs in this lane: a bounded spin
    /// would let an Add proceed while a later retirement was still installed, which is precisely the
    /// overlap the lane exists to prevent. Termination is unaffected — quitting freezes admission
    /// rather than waiting here.
    private func awaitPairRetirement(_ pair: AgentSessionOversightIntent) async {
        while let lane = pairRetirementBarriers[pair] {
            await lane.task.value
            // A lane releases itself before its task finishes, so a surviving entry is normally a
            // *newer* lane and must also be waited for. Finding the same identity means the release
            // was lost; clearing it here is the only branch that could otherwise spin.
            guard pairRetirementBarriers[pair]?.id != lane.id else {
                pairRetirementBarriers.removeValue(forKey: pair)
                return
            }
        }
    }

    /// Runs one pair-exclusive durable mutation as this pair's retirement lane.
    ///
    /// Every durable removal a pair can suffer — user Stop, automatic launch retirement, and the
    /// **Retry saving** cleanup — goes through here, and Add holds the same lane across its insert.
    /// Without that, a cleanup already suspended on the store actor would still commit its
    /// expected-token removal after an explicit Add reused the very token it holds, deleting the
    /// intent the user just reasserted.
    private func withPairRetirementLane<T: Sendable>(
        _ pair: AgentSessionOversightIntent,
        operation: @escaping @MainActor () async -> T
    ) async -> T {
        await awaitPairRetirement(pair)
        let id = UUID()
        let work = Task { @MainActor [weak self] in
            let value = await operation()
            self?.releasePairRetirementLane(pair, id: id)
            return value
        }
        // Installed synchronously, before the first suspension, so a concurrent caller can never
        // observe an unlaned window between the lane's creation and its registration.
        pairRetirementBarriers[pair] = PairRetirementLane(
            id: id,
            task: Task { @MainActor in _ = await work.value }
        )
        return await work.value
    }

    private func releasePairRetirementLane(_ pair: AgentSessionOversightIntent, id: UUID) {
        guard pairRetirementBarriers[pair]?.id == id else { return }
        pairRetirementBarriers.removeValue(forKey: pair)
    }

    /// Runs one complete Add or restoration at a time for a semantic UUID pair.
    ///
    /// The retirement lane alone cannot provide this ownership boundary because it deliberately ends
    /// after durable insertion. This lane remains held through authority establishment and any outer
    /// compensation, so another incarnation cannot reassert the token or reserve a sibling grant in
    /// the gap before the first relationship becomes active.
    private func withPairEstablishmentLane<T: Sendable>(
        _ pair: AgentSessionOversightIntent,
        operation: @escaping @MainActor () async -> T
    ) async -> T {
        while let lane = pairEstablishmentBarriers[pair] {
            #if DEBUG
                await test_beforePairEstablishmentWait?(pair)
            #endif
            await lane.task.value
            guard pairEstablishmentBarriers[pair]?.id != lane.id else {
                pairEstablishmentBarriers.removeValue(forKey: pair)
                break
            }
        }
        let id = UUID()
        let work = Task { @MainActor [weak self] in
            let value = await operation()
            self?.releasePairEstablishmentLane(pair, id: id)
            return value
        }
        pairEstablishmentBarriers[pair] = PairEstablishmentLane(
            id: id,
            task: Task { @MainActor in _ = await work.value }
        )
        return await work.value
    }

    private func releasePairEstablishmentLane(_ pair: AgentSessionOversightIntent, id: UUID) {
        guard pairEstablishmentBarriers[pair]?.id == id else { return }
        pairEstablishmentBarriers.removeValue(forKey: pair)
    }

    /// Starts or joins the `(pair, token)` establishment.
    private func establish(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?,
        assertedAt generation: UInt64?,
        proof: AgentSessionOversightRestorationProof? = nil,
        expectedEndpoints: AddEndpointExpectations = AddEndpointExpectations(observer: nil, target: nil),
        preservingActivity: Bool
    ) async -> EstablishmentResult {
        let key = EstablishmentKey(
            pair: pair,
            token: token,
            expectedEndpoints: expectedEndpoints
        )
        if let existing = establishmentTasks[key] {
            #if DEBUG
                logPairLane(pair: pair, outcome: "joined")
            #endif
            let result = await validateCompletedEstablishment(
                existing.value,
                pair: pair,
                token: token,
                proof: proof,
                expectedEndpoints: expectedEndpoints,
                preserveOnExpectationMismatch: true
            )
            // Same-token explicit assertions join one establishment. Adopt the newer assertion only
            // after the older task finished writing its bookkeeping, so it cannot overwrite us.
            if result.outcome.failureMessage == nil, let reference = result.reference,
               let observerEndpoint = result.observerEndpoint, let targetEndpoint = result.targetEndpoint
            {
                bookkeepingByReference[reference] = ReferenceBookkeeping(
                    pair: pair,
                    token: token,
                    assertionGeneration: generation,
                    observerEndpoint: observerEndpoint,
                    targetEndpoint: targetEndpoint
                )
            }
            return result
        }
        let task = Task { @MainActor [weak self] in
            guard let self else {
                return EstablishmentResult(outcome: .rejected(message: Self.unavailableMessage))
            }
            return await performFreshEstablishment(
                pair: pair,
                token: token,
                assertedAt: generation,
                proof: proof,
                expectedEndpoints: expectedEndpoints
            )
        }
        establishmentTasks[key] = task
        // Membership must advance the sample witness before any suspension, independently of
        // the earlier cap admission/target assignment and the later outer compensation/defer.
        if expectedEndpoints.laneCreationActivation != nil {
            laneCreationCapGeneration[pair.observerSessionID, default: 0] &+= 1
        }
        #if DEBUG
            if expectedEndpoints.laneCreationActivation != nil {
                await test_afterActivationBackedEstablishmentMutation?(pair, true)
            }
            logPairLane(pair: pair, outcome: "inserted")
        #endif
        let outcome = await validateCompletedEstablishment(
            task.value,
            pair: pair,
            token: token,
            proof: proof,
            expectedEndpoints: expectedEndpoints,
            preserveOnExpectationMismatch: false
        )
        if case .added = outcome.outcome, let reference = outcome.reference {
            activityRecorder?.bind(
                .init(
                    id: reference.linkID,
                    generation: reference.generation,
                    observer: pair.observerSessionID,
                    target: pair.targetSessionID
                ),
                preservingHistory: preservingActivity
            )
        }
        if establishmentTasks[key] == task {
            establishmentTasks.removeValue(forKey: key)
            if expectedEndpoints.laneCreationActivation != nil {
                laneCreationCapGeneration[pair.observerSessionID, default: 0] &+= 1
            }
            #if DEBUG
                if expectedEndpoints.laneCreationActivation != nil {
                    await test_afterActivationBackedEstablishmentMutation?(pair, false)
                }
            #endif
        }
        return outcome
    }

    /// Final caller-side fence after the retained task completes.
    ///
    /// Task completion and the awaiting continuation are distinct MainActor turns. Stop, deletion, or
    /// termination can settle the grant between them, so no caller may report the cached success
    /// without re-proving current token, deletion admission, freeze, and exact reference ownership.
    private func validateCompletedEstablishment(
        _ result: EstablishmentResult,
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?,
        proof: AgentSessionOversightRestorationProof?,
        expectedEndpoints: AddEndpointExpectations,
        preserveOnExpectationMismatch: Bool
    ) async -> EstablishmentResult {
        guard result.outcome.failureMessage == nil, let reference = result.reference else { return result }
        if !expectedEndpoints.isEmpty {
            guard let observerEndpoint = result.observerEndpoint,
                  let targetEndpoint = result.targetEndpoint,
                  expectedEndpoints.matches(observer: observerEndpoint, target: targetEndpoint)
            else {
                if preserveOnExpectationMismatch || result.isAlreadyLinked {
                    return EstablishmentResult(
                        outcome: .failed(.rebinding),
                        preservesDurableIntentOnFailure: true
                    )
                }
                await revoke(reference: reference, settlesDurableIntent: false)
                return EstablishmentResult(outcome: .failed(.rebinding))
            }
        }
        guard await deletionFenceAllowsEstablishment(pair) else {
            await revoke(
                reference: reference,
                reason: .sessionDeleted,
                settlesDurableIntent: false
            )
            return EstablishmentResult(outcome: .failed(.closing))
        }
        if let failure = await retiringOrProofFailure(
            result, pair: pair, proof: proof, reference: reference,
            preserveOnExpectationMismatch: preserveOnExpectationMismatch
        ) { return failure }
        guard await tokenIsCurrent(token) else {
            await revoke(reference: reference, settlesDurableIntent: false)
            return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
        }
        let registry = AgentSessionDeletionRegistry.shared
        guard !isFrozenForTermination,
              !registry.blocksNewOversight(sessionID: pair.observerSessionID),
              !registry.blocksNewOversight(sessionID: pair.targetSessionID),
              let bookkeeping = bookkeepingByReference[reference],
              bookkeeping.pair == pair,
              bookkeeping.token == token
        else {
            await revoke(
                reference: reference,
                reason: isFrozenForTermination ? .appTerminating : .sessionDeleted,
                settlesDurableIntent: false
            )
            return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
        }
        if !expectedEndpoints.isEmpty,
           !liveCandidatesStillMatch(expectedEndpoints, pair: pair)
        {
            if preserveOnExpectationMismatch || result.isAlreadyLinked {
                return EstablishmentResult(
                    outcome: .failed(.rebinding),
                    preservesDurableIntentOnFailure: true
                )
            }
            await revoke(reference: reference, settlesDurableIntent: false)
            return EstablishmentResult(outcome: .failed(.rebinding))
        }
        // No await remains after this check. A readiness regression or retirement fence that
        // landed during the final token/deletion hops cannot be reported as an accepted Add.
        if let failure = await retiringOrProofFailure(
            result, pair: pair, proof: proof, reference: reference,
            preserveOnExpectationMismatch: preserveOnExpectationMismatch
        ) { return failure }
        return result
    }

    private func retiringOrProofFailure(
        _ result: EstablishmentResult,
        pair: AgentSessionOversightIntent,
        proof: AgentSessionOversightRestorationProof?,
        reference: DomainAgentSessionLinkReference,
        preserveOnExpectationMismatch: Bool
    ) async -> EstablishmentResult? {
        guard isRetiringEndpoint(in: pair) || (proof.map { !liveCandidatesStillMatch($0) } ?? false)
        else { return nil }
        let preserve = preserveOnExpectationMismatch || result.isAlreadyLinked
        if !preserve { await revoke(reference: reference, settlesDurableIntent: false) }
        return EstablishmentResult(
            outcome: .failed(.rebinding), preservesDurableIntentOnFailure: preserve
        )
    }

    /// Waits for one exact `(pair, token)` establishment to finish, without starting one.
    private func settleEstablishment(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?
    ) async {
        let tasks = establishmentTasks.compactMap { key, task in
            key.pair == pair && key.token == token ? task : nil
        }
        for task in tasks {
            _ = await task.value
        }
    }

    // MARK: - Add

    /// Durable-intent transaction around one user-authorized Add.
    ///
    /// Ordering is the contract: persistence commits *before* the reservation, so a reported Add
    /// always implies a committed insert, and a crash between the two can only leave an intent that
    /// the next launch re-derives from scratch — never a grant with no durable record. Everything
    /// after the insert runs through the same fresh authorization path automatic restoration uses.
    func addMonitorLink(
        observerSessionID: UUID,
        rawTargetSessionID: String
    ) async -> AgentMonitorAddOutcome {
        guard host != nil else { return .rejected(message: Self.unavailableMessage) }
        // Freeze is checked before anything is parsed: the honest answer during shutdown is that
        // nothing changed, not a resolution error the user might act on.
        guard !isFrozenForTermination else {
            return .rejected(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }
        guard let targetSessionID = AgentSessionLinkEndpointResolver.parseSessionID(rawTargetSessionID) else {
            return .failed(.malformedIdentifier)
        }
        guard targetSessionID != observerSessionID else { return .failed(.selfMonitor) }
        return await addMonitorLink(
            pair: AgentSessionOversightIntent(
                observerSessionID: observerSessionID,
                targetSessionID: targetSessionID
            )
        )
    }

    /// Exact endpoint Add used by target-centric relationship management.
    ///
    /// This is only an addressing overload. Persistence, pair serialization, reservation, seed,
    /// activation, compensation, and publication all remain owned by the shared durable core below.
    func addMonitorLink(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentMonitorAddOutcome {
        await addMonitorLink(
            pair: AgentSessionOversightIntent(
                observerSessionID: observerEndpoint.sessionID,
                targetSessionID: targetEndpoint.sessionID
            ),
            expectedObserverEndpoint: observerEndpoint,
            expectedTargetEndpoint: targetEndpoint
        )
    }

    /// Exact endpoint Add from the target-centric sidebar menu.
    ///
    /// Unlike general Add, this may only extend an exact observer that still holds authority for at
    /// least one outbound link. The same authority that projects the menu enforces the precondition
    /// again at reservation and activation, closing a stale-menu race without preventing other
    /// surfaces from creating an observer's first link.
    ///
    /// For "Link overseer" menu picks — that list only offers active observers.
    func addSidebarMonitorLink(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentMonitorAddOutcome {
        await addMonitorLink(
            pair: AgentSessionOversightIntent(
                observerSessionID: observerEndpoint.sessionID,
                targetSessionID: targetEndpoint.sessionID
            ),
            expectedObserverEndpoint: observerEndpoint,
            expectedTargetEndpoint: targetEndpoint,
            requiresExistingOutboundLink: true
        )
    }

    /// Exact endpoint Add on behalf of a delegated `session_admin link`.
    ///
    /// Same shared durable core as every other Add; the delegated authority is re-proved at each of
    /// its commit points (see `AgentSessionLinkDelegatedAddAuthorization`), so a scope revoked or a
    /// membership lost while the transaction is suspended fails closed instead of leaving a durable
    /// managed link behind.
    func addDelegatedMonitorLink(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        authorization: AgentSessionLinkDelegatedAddAuthorization
    ) async -> AgentMonitorAddOutcome {
        await addMonitorLink(
            pair: AgentSessionOversightIntent(
                observerSessionID: observerEndpoint.sessionID,
                targetSessionID: targetEndpoint.sessionID,
                sourceScopeID: authorization.sourceScopeID
            ),
            expectedEndpoints: AddEndpointExpectations(
                observer: observerEndpoint,
                target: targetEndpoint,
                delegatedAuthorization: authorization
            ),
            proof: nil
        )
    }

    /// Complete durable Add transaction for one canonical pair.
    ///
    /// Passing neither exact endpoint preserves pasted-ID Add and launch-restoration behavior.
    /// Passing expectations adds fail-closed incarnation fences without bypassing any persistence,
    /// pair-lane, reservation, activation, publication, invalidation, or compensation step.
    func addMonitorLink(
        pair: AgentSessionOversightIntent,
        expectedObserverEndpoint: DomainAgentSessionLinkEndpointIdentity? = nil,
        expectedTargetEndpoint: DomainAgentSessionLinkEndpointIdentity? = nil,
        requiresExistingOutboundLink: Bool = false,
        requiresExistingDirectLink: Bool = false,
        proof: AgentSessionOversightRestorationProof? = nil
    ) async -> AgentMonitorAddOutcome {
        let expectedEndpoints = AddEndpointExpectations(
            observer: expectedObserverEndpoint,
            target: expectedTargetEndpoint,
            requiresExistingOutboundLink: requiresExistingOutboundLink,
            requiresExistingDirectLink: requiresExistingDirectLink
        )
        return await addMonitorLink(pair: pair, expectedEndpoints: expectedEndpoints, proof: proof)
    }

    private func addMonitorLink(
        pair: AgentSessionOversightIntent,
        expectedEndpoints: AddEndpointExpectations,
        proof: AgentSessionOversightRestorationProof?
    ) async -> AgentMonitorAddOutcome {
        await withPairEstablishmentLane(pair) { [weak self] in
            guard let self else {
                return .rejected(message: Self.unavailableMessage)
            }
            return await performAddMonitorLink(
                pair: pair,
                expectedEndpoints: expectedEndpoints,
                proof: proof
            )
        }
    }

    private func performAddMonitorLink(
        pair: AgentSessionOversightIntent,
        expectedEndpoints: AddEndpointExpectations,
        proof: AgentSessionOversightRestorationProof?
    ) async -> AgentMonitorAddOutcome {
        var pair = pair
        guard host != nil else { return .rejected(message: Self.unavailableMessage) }
        guard !isFrozenForTermination else {
            return .rejected(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }
        guard pair.observerSessionID != pair.targetSessionID else { return .failed(.selfMonitor) }
        if pair.sourceScopeID != nil, await !ensureScopedLinkConsent() {
            return .rejected(message: "source_scope_unavailable: The exact-target decision owner is unavailable. Call session_admin scope_status; nothing was linked.")
        }
        if isRetiringEndpoint(in: pair) { return .failed(.closing) }
        // A deleted transcript is not an oversight endpoint, however live its tab still looks: the
        // view-model teardown that removes it from the candidate sweep runs several awaits after the
        // file is gone.
        if let refusal = Self.deletionRefusal(for: pair) { return refusal }

        let transaction = registerTransaction()
        defer { finishTransaction(transaction) }
        let active = await authority.links(forObserver: pair.observerSessionID)
        let matching = active.items.filter { $0.targetSessionID == pair.targetSessionID }
        if matching.count == 1, let existing = matching.first {
            // Reassertion never changes an already-active grant's consent provenance.
            pair = AgentSessionOversightIntent(
                observerSessionID: pair.observerSessionID, targetSessionID: pair.targetSessionID,
                sourceScopeID: existing.sourceScopeID
            )
        }

        let store: AgentSessionOversightIntentStore? = switch intentContinuityLookup() {
        case .noDurableLayer:
            nil
        case let .available(value):
            value
        }

        // Token B may not reserve until token A's removal and establishment have settled, and the
        // insert itself runs *inside* the lane: an automatic cleanup suspended on the store actor
        // would otherwise commit its expected-token removal after this Add reused that same token.
        let insertion = await withPairRetirementLane(pair) { [weak self] () -> AddInsertion in
            guard let self else {
                return .refused(.rejected(message: Self.unavailableMessage))
            }
            // Rechecked inside the lane: a freeze can land while an older retirement settles, and
            // the honest answer then is that nothing changed.
            guard !isFrozenForTermination else {
                return .refused(
                    .rejected(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
                )
            }
            if isRetiringEndpoint(in: pair) { return .refused(.failed(.closing)) }
            // Preflight the live resolver before writing anything. This is for the popover's precise
            // messages only — it is not authorization, and the shared path below re-resolves
            // everything.
            if let refusal = preflightAddRefusal(
                pair: pair,
                expectedEndpoints: expectedEndpoints
            ) {
                return .refused(refusal)
            }
            if await activePairUsesDifferentExpectedEndpoints(
                pair: pair,
                expectedEndpoints: expectedEndpoints
            ) {
                return .refused(.failed(.rebinding))
            }
            if expectedEndpoints.requiresExistingOutboundLink {
                guard let observerEndpoint = expectedEndpoints.observer,
                      await authority.hasActiveOutboundLink(observerEndpoint: observerEndpoint)
                else {
                    return .refused(.rejected(message: Self.existingOverseerRequiredMessage))
                }
            }
            if expectedEndpoints.requiresExistingDirectLink {
                guard let observerEndpoint = expectedEndpoints.observer,
                      await authority.hasActiveLink(endpoint: observerEndpoint)
                else { return .refused(.failed(.closing)) }
            }
            #if DEBUG
                await test_beforeDurableAddInsert?(pair)
            #endif
            // Last fence before anything durable is written; no suspension follows it before the insert.
            guard !expectedEndpoints.requiresLiveRecheck || liveCandidatesStillMatch(expectedEndpoints, pair: pair) else {
                return .refused(.failed(.rebinding))
            }
            guard let store else {
                return .inserted(
                    token: nil,
                    assertionGeneration: nil,
                    insertedDurableIntent: false
                )
            }
            let receipt = await store.insert(pair)
            if !receipt.isDurable {
                persistencePresentation.availability = receipt.saveState == "pending" ? .saving
                    : receipt.saveState == "not_persisted" ? .suppressed
                    : .blocked(receipt.saveError ?? "Live link applied; continuity saving failed. It is not durable or shared.")
                publishPersistencePresentation()
            }
            switch receipt.outcome {
            case .applied, .unchanged:
                // Idempotent: an existing pair reuses its token rather than superseding it, so an
                // explicit Add of a launch-loaded pair joins that token instead of racing it.
                guard let token = receipt.token(for: pair),
                      let assertionGeneration = receipt.assertionGeneration
                else {
                    return .refused(.rejected(message: AgentSessionOversightPersistenceCopy.unreadable))
                }
                #if DEBUG
                    if receipt.outcome == .unchanged { logPairLane(pair: pair, outcome: "reused") }
                #endif
                // A delegated Add reasserting a row that still owes a cleanup (the user stopped it but
                // the removal failed to write) only counts as a reassertion once it is established:
                // its scope authority can still end, and retiring the cleanup now would keep the row
                // the user stopped. The bumped assertion generation already fences Retry out of this
                // row until the outcome is settled below.
                let defersCleanupReassertion = expectedEndpoints.delegatedAuthorization != nil
                    && receipt.outcome == .unchanged
                    && launchCoordinator?.pendingCleanupToken(for: pair) == token
                // Retires any failed automatic cleanup for this pair, still holding the lane: the
                // user has reasserted it, so neither a queued **Retry saving** nor a launch
                // retirement may delete what they just recreated.
                if !defersCleanupReassertion {
                    launchCoordinator?.noteInteractiveTokenChange(
                        pair: pair,
                        token: token,
                        assertedAt: assertionGeneration
                    )
                }
                return .inserted(
                    token: token,
                    assertionGeneration: assertionGeneration,
                    insertedDurableIntent: receipt.outcome == .applied,
                    defersCleanupReassertion: defersCleanupReassertion
                )
            case .writeFailed:
                return .refused(.rejected(message: AgentSessionOversightPersistenceCopy.addWriteFailed))
            case .blocked, .absent, .tokenMismatch:
                return .refused(.rejected(message: AgentSessionOversightPersistenceCopy.unreadable))
            }
        }
        let token: AgentSessionOversightIntentToken?
        let assertionGeneration: UInt64?
        let insertedDurableIntent: Bool
        let defersCleanupReassertion: Bool
        switch insertion {
        case let .refused(refusal):
            return refusal
        case let .inserted(value, generation, inserted, defers):
            token = value
            assertionGeneration = generation
            insertedDurableIntent = inserted
            defersCleanupReassertion = defers
        }

        // The insert is committed. A freeze that lands now preserves the token for the next launch
        // rather than compensating it away: the user's request is durable, it just cannot start here.
        if isFrozenForTermination {
            return .rejected(message: AgentSessionOversightPersistenceCopy.shutdownAfterInsert)
        }
        publishPersistencePresentation()

        #if DEBUG
            await test_afterAddInsertionBeforeEstablishment?(pair)
        #endif

        let establishment = await establish(
            pair: pair,
            token: token,
            assertedAt: assertionGeneration,
            proof: proof,
            expectedEndpoints: expectedEndpoints,
            preservingActivity: token != nil && !insertedDurableIntent
        )
        let outcome = establishment.outcome
        // Settles a deferred delegated reassertion: an established link retires the pending cleanup
        // exactly as an interactive Add does; a failed one moves that cleanup onto the generation this
        // insert asserted, so **Retry saving** still removes the row the user stopped.
        if defersCleanupReassertion, let token {
            if outcome.failureMessage == nil {
                launchCoordinator?.noteInteractiveTokenChange(pair: pair, token: token, assertedAt: assertionGeneration)
            } else {
                launchCoordinator?.noteCleanupPending(pair: pair, token: token, assertedAt: assertionGeneration)
            }
            publishPersistencePresentation()
        }
        guard !establishment.preservesDurableIntentOnFailure else { return outcome }
        // An idempotent `.unchanged` insertion reasserted a row that predates this attempt. A later
        // transient resolution failure must never compensate that existing durable relationship away.
        guard insertedDurableIntent else { return outcome }
        guard outcome.failureMessage != nil, let store, let token else { return outcome }
        // Shutdown is not a failure that owes a compensation — see above.
        guard !isFrozenForTermination else {
            return .rejected(message: AgentSessionOversightPersistenceCopy.shutdownAfterInsert)
        }

        // Compensation is expected-token *and* laned: a concurrent re-add's token B must survive this
        // failure, and a launch cleanup must not interleave with it.
        let compensation = await withPairRetirementLane(pair) { [store, pair, token, assertionGeneration] in
            await store.remove(pair, ifCurrent: token, assertedAt: assertionGeneration)
        }
        switch compensation.outcome {
        case .writeFailed, .blocked:
            reportPersistenceWarning(
                id: AgentSessionOversightWarningID.compensationFailed,
                message: AgentSessionOversightPersistenceCopy.addCompensationFailed
            )
            launchCoordinatorIfNeeded().noteCleanupPending(
                pair: pair,
                token: token,
                assertedAt: assertionGeneration
            )
            publishPersistencePresentation()
            return .rejected(message: AgentSessionOversightPersistenceCopy.addCompensationFailed)
        case .tokenMismatch:
            // A newer explicit Add reasserted the same token while this failed establishment was
            // compensating. Its durable row and coordinator entry belong to that newer assertion.
            return outcome
        case .applied, .unchanged, .absent:
            launchCoordinator?.noteInteractiveTokenChange(
                pair: pair,
                token: nil,
                assertedAt: assertionGeneration
            )
            publishPersistencePresentation()
            return outcome
        }
    }

    /// Best-effort one-level inheritance of a parent's authority-active outbound targets.
    ///
    /// The single authority projection read is the membership linearization point. Every target is
    /// then re-resolved and added sequentially through the complete durable Add transaction with
    /// exact child/target endpoint constraints. Failures are isolated per target and successful
    /// grants are never rolled back.
    func inheritActiveOutboundTargets(
        from parentEndpoint: DomainAgentSessionLinkEndpointIdentity,
        to childEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentSessionLinkForkInheritanceSummary {
        guard !isFrozenForTermination,
              parentEndpoint != childEndpoint,
              let host
        else {
            return .empty
        }

        let initialCandidates = host.agentSessionLinkCandidates()
        guard inheritanceObserverCandidate(
            endpoint: parentEndpoint,
            candidates: initialCandidates
        ) != nil,
            inheritanceObserverCandidate(
                endpoint: childEndpoint,
                candidates: initialCandidates
            ) != nil
        else {
            return .empty
        }

        let inputs = await authority.projectionInputs(forEndpoint: parentEndpoint)
        guard !isFrozenForTermination, let host = self.host else { return .empty }
        let confirmedCandidates = host.agentSessionLinkCandidates()
        guard inheritanceObserverCandidate(
            endpoint: parentEndpoint,
            candidates: confirmedCandidates
        ) != nil,
            inheritanceObserverCandidate(
                endpoint: childEndpoint,
                candidates: confirmedCandidates
            ) != nil
        else {
            return .empty
        }

        let frozenTargets = inputs.outbound.items
            .map { item in
                (
                    sessionID: item.targetSessionID,
                    endpoint: inputs.outboundTargetEndpoints[item.linkID]
                )
            }
            .sorted { lhs, rhs in
                lhs.sessionID.uuidString < rhs.sessionID.uuidString
            }

        var addedCount = 0
        var alreadyLinkedCount = 0
        var skippedCount = 0
        for (index, frozen) in frozenTargets.enumerated() {
            if Task.isCancelled || isFrozenForTermination {
                skippedCount += frozenTargets.count - index
                break
            }
            guard let expectedTargetEndpoint = frozen.endpoint,
                  expectedTargetEndpoint.sessionID == frozen.sessionID,
                  let host = self.host
            else {
                skippedCount += 1
                continue
            }

            let candidates = host.agentSessionLinkCandidates()
            guard inheritanceObserverCandidate(
                endpoint: childEndpoint,
                candidates: candidates
            ) != nil,
                case let .success(target) = resolveAddCandidate(
                    sessionID: frozen.sessionID, expectedEndpoint: nil,
                    candidates: candidates, observerSessionID: childEndpoint.sessionID
                ),
                target.domainEndpoint == expectedTargetEndpoint
            else {
                skippedCount += 1
                continue
            }

            let outcome = await addMonitorLink(
                pair: AgentSessionOversightIntent(
                    observerSessionID: childEndpoint.sessionID,
                    targetSessionID: frozen.sessionID
                ),
                expectedObserverEndpoint: childEndpoint,
                expectedTargetEndpoint: expectedTargetEndpoint
            )
            switch outcome {
            case .added:
                addedCount += 1
            case .alreadyLinked:
                alreadyLinkedCount += 1
            case .failed, .rejected:
                skippedCount += 1
            }
        }

        return AgentSessionLinkForkInheritanceSummary(
            consideredCount: frozenTargets.count,
            addedCount: addedCount,
            alreadyLinkedCount: alreadyLinkedCount,
            skippedCount: skippedCount
        )
    }

    private func inheritanceObserverCandidate(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        candidates: [AgentSessionLinkEndpointCandidate]
    ) -> AgentSessionLinkEndpointCandidate? {
        guard let candidate = candidates.first(where: { $0.domainEndpoint == endpoint }),
              AgentSessionLinkEndpointEligibility.addDisabledReason(
                  candidate.eligibilityInput,
                  roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
              ) == nil
        else {
            return nil
        }
        return candidate
    }

    /// The durable half of one Add, decided while holding the pair lane.
    private enum AddInsertion {
        case inserted(
            token: AgentSessionOversightIntentToken?,
            assertionGeneration: UInt64?,
            insertedDurableIntent: Bool,
            defersCleanupReassertion: Bool = false
        )
        case refused(AgentMonitorAddOutcome)
    }

    /// Detects a UUID-identical active pair owned by another exact observer/target incarnation.
    ///
    /// This runs inside the pair lane and before durable insertion. The endpoint-scoped projection
    /// proves whether the expected observer owns the pair; the UUID inventory detects an active pair
    /// that exists elsewhere. A later race is still fenced in fresh establishment.
    private func activePairUsesDifferentExpectedEndpoints(
        pair: AgentSessionOversightIntent,
        expectedEndpoints: AddEndpointExpectations
    ) async -> Bool {
        guard let expectedObserver = expectedEndpoints.observer else { return false }
        let exactInputs = await authority.projectionInputs(forEndpoint: expectedObserver)
        if let item = exactInputs.outbound.items.first(where: {
            $0.targetSessionID == pair.targetSessionID
        }) {
            guard let exactTarget = exactInputs.outboundTargetEndpoints[item.linkID] else { return true }
            return expectedEndpoints.target.map { $0 != exactTarget } ?? false
        }
        let sessionInventory = await authority.links(forObserver: pair.observerSessionID)
        return sessionInventory.items.contains { $0.targetSessionID == pair.targetSessionID }
    }

    /// Resolves one Add endpoint by the caller's addressing mode.
    ///
    /// Pasted-ID and restoration callers retain the fail-closed UUID ambiguity contract. Exact
    /// callers may select one presented incarnation from that ambiguous set, but only when the full
    /// endpoint identity still exists exactly once and remains target-eligible. A same-UUID
    /// replacement therefore reports rebinding instead of being silently adopted.
    /// Re-sampled at each endpoint/commit fence, including after full access is switched off.
    /// This is eligibility only; the ordinary scope/link authority still authorizes every effect.
    func targetResolveFailure(
        for candidate: AgentSessionLinkEndpointCandidate, observerSessionID: UUID?
    ) -> AgentSessionLinkResolveFailure? {
        guard let observerSessionID else {
            return AgentSessionLinkEndpointEligibility.targetResolveFailure(for: candidate)
        }
        let approved = delegationScopes.authorization.permitsChildLinkTarget(
            observerSessionID: observerSessionID, targetSessionID: candidate.sessionID
        )
        return AgentSessionLinkEndpointEligibility.targetResolveFailure(
            for: candidate, observerSessionID: observerSessionID, permitsChildTarget: approved
        )
    }

    private func resolveAddCandidate(
        sessionID: UUID,
        expectedEndpoint: DomainAgentSessionLinkEndpointIdentity?,
        candidates: [AgentSessionLinkEndpointCandidate],
        observerSessionID: UUID? = nil
    ) -> Result<AgentSessionLinkEndpointCandidate, AgentSessionLinkResolveFailure> {
        let matches = candidates.filter { $0.sessionID == sessionID }
        guard !matches.isEmpty else { return .failure(.notFound) }
        let match: AgentSessionLinkEndpointCandidate
        if let expectedEndpoint {
            guard expectedEndpoint.sessionID == sessionID else { return .failure(.rebinding) }
            let exact = matches.filter { $0.domainEndpoint == expectedEndpoint }
            guard !exact.isEmpty else { return .failure(.rebinding) }
            guard exact.count == 1 else { return .failure(.ambiguous) }
            match = exact[0]
        } else {
            guard matches.count == 1 else { return .failure(.ambiguous) }
            match = matches[0]
        }
        if let failure = targetResolveFailure(for: match, observerSessionID: observerSessionID) {
            return .failure(failure)
        }
        return .success(match)
    }

    /// Live resolver/eligibility preflight, phrased exactly as the popover renders it.
    private func preflightAddRefusal(
        pair: AgentSessionOversightIntent,
        expectedEndpoints: AddEndpointExpectations = AddEndpointExpectations(observer: nil, target: nil)
    ) -> AgentMonitorAddOutcome? {
        guard let host else { return .rejected(message: Self.unavailableMessage) }
        if let refusal = Self.deletionRefusal(for: pair) { return refusal }
        let candidates = host.agentSessionLinkCandidates()
        let observer: AgentSessionLinkEndpointCandidate
        switch resolveAddCandidate(
            sessionID: pair.observerSessionID,
            expectedEndpoint: expectedEndpoints.observer,
            candidates: candidates
        ) {
        case let .success(resolved):
            observer = resolved
        case let .failure(failure):
            return .rejected(message: Self.observerMessage(for: failure))
        }
        if let reason = AgentSessionLinkEndpointEligibility.addDisabledReason(
            observer.eligibilityInput,
            roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
        ) {
            return .rejected(message: reason)
        }
        let target: AgentSessionLinkEndpointCandidate
        switch resolveAddCandidate(
            sessionID: pair.targetSessionID,
            expectedEndpoint: expectedEndpoints.target,
            candidates: candidates,
            observerSessionID: pair.observerSessionID
        ) {
        case let .success(resolved):
            target = resolved
        case let .failure(failure):
            return .failed(failure)
        }
        guard liveCandidatesMatch(expectedEndpoints, pair: pair, candidates: [observer, target]) else {
            return .failed(.rebinding)
        }
        return nil
    }

    // MARK: - Shared fresh establishment

    /// The single fresh authorization path, shared by manual Add and automatic launch restoration.
    ///
    /// Nothing may bypass or reorder it: candidate snapshot, unique observer resolution, observer
    /// eligibility and role policy, self-link rejection, unique target resolution, non-authorizing
    /// reservation, collateral revocation reconciliation, a fresh exact-incarnation reread, the
    /// synchronous sanitized seed, the prompt-inventory hold, activation, hold release with the
    /// authority-returned inventory, and observation install/projection refresh/advertisement
    /// invalidation.
    ///
    /// A durable pair is never authority: knowing a `(observer, target)` UUID pair grants nothing,
    /// which is why restoration enters here rather than reconstructing a grant from what it read.
    ///
    /// The seed snapshot is built synchronously on MainActor between reservation and activation. If
    /// seeding is impossible or either identity drifts, the reservation is rolled back and no active
    /// link is ever visible in an uninitialized state.
    /// - Parameter proof: the exact incarnations and binding-qualified hydration outcomes an
    ///   automatic restoration was classified against, or `nil` for a manual Add. Restoration adds
    ///   this precondition on top of the shared path rather than beside it. Compare a unique raw
    ///   candidate pair before eligibility so a superseded hydration proof retains its typed drift
    ///   outcome instead of being relabeled as a generic loading refusal.
    private func performFreshEstablishment(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?,
        assertedAt assertionGeneration: UInt64?,
        proof: AgentSessionOversightRestorationProof? = nil,
        expectedEndpoints: AddEndpointExpectations = AddEndpointExpectations(observer: nil, target: nil)
    ) async -> EstablishmentResult {
        guard let host else {
            return EstablishmentResult(outcome: .rejected(message: Self.unavailableMessage))
        }
        // Re-read rather than trusted from the caller's preflight: a deletion can commit while an Add
        // is resolving, and restoration enters here without a preflight at all.
        if let refusal = Self.deletionRefusal(for: pair) { return EstablishmentResult(outcome: refusal) }
        if isRetiringEndpoint(in: pair) {
            return EstablishmentResult(outcome: .failed(.closing))
        }
        guard !isFrozenForTermination else {
            return EstablishmentResult(
                outcome: .rejected(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
            )
        }
        let observerSessionID = pair.observerSessionID
        let targetSessionID = pair.targetSessionID

        let candidates = host.agentSessionLinkCandidates(
            forSessionIDs: [observerSessionID, targetSessionID], includeLocation: true
        ).values.flatMap(\.self)
        if let proof, proof.requireObserverAuthoritative {
            let observers = candidates.filter { $0.sessionID == observerSessionID }
            let targets = candidates.filter { $0.sessionID == targetSessionID }
            if observers.count == 1, targets.count == 1,
               !proof.matches(observer: observers[0], target: targets[0])
            {
                // Preserve the restoration drift classification before readiness-aware resolution
                // rejects either endpoint. Missing and duplicate candidates keep resolver semantics.
                return EstablishmentResult(outcome: .failed(.rebinding))
            }
        }
        let observer: AgentSessionLinkEndpointCandidate
        switch resolveAddCandidate(
            sessionID: observerSessionID,
            expectedEndpoint: expectedEndpoints.observer,
            candidates: candidates
        ) {
        case let .success(resolved):
            observer = resolved
        case let .failure(failure):
            return EstablishmentResult(outcome: .rejected(message: Self.observerMessage(for: failure)))
        }
        if let reason = AgentSessionLinkEndpointEligibility.addDisabledReason(
            observer.eligibilityInput,
            roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
        ) {
            return EstablishmentResult(outcome: .rejected(message: reason))
        }
        guard targetSessionID != observerSessionID else {
            return EstablishmentResult(outcome: .failed(.selfMonitor))
        }

        let target: AgentSessionLinkEndpointCandidate
        switch resolveAddCandidate(
            sessionID: targetSessionID,
            expectedEndpoint: expectedEndpoints.target,
            candidates: candidates,
            observerSessionID: observerSessionID
        ) {
        case let .success(resolved):
            target = resolved
        case let .failure(failure):
            return EstablishmentResult(outcome: .failed(failure))
        }

        // First restoration/expectation fence: the incarnations resolved here must be byte-for-byte
        // the ones the caller proved before entering this transaction.
        if let proof, !proof.matches(observer: observer, target: target) {
            return EstablishmentResult(outcome: .failed(.rebinding))
        }
        guard expectedEndpoints.matches(
            observer: observer.domainEndpoint,
            target: target.domainEndpoint
        ) else {
            return EstablishmentResult(outcome: .failed(.rebinding))
        }

        // Last check before the first authority mutation: a Stop that committed while this task was
        // resolving must not be followed by a reservation for the token it just retired.
        guard await tokenIsCurrent(token) else {
            return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
        }
        guard await deletionFenceAllowsEstablishment(pair) else {
            return EstablishmentResult(outcome: .failed(.closing))
        }
        guard !isFrozenForTermination else {
            return EstablishmentResult(
                outcome: .rejected(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
            )
        }

        let observerEndpoint = observer.domainEndpoint
        let targetEndpoint = target.domainEndpoint
        // Exact callers add one more incarnation fence immediately before reservation. Ordinary
        // Add/restoration retain the UUID-unique initial resolution above.
        if !expectedEndpoints.isEmpty,
           !liveCandidatesStillMatch(expectedEndpoints, pair: pair)
        {
            return EstablishmentResult(outcome: .failed(.rebinding))
        }
        let capturedBookkeeping = bookkeepingByReference
        let reservation: DomainAgentSessionLinkPendingReservation
        var collateralRevocations: [DomainAgentSessionLinkRevocationNotice] = []
        switch await authority.reserveLink(
            observer: observerEndpoint,
            target: targetEndpoint,
            requiresExistingOutboundLink: expectedEndpoints.requiresExistingOutboundLink,
            requiresExistingDirectLink: expectedEndpoints.requiresExistingDirectLink,
            sourceScopeID: pair.sourceScopeID
        ) {
        case let .reserved(pending, collateral):
            reservation = pending
            collateralRevocations = collateral
            // Registered immediately, before activation: a Stop or lifecycle owner that arrives
            // while this reservation is in flight has to be able to recognize it as *this* token's
            // work rather than guessing.
            bookkeepingByReference[Self.reference(for: pending)] = ReferenceBookkeeping(
                pair: pair,
                token: token,
                assertionGeneration: assertionGeneration,
                observerEndpoint: observerEndpoint,
                targetEndpoint: targetEndpoint
            )
            #if DEBUG
                await test_afterReservationBeforeActivation?(pair)
            #endif
            guard await deletionFenceAllowsEstablishment(pair) else {
                await authority.abandonReservation(pending)
                bookkeepingByReference.removeValue(forKey: Self.reference(for: pending))
                return EstablishmentResult(outcome: .failed(.closing))
            }
            guard !expectedEndpoints.requiresLiveRecheck || liveCandidatesStillMatch(expectedEndpoints, pair: pair) else {
                await authority.abandonReservation(pending)
                bookkeepingByReference.removeValue(forKey: Self.reference(for: pending))
                return EstablishmentResult(outcome: .failed(.rebinding))
            }
            guard !isRetiringEndpoint(observerEndpoint, targetEndpoint) else {
                await authority.abandonReservation(pending)
                bookkeepingByReference.removeValue(forKey: Self.reference(for: pending))
                return EstablishmentResult(outcome: .failed(.closing))
            }
        case let .existing(grant):
            let reference = Self.reference(for: grant)
            @MainActor func existingGrantClosureFailure() async -> EstablishmentResult? {
                guard await deletionFenceAllowsEstablishment(pair) else {
                    await revoke(
                        reference: reference,
                        reason: .sessionDeleted,
                        settlesDurableIntent: false
                    )
                    return EstablishmentResult(outcome: .failed(.closing))
                }
                if isRetiringEndpoint(observerEndpoint, targetEndpoint) {
                    return EstablishmentResult(
                        outcome: .failed(.closing), preservesDurableIntentOnFailure: true
                    )
                }
                return nil
            }
            if isRetiringEndpoint(observerEndpoint, targetEndpoint) {
                return EstablishmentResult(
                    outcome: .failed(.closing), preservesDurableIntentOnFailure: true
                )
            }
            // A relationship owned by another exact incarnation is not this inheritance attempt's
            // work. Fail without adopting, revoking, or compensating its durable intent.
            guard expectedEndpoints.matches(observer: grant.observer, target: grant.target),
                  expectedEndpoints.isEmpty || liveCandidatesStillMatch(expectedEndpoints, pair: pair)
            else {
                return EstablishmentResult(
                    outcome: .failed(.rebinding),
                    preservesDurableIntentOnFailure: true
                )
            }
            // Joining an existing grant still crossed an authority hop, so it owes the same fences a
            // fresh activation does before it may be reported as success: a Stop that retired this
            // token, a freeze, or an incarnation that drifted underneath it all invalidate the claim.
            //
            // A failed fence deliberately neither claims nor revokes this reference. This task did
            // not create the grant, and a pair that was stopped and re-added while this attempt was
            // suspended leaves it owned by token B — adopting the mapping would relabel B's grant as
            // A's, and revoking it would let stale work terminate a newer explicit re-add.
            guard await tokenIsCurrent(token), !isFrozenForTermination else {
                return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
            }
            if let failure = await existingGrantClosureFailure() { return failure }
            if let proof, !liveCandidatesStillMatch(proof) {
                return EstablishmentResult(outcome: .failed(.rebinding))
            }
            guard !expectedEndpoints.requiresLiveRecheck || liveCandidatesStillMatch(expectedEndpoints, pair: pair) else {
                return EstablishmentResult(outcome: .failed(.rebinding), preservesDurableIntentOnFailure: true)
            }
            bookkeepingByReference[reference] = ReferenceBookkeeping(
                pair: pair,
                token: token,
                assertionGeneration: assertionGeneration,
                observerEndpoint: observerEndpoint,
                targetEndpoint: targetEndpoint
            )
            await sweepKnownEndpointsForMembershipRefresh()
            await requestProjectionRefresh(.sessions([observerEndpoint.sessionID, targetEndpoint.sessionID]))
            guard await tokenIsCurrent(token) else {
                await revoke(reference: reference, settlesDurableIntent: false)
                return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
            }
            // Last suspension before success. Deletion is checked after the token hop so a commit
            // during that hop cannot slip through.
            if let failure = await existingGrantClosureFailure() { return failure }
            guard !expectedEndpoints.requiresLiveRecheck || liveCandidatesStillMatch(expectedEndpoints, pair: pair) else {
                return EstablishmentResult(outcome: .failed(.rebinding), preservesDurableIntentOnFailure: true)
            }
            return EstablishmentResult(
                outcome: .alreadyLinked(linkID: grant.id, targetSessionID: grant.target.sessionID),
                observerEndpoint: grant.observer,
                targetEndpoint: grant.target,
                reference: reference
            )
        case let .rejected(rejection):
            return EstablishmentResult(outcome: .rejected(message: Self.message(for: rejection)))
        }

        @MainActor func pendingReservationClosureFailure() async -> EstablishmentResult? {
            guard await deletionFenceAllowsEstablishment(pair),
                  !isRetiringEndpoint(observerEndpoint, targetEndpoint)
            else {
                await authority.abandonReservation(reservation)
                bookkeepingByReference.removeValue(forKey: Self.reference(for: reservation))
                return EstablishmentResult(outcome: .failed(.closing))
            }
            return nil
        }

        // Reserving can revoke a stale target incarnation's inbound links inside the authority. Those
        // belong to *other* observers, so they get the same follow-through as any other revocation —
        // observation teardown, endpoint pruning, projection refresh, and advertisement invalidation —
        // rather than depending on the lossy change feed to repair them.
        if !collateralRevocations.isEmpty {
            await reconcile(after: collateralRevocations, capturedBookkeeping: capturedBookkeeping)
        }
        if let failure = await pendingReservationClosureFailure() { return failure }

        await host.agentSessionLinkWillActivate(observerEndpoint)
        await host.agentSessionLinkWillActivate(targetEndpoint)

        // Second token fence: the reservation authorizes nothing, so a Stop that committed during
        // the reserve hop is settled by abandoning here rather than by revoking a grant that this
        // task would otherwise be about to create.
        guard await tokenIsCurrent(token) else {
            await authority.abandonReservation(reservation)
            bookkeepingByReference.removeValue(forKey: Self.reference(for: reservation))
            return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
        }
        if let failure = await pendingReservationClosureFailure() { return failure }
        #if DEBUG
            test_beforeSynchronousSeed?()
        #endif
        // Synchronous seed: revalidate both live identities on MainActor, then build the initial
        // sanitized snapshot before the link can become visible to any operation.
        guard !isFrozenForTermination,
              let liveObserver = host.agentSessionLinkCandidate(for: observerEndpoint, includeLocation: true),
              let liveTarget = host.agentSessionLinkCandidate(for: targetEndpoint, includeLocation: true),
              expectedEndpoints.isEmpty || liveCandidatesStillMatch(expectedEndpoints, pair: pair)
        else {
            await authority.abandonReservation(reservation)
            bookkeepingByReference.removeValue(forKey: Self.reference(for: reservation))
            return EstablishmentResult(outcome: .failed(.rebinding))
        }
        // Second restoration fence, taken from the same MainActor pass as the seed: an incarnation
        // that rebound during the reserve hop can present the same endpoint identity with a fresh
        // pending proof, and reauthorizing that would grant against a transcript this process has
        // not proved it read.
        if let proof, !proof.matches(observer: liveObserver, target: liveTarget) {
            await authority.abandonReservation(reservation)
            bookkeepingByReference.removeValue(forKey: Self.reference(for: reservation))
            return EstablishmentResult(outcome: .failed(.rebinding))
        }
        let seed = host.agentSessionLinkObservationSnapshot(for: liveTarget)
        let seedFacts = host.agentSessionLinkRunFacts(for: liveTarget, capturedStatus: seed.status)
        let seedSequence = allocateSourcePublicationSequence(for: targetEndpoint.sessionID)

        // Prompt claiming is linearized with this observer's membership write, and the fence has to
        // be raised *before* the hop: `activateLink` inserts the grant inside the authority actor
        // while this task is suspended, so from that instant the tool is advertised and callable
        // while the last published inventory still describes the pre-activation membership. A
        // dispatch composed in that window against an empty published inventory renders the terminal
        // revocation notice — telling the model oversight has ended and its tool is gone, at a moment
        // when the replacement link is already live and the tool already answers.
        //
        // Fencing is deliberately all this does. The supplement stays owed, so the window costs at
        // most one undecorated dispatch; the alternative — leaving a claimable snapshot up and
        // repairing the model's belief afterwards — cannot unsay a terminal notice.
        //
        // The fence is host state, not a local here, because this task is not the only publisher.
        // `performProjectionRefresh` can be suspended on its own `projectionInputs` hop holding the
        // pre-activation inventory; it resumes and publishes inside this window, and the retraction
        // alone would not stop it.
        let hold = host.agentSessionLinkWithholdPromptInventory(for: observerEndpoint)
        let disposition = await authority.activateLink(
            reservation: reservation,
            initialSnapshot: seed,
            sourcePublicationSequence: seedSequence,
            runFacts: seedFacts
        )
        /// The new first-lane exception, and a delegated Add whose scope authority ended during the
        /// activation hop, must not publish inventory for a consumed activation. Rollback remains in
        /// this transaction owner: it revokes only this activation's own grant and compensates only
        /// its own fresh durable insert.
        func settleStaleLaneActivation(_ value: DomainAgentSessionLinkActivation) async -> EstablishmentResult? {
            guard expectedEndpoints.requiresLiveRecheck,
                  !liveCandidatesStillMatch(expectedEndpoints, pair: pair) else { return nil }
            host.agentSessionLinkReleasePromptInventoryHold(hold, for: observerEndpoint, publishing: nil)
            bookkeepingByReference.removeValue(forKey: Self.reference(for: reservation))
            let reference = Self.reference(for: value.grant)
            bookkeepingByReference[reference] = ReferenceBookkeeping(
                pair: pair, token: token, assertionGeneration: assertionGeneration,
                observerEndpoint: value.grant.observer, targetEndpoint: value.grant.target
            )
            await revoke(reference: reference, settlesDurableIntent: false)
            return EstablishmentResult(outcome: .failed(.rebinding))
        }
        let activation: DomainAgentSessionLinkActivation
        switch disposition {
        case let .activated(value):
            activation = value
            if let refusal = await settleStaleLaneActivation(value) { return refusal }
            // The manager-owned catalog projection must become unready before active inventory is
            // published. Awaiting the existing invalidation path keeps the prompt hold across both
            // authority activation and projection application.
            await invalidateToolAdvertisement(forObserverSession: observerEndpoint.sessionID)
            if let refusal = await settleStaleLaneActivation(value) { return refusal }
            host.agentSessionLinkReleasePromptInventoryHold(
                hold,
                for: observerEndpoint,
                publishing: laneAnnotatedPromptInventory(value.observerInventory)
            )
        case let .rejected(rejection):
            // The authority already dropped the reservation on every rejection path, so there is no
            // pending record left to roll back here. *This* write changed no membership, so it
            // reports no inventory — which is a request to return the endpoint to its pre-fence
            // value, not an assertion that nothing changed. An overlapping sibling may have committed
            // meanwhile; the host settles that by revision, so this rejection cannot undo it.
            host.agentSessionLinkReleasePromptInventoryHold(
                hold,
                for: observerEndpoint,
                publishing: nil
            )
            // The restore hands back the value the first withhold retracted, which is stale if an
            // ordinary publication was refused while the fence was up — a revocation refresh dropped
            // there is dropped for good, leaving the endpoint over-reporting a link that is gone.
            // Re-deriving from the authority after the fence settles is what repairs it; the
            // activated arm already refreshes for its own reasons, so only this arm needed it.
            await requestProjectionRefresh(.sessions([observerEndpoint.sessionID]))
            bookkeepingByReference.removeValue(forKey: Self.reference(for: reservation))
            return EstablishmentResult(outcome: .rejected(message: Self.message(for: rejection)))
        }

        let grantReference = Self.reference(for: activation.grant)
        bookkeepingByReference.removeValue(forKey: Self.reference(for: reservation))
        bookkeepingByReference[grantReference] = ReferenceBookkeeping(
            pair: pair,
            token: token,
            assertionGeneration: assertionGeneration,
            observerEndpoint: activation.grant.observer,
            targetEndpoint: activation.grant.target
        )

        #if DEBUG
            await test_afterActivationBeforeDeletionFence?(pair)
        #endif
        // Third token fence. The grant is live from the instant `activateLink` committed, so a Stop
        // that removed this token while this task was suspended on that hop has already reported the
        // link gone. Revoking here — rather than leaving it and trusting a later sweep — is what
        // makes "reported Stop implies the grant is settled" true.
        guard await tokenIsCurrent(token), !isFrozenForTermination else {
            await revoke(reference: grantReference, settlesDurableIntent: false)
            return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
        }
        // Checked after the token actor hop: a deletion beginning during that suspension is either
        // awaited to failure or observed committed before any post-activation work continues.
        guard await deletionFenceAllowsEstablishment(pair) else {
            await revoke(
                reference: grantReference,
                reason: .sessionDeleted,
                settlesDurableIntent: false
            )
            return EstablishmentResult(outcome: .failed(.closing))
        }
        guard !isRetiringEndpoint(observerEndpoint, targetEndpoint) else {
            await revoke(reference: grantReference, settlesDurableIntent: false)
            return EstablishmentResult(outcome: .failed(.closing))
        }
        @MainActor func activationEndpointsDrifted() -> Bool {
            if let proof, !liveCandidatesStillMatch(proof) { return true }
            return !expectedEndpoints.isEmpty && !liveCandidatesStillMatch(expectedEndpoints, pair: pair)
        }
        // Recheck proof after activation: revoke stale runtime authority immediately;
        // the qualified coordinator retains durable retirement ownership.
        if activationEndpointsDrifted() {
            await revoke(reference: grantReference, settlesDurableIntent: false)
            return EstablishmentResult(outcome: .failed(.rebinding))
        }

        knownObserverEndpoints.insert(activation.grant.observer)
        knownTargetEndpoints.insert(activation.grant.target)

        // The activation that actually created the target record owns the observation and its
        // publication chain. A provisionally elected reservation can be abandoned or invalidated, so
        // only this flag is authoritative.
        //
        // The publication-dedupe entry is seeded on exactly the same condition, and never
        // unconditionally: `activateLink` deliberately ignores the seed of an activation that joins
        // an existing target record, so recording that ignored seed as "already published" would
        // make the installing chain's next identical rebuild compare equal and be dropped, leaving
        // `change_sequence` frozen and every `poll`/`wait` stale until an unrelated mutation.
        if activation.installsTargetObservation {
            // This activation seeded the authority with exactly `seed`, so the observation's initial
            // replay burst reproduces it and is correctly dropped instead of advancing
            // `change_sequence`.
            lastPublishedSnapshotBySession[targetEndpoint.sessionID] = seed
            let initialFrame = seedFacts?.supplementalNeedsUser == nil ? nil : TargetPublicationFrame(
                endpoint: targetEndpoint, sourceSequence: seedSequence, snapshot: seed, runFacts: seedFacts
            )
            installObservation(for: liveTarget, initialActivity: seed.lastActivityAt, initialFrame: initialFrame)
        } else if chains[targetEndpoint.sessionID] == nil {
            // The authority already has a target record but this process lost its chain (for example
            // the previous installer's window closed between activations). Reinstalling keeps status
            // flowing; the never-reset sequence allocator guarantees the next publication is accepted.
            //
            // The authority kept its own stored snapshot and ignored this caller's seed, so the live
            // state may be strictly newer. Clear the dedupe entry and publish it rather than marking
            // an unpublished value as published.
            lastPublishedSnapshotBySession.removeValue(forKey: targetEndpoint.sessionID)
            installObservation(for: liveTarget, initialActivity: seed.lastActivityAt)
            publishTargetSnapshot(forTargetSession: targetEndpoint.sessionID)
        }
        // Otherwise this activation joined a record whose live chain already owns the dedupe state;
        // overwriting it would discard that chain's next publication.

        await sweepKnownEndpointsForMembershipRefresh()
        await requestProjectionRefresh(.sessions([observerEndpoint.sessionID, targetEndpoint.sessionID]))
        if activation.installsTargetObservation {
            let targetHoldsOutboundLink = await authority.hasActiveOutboundLink(
                observerEndpoint: targetEndpoint
            )
            if !targetHoldsOutboundLink {
                await toolAdvertisementInvalidator(targetEndpoint.sessionID)
            }
        }
        // Both calls above suspend. A deletion committed in either hop must not be followed by a
        // success report for a grant that the commit observer already invalidated.
        guard await tokenIsCurrent(token) else {
            await revoke(reference: grantReference, settlesDurableIntent: false)
            return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
        }
        guard await deletionFenceAllowsEstablishment(pair) else {
            await revoke(
                reference: grantReference,
                reason: .sessionDeleted,
                settlesDurableIntent: false
            )
            return EstablishmentResult(outcome: .failed(.closing))
        }
        // Recheck incarnations after projection/authority/advertisement hops. Runtime proof
        // rollback leaves durable cleanup with the qualified coordinator.
        if activationEndpointsDrifted() {
            await revoke(reference: grantReference, settlesDurableIntent: false)
            return EstablishmentResult(outcome: .failed(.rebinding))
        }
        return EstablishmentResult(
            outcome: .added(
                linkID: activation.grant.id,
                targetSessionID: activation.grant.target.sessionID
            ),
            observerEndpoint: activation.grant.observer,
            targetEndpoint: activation.grant.target,
            reference: grantReference
        )
    }

    /// Whether both proved incarnations are still live with the same authoritative hydration proof.
    private func liveCandidatesStillMatch(_ proof: AgentSessionOversightRestorationProof) -> Bool {
        guard let host,
              let observer = host.agentSessionLinkCandidate(for: proof.observerEndpoint, includeLocation: true),
              let target = host.agentSessionLinkCandidate(for: proof.targetEndpoint, includeLocation: true)
        else { return false }
        return proof.matches(observer: observer, target: target)
    }

    private func liveCandidatesStillMatch(
        _ expectations: AddEndpointExpectations,
        pair: AgentSessionOversightIntent
    ) -> Bool {
        guard let host else { return false }
        // Exact expectations address their presented incarnation. An unspecified endpoint keeps
        // the pasted-UUID resolver's ambiguity policy, with only that UUID's fresh census.
        var requestedIDs = Set<UUID>()
        if expectations.observer == nil { requestedIDs.insert(pair.observerSessionID) }
        if expectations.target == nil { requestedIDs.insert(pair.targetSessionID) }
        var candidates = requestedIDs.isEmpty ? [] : host.agentSessionLinkCandidates(
            forSessionIDs: requestedIDs, includeLocation: true
        ).values.flatMap(\.self)
        for endpoint in [expectations.observer, expectations.target].compactMap(\.self) {
            guard let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: true) else { return false }
            candidates.append(candidate)
        }
        return liveCandidatesMatch(expectations, pair: pair, candidates: candidates)
    }

    private func liveCandidatesMatch(
        _ expectations: AddEndpointExpectations,
        pair: AgentSessionOversightIntent,
        candidates: [AgentSessionLinkEndpointCandidate]
    ) -> Bool {
        // Evaluated synchronously with the endpoint proof, so every commit point that re-proves the
        // exact incarnations also re-proves the delegated scope authority behind the Add.
        if let delegated = expectations.delegatedAuthorization, !delegated.isCurrent { return false }
        guard case let .success(observer) = resolveAddCandidate(
            sessionID: pair.observerSessionID,
            expectedEndpoint: expectations.observer,
            candidates: candidates
        ),
            case let .success(target) = resolveAddCandidate(
                sessionID: pair.targetSessionID,
                expectedEndpoint: expectations.target,
                candidates: candidates,
                observerSessionID: pair.observerSessionID
            ),
            AgentSessionLinkEndpointEligibility.addDisabledReason(
                observer.eligibilityInput,
                roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
            ) == nil
        else {
            return false
        }
        if let basis = expectations.laneCreationActivation {
            guard host?.agentSessionLinkBootstrapState(for: observer.domainEndpoint)?.activation == basis.activation,
                  basis.activation.endpoint == observer.domainEndpoint,
                  basis.target == target.domainEndpoint,
                  target.restorationReadiness == .authoritative(basis.bindingToken, .freshBindingDurablyCreated),
                  host?.agentSessionLinkLaneProvenance(for: target.domainEndpoint) == observer.sessionID else { return false }
        }
        return expectations.matches(
            observer: observer.domainEndpoint,
            target: target.domainEndpoint
        )
    }

    // MARK: - Stop

    private static let staleRelationshipMessage = "That oversight relationship is no longer active."

    /// Legacy adapter: grant or pre-suspension admission supplies exact endpoints to the Stop core.
    func stopMonitorLink(
        observerSessionID: UUID,
        targetSessionID: UUID,
        linkID: UUID,
        generation: UInt64,
        isStillAuthorized: (@MainActor () -> Bool)? = nil
    ) async -> AgentMonitorStopOutcome {
        guard !isFrozenForTermination else {
            return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }
        let reference = DomainAgentSessionLinkReference(linkID: linkID, generation: generation)
        let admitted = admittedRetirement(for: reference)
        let grant = await authority.activeGrant(for: reference)
        guard let observerEndpoint = grant?.observer ?? admitted?.observerEndpoint,
              let targetEndpoint = grant?.target ?? admitted?.targetEndpoint
        else { return .alreadyStopped }
        guard observerEndpoint.sessionID == observerSessionID,
              targetEndpoint.sessionID == targetSessionID
        else {
            return .failed(message: Self.staleRelationshipMessage)
        }
        return await performStop(
            observerEndpoint: observerEndpoint, targetEndpoint: targetEndpoint,
            expectedReference: reference, admitted: admitted, isStillAuthorized: isStillAuthorized
        )
    }

    /// Commits durable removal before revoking the exact relationship. After close, only ownership
    /// captured at invocation may retire its parked token; no successor can substitute.
    func stopMonitorLink(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        expectedReference: DomainAgentSessionLinkReference
    ) async -> AgentMonitorStopOutcome {
        await performStop(
            observerEndpoint: observerEndpoint, targetEndpoint: targetEndpoint,
            expectedReference: expectedReference, admitted: admittedRetirement(for: expectedReference)
        )
    }

    private func admittedRetirement(for reference: DomainAgentSessionLinkReference) -> ReferenceBookkeeping? {
        guard let mapped = bookkeepingByReference[reference], mapped.token != nil,
              mapped.assertionGeneration != nil,
              launchCoordinator?.preservesClosedReference(
                  reference, pair: mapped.pair, token: mapped.token, assertedAt: mapped.assertionGeneration
              ) != true
        else { return nil }
        return mapped
    }

    private func performStop(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        expectedReference: DomainAgentSessionLinkReference,
        admitted: ReferenceBookkeeping?,
        isStillAuthorized: (@MainActor () -> Bool)? = nil
    ) async -> AgentMonitorStopOutcome {
        let pair = AgentSessionOversightIntent(
            observerSessionID: observerEndpoint.sessionID,
            targetSessionID: targetEndpoint.sessionID
        )
        guard !isFrozenForTermination else {
            return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }
        let transaction = registerTransaction()
        defer { finishTransaction(transaction) }
        #if DEBUG
            await test_afterStopAdmission?()
        #endif
        // The lane is installed *before* the removal is awaited, so an Add racing this Stop blocks
        // on it instead of reserving against a token that is being retired.
        let outcome = await withPairRetirementLane(pair) { [weak self] () -> AgentMonitorStopOutcome in
            guard let self else { return .alreadyStopped }
            guard !isFrozenForTermination else {
                return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
            }
            let grant = await authority.activeGrant(for: expectedReference)
            guard !isFrozenForTermination else {
                return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
            }
            if let admitted, admitted.pair == pair,
               admitted.observerEndpoint == observerEndpoint, admitted.targetEndpoint == targetEndpoint,
               launchCoordinator?.permitsCloseRetirement(
                   expectedReference, pair: pair, token: admitted.token, assertedAt: admitted.assertionGeneration
               ) == true
            {
                return await performPairRetirement(
                    pair: pair, reference: expectedReference, admittedClose: admitted,
                    isStillAuthorized: isStillAuthorized
                )
            }
            guard let grant else { return .alreadyStopped }
            guard grant.observer == observerEndpoint, grant.target == targetEndpoint else {
                return .failed(message: Self.staleRelationshipMessage)
            }
            if let admitted, bookkeepingByReference[expectedReference] != admitted { return .alreadyStopped }
            return await performPairRetirement(
                pair: pair, reference: expectedReference, isStillAuthorized: isStillAuthorized
            )
        }
        #if DEBUG
            logPairLane(pair: pair, outcome: "retired")
        #endif
        if outcome == .stopped,
           let host,
           let observer = host.agentSessionLinkCandidates().first(where: {
               $0.domainEndpoint == observerEndpoint
           })
        {
            var selected = host.agentSessionLinkAutoWakeTargetSessionIDs(for: observer)
            if selected.remove(targetEndpoint.sessionID) != nil {
                _ = host.agentSessionLinkSetAutoWakeTargetSessionIDs(
                    selected,
                    for: observerEndpoint
                )
            }
        }
        return outcome
    }

    private func performPairRetirement(
        pair: AgentSessionOversightIntent,
        reference: DomainAgentSessionLinkReference,
        admittedClose: ReferenceBookkeeping? = nil,
        isStillAuthorized: (@MainActor () -> Bool)? = nil
    ) async -> AgentMonitorStopOutcome {
        guard isStillAuthorized?() ?? true else {
            return .failed(message: "Delegated authority ended before the unlink.")
        }
        if let admittedClose {
            guard launchCoordinator?.permitsCloseRetirement(
                reference, pair: pair, token: admittedClose.token,
                assertedAt: admittedClose.assertionGeneration
            ) == true,
                bookkeepingByReference[reference].map({ $0 == admittedClose }) ?? true
            else { return .alreadyStopped }
        }
        let mapped = admittedClose ?? bookkeepingByReference[reference]
        if let mapped, mapped.pair != pair {
            // The authority endpoints matched before entry, so a different bookkeeping pair is an
            // internal stale-owner mismatch. Neither the durable row nor the grant may be guessed at.
            return .failed(message: Self.staleRelationshipMessage)
        }

        // Never infer ownership from UUIDs: a stale reference must not retire a newer re-add.
        // Require live bookkeeping or an admitted, still-parked close reference.
        guard let intentStore else {
            #if DEBUG
                if mapped == nil { logPairLane(pair: pair, outcome: "unmapped_reference") }
            #endif
            return await revoke(reference: reference) ? .stopped : .alreadyStopped
        }
        guard let mapped, let token = mapped.token else {
            // Production persistence is installed but this exact reference owns no durable token.
            // Revoking would report success while leaving an intent that can resurrect next launch.
            return .failed(message: Self.staleRelationshipMessage)
        }

        // Rechecked immediately before the durable removal: `stopMonitorLink` admitted this Stop
        // before waiting for an older retirement, and a freeze landing in that window must leave the
        // saved relationship exactly as it was.
        guard !isFrozenForTermination else {
            return .failed(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
        }

        var receipt = await intentStore.remove(
            pair,
            ifCurrent: token,
            assertedAt: mapped.assertionGeneration
        )
        // A retired close reference cannot retry against a newer assertion, even of the same token.
        if admittedClose != nil, receipt.outcome == .tokenMismatch { return .alreadyStopped }
        var compensationAttempts = 0
        while receipt.outcome == .tokenMismatch,
              receipt.token(for: pair) == token,
              compensationAttempts < 3
        {
            // An unchanged Add can bump the assertion before its establishment is fenced out.
            // Settle it first; only the *same* mapped reference, still owned by this Stop, may
            // retry removal without the stale generation. A successful reassertion updates that
            // mapping and must keep its durable row.
            await settleEstablishment(pair: pair, token: token)
            guard bookkeepingByReference[reference] == mapped, !isFrozenForTermination else { break }
            guard isStillAuthorized?() ?? true else {
                return .failed(message: "Delegated authority ended before the unlink.")
            }
            compensationAttempts += 1
            receipt = await intentStore.remove(pair, ifCurrent: token, assertedAt: nil)
        }
        if receipt.outcome == .tokenMismatch,
           receipt.token(for: pair) == token,
           bookkeepingByReference[reference] == mapped
        {
            return .failed(message: Self.staleRelationshipMessage)
        }
        switch receipt.outcome {
        case .writeFailed:
            // Intent stays saved. A captured close may already have revoked authority, but a failed
            // durable write still cannot report that the user's saved relationship was forgotten.
            return .failed(message: AgentSessionOversightPersistenceCopy.stopWriteFailed)
        case .blocked:
            return .failed(message: AgentSessionOversightPersistenceCopy.unreadable)
        case .absent, .tokenMismatch:
            if admittedClose != nil, receipt.outcome == .absent {
                launchCoordinator?.noteRevocation(pair: pair, assertedAt: mapped.assertionGeneration, preservesIntent: false)
            }
            // A newer token is current, or the pair was already removed. Settle only this stale
            // token's work and revoke only the authority-validated expected reference; never remove
            // the newer token or infer a replacement reference from the UUID pair.
            #if DEBUG
                logPairLane(
                    pair: pair,
                    outcome: receipt.outcome == .tokenMismatch ? "token_mismatch" : "absent"
                )
            #endif
            await settleEstablishment(pair: pair, token: token)
            if bookkeepingByReference[reference] == mapped {
                bookkeepingByReference.removeValue(forKey: reference)
            }
            return await revoke(
                reference: reference,
                settlesDurableIntent: false
            ) ? .stopped : .alreadyStopped
        case .applied, .unchanged:
            break
        }

        launchCoordinator?.noteRevocation(pair: pair, assertedAt: mapped.assertionGeneration, preservesIntent: false)
        // The saved link can be stopped after its runtime reference was already parked on close.
        activityRecorder?.retire(.init(
            id: reference.linkID, generation: reference.generation,
            observer: pair.observerSessionID, target: pair.targetSessionID
        ))
        // Token A is gone from disk. Settle its establishment first so an in-flight activation
        // cannot leave its grant behind the removal, then retire only the expected reference.
        await settleEstablishment(pair: pair, token: token)
        // Stop already removed this token durably while holding the pair lane. Clearing this exact
        // bookkeeping before the authority hop prevents common revocation follow-through from
        // trying to remove the same row by recursively acquiring this lane.
        bookkeepingByReference.removeValue(forKey: reference)
        return await revoke(reference: reference) ? .stopped : .alreadyStopped
    }

    // MARK: - Revoke

    /// Either endpoint may revoke. Both windows update from the same authority transition.
    func revokeLink(linkID: UUID, generation: UInt64) async {
        let transaction = registerTransaction()
        defer { finishTransaction(transaction) }
        let reference = DomainAgentSessionLinkReference(linkID: linkID, generation: generation)
        let admitted = admittedRetirement(for: reference)
        #if DEBUG
            await test_afterStopAdmission?()
        #endif
        // Keep authority-first revocation and its existing best-effort persistence semantics.
        if let admitted, let current = bookkeepingByReference[reference], current != admitted { return }
        let revoked = await revoke(reference: reference)
        guard !revoked, let admitted else { return }
        await withPairRetirementLane(admitted.pair) { [self] in
            let outcome = await performPairRetirement(pair: admitted.pair, reference: reference, admittedClose: admitted)
            // After the write hop, only its still-current parked owner may queue cleanup.
            if case .failed = outcome, launchCoordinator?.permitsCloseRetirement(
                reference, pair: admitted.pair, token: admitted.token, assertedAt: admitted.assertionGeneration
            ) == true {
                queueFailedIntentCleanup(admitted)
            }
        }
    }

    @discardableResult
    private func revoke(
        reference: DomainAgentSessionLinkReference,
        reason: DomainAgentSessionLinkRevocationReason = .userRequested,
        settlesDurableIntent: Bool = true
    ) async -> Bool {
        // Captured before the authority hop, exactly like every other lifecycle owner: the mapping
        // this revocation owns has to be read from a value it took while it still held MainActor,
        // not from a table concurrent work may have replaced meanwhile.
        let capturedBookkeeping = bookkeepingByReference
        let disposition = await authority.revoke(
            linkID: reference.linkID,
            generation: reference.generation,
            reason: reason
        )
        // Routed through the common reconcile so a manual Stop prunes the known endpoint sets on the
        // same path lifecycle invalidation does; otherwise a revoked incarnation would linger and a
        // later sweep could act on it. The reference mapping is deliberately *not* dropped first:
        // `settleDurableIntent` needs it to identify which durable token this revocation owns, and
        // guessing is exactly the mistake the mapping exists to prevent.
        if case let .revoked(notice) = disposition {
            if !settlesDurableIntent {
                bookkeepingByReference.removeValue(forKey: reference)
            }
            await reconcile(
                after: [notice],
                capturedBookkeeping: capturedBookkeeping,
                settlesDurableIntent: settlesDurableIntent
            )
            return true
        }
        bookkeepingByReference.removeValue(forKey: reference)
        monitorSeenByReference.removeValue(forKey: reference)
        await requestProjectionRefresh()
        return false
    }

    // MARK: - Lifecycle invalidation

    func invalidate(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        reason: DomainAgentSessionLinkRevocationReason
    ) async {
        let capturedBookkeeping = bookkeepingByReference
        let notices = await authority.invalidate(endpoint: endpoint, reason: reason)
        await retireLocalInput(for: [endpoint])
        await reconcile(after: notices, capturedBookkeeping: capturedBookkeeping)
        noteLifecycleEnded(sessionIDs: [endpoint.sessionID])
    }

    /// Revokes every link touching `sessionID` in **every** window, regardless of incarnation.
    ///
    /// Valid only when the session itself is known to be gone process-wide — a real delete — never for
    /// tab teardown or rebinding. One session UUID can be live in several windows at once, so routing
    /// an ordinary tab close through here revokes grants other windows still legitimately hold; use
    /// `invalidateBinding(windowID:tabID:reason:)` for anything endpoint-local.
    func invalidateSession(_ sessionID: UUID, reason: DomainAgentSessionLinkRevocationReason) async {
        let capturedBookkeeping = bookkeepingByReference
        let notices = await authority.invalidateSession(sessionID: sessionID, reason: reason)
        await retireLocalInput(for: localInputGenerations.keys.filter { $0.sessionID == sessionID })
        await reconcile(after: notices, capturedBookkeeping: capturedBookkeeping)
        noteLifecycleEnded(sessionIDs: [sessionID])
    }

    func invalidateWindow(_ windowID: Int, reason: DomainAgentSessionLinkRevocationReason) async {
        let capturedBookkeeping = bookkeepingByReference
        let notices = await authority.invalidateWindow(windowID: windowID, reason: reason)
        await retireLocalInput(for: localInputGenerations.keys.filter { $0.windowID == windowID })
        await reconcile(after: notices, capturedBookkeeping: capturedBookkeeping)
        noteLifecycleEnded(sessionIDs: Set(notices.flatMap { [$0.observerSessionID, $0.targetSessionID] }))
    }

    func invalidateWorkspace(
        _ workspaceID: UUID,
        windowID: Int?,
        reason: DomainAgentSessionLinkRevocationReason
    ) async {
        let capturedBookkeeping = bookkeepingByReference
        let notices = await authority.invalidateWorkspace(
            workspaceID: workspaceID,
            windowID: windowID,
            reason: reason
        )
        await retireLocalInput(for: localInputGenerations.keys.filter {
            $0.workspaceID == workspaceID && (windowID == nil || $0.windowID == windowID)
        })
        await reconcile(after: notices, capturedBookkeeping: capturedBookkeeping)
        noteLifecycleEnded(sessionIDs: Set(notices.flatMap { [$0.observerSessionID, $0.targetSessionID] }))
    }

    /// Hands one teardown directly to launch reconciliation.
    ///
    /// A *waiting* launch entry holds no grant, so no authority notice is produced when its window,
    /// tab, or workspace goes away and `settleDurableIntent` has nothing to remove. Without this, an
    /// ordinary close of a saved-but-never-granted pair would leave the intent durable under an
    /// uncertain topology and let it reactivate later, despite the user closing it.
    private func noteLifecycleEnded(sessionIDs: Set<UUID>) {
        guard !isFrozenForTermination, !sessionIDs.isEmpty else { return }
        launchCoordinator?.noteLifecycleEnded(sessionIDs: sessionIDs)
    }

    /// Eager, incarnation-scoped invalidation for one tab whose persistent binding just changed.
    ///
    /// Covers observer-side unbind, rebind, and delete. It revokes only the endpoint incarnations of
    /// that exact `(window, tab)` that are no longer live, so re-binding tab A from S1 to S2 never
    /// disturbs a different window's still-valid link to S2, and a binding-generation change with an
    /// unchanged session UUID is still caught.
    func invalidateBinding(
        windowID: Int,
        tabID: UUID,
        reason: DomainAgentSessionLinkRevocationReason = .bindingChanged
    ) async {
        guard let host else { return }
        let affected = knownObserverEndpoints.union(knownTargetEndpoints).union(localInputGenerations.keys).filter { endpoint in
            endpoint.windowID == windowID && endpoint.tabID == tabID
                && host.agentSessionLinkCandidate(for: endpoint, includeLocation: false)?.domainEndpoint != endpoint
        }
        guard !affected.isEmpty else {
            // Still a lifecycle fact even with no grant to revoke — that is exactly the shape a
            // waiting launch entry has.
            launchCoordinator?.markDirty()
            return
        }

        let capturedBookkeeping = bookkeepingByReference
        var notices: [DomainAgentSessionLinkRevocationNotice] = []
        for endpoint in affected {
            notices += await authority.invalidate(endpoint: endpoint, reason: reason)
            await retireLocalInput(for: [endpoint])
            knownObserverEndpoints.remove(endpoint)
            knownTargetEndpoints.remove(endpoint)
            removeChain(forTargetSession: endpoint.sessionID, matching: endpoint)
        }
        await reconcile(after: notices, capturedBookkeeping: capturedBookkeeping)
        noteLifecycleEnded(sessionIDs: Set(affected.map(\.sessionID)))
    }

    /// Lazy revalidation entry point for callers outside a refresh pass (workspace switches, window
    /// lifecycle, tests).
    func revalidateLiveEndpoints() async {
        await requestProjectionRefresh()
    }

    /// Membership used to refresh full topology, which also settled disappeared grants/input
    /// owners. Retain that lifecycle fence without discovering or projecting unrelated chats.
    private func sweepKnownEndpointsForMembershipRefresh() async {
        guard let host else { return }
        let endpoints = knownObserverEndpoints.union(knownTargetEndpoints).union(localInputGenerations.keys)
        let live = endpoints.compactMap { host.agentSessionLinkCandidate(for: $0, includeLocation: false) }
        await sweepStaleEndpoints(liveCandidates: live)
    }

    /// Revokes every known endpoint incarnation that is no longer live.
    ///
    /// Runs inline inside a refresh pass and therefore must never call `requestProjectionRefresh`:
    /// the invalidations it performs publish authority events that schedule the next pass on their
    /// own. Everything *else* the revocation follow-through does still has to happen here — in
    /// particular advertisement invalidation, which used to reach these observers only through the
    /// lossy change feed, on exactly the lifecycle path that exists to repair stale state.
    private func sweepStaleEndpoints(liveCandidates: [AgentSessionLinkEndpointCandidate]) async {
        guard !knownObserverEndpoints.isEmpty || !knownTargetEndpoints.isEmpty || !localInputGenerations.isEmpty else { return }
        let live = Set(liveCandidates.map(\.domainEndpoint))
        let capturedBookkeeping = bookkeepingByReference
        var notices: [DomainAgentSessionLinkRevocationNotice] = []

        for endpoint in knownObserverEndpoints.subtracting(live) {
            notices += await authority.invalidate(
                endpoint: endpoint,
                reason: .observerEndpointInvalidated
            )
            knownObserverEndpoints.remove(endpoint)
        }
        for endpoint in knownTargetEndpoints.subtracting(live) {
            notices += await authority.invalidate(
                endpoint: endpoint,
                reason: .targetEndpointInvalidated
            )
            knownTargetEndpoints.remove(endpoint)
            // Incarnation-scoped: a stale endpoint E1 must never tear down the chain a newer
            // incarnation E2 installed for the same session UUID.
            removeChain(forTargetSession: endpoint.sessionID, matching: endpoint)
        }

        await retireLocalInput(for: localInputGenerations.keys.filter { !live.contains($0) })
        await reconcile(
            after: notices,
            capturedBookkeeping: capturedBookkeeping,
            refreshingProjections: false
        )
    }

    /// Common follow-through for a set of revocations.
    ///
    /// - Parameter refreshingProjections: `false` only for callers already running inside a
    ///   projection refresh pass. Re-entering the coalescer from there would make the pass wait on
    ///   itself; that pass republishes the affected endpoints as soon as the sweep returns.
    private func reconcile(
        after notices: [DomainAgentSessionLinkRevocationNotice],
        capturedBookkeeping: [DomainAgentSessionLinkReference: ReferenceBookkeeping],
        refreshingProjections: Bool = true,
        settlesDurableIntent: Bool = true
    ) async {
        for notice in notices {
            let reference = DomainAgentSessionLinkReference(
                linkID: notice.linkID,
                generation: notice.generation
            )
            // Seen state is generation-qualified: a fresh re-add of the same pair baselines against
            // current activity instead of inheriting an acknowledgement made under removed authority.
            monitorSeenByReference.removeValue(forKey: reference)
            AgentSessionLinkExecutionRuntime.cancelRunStartedByRevokedLink(notice)
            // The exact grant already ended. A saved relationship's history ends only when
            // its token-qualified retirement succeeds.
            let hasDurableIntent = capturedBookkeeping[reference]?.token != nil
            let preservesActivity = hasDurableIntent || !settlesDurableIntent || isFrozenForTermination
                || Self.durableIntentPolicy(for: notice.reason) == .preserveIntent
            activityRecorder?.retire(
                .init(
                    id: notice.linkID,
                    generation: notice.generation,
                    observer: notice.observerSessionID,
                    target: notice.targetSessionID
                ),
                removingHistory: !preservesActivity
            )
            // Retire only the disclosure lease before durable settlement can suspend. A proof
            // completed just before this known revocation must not survive its disk-write hop.
            if let observer = notice.observerEndpoint {
                passiveNoticesByObserver[observer]?.localInputFrontiers.removeValue(forKey: reference)
            }
        }
        // Generation-qualified for the same reason, and released before anything republishes: a
        // queued message must never outlive the exact grant that admitted it.
        releasePendingSends(after: notices)
        var touched = Set(notices.map(\.targetSessionID))
        touched.formUnion(notices.map(\.observerSessionID))
        // Runs before the projection work so a revoked link's saved row is already gone by the time
        // the surviving endpoint repaints. Authority was revoked before this call, so a disk failure
        // here can only affect what comes back next launch, never what is operable now.
        if settlesDurableIntent {
            await settleDurableIntent(after: notices, capturedBookkeeping: capturedBookkeeping)
        }
        await reconcile(afterTargetSessions: Set(notices.map(\.targetSessionID)))
        await pruneKnownEndpoints(sessionIDs: touched)
        if refreshingProjections {
            await sweepKnownEndpointsForMembershipRefresh()
            await requestProjectionRefresh(.sessions(touched))
        }
        // Every revocation path — manual Stop, lifecycle invalidation, stale-endpoint sweep — funnels
        // through here, so this is the one place that covers losing a link the way the add path covers
        // gaining one.
        for observerSessionID in Set(notices.map(\.observerSessionID)) {
            await invalidateToolAdvertisement(forObserverSession: observerSessionID)
        }
        for targetEndpoint in Set(notices.compactMap(\.targetEndpoint)) {
            let remainsLinked = await authority.hasActiveLink(endpoint: targetEndpoint)
            guard !remainsLinked else { continue }
            await toolAdvertisementInvalidator(targetEndpoint.sessionID)
        }
    }

    private func reconcile(afterTargetSessions sessionIDs: Set<UUID>) async {
        for targetSessionID in sessionIDs {
            await reconcileObservation(forTargetSession: targetSessionID)
        }
    }

    /// Drops endpoint incarnations that no longer back any link.
    ///
    /// Without this, a revoked incarnation E1 stays in the known sets forever; a later sweep would
    /// still see it as "not live" and invalidate it, and — before the incarnation-scoped teardown
    /// below — would tear down the chain a newer E2 had installed for the same session UUID.
    private func pruneKnownEndpoints(sessionIDs: Set<UUID>) async {
        for sessionID in sessionIDs {
            let outbound = await authority.links(forObserver: sessionID)
            if outbound.isEmpty {
                knownObserverEndpoints = knownObserverEndpoints.filter { $0.sessionID != sessionID }
            }
            let inbound = await authority.links(forTarget: sessionID)
            if inbound.isEmpty {
                knownTargetEndpoints = knownTargetEndpoints.filter { $0.sessionID != sessionID }
            }
        }
    }

    /// Tears the observation down only after the last inbound link for that target is gone.
    private func reconcileObservation(forTargetSession sessionID: UUID) async {
        guard let endpoint = chains[sessionID]?.endpoint else { return }
        let inbound = await authority.links(forTarget: sessionID)
        guard inbound.isEmpty else { return }
        removeChain(forTargetSession: sessionID, matching: endpoint)
    }

    // MARK: - Observation and serial publication

    private func installObservation(
        for candidate: AgentSessionLinkEndpointCandidate,
        initialActivity: Date?,
        initialFrame: TargetPublicationFrame? = nil
    ) {
        guard let host else { return }
        let endpoint = candidate.domainEndpoint
        if let existing = chains[endpoint.sessionID]?.endpoint {
            removeChain(forTargetSession: endpoint.sessionID, matching: existing)
        }
        let chain = TargetPublicationChain(endpoint: endpoint, activityHighWater: initialActivity)
        // The installing seed owns this frame; ignored joining seeds must remain unseeded.
        chain.scheduledFrame = initialFrame
        chains[endpoint.sessionID] = chain
        chain.token = host.agentSessionLinkInstallObservation(for: candidate) { [weak self, weak chain] in
            guard let chain else { return }
            self?.publishTargetSnapshot(endpoint: endpoint, originatingChain: chain)
        }
        guard chain.token != nil else {
            // The endpoint disappeared between activation and observation install. Fail closed.
            chains.removeValue(forKey: endpoint.sessionID)
            lastPublishedSnapshotBySession.removeValue(forKey: endpoint.sessionID)
            Task { [weak self] in
                await self?.invalidate(endpoint: endpoint, reason: .activationSeedFailed)
            }
            return
        }
    }

    /// Removes a chain **only** when it still belongs to `endpoint`.
    ///
    /// `chains` is keyed by session UUID, but a session UUID can be re-bound to a new incarnation
    /// while a stale incarnation is still queued for cleanup. An unqualified removal would silently
    /// stop publishing for the live incarnation.
    private func removeChain(
        forTargetSession sessionID: UUID,
        matching endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        guard let chain = chains[sessionID], chain.endpoint == endpoint else { return }
        chains.removeValue(forKey: sessionID)
        lastPublishedSnapshotBySession.removeValue(forKey: sessionID)
        chain.token?.invalidate()
        chain.token = nil
        chain.tail = nil
    }

    private enum CandidateLookup {
        case unqueried
        /// nil is authoritative absence, not permission to rediscover candidates.
        case resolved(AgentSessionLinkEndpointCandidate?)
    }

    /// Builds the sanitized snapshot on MainActor, allocates its source publication sequence
    /// synchronously, then appends the publish to this target's retained serial chain.
    ///
    /// Sequence allocation happens before the actor hop, so ordering is decided by MainActor order
    /// rather than by task scheduling; the authority's high-water rule is the second line of defence.
    private func publishTargetSnapshot(forTargetSession sessionID: UUID) {
        guard let chain = chains[sessionID] else { return }
        publishTargetSnapshot(endpoint: chain.endpoint, originatingChain: chain)
    }

    private func publishTargetSnapshot(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        originatingChain chain: TargetPublicationChain,
        lookup: CandidateLookup = .unqueried
    ) {
        let sessionID = endpoint.sessionID
        // Ownership precedes lookup, sampling, sequence allocation AND cleanup. Endpoint equality
        // alone cannot distinguish reinstalling an observation on the same exact incarnation.
        guard !isFrozenForTermination, chains[sessionID] === chain,
              chain.endpoint == endpoint, let host else { return }
        let current: AgentSessionLinkEndpointCandidate? = switch lookup {
        case .unqueried:
            host.agentSessionLinkCandidate(for: endpoint, includeLocation: false)
        case let .resolved(candidate):
            candidate
        }
        guard let candidate = current, candidate.domainEndpoint == endpoint else {
            removeChain(forTargetSession: sessionID, matching: endpoint)
            Task { [weak self] in
                await self?.invalidate(endpoint: endpoint, reason: .targetIdentityDrift)
            }
            return
        }

        let snapshot = host.agentSessionLinkObservationSnapshot(for: candidate)
        observeActivity(snapshot.lastActivityAt, for: endpoint)
        let facts = host.agentSessionLinkRunFacts(for: candidate, capturedStatus: snapshot.status)
        // An initial unknown pair adds no proof to an already seeded public snapshot. Preserve the
        // upstream no-op behavior of unrelated/default-unknown hosts and temporarily unreadable tabs.
        if chain.scheduledFrame == nil, facts == nil, lastPublishedSnapshotBySession[sessionID] == snapshot { return }
        // Deduplicate the pair. Private settlement advancement is not public activity/readiness.
        guard chain.scheduledFrame?.snapshot != snapshot || chain.scheduledFrame?.runFacts != facts else { return }
        let previousSnapshot = lastPublishedSnapshotBySession[sessionID]
        let publicChanged = previousSnapshot?.hasSamePublishedState(as: snapshot) != true
        lastPublishedSnapshotBySession[sessionID] = snapshot
        let readOnlyBlocker = AgentSessionLinkDeliveryReadiness.BlockReason.targetSubscriptionReadOnly.rawValue
        let becameReadOnly = snapshot.board.sendBlockers.contains(readOnlyBlocker)
            && previousSnapshot?.board.sendBlockers.contains(readOnlyBlocker) != true
        if publicChanged, snapshot.idleForSend || becameReadOnly {
            notePendingSendReadiness(forTargetSession: sessionID)
        }
        let sequence = allocateSourcePublicationSequence(for: sessionID)
        let frame = TargetPublicationFrame(endpoint: endpoint, sourceSequence: sequence, snapshot: snapshot, runFacts: facts)
        chain.scheduledFrame = frame
        let previous = chain.tail
        chain.tail = Task { [weak self, weak chain, weak host, authority] in
            await previous?.value
            let result = await authority.publishTargetSnapshot(
                endpoint: endpoint, snapshot: snapshot, sourcePublicationSequence: sequence, runFacts: facts
            )
            #if DEBUG
                await self?.test_afterTargetPublicationAcceptance?(sequence)
            #endif
            guard let self, let chain, let host, self.host === host,
                  !isFrozenForTermination, chains[sessionID] === chain,
                  chain.endpoint == endpoint, chain.scheduledFrame?.sourceSequence == sequence
            else { return }
            switch result {
            case .accepted:
                // The existing change feed owns the single public-change refresh.
                return
            case .unchanged:
                // Every deduplicated, owner-current unchanged completion must deliver, even nil.
                // A superseded completion need not have populated any private bridge cache.
                break
            default: return
            }
            // Private run facts and census availability lack an authority event. Reuse the existing directional
            // inbound query and coalescer. Its inherited O(links) scans are measured, not optimized.
            #if DEBUG
                let fanoutStart = test_onFactsFanout.map { _ in ContinuousClock.now }
                defer {
                    if let fanoutStart { test_onFactsFanout?(fanoutStart.duration(to: .now)) }
                }
            #endif
            let observers = await authority.links(forTarget: sessionID).items.map(\.observerSessionID)
            guard chains[sessionID] === chain, chain.scheduledFrame?.sourceSequence == sequence,
                  chain.endpoint == endpoint, self.host === host,
                  !isFrozenForTermination else { return }
            // Readiness and status are already committed. UI and prompt projections may
            // converge independently of the next target publication and of wait callers.
            _ = enqueueProjectionRefresh(.sessions(Set(observers)))
        }
    }

    private func allocateSourcePublicationSequence(for sessionID: UUID) -> UInt64 {
        let next = (nextSourcePublicationSequenceBySession[sessionID] ?? 0) &+ 1
        nextSourcePublicationSequenceBySession[sessionID] = next
        return next
    }

    // MARK: - Projections

    /// Coalesces refreshes so a burst of authority events produces one projection pass.
    ///
    /// Scopes merge rather than overwrite: a status-only refresh queued behind a membership change
    /// must not narrow that pending full rebuild.
    private func requestProjectionRefresh(_ scope: ProjectionRefreshScope = .full) async {
        await enqueueProjectionRefresh(scope).value
    }

    private func enqueueProjectionRefresh(_ scope: ProjectionRefreshScope) -> Task<Void, Never> {
        pendingRefreshScope = pendingRefreshScope?.merged(with: scope) ?? scope
        if let refreshTask { return refreshTask }
        let task = Task { [weak self] in
            guard let self else { return }
            while let scope = pendingRefreshScope {
                pendingRefreshScope = nil
                await performProjectionRefresh(scope)
            }
            refreshTask = nil
        }
        refreshTask = task
        return task
    }

    private func performProjectionRefresh(_ scope: ProjectionRefreshScope) async {
        guard !isFrozenForTermination, let host else { return }
        var fullCandidates: [AgentSessionLinkEndpointCandidate] = []
        if scope.isFull {
            await sweepStaleEndpoints(liveCandidates: host.agentSessionLinkCandidates(includeLocation: false))
            guard !isFrozenForTermination, self.host === host else { return }
            fullCandidates = host.agentSessionLinkCandidates(includeLocation: false)
        }
        let previousCatalog = menuCatalog
        let previousKeys = previousCatalog?.endpoints ?? []
        let retained = previousKeys.union(projectedEndpoints).union(passiveNoticesByObserver.keys)
        let snapshot = await authority.presentationSnapshot(additionalEndpoints: retained)
        #if DEBUG
            await test_afterPresentationSnapshot?()
        #endif
        guard !isFrozenForTermination, self.host === host,
              snapshot.authorityRevision >= (menuCatalog?.authorityRevision ?? 0)
        else { return }
        // Equal revisions are intentionally installable: dismissal changes notices, not revision.
        // No other lane installs, so equal-revision snapshots follow transaction order.
        let availabilityChanged = menuCatalog == nil
            || menuCatalog?.activeOutboundObserverEndpoints != snapshot.activeOutboundObserverEndpoints
        // Notice eviction/dismissal can change an owner that still has links and is outside scope.
        // Compare actual old/new inputs, not only key removal or authority revisions.
        let changedNoticeOwners = previousKeys.union(snapshot.endpoints).filter {
            (previousCatalog?.inputs[$0]?.notices ?? []) != (snapshot.inputs[$0]?.notices ?? [])
        }
        menuCatalog = snapshot
        let removed = previousKeys.subtracting(snapshot.endpoints)
        var endpoints: Set<DomainAgentSessionLinkEndpointIdentity> = switch scope {
        case .full:
            snapshot.endpoints.union(retained)
        case let .sessions(sessionIDs):
            snapshot.endpoints.union(retained).filter { sessionIDs.contains($0.sessionID) }
        }
        endpoints.formUnion(removed)
        endpoints.formUnion(changedNoticeOwners)
        endpoints.formUnion(Set(passiveNoticesByObserver.keys).subtracting(snapshot.endpoints))
        var fullMap: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate] = [:]
        if scope.isFull {
            // Discovery proves topology without resolving N execution locations. Only exact peers
            // recorded by this authority snapshot contribute display fields to linked/notice rows.
            var peers: Set<DomainAgentSessionLinkEndpointIdentity> = []
            for inputs in snapshot.inputs.values {
                peers.formUnion(inputs.outboundTargetEndpoints.values)
                peers.formUnion(inputs.inboundObserverEndpoints.values)
                for notice in inputs.notices {
                    if let observer = notice.observerEndpoint { peers.insert(observer) }
                    if let target = notice.targetEndpoint { peers.insert(target) }
                }
            }
            for peer in peers {
                if let current = host.agentSessionLinkCandidate(for: peer, includeLocation: true) {
                    fullMap[peer] = current
                }
            }
        }
        for endpoint in endpoints {
            guard !isFrozenForTermination, self.host === host else { return }
            // Re-read exact ownership after the authority hop; a displaced endpoint cannot clear
            // or label its successor. UI empty defaults never enter this publication path.
            guard let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: true),
                  let inputs = snapshot.inputs[endpoint]
            else {
                projectedEndpoints.remove(endpoint)
                continue
            }
            let projection = await makeProjection(
                for: candidate,
                inputs: inputs,
                candidatesByEndpoint: scope.isFull ? fullMap : presentationCandidates(for: endpoint, inputs: inputs)
            )
            guard !isFrozenForTermination, self.host === host else { return }
            // An obsolete observer pair cannot discard the other observers in this scoped pass.
            guard let projection else { continue }
            guard host.agentSessionLinkCandidate(for: endpoint, includeLocation: false) != nil else { continue }
            host.agentSessionLinkPublishProjection(projection.props, to: endpoint)
            // Membership holds and inventory revisions remain the publication fence.
            host.agentSessionLinkPublishPromptInventory(projection.promptInventory, to: endpoint)
            if let passiveNotices = projection.passiveNotices {
                host.agentSessionLinkPublishPassiveStatusNotices(passiveNotices, to: endpoint)
            }
            if snapshot.endpoints.contains(endpoint) {
                projectedEndpoints.insert(endpoint)
            } else {
                projectedEndpoints.remove(endpoint)
            }
        }
        if availabilityChanged { notifyCandidateAvailabilityChanged() }
        // A missing observer cannot reconcile its last-link projection. Retire that exact queue
        // even during sparse refreshes, looking up only existing reducer owners through the host index.
        let livePassiveOwners = Set(passiveNoticesByObserver.keys.filter {
            host.agentSessionLinkCandidate(for: $0, includeLocation: false) != nil
        })
        prunePassiveNotices(liveEndpoints: livePassiveOwners)
        if scope.isFull {
            let live = Set(fullCandidates.map(\.domainEndpoint))
            projectedEndpoints.formIntersection(live)
            await reconcilePendingSends()
        }
    }

    private func invalidateMenuCatalog() {
        guard menuCatalog != nil else { return }
        menuCatalog = nil
        sidebarObserverIndex = nil
        notifyCandidateAvailabilityChanged()
    }

    /// Payload-free shared availability invalidation, always after catalog storage. It is not a
    /// status event and never runs for ordinary target snapshots.
    private func notifyCandidateAvailabilityChanged() {
        // Invalidate synchronously even when the repaint notification is already coalesced.
        // Hydration, rebind, role and MCP eligibility can change without an authority revision.
        sidebarObserverIndex = nil
        guard !candidateAvailabilityNotificationPending, !isFrozenForTermination else { return }
        candidateAvailabilityNotificationPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            candidateAvailabilityNotificationPending = false
            guard !isFrozenForTermination else { return }
            NotificationCenter.default.post(name: .agentSessionLinkCandidatesDidChange, object: nil)
        }
    }

    /// UI-only empty inputs require a coherent catalog and fresh exact ownership. They are never
    /// published as agent inventories or consumed by authorization.
    private func menuInputs(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> DomainAgentSessionLinkEndpointProjectionInputs? {
        #if DEBUG
            guard !test_menuCatalogUnavailable else { return nil }
        #endif
        guard !isFrozenForTermination, let catalog = menuCatalog,
              host?.agentSessionLinkCandidate(for: endpoint, includeLocation: false) != nil
        else { return nil }
        if catalog.endpoints.contains(endpoint) { return catalog.inputs[endpoint] }
        return DomainAgentSessionLinkEndpointProjectionInputs(
            outbound: DomainAgentSessionLinkInventory(sessionID: endpoint.sessionID, linkSetRevision: 0, authorityRevision: catalog.authorityRevision, items: []),
            inbound: DomainAgentSessionLinkInventory(sessionID: endpoint.sessionID, linkSetRevision: 0, authorityRevision: catalog.authorityRevision, items: []),
            outboundTargetEndpoints: [:], inboundObserverEndpoints: [:],
            activeOutboundObserverEndpoints: catalog.activeOutboundObserverEndpoints, notices: []
        )
    }

    /// Fresh single-row choice construction at a menu tracking boundary, never during row rendering.
    func sidebarOversightMenu(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSidebarOversightMenuProps? {
        guard let host, let inputs = menuInputs(for: endpoint),
              let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: true)
        else { return nil }
        let candidates = host.agentSessionLinkCandidates()
        let creatorID = host.agentSessionLinkLaneProvenance(for: endpoint)
        let creatorFallback = creatorID.flatMap { id -> String? in
            // The unchanged builder resolves live names itself. Fallback only for a known,
            // non-live creator, exactly as the former eager projection did.
            if candidates.contains(where: { $0.sessionID == id }) { return nil }
            return creatorNames.snapshot[id] ?? host.agentSessionLinkLaneCreatorLabel(for: endpoint)
        }
        return AgentSidebarOversightMenuProjection.make(
            target: candidate, inputs: inputs, candidates: candidates,
            createdByLabel: creatorFallback, creatorSessionID: creatorID
        )
    }

    private func sidebarObservers(in catalog: DomainAgentSessionLinkPresentationSnapshot) -> SidebarObserverIndex {
        if let index = sidebarObserverIndex, index.authorityRevision == catalog.authorityRevision {
            return index
        }
        var eligibleEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
        var eligibleCountBySession: [UUID: Int] = [:]
        if let host {
            for endpoint in catalog.activeOutboundObserverEndpoints {
                guard let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false),
                      AgentSessionLinkEndpointEligibility.addDisabledReason(candidate.eligibilityInput, roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring) == nil
                else { continue }
                eligibleEndpoints.insert(endpoint)
                eligibleCountBySession[endpoint.sessionID, default: 0] += 1
            }
        }
        let index = SidebarObserverIndex(
            authorityRevision: catalog.authorityRevision,
            eligibleEndpoints: eligibleEndpoints,
            eligibleCountBySession: eligibleCountBySession
        )
        sidebarObserverIndex = index
        return index
    }

    /// Closed-row summary: O(exact linked peers), with the observer census built once per revision.
    /// Candidate-local invalidation also retires the census; actions still resolve live candidates.
    func sidebarOversightSummary(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSidebarOversightSummary? {
        guard let host, let inputs = menuInputs(for: endpoint),
              let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false)
        else { return nil }
        let linked = Set(inputs.inboundObserverEndpoints.values)
        let targetReason = AgentSessionLinkEndpointEligibility.targetResolveFailure(for: candidate)?.uiMessage
        var available = 0
        if targetReason == nil, let catalog = menuCatalog {
            let observers = sidebarObservers(in: catalog)
            available = observers.eligibleEndpoints.count - observers.eligibleCountBySession[endpoint.sessionID, default: 0]
            for peer in linked where peer.sessionID != endpoint.sessionID && observers.eligibleEndpoints.contains(peer) {
                available -= 1
            }
        }
        let creatorID = host.agentSessionLinkLaneProvenance(for: endpoint)
        let peerIDs = Set(inputs.inbound.items.map(\.observerSessionID)).union(inputs.outbound.items.map(\.targetSessionID)).union(creatorID.map { [$0] } ?? [])
        let peers = host.agentSessionLinkCandidates(forSessionIDs: peerIDs, includeLocation: false).compactMapValues { $0.first }
        func name(_ exact: DomainAgentSessionLinkEndpointIdentity?, id: UUID, fallback: String?) -> String {
            exact.flatMap { host.agentSessionLinkCandidate(for: $0, includeLocation: false)?.resolvedDisplayName }
                ?? peers[id]?.resolvedDisplayName ?? fallback ?? AgentMonitorSessionIDFormatter.short(id)
        }
        return AgentSidebarOversightSummary(
            linkedObserverCount: linked.count, availableObserverCount: available,
            inboundObserverNames: inputs.inbound.items.map { name(inputs.inboundObserverEndpoints[$0.linkID], id: $0.observerSessionID, fallback: $0.displayName) },
            inboundObserverSessionIDs: inputs.inbound.items.map(\.observerSessionID),
            outboundTargetNames: inputs.outbound.items.map { name(inputs.outboundTargetEndpoints[$0.linkID], id: $0.targetSessionID, fallback: $0.displayName) },
            createdByLabel: creatorID.flatMap { peers[$0]?.resolvedDisplayName ?? creatorNames.snapshot[$0] ?? host.agentSessionLinkLaneCreatorLabel(for: endpoint) },
            creatorSessionID: creatorID,
            targetIneligibleReason: targetReason,
            observerIneligibleReason: AgentSessionLinkEndpointEligibility.addDisabledReason(candidate.eligibilityInput, roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring)
        )
    }

    /// One endpoint's refreshed projections: the Oversee rows the user sees and the inventory the
    /// observing agent may be told about. Built together from one authority read so the two can never
    /// be sourced from different membership snapshots.
    private struct EndpointProjection {
        let props: AgentMonitorPillProps
        let promptInventory: AgentSessionLinkPromptInventory
        /// Present for every observer that currently holds — or has just stopped holding — a
        /// collectable direct outbound link.
        let passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot?
    }

    private func makeProjection(
        for candidate: AgentSessionLinkEndpointCandidate,
        inputs: DomainAgentSessionLinkEndpointProjectionInputs,
        candidatesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate]
    ) async -> EndpointProjection? {
        guard !isFrozenForTermination, let host else { return nil }
        guard let monitor = await makeMonitorProjection(
            for: candidate, inputs: inputs, candidatesByEndpoint: candidatesByEndpoint,
            collectsStatusSamples: true
        ) else { return nil }
        #if DEBUG
            await test_afterMonitorProjection?()
        #endif
        guard !isFrozenForTermination, self.host === host,
              monitor.sampleOwners.allSatisfy({
                  chains[$0.endpoint.sessionID] === $0.chain
                      && ($0.chain != nil || passiveNoticesByObserver[candidate.domainEndpoint] == nil)
              }) else { return nil }
        #if DEBUG
            for sample in monitor.statusSamples {
                test_onPassiveSample?(sample)
            }
        #endif
        // Reconciled here rather than inside the row builder, because this is the only pass that is
        // authoritative about membership *and* status at once.
        // One post-await snapshot serves both eligibility and app-wide UUID uniqueness. Empty,
        // unrelated chats need neither. Do not share this freshness-sensitive snapshot across hops.
        let needsFreshCandidates = passiveNoticesByObserver[candidate.domainEndpoint] != nil
            || !monitor.statusSamples.isEmpty || !inputs.outbound.items.isEmpty
        let freshCandidates = needsFreshCandidates ? host.agentSessionLinkCandidates(
            forSessionIDs: Set(inputs.outbound.items.map(\.targetSessionID)), includeLocation: false
        ).values.flatMap(\.self) : []
        let currentCandidate = needsFreshCandidates
            ? host.agentSessionLinkCandidate(for: candidate.domainEndpoint, includeLocation: false) : nil
        scheduleReadOnlyApprovals(observer: candidate.domainEndpoint, targetIDs: inputs.outbound.items.map(\.targetSessionID))
        let passiveNotices = reconcilePassiveNotices(
            for: candidate,
            samples: monitor.statusSamples,
            linkSetRevision: inputs.outbound.linkSetRevision,
            currentCandidate: currentCandidate,
            localInputSources: inputs.outbound.items.compactMap { item in
                guard item.capabilities.contains(.read),
                      let target = inputs.outboundTargetEndpoints[item.linkID] else { return nil }
                return AgentSessionLinkPassiveStatusNotices.LocalInputSource(
                    reference: .init(linkID: item.linkID, generation: item.generation), target: target,
                    snapshot: host.agentSessionLinkLocalInputSnapshot(for: target, includeRecords: false)
                )
            }
        )
        return EndpointProjection(
            props: monitor.props,
            // Built from the authority inventory, not from the UI rows: those substitute a live
            // candidate's name and status when the grant carries none, and neither substitution may
            // leak into agent-facing prompt text.
            promptInventory: laneAnnotatedPromptInventory(inputs.outbound, freshCandidates: freshCandidates),
            passiveNotices: passiveNotices
        )
    }

    /// Only authority-recorded exact peers can contribute to these linked rows/inbound choices.
    private func presentationCandidates(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        inputs: DomainAgentSessionLinkEndpointProjectionInputs
    ) -> [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate] {
        var endpoints: Set<DomainAgentSessionLinkEndpointIdentity> = [endpoint]
        endpoints.formUnion(inputs.outboundTargetEndpoints.values)
        endpoints.formUnion(inputs.inboundObserverEndpoints.values)
        for notice in inputs.notices {
            if let observer = notice.observerEndpoint {
                endpoints.insert(observer)
            }
            if let target = notice.targetEndpoint {
                endpoints.insert(target)
            }
        }
        // Fork linked summaries retain app-wide UUID name fallback, including a moved incarnation.
        // This bounded census does not build the complete outbound menu choices.
        var sessionIDs = Set(endpoints.map(\.sessionID))
        if let creator = host?.agentSessionLinkLaneProvenance(for: endpoint) { sessionIDs.insert(creator) }
        let candidates = host?.agentSessionLinkCandidates(forSessionIDs: sessionIDs, includeLocation: true).values.flatMap(\.self) ?? []
        return Dictionary(candidates.map { ($0.domainEndpoint, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Annotate only uniquely resolved live targets; an ambiguous session UUID grants no provenance.
    func laneAnnotatedPromptInventory(
        _ inventory: DomainAgentSessionLinkInventory
    ) -> AgentSessionLinkPromptInventory {
        guard !inventory.items.isEmpty else { return AgentSessionLinkPromptInventory(inventory) }
        return laneAnnotatedPromptInventory(inventory, freshCandidates: host?.agentSessionLinkCandidates(
            forSessionIDs: Set(inventory.items.map(\.targetSessionID)), includeLocation: false
        ).values.flatMap(\.self) ?? [])
    }

    /// Called synchronously with a snapshot read after this endpoint's final authority hop.
    private func laneAnnotatedPromptInventory(
        _ inventory: DomainAgentSessionLinkInventory,
        freshCandidates: [AgentSessionLinkEndpointCandidate]
    ) -> AgentSessionLinkPromptInventory {
        guard !inventory.items.isEmpty else { return AgentSessionLinkPromptInventory(inventory) }
        let bySessionID = Dictionary(grouping: freshCandidates, by: \.sessionID)
        return AgentSessionLinkPromptInventory(inventory) { targetID in
            guard let matches = bySessionID[targetID], matches.count == 1 else { return false }
            return host?.agentSessionLinkLaneProvenance(for: matches[0].domainEndpoint)
                == inventory.sessionID
        }
    }

    /// One endpoint's Oversee rows plus the passive status samples those same rows were built from.
    private struct MonitorProjection {
        let props: AgentMonitorPillProps
        /// Consumed only by the authoritative pass. Presentation-only projection refreshes discard
        /// these samples, so location, Seen, settings, sidebar-menu, and observer-role repaints cannot
        /// narrate a transition, queue passive work, or trigger Auto-wake.
        let statusSamples: [AgentSessionLinkPassiveStatusNotices.Sample]
        /// Initial baselining may precede chain installation; retain absence as an owner witness too.
        /// Neither a second snapshot/facts source nor permission to rebaseline established debt.
        let sampleOwners: [(endpoint: DomainAgentSessionLinkEndpointIdentity, chain: TargetPublicationChain?)]
    }

    /// The Oversee rows for one endpoint, and nothing else.
    ///
    /// Deliberately separate from `makeProjection`: presentation-only refreshes publish this value
    /// alone, and factoring it out is what makes location, Seen, settings, sidebar-menu, and
    /// observer-role repaints incapable of emitting prompt inventory or reconciling passive work.
    private func makeMonitorProjection(
        for candidate: AgentSessionLinkEndpointCandidate,
        inputs: DomainAgentSessionLinkEndpointProjectionInputs,
        candidatesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate],
        collectsStatusSamples: Bool = false
    ) async -> MonitorProjection? {
        let sessionID = candidate.sessionID
        let endpoint = candidate.domainEndpoint
        // Display names resolve app-wide by session ID: a linked peer whose exact endpoint
        // incarnation moved (rebind or another window) still names itself, and the compact ID
        // only shows for a truly unknown session.
        let peerIDs = Set(inputs.outbound.items.map(\.targetSessionID)).union(inputs.inbound.items.map(\.observerSessionID))
        let candidatesBySessionID = host?.agentSessionLinkCandidates(forSessionIDs: peerIDs, includeLocation: true).compactMapValues { $0.first } ?? [:]

        var outbound: [AgentMonitorPillProps.Outbound] = []
        var statusSamples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        var sampleOwners: [(endpoint: DomainAgentSessionLinkEndpointIdentity, chain: TargetPublicationChain?)] = []
        for item in inputs.outbound.items {
            // The grant's own target incarnation, not "some live session with that UUID".
            guard let targetEndpoint = inputs.outboundTargetEndpoints[item.linkID] else {
                assertionFailure("Active outbound oversight link is missing its exact target endpoint.")
                continue
            }
            let target = candidatesByEndpoint[targetEndpoint]
            let presentation = targetPresentation(for: target, exactEndpoint: targetEndpoint)
            let reference = DomainAgentSessionLinkReference(
                linkID: item.linkID,
                generation: item.generation
            )
            let hasUnreadActivity = monitorHasUnreadActivity(
                for: reference,
                observerEndpoint: endpoint,
                targetEndpoint: targetEndpoint,
                currentActivity: presentation.lastActivityAt
            )
            let targetRoute = AgentSessionDeepLinkRoute(
                windowID: targetEndpoint.windowID,
                workspaceID: targetEndpoint.workspaceID,
                tabID: targetEndpoint.tabID,
                sessionID: targetEndpoint.sessionID
            )
            if collectsStatusSamples {
                // Readiness and preview come from the agent-facing observation snapshot, never from
                // the row presentation below: the row substitutes a live candidate's name when the
                // grant carries none and knows nothing about send readiness, and neither substitution
                // may reach a queued notice. Materializing the redacted preview is why this runs only
                // on the authoritative pass, never on a location, Seen, settings, sidebar-menu, or
                // observer-role repaint.
                guard let capturedHost = host else { return nil }
                let capturedChain = chains[targetEndpoint.sessionID]
                // Authority activation precedes local observation installation. The first baseline
                // can use that exact atomic pair, but established debt still requires its live owner.
                guard capturedChain?.endpoint == targetEndpoint
                    || (capturedChain == nil && passiveNoticesByObserver[endpoint] == nil) else { return nil }
                #if DEBUG
                    await test_beforePassiveObservationSnapshot?(targetEndpoint)
                #endif
                let envelope = await authority.observationSnapshot(forTargetEndpoint: targetEndpoint)
                #if DEBUG
                    await test_afterPassiveObservationSnapshot?(targetEndpoint)
                #endif
                // Obsolete ownership rejects the WHOLE observation, not just its facts. Same-owner
                // accepted samples remain valid point-in-time pairs while a newer refresh is queued.
                guard let envelope, envelope.endpoint == targetEndpoint,
                      chains[targetEndpoint.sessionID] === capturedChain,
                      capturedChain != nil || passiveNoticesByObserver[endpoint] == nil,
                      host === capturedHost, !isFrozenForTermination else { return nil }
                let observation = envelope.snapshot
                sampleOwners.append((targetEndpoint, capturedChain))

                statusSamples.append(AgentSessionLinkPassiveStatusNotices.Sample(
                    reference: reference,
                    targetEndpoint: targetEndpoint,
                    targetSessionID: item.targetSessionID,
                    // The grant's own name, never the live candidate substitute the row below uses:
                    // a queued notice is agent-facing, exactly like the prompt inventory.
                    displayName: item.displayName,
                    status: AgentSessionLinkPassiveStatusNotices.Status(observation.status),
                    idleForSend: observation.idleForSend,
                    idleSince: observation.idleSince,
                    waitingOn: observation.waitingOn,
                    latestVisibleAssistantPreview: observation.latestVisibleAssistantPreview,
                    runFacts: envelope.runFacts,
                    managedMetadata: item.capabilities.contains(.manage) ? .init(observation) : nil,
                    hasPendingInteraction: observation.hasPendingInteraction
                ))
            }
            outbound.append(AgentMonitorPillProps.Outbound(
                linkID: item.linkID,
                generation: item.generation,
                targetSessionID: item.targetSessionID,
                targetEndpoint: targetEndpoint,
                linkCreatedAt: item.createdAt,
                displayName: item.displayName ?? target?.resolvedDisplayName
                    ?? candidatesBySessionID[item.targetSessionID]?.resolvedDisplayName
                    ?? AgentMonitorSessionIDFormatter.short(item.targetSessionID),
                providerDisplayName: target?.providerDisplayName,
                locationLabel: target?.locationLabel,
                status: presentation.status,
                lastActivityAt: presentation.lastActivityAt,
                hasUnreadActivity: hasUnreadActivity,
                targetRoute: targetRoute
            ))
        }

        let inbound: [AgentMonitorPillProps.Inbound] = inputs.inbound.items.compactMap { item -> AgentMonitorPillProps.Inbound? in
            guard let observerEndpoint = inputs.inboundObserverEndpoints[item.linkID] else {
                assertionFailure("Active inbound oversight link is missing its exact observer endpoint.")
                return nil
            }
            let observer = candidatesByEndpoint[observerEndpoint]
            return AgentMonitorPillProps.Inbound(
                linkID: item.linkID,
                generation: item.generation,
                observerSessionID: item.observerSessionID,
                observerEndpoint: observerEndpoint,
                linkCreatedAt: item.createdAt,
                displayName: observer?.resolvedDisplayName
                    ?? candidatesBySessionID[item.observerSessionID]?.resolvedDisplayName
                    ?? AgentMonitorSessionIDFormatter.short(item.observerSessionID),
                // UI only, exactly as on the outbound rows: the observing session's window is what
                // the user needs to identify here, and it never reaches an agent-facing payload.
                //
                // Deliberately no location. Nothing observes an *observer's* session, so no
                // observer-side change schedules a refresh of this projection, and an execution-location
                // change neither drifts the endpoint identity nor feeds the oversight change channel.
                // A location rendered here would freeze. Provider survives that because it is locked
                // at first send, not because anything refreshes it.
                providerDisplayName: observer?.providerDisplayName
            )
        }

        var props = AgentMonitorPillProps(
            sessionID: sessionID,
            endpoint: endpoint,
            outbound: outbound,
            inbound: inbound,
            recentNotices: inputs.notices.map { notice in
                AgentMonitorPillProps.Notice(
                    linkID: notice.linkID,
                    generation: notice.generation,
                    message: AgentMonitorNoticeFormatter.message(
                        for: notice,
                        endpointSessionID: sessionID,
                        // Resolved from the incarnations the revoked grant actually joined, which
                        // the notice carries: the grant record is gone, and a session-UUID lookup
                        // could label this ending with a duplicate incarnation's tab name.
                        observerDisplayName: notice.observerEndpoint
                            .flatMap { candidatesByEndpoint[$0] }?.resolvedDisplayName,
                        targetDisplayName: notice.targetEndpoint
                            .flatMap { candidatesByEndpoint[$0] }?.resolvedDisplayName
                    )
                )
            },
            canAddReason: AgentSessionLinkEndpointEligibility.addDisabledReason(
                candidate.eligibilityInput,
                roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
            ),
            // The persisted observer-session setting, read straight from the exact live incarnation.
            // Unlike the queue it schedules against, it is session configuration rather than runtime
            // state, so it renders identically on an authoritative pass and a presentation-only repaint.
            autoWakeOnUpdatesEnabled: host?
                .agentSessionLinkAutoWakeOnUpdatesEnabled(for: candidate) ?? false,
            autoWakeTargetSessionIDs: host?
                .agentSessionLinkAutoWakeTargetSessionIDs(for: candidate) ?? [],
            autoWakeUnavailableReason: Self.autoWakeUnavailableReason(
                for: candidate,
                isFrozenForTermination: isFrozenForTermination
            )
        )
        props.readOnlyAutoApprovalEnabled = readOnlyApprovalTokens[endpoint] != nil
        return MonitorProjection(props: props, statusSamples: statusSamples, sampleOwners: sampleOwners)
    }

    /// Why this exact incarnation cannot take a setting write, or `nil` when it can.
    ///
    /// Deliberately only lifecycle states in which the write itself would fail. Zero links and
    /// temporary prompt-ineligibility are *not* reasons: the setting is session configuration, it is
    /// saved either way, and turning it off has to stay reachable from every state it can be on in.
    private static func autoWakeUnavailableReason(
        for candidate: AgentSessionLinkEndpointCandidate,
        isFrozenForTermination: Bool
    ) -> String? {
        if isFrozenForTermination { return AgentMonitorAutoWakeCopy.missingReason }
        if candidate.isClosing { return AgentMonitorAutoWakeCopy.closingReason }
        if !candidate.hasLoadedPersistedState || candidate.bindingTransitionInProgress {
            return AgentMonitorAutoWakeCopy.loadingReason
        }
        return nil
    }

    private struct MonitorTargetPresentation {
        let status: AgentMonitorLinkStatus
        let lastActivityAt: Date?
    }

    /// Cheap live status plus the monotonic activity high-water for one exact target incarnation.
    private func targetPresentation(
        for candidate: AgentSessionLinkEndpointCandidate?,
        exactEndpoint: DomainAgentSessionLinkEndpointIdentity?
    ) -> MonitorTargetPresentation {
        let chain = exactEndpoint.flatMap { endpoint in
            chains[endpoint.sessionID].flatMap { $0.endpoint == endpoint ? $0 : nil }
        }
        guard let projection = liveStatusProjection(for: candidate) else {
            return MonitorTargetPresentation(
                status: .unavailable,
                lastActivityAt: chain?.activityHighWater
            )
        }
        let highWater = exactEndpoint.map {
            observeActivity(projection.lastActivityAt, for: $0)
        } ?? projection.lastActivityAt
        return MonitorTargetPresentation(
            status: Self.monitorStatus(projection),
            lastActivityAt: highWater
        )
    }

    /// One exact live incarnation's cheap status/activity projection, or `nil` when there is nothing
    /// live to report on.
    private func liveStatusProjection(
        for candidate: AgentSessionLinkEndpointCandidate?
    ) -> AgentSessionLinkStatusProjection? {
        guard let candidate, let host else { return nil }
        return host.agentSessionLinkStatusProjection(for: candidate)
    }

    /// The single mapping from an observed projection to a rendered status.
    ///
    /// Shared by the rows and by the passive samples so a queued notice can never disagree with the
    /// row the user is looking at about what a target is doing.
    private static func monitorStatus(
        _ projection: AgentSessionLinkStatusProjection?
    ) -> AgentMonitorLinkStatus {
        guard let projection else { return .unavailable }
        return AgentMonitorLinkStatus(
            status: projection.status,
            pendingInteraction: projection.pendingInteractionKind
        )
    }

    /// Resolves one generation-qualified unread state while building the authoritative row, and
    /// establishes the baseline the first time this exact reference is rendered.
    ///
    /// Baselining here rather than at Add time is deliberate: the first authoritative row is the
    /// first moment the observer could have seen anything, so activity that predates the grant is
    /// never announced as new. The record is only *advanced* by an explicit acknowledgement — an
    /// unread row that keeps being repainted must stay unread.
    private func monitorHasUnreadActivity(
        for reference: DomainAgentSessionLinkReference,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        currentActivity: Date?
    ) -> Bool {
        guard let record = monitorSeenByReference[reference],
              record.observerEndpoint == observerEndpoint,
              record.targetEndpoint == targetEndpoint
        else {
            // First construction, or an endpoint replacement carrying the same reference: rebaseline
            // against current state rather than inferring a transition across the gap.
            monitorSeenByReference[reference] = MonitorSeenRecord(
                observerEndpoint: observerEndpoint,
                targetEndpoint: targetEndpoint,
                activityWatermark: currentActivity
            )
            return false
        }
        guard let currentActivity else { return false }
        guard let watermark = record.activityWatermark else { return true }
        return currentActivity > watermark
    }

    /// Advances one exact target's monotonic high-water and reconciles every observer against it.
    @discardableResult
    private func observeActivity(
        _ activity: Date?,
        for targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Date? {
        let chain = chains[targetEndpoint.sessionID].flatMap {
            $0.endpoint == targetEndpoint ? $0 : nil
        }
        return chain?.noteActivity(activity) ?? activity
    }

    // MARK: - Presentation-only monitor projection refresh

    /// Repaints the Oversee rows that render one target's execution location, and nothing else.
    ///
    /// Location lives only on observer-side outbound rows, is rebuilt from live window state, and is
    /// absent from every domain observation, prompt inventory, and MCP payload. A worktree, branch,
    /// workspace-name, or global-label edit therefore changes what the user should see while changing
    /// nothing the authority models — no change event is emitted, and the ordinary refresh would
    /// deduplicate the identical location-free snapshot anyway.
    ///
    /// Deliberately *not* an axis on `requestProjectionRefresh`: this path has no authority at all.
    /// It never sweeps, never invalidates or revokes a drifted endpoint, never publishes a target
    /// snapshot or prompt inventory, never invalidates tool advertisement, never advances the change
    /// sequence, and never wakes a waiter. Drift found on either hop is simply skipped and left to
    /// the authoritative paths that own it.
    func requestMonitorLocationRefresh(
        forExactTargetEndpoints endpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) {
        guard !isFrozenForTermination else { return }
        // Only incarnations some observer actually renders: a location change on a session nobody
        // oversees has no row to repaint.
        let queued = endpoints.intersection(knownTargetEndpoints)
        guard !queued.isEmpty else { return }
        #if DEBUG
            restorePerfRecorder.event(
                "oversight.locationRefresh",
                fields: [
                    "scope": "exact",
                    "requested": String(endpoints.count),
                    "queued": String(queued.count)
                ]
            )
        #endif
        requestMonitorProjectionRefresh(forExactTargetEndpoints: queued)
    }

    /// Conservative scan for the label inputs that carry no tab identity.
    ///
    /// A workspace rename or a global worktree label can change many endpoints' labels at once and
    /// names none of them. Scanning the observed targets — optionally narrowed to one workspace — is
    /// bounded by the number of live grants, and equal props deduplicate at the publication boundary.
    func requestMonitorLocationRefreshForObservedTargets(inWorkspace workspaceID: UUID? = nil) {
        let targets = workspaceID.map { id in
            knownTargetEndpoints.filter { $0.workspaceID == id }
        } ?? knownTargetEndpoints
        #if DEBUG
            restorePerfRecorder.event(
                "oversight.locationRefresh",
                fields: [
                    "scope": "global",
                    "observedTargets": String(targets.count),
                    "workspaceScoped": workspaceID == nil ? "0" : "1"
                ]
            )
        #endif
        requestMonitorLocationRefresh(forExactTargetEndpoints: targets)
    }

    /// Resolves the exact observers of each changed target, revalidating the target across its own
    /// authority hop.
    private func resolveMonitorObservers(
        forExactTargetEndpoints targets: Set<DomainAgentSessionLinkEndpointIdentity>
    ) async -> Set<DomainAgentSessionLinkEndpointIdentity> {
        var observers: Set<DomainAgentSessionLinkEndpointIdentity> = []
        for target in targets {
            guard !isFrozenForTermination, monitorProjectionEndpointIsLive(target) else { continue }
            let inputs = await authority.projectionInputs(forEndpoint: target)
            // Re-proved after the hop: the tab may have closed or rebound while suspended, and a
            // superseded incarnation must not drag its former observers into a repaint.
            guard !isFrozenForTermination, monitorProjectionEndpointIsLive(target) else { continue }
            observers.formUnion(inputs.inboundObserverEndpoints.values)
        }
        #if DEBUG
            restorePerfRecorder.event(
                "oversight.locationRefresh",
                fields: [
                    "scope": "drained",
                    "targets": String(targets.count),
                    "observers": String(observers.count)
                ]
            )
        #endif
        return observers
    }

    /// Queues observers already known to need a presentation-only projection repaint.
    private func requestMonitorProjectionRefresh(
        forExactObserverEndpoints endpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) {
        guard !isFrozenForTermination else { return }
        pendingMonitorObserverEndpoints.formUnion(endpoints)
        scheduleMonitorProjectionRefresh()
    }

    /// Repaints every exact observer of the supplied targets through the same presentation-only lane.
    private func requestMonitorProjectionRefresh(
        forExactTargetEndpoints endpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) {
        guard !isFrozenForTermination else { return }
        pendingMonitorTargetEndpoints.formUnion(endpoints)
        scheduleMonitorProjectionRefresh()
    }

    /// Repaints every live endpoint after candidate-local eligibility changes that carry no
    /// authority event.
    ///
    /// A session becoming hydrated, MCP-controlled, role-denied, or settled after a rebind changes
    /// both whether it appears as an available observer and whether its own target menu exists. This
    /// uses the presentation-only lane so the repaint cannot publish prompt inventory, consume its
    /// discarded `statusSamples`, reconcile passive work, advance target activity, or trigger Auto-wake.
    private func requestCandidatePresentationRefresh() {
        // Retire the census at emission time, before the coalesced hop: eligibility and existence
        // inputs can change without an authority revision, and a queued settle cannot stand in for
        // the synchronous presentation fence the census contract requires.
        sidebarObserverIndex = nil
        guard !isFrozenForTermination, host != nil, !candidatePresentationRefreshPending else { return }
        // Queued, not inline: the settle's own publish re-signals readiness, which would nest a
        // full candidate pass on the caller's stack.
        candidatePresentationRefreshPending = true
        Task { @MainActor [weak self] in
            self?.performCandidatePresentationRefresh()
        }
    }

    /// Must stay synchronous: coalescing relies on each settle being atomic.
    private func performCandidatePresentationRefresh() {
        candidatePresentationRefreshPending = false
        guard !isFrozenForTermination, let host else { return }
        // Keep creator-name publication with its existing owner; it is not menu materialization.
        settleCreatorNames(host.agentSessionLinkCandidates())
        requestMonitorProjectionRefresh(forExactObserverEndpoints: menuCatalog?.endpoints ?? [])
        notifyCandidateAvailabilityChanged()
    }

    private func scheduleMonitorProjectionRefresh() {
        guard monitorProjectionRefreshTask == nil else { return }
        monitorProjectionRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !isFrozenForTermination,
                  !pendingMonitorTargetEndpoints.isEmpty || !pendingMonitorObserverEndpoints.isEmpty
            {
                let targets = pendingMonitorTargetEndpoints
                var observers = pendingMonitorObserverEndpoints
                pendingMonitorTargetEndpoints.removeAll()
                pendingMonitorObserverEndpoints.removeAll()
                await observers.formUnion(
                    resolveMonitorObservers(forExactTargetEndpoints: targets)
                )
                await performMonitorProjectionRefresh(forExactObserverEndpoints: observers)
            }
            monitorProjectionRefreshTask = nil
        }
    }

    /// Rebuilds and publishes monitor props for each exact observer incarnation.
    private func performMonitorProjectionRefresh(
        forExactObserverEndpoints endpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) async {
        for observer in endpoints {
            guard !isFrozenForTermination else { continue }
            guard let inputs = menuCatalog?.inputs[observer],
                  menuCatalog?.endpoints.contains(observer) == true,
                  let host,
                  let candidate = host.agentSessionLinkCandidate(for: observer, includeLocation: true)
            else { continue }
            let candidates = presentationCandidates(for: observer, inputs: inputs)
            // Rows only: `statusSamples` are deliberately dropped here. Location, Seen, settings,
            // sidebar-menu, and observer-role repaints are not authoritative status observations;
            // presentation work cannot queue a notice or trigger Auto-wake.
            let monitor = await makeMonitorProjection(
                for: candidate,
                inputs: inputs,
                candidatesByEndpoint: candidates
            )
            if let monitor { host.agentSessionLinkPublishProjection(monitor.props, to: observer) }
        }
    }

    private func monitorProjectionEndpointIsLive(
        _ endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        host?.agentSessionLinkCandidate(for: endpoint, includeLocation: false) != nil
    }

    #if DEBUG
        /// Test seam: drains queued presentation-only projection refreshes, including work a drain
        /// enqueues, so assertions observe settled rows. Tests that must fail rather than hang on
        /// non-convergence pass `maxYields`; the drain then reports false instead of looping.
        @discardableResult
        func test_settleMonitorProjectionRefresh(maxYields: Int = .max) async -> Bool {
            await test_drainPresentationPipelines(maxYields: maxYields)
        }
    #endif

    func dismissNotices(forEndpoint endpoint: DomainAgentSessionLinkEndpointIdentity) async {
        await authority.clearRecentRevocationNotices(forEndpoint: endpoint)
        await requestProjectionRefresh(.sessions([endpoint.sessionID]))
    }

    // MARK: - Unread acknowledgement

    /// One authorized, fully revalidated Seen action.
    ///
    /// Returned with both endpoint incarnations proved live and the target's activity high-water
    /// already advanced, so the caller commits its record with no further suspension.
    private struct AuthorizedSeenCommit {
        let lease: DomainAgentSessionLinkLease
        /// Activity already settled on the live target at the commit boundary.
        let activityHighWater: Date?
    }

    private enum SeenCommitAuthorization {
        case authorized(AuthorizedSeenCommit)
        case denied(message: String)
    }

    /// Authorizes Seen through the target's `.monitorPoll` proof, then revalidates the exact grant,
    /// endpoint incarnations, and live activity before returning a synchronous commit boundary.
    private func authorizeSeenCommit(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference
    ) async -> SeenCommitAuthorization {
        let staleMessage = "That oversight link is no longer active."
        let shutdownMessage = "RepoPrompt is shutting down, so new activity wasn’t marked seen."
        guard !isFrozenForTermination else {
            return .denied(message: shutdownMessage)
        }

        #if DEBUG
            test_observeSeenAuthorizationOperation?(.monitorPoll)
        #endif

        let authorized: AuthorizedTarget
        switch await authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID
        ) {
        case let .success(target):
            authorized = target
        case .failure(.shuttingDown):
            return .denied(message: shutdownMessage)
        case .failure(.denied), .failure(.managementNotGranted):
            // `.monitorPoll` never requires management; both read as a stale row.
            return .denied(message: staleMessage)
        }

        let lease = authorized.lease
        let actualReference = DomainAgentSessionLinkReference(
            linkID: lease.linkID,
            generation: lease.linkGeneration
        )
        guard actualReference == expectedReference,
              lease.observer == observerEndpoint,
              lease.target == authorized.candidate.domainEndpoint
        else {
            return .denied(message: staleMessage)
        }

        guard await finalSeenLeaseValidation(lease) == nil,
              let host
        else {
            return .denied(message: staleMessage)
        }

        let currentCandidates = host.agentSessionLinkCandidates()
        guard currentCandidates.contains(where: { $0.domainEndpoint == lease.observer }),
              let currentTarget = currentCandidates.first(where: { $0.domainEndpoint == lease.target })
        else {
            return .denied(message: staleMessage)
        }

        let liveActivity = host.agentSessionLinkStatusProjection(for: currentTarget)?.lastActivityAt
        return .authorized(AuthorizedSeenCommit(
            lease: lease,
            activityHighWater: observeActivity(liveActivity, for: lease.target)
        ))
    }

    /// Acknowledges one row's newest activity as reviewed.
    ///
    /// Observer-local and presentation-only: it changes no target or authority, adds no MCP
    /// operation, and has no agent-visible effect. It is deliberately *not* invoked by View Agent —
    /// routing proves the exact target opened, not that its newest activity was read.
    func markMonitorActivitySeen(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference
    ) async -> AgentMonitorSeenOutcome {
        let commit: AuthorizedSeenCommit
        switch await authorizeSeenCommit(
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID,
            expectedReference: expectedReference
        ) {
        case let .authorized(value):
            commit = value
        case let .denied(message):
            return .failed(message: message)
        }

        guard let activityHighWater = commit.activityHighWater else {
            return .failed(message: "Current activity is unavailable. Try again.")
        }
        let record = MonitorSeenRecord(
            observerEndpoint: observerEndpoint,
            targetEndpoint: commit.lease.target,
            activityWatermark: activityHighWater
        )
        guard monitorSeenByReference[expectedReference] != record else {
            return .alreadySeen
        }
        monitorSeenByReference[expectedReference] = record
        requestMonitorProjectionRefresh(forExactTargetEndpoints: [commit.lease.target])
        return .marked
    }

    private func finalSeenLeaseValidation(
        _ lease: DomainAgentSessionLinkLease
    ) async -> DomainAgentSessionLinkError? {
        #if DEBUG
            await test_duringFinalSeenLeaseValidation?()
        #endif
        return await authority.validate(lease: lease)
    }

    // MARK: - Lane status notices

    private func autoWakeConfigurationTarget(
        _ observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        operation: AgentSessionLinkAutoWakeDiagnostics.WakePolicyOperation
    ) async -> (AgentSessionLinkEndpointHost, AgentSessionLinkEndpointCandidate, Int)? {
        guard let host else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeHostMissing)
            return nil
        }
        guard let candidate = host.agentSessionLinkCandidate(for: observerEndpoint, includeLocation: false),
              candidate.domainEndpoint == observerEndpoint
        else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeCandidateMissingPreHop)
            return nil
        }
        let activeLinkCount = await authority.projectionInputs(forEndpoint: observerEndpoint).outbound.items.count
        // Re-prove the exact endpoint after the authority hop, retaining the original candidate.
        guard !isFrozenForTermination else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeFrozen)
            return nil
        }
        guard let host = self.host else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeHostMissing)
            return nil
        }
        guard host.agentSessionLinkCandidate(for: observerEndpoint, includeLocation: false)?.domainEndpoint == observerEndpoint else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeCandidateMissingPostHop)
            return nil
        }
        return (host, candidate, activeLinkCount)
    }

    /// Switches one exact observer incarnation's persisted **Auto-wake on updates** setting.
    ///
    /// Only the dashboard lands here; there is deliberately no agent-facing surface for it. It
    /// changes observer-session configuration only — no target is polled or mutated, no capability is
    /// minted, no link authority moves, and no turn is started here. Status collection and natural
    /// delivery are unaffected either way: they are always on for a live, eligible direct link, and
    /// this switch only decides whether already-pending actionable content may reserve one
    /// system-origin follow-up.
    ///
    /// Unlike the preference it replaces, it is symmetric and needs no links: the setting is saved
    /// with the session and is simply inert while the observer oversees nothing.
    func setAutoWakeOnOversightUpdates(
        _ enabled: Bool,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentMonitorPassiveNoticeOutcome {
        let staleMessage = "That Agent session is no longer active."
        guard !isFrozenForTermination else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .automaticUpdates, reason: .bridgeFrozen)
            return .failed(message: "RepoPrompt is shutting down, so auto-wake wasn’t changed.")
        }
        guard let (host, candidate, activeLinkCount) = await autoWakeConfigurationTarget(
            observerEndpoint,
            operation: .automaticUpdates
        ) else {
            return .failed(message: staleMessage)
        }
        guard host.agentSessionLinkAutoWakeOnUpdatesEnabled(for: candidate) != enabled else {
            return .alreadyInRequestedState(enabled: enabled, activeLinkCount: activeLinkCount)
        }
        guard host.agentSessionLinkSetAutoWakeOnUpdatesEnabled(enabled, for: observerEndpoint) else {
            return .failed(message: staleMessage)
        }
        // Republishes the rows carrying the settled value and re-evaluates the current queue: enabling
        // may schedule already-pending actionable content, and disabling cancels not-yet-accepted wake
        // work without ever clearing the lane queue.
        await requestProjectionRefresh(.sessions([observerEndpoint.sessionID]))
        return .changed(enabled: enabled, activeLinkCount: activeLinkCount)
    }

    func setAutoWakeTargetSelection(
        targetSessionIDs: Set<UUID>,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentMonitorPassiveNoticeOutcome {
        let staleMessage = "That Agent session is no longer active."
        guard !isFrozenForTermination else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .selectedTargets, reason: .bridgeFrozen)
            return .failed(message: staleMessage)
        }
        guard let (host, candidate, activeLinkCount) = await autoWakeConfigurationTarget(
            observerEndpoint,
            operation: .selectedTargets
        )
        else { return .failed(message: staleMessage) }
        let current = host.agentSessionLinkAutoWakeTargetSessionIDs(for: candidate)
        guard current != targetSessionIDs else {
            return .alreadyInRequestedState(enabled: true, activeLinkCount: activeLinkCount)
        }
        guard host.agentSessionLinkSetAutoWakeTargetSessionIDs(targetSessionIDs, for: observerEndpoint) else {
            return .failed(message: staleMessage)
        }
        await requestProjectionRefresh(.sessions([observerEndpoint.sessionID]))
        return .changed(enabled: true, activeLinkCount: activeLinkCount)
    }

    func setAutoWakeTargetSelection(
        targetSessionIDs: Set<UUID>,
        observerSessionID: UUID
    ) async -> AgentMonitorPassiveNoticeOutcome {
        guard let endpoint = host?.agentSessionLinkCandidates()
            .first(where: { $0.sessionID == observerSessionID })?.domainEndpoint
        else { return .failed(message: "That Agent session is no longer active.") }
        return await setAutoWakeTargetSelection(
            targetSessionIDs: targetSessionIDs,
            observerEndpoint: endpoint
        )
    }

    /// One observer's saved Auto-wake target selection, addressed by session UUID.
    ///
    /// An inbound row renders the *overseen* session's projection, whose selections belong to that
    /// session and never to the observer above it. Unlink recovery therefore has to ask for the
    /// observer's value by ID instead of reading the props it was invoked from.
    func autoWakeTargetSelection(observerSessionID: UUID) -> Set<UUID> {
        guard !isFrozenForTermination,
              let host,
              let observer = host.agentSessionLinkCandidates()
              .first(where: { $0.sessionID == observerSessionID })
        else { return [] }
        return host.agentSessionLinkAutoWakeTargetSessionIDs(for: observer)
    }

    /// Re-selects one target for an observer after a successful Undo re-link.
    ///
    /// Additive against whatever the observer holds *now*, so a selection the user changed during
    /// the recovery window survives the restore rather than being overwritten by a stale set.
    @discardableResult
    func restoreAutoWakeTargetSelection(
        targetSessionID: UUID,
        observerSessionID: UUID
    ) async -> AgentMonitorPassiveNoticeOutcome {
        await setAutoWakeTargetSelection(
            targetSessionIDs: autoWakeTargetSelection(observerSessionID: observerSessionID)
                .union([targetSessionID]),
            observerSessionID: observerSessionID
        )
    }

    /// Rechecks both exact live endpoint incarnations before a management action commits.
    private func managementEndpointsAreEligible(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        host: any AgentSessionLinkEndpointHost
    ) -> Bool {
        let candidates = host.agentSessionLinkCandidates()
        guard let observer = candidates.first(where: { $0.domainEndpoint == observerEndpoint }),
              let target = candidates.first(where: { $0.domainEndpoint == targetEndpoint })
        else { return false }
        return AgentSessionLinkEndpointEligibility.observerOperationEligibility(
            observer.eligibilityInput,
            roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
        ) == .eligible
            && targetResolveFailure(for: target, observerSessionID: observerEndpoint.sessionID) == nil
    }

    /// Rebuild terminal-wait survivors without releasing a row or successor cursor through a
    /// deletion, lost endpoint, or no-longer-eligible observer. The revoked member is deliberately
    /// checked independently rather than failing the entire original batch.
    func terminalWaitSurvivingStates(
        leases: [DomainAgentSessionLinkLease]
    ) async -> [DomainAgentSessionLinkTargetState] {
        guard !isFrozenForTermination, let host else { return [] }
        var surviving: [(DomainAgentSessionLinkLease, DomainAgentSessionLinkTargetState)] = []
        for lease in leases {
            guard await revalidateEndpoints(for: lease) != nil,
                  let state = await authority.targetState(for: lease)
            else { continue }
            surviving.append((lease, state))
        }
        guard await authority.managedObservationTargetsIfValid(leases: surviving.map(\.0)) != nil
        else { return [] }
        #if DEBUG
            test_afterTerminalWaitSurvivorAuthorityValidation?()
        #endif
        // Authority validation suspends; termination may freeze the bridge before release.
        guard !isFrozenForTermination, self.host === host else { return [] }
        let registry = AgentSessionDeletionRegistry.shared
        let candidates = host.agentSessionLinkCandidates()
        return surviving.compactMap { survivor in
            let (lease, state) = survivor
            guard !registry.blocksNewOversight(sessionID: lease.observer.sessionID),
                  !registry.blocksNewOversight(sessionID: lease.target.sessionID),
                  let observer = candidates.first(where: { $0.domainEndpoint == lease.observer }),
                  AgentSessionLinkEndpointEligibility.observerOperationEligibility(
                      observer.eligibilityInput,
                      roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
                  ) == .eligible,
                  let target = candidates.first(where: { $0.domainEndpoint == lease.target }),
                  targetResolveFailure(for: target, observerSessionID: lease.observer.sessionID) == nil
            else { return nil }
            return state
        }
    }

    /// Fresh observer-local prompt projection after the whole requested batch passes a final
    /// authority and live-endpoint fence. A parked wait never trusts its pre-wait candidates or a
    /// snapshot's coarse `hasPendingInteraction` bit. Watch-only leases get no prompt body.
    func pendingInteractionsForObservation(
        leases: [DomainAgentSessionLinkLease]
    ) async -> [UUID: AgentSessionLinkPendingInteractionInspection]? {
        guard !isFrozenForTermination, let host else { return nil }
        for lease in leases {
            guard await revalidateEndpoints(for: lease) != nil else { return nil }
        }
        guard await authority.managedObservationTargetsIfValid(leases: leases) != nil,
              !isFrozenForTermination
        else { return nil }
        #if DEBUG
            await test_afterManagedObservationAuthorityValidation?()
        #endif
        // The test seam can suspend while Manage is withdrawn. Re-prove the whole batch after it.
        guard let managedIDs = await authority.managedObservationTargetsIfValid(leases: leases) else {
            return nil
        }
        // Deletion can begin while the authority hop is suspended without revoking a valid grant.
        // Recheck both endpoints before the no-suspension release of any prompt body.
        let registry = AgentSessionDeletionRegistry.shared
        guard !isFrozenForTermination,
              self.host === host,
              !leases.contains(where: {
                  registry.blocksNewOversight(sessionID: $0.observer.sessionID)
                      || registry.blocksNewOversight(sessionID: $0.target.sessionID)
              })
        else { return nil }
        let candidates = host.agentSessionLinkCandidates()
        var inspections: [UUID: AgentSessionLinkPendingInteractionInspection] = [:]
        for lease in leases {
            guard let candidate = candidates.first(where: { $0.domainEndpoint == lease.target }),
                  targetResolveFailure(for: candidate, observerSessionID: lease.observer.sessionID) == nil,
                  let observer = candidates.first(where: { $0.domainEndpoint == lease.observer }),
                  AgentSessionLinkEndpointEligibility.observerOperationEligibility(
                      observer.eligibilityInput,
                      roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
                  ) == .eligible
            else { return nil }
            if managedIDs.contains(lease.target.sessionID) {
                inspections[lease.target.sessionID] = host.agentSessionLinkPendingInteraction(for: candidate)
            }
        }
        return inspections
    }

    /// Multi-target wait variant of `pendingInteractionsForObservation`.
    ///
    /// A parked multi-target wait already holds fresh successor cursors for every target. If one
    /// sibling's lease, endpoint, or eligibility stopped holding while it was parked, failing the
    /// whole batch would discard the healthy siblings' cursors. Instead each target is re-fenced on
    /// its own, like `terminalWaitSurvivingStates`: survivors keep their rows and prompts, and a
    /// target that fails its own fence releases nothing. Returns `nil` only when no target survives
    /// (or for a single target that fails), so the caller denies exactly as before.
    func pendingInteractionsForWaitObservation(
        leases: [DomainAgentSessionLinkLease]
    ) async -> (
        inspections: [UUID: AgentSessionLinkPendingInteractionInspection],
        survivingTargets: Set<UUID>
    )? {
        if let inspections = await pendingInteractionsForObservation(leases: leases) {
            return (inspections, Set(leases.map(\.target.sessionID)))
        }
        guard leases.count > 1, !isFrozenForTermination else { return nil }
        var surviving: [DomainAgentSessionLinkLease] = []
        for lease in leases {
            guard await pendingInteractionsForObservation(leases: [lease]) != nil else { continue }
            surviving.append(lease)
        }
        // A later sibling's authority hop can invalidate an earlier survivor. Release only a fresh
        // projection of the final whole-survivor batch, never the provisional per-target prompts.
        guard !surviving.isEmpty,
              let inspections = await pendingInteractionsForObservation(leases: surviving)
        else { return nil }
        return (inspections, Set(surviving.map(\.target.sessionID)))
    }

    /// Submits one explicit observer answer to the target's exact current interaction.
    ///
    /// The host validates the answer and compares the interaction ID, then calls `authorize` as the
    /// last suspension point, re-compares, and submits synchronously. `authorize` re-validates the
    /// management lease inside the authority plus both live endpoints, so an unlink, relink,
    /// withdrawn management, or endpoint replacement that lands mid-call applies nothing.
    func respondToInteraction(
        target: AuthorizedTarget,
        request: AgentSessionLinkInteractionResponseRequest,
        readOnlyApprovalToken: UUID? = nil
    ) async -> AgentSessionLinkInteractionDisposition {
        guard !isFrozenForTermination else { return .shuttingDown }
        guard let host else { return .denied }
        let lease = target.lease
        let outcome = await host.agentSessionLinkRespondToPendingInteraction(
            for: target.candidate,
            request: request,
            authorize: { [weak self] in
                guard let self else { return false }
                guard await managementLeaseIsStillAuthorized(lease) else { return false }
                if request.readOnlyAutoApproval {
                    guard let readOnlyApprovalToken,
                          readOnlyApprovalTokens[lease.observer] == readOnlyApprovalToken else { return false }
                }
                return true
            }
        )
        if case .submitted = outcome {
            recordInstruction(lease, at: now())
        }
        return .responded(outcome)
    }

    /// Final fence for one management operation: the lease re-validated inside the authority (exact
    /// generation, both endpoints, and the `.manage` capability still on the grant), then deletion
    /// state and both live endpoints' eligibility.
    /// Worktree mutations retain this exact lease through provider/root preparation suspensions.
    func managementLeaseIsStillAuthorized(_ lease: DomainAgentSessionLinkLease) async -> Bool {
        guard await authority.validate(lease: lease) == nil else { return false }
        return managementLeaseEndpointsAreStillAuthorized(lease)
    }

    func managementCommitAuthorization(for lease: DomainAgentSessionLinkLease) async -> DomainAgentSessionLinkCommitAuthorization? {
        guard lease.capability == .manage else { return nil }
        return await authority.commitAuthorization(for: lease)
    }

    /// No suspension is permitted between live endpoint validation and the authority-fenced body.
    func withManagementCommitAuthorization(
        _ authorization: DomainAgentSessionLinkCommitAuthorization,
        commit: @MainActor () throws -> Void
    ) throws {
        // Reconcile the owner before reading its live elevation/consent inputs in the fence.
        // Endpoint eligibility can itself consult the owner, so it also precedes that read.
        delegationScopes.reconcileGlobalAutoApprove()
        guard managementLeaseEndpointsAreStillAuthorized(authorization.lease) else {
            throw DomainAgentSessionLinkError.endpointInvalidated
        }
        try authorization.withAuthorization(commit)
    }

    private func managementLeaseEndpointsAreStillAuthorized(_ lease: DomainAgentSessionLinkLease) -> Bool {
        guard !isFrozenForTermination, lease.capability == .manage, let host else { return false }
        guard managementEndpointsAreEligible(
            observerEndpoint: lease.observer,
            targetEndpoint: lease.target,
            host: host
        ) else { return false }
        let registry = AgentSessionDeletionRegistry.shared
        for sessionID in [lease.observer.sessionID, lease.target.sessionID] {
            if registry.isPermanentlyDeleted(sessionID: sessionID)
                || registry.isDeletionInProgress(sessionID: sessionID)
            {
                return false
            }
        }
        return true
    }

    /// User consent only: this method has no MCP surface and changes no grant or wake setting.
    @discardableResult
    func setReadOnlyAutoApproval(_ enabled: Bool, observer: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard !isFrozenForTermination,
              host?.agentSessionLinkCandidate(for: observer, includeLocation: false) != nil else { return false }
        if enabled {
            if readOnlyApprovalTokens[observer] == nil { readOnlyApprovalTokens[observer] = UUID() }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let links = await authority.links(forObserver: observer.sessionID)
                scheduleReadOnlyApprovals(observer: observer, targetIDs: links.items.map(\.targetSessionID))
            }
        } else {
            readOnlyApprovalTokens.removeValue(forKey: observer)
        }
        requestObserverLocalPolicyRepaint(for: observer)
        return true
    }

    private func scheduleReadOnlyApprovals(observer: DomainAgentSessionLinkEndpointIdentity, targetIDs: [UUID]) {
        guard let token = readOnlyApprovalTokens[observer], !readOnlyApprovalTasks.contains(observer) else { return }
        readOnlyApprovalTasks.insert(observer)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { readOnlyApprovalTasks.remove(observer) }
            for targetID in targetIDs {
                guard readOnlyApprovalTokens[observer] == token, !isFrozenForTermination else { return }
                guard case let .success(target) = await authorizeTarget(
                    operation: .monitorRespond, observerEndpoint: observer, targetSessionID: targetID
                ), readOnlyApprovalTokens[observer] == token,
                let interaction = host?.agentSessionLinkPendingInteraction(for: target.candidate).interaction,
                interaction.kind == .approval else { continue }
                var request = AgentSessionLinkInteractionResponseRequest(
                    interactionID: interaction.id,
                    payload: .init(text: nil, skip: false, responseArgument: .scalar("accept"), amendment: nil, answersByQuestionID: [:])
                )
                request.readOnlyAutoApproval = true
                _ = await respondToInteraction(target: target, request: request, readOnlyApprovalToken: token)
            }
        }
    }

    // MARK: Routine wake interval and Wake now routing

    /// Writes one observer's routine wake interval, addressed to the exact live incarnation.
    ///
    /// Synchronous and authority-free, unlike the Auto-wake calls above: it changes no grant and
    /// reports no link count, so an authority hop would add only a suspension point the endpoint
    /// could be replaced across.
    @discardableResult
    func setRoutineWakeInterval(
        enabled: Bool,
        seconds: Int,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        guard !isFrozenForTermination else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .routineInterval, reason: .bridgeFrozen)
            return false
        }
        guard let host else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .routineInterval, reason: .bridgeHostMissing)
            return false
        }
        guard host.agentSessionLinkCandidate(for: observerEndpoint, includeLocation: false)?.domainEndpoint == observerEndpoint else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .routineInterval, reason: .bridgeCandidateMissingPreHop)
            return false
        }
        return host.agentSessionLinkSetRoutineWakeInterval(
            enabled: enabled,
            seconds: seconds,
            for: observerEndpoint
        )
    }

    /// The setting is local policy; the timer separately checks effective outbound membership.
    @discardableResult
    func setPeriodicIdleWake(
        enabled: Bool,
        seconds: Int,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        guard isPeriodicWakeObserverLive(for: observerEndpoint), let host else {
            let reason: AgentSessionLinkAutoWakeDiagnostics.WakePolicyFailureReason = isFrozenForTermination
                ? .bridgeFrozen : (host == nil ? .bridgeHostMissing : .bridgeCandidateMissingPreHop)
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .periodicIdle, reason: reason)
            return false
        }
        return host.agentSessionLinkSetPeriodicIdleWake(
            enabled: enabled,
            seconds: seconds,
            for: observerEndpoint
        )
    }

    func isPeriodicWakeObserverLive(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard !isFrozenForTermination, let host,
              let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false)
        else { return false }
        return candidate.domainEndpoint == endpoint && !candidate.isClosing
    }

    /// Requests one manual wake for pending updates on the exact live incarnation.
    ///
    /// Synchronous because its refusal is only true of the instant it was computed: a suspension
    /// before the reservation would make `.sessionBusy` and `.alreadyWaking` stale by construction.
    @discardableResult
    func wakeNowForPendingOversightUpdates(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentMonitorWakeNowOutcome {
        guard !isFrozenForTermination else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .wakeNow, reason: .bridgeFrozen)
            return .refused(.observerUnavailable)
        }
        guard let host else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .wakeNow, reason: .bridgeHostMissing)
            return .refused(.observerUnavailable)
        }
        guard host.agentSessionLinkCandidate(for: observerEndpoint, includeLocation: false)?.domainEndpoint == observerEndpoint else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .wakeNow, reason: .bridgeCandidateMissingPreHop)
            return .refused(.observerUnavailable)
        }
        return host.agentSessionLinkRequestManualWakeNow(for: observerEndpoint)
    }

    // MARK: Auto-wake snooze routing

    /// Routes one pure Auto-wake snooze read to the live owning observer session.
    ///
    /// The bridge stores no snooze state, schedules no deadline, and decides no admission policy. It
    /// is the trusted *routing* boundary and nothing more: it re-resolves the current directional
    /// outbound link and re-proves the exact observer endpoint, target session, link ID, and
    /// generation before the coordinator is allowed to answer.
    func autoWakeSnoozeProjection(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference
    ) async -> Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure> {
        switch await resolveAutoWakeSnoozeHost(
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID,
            expectedReference: expectedReference,
            operation: .snoozeRead
        ) {
        case let .failure(failure):
            .failure(failure)
        case let .success(host):
            host.agentSessionLinkAutoWakeSnoozeProjection(
                for: observerEndpoint,
                targetSessionID: targetSessionID,
                expectedReference: expectedReference
            )
        }
    }

    /// Routes one exact-reference Auto-wake snooze mutation to the live owning observer session.
    ///
    /// Same validation as the read, for the same reason: an unlink/relink reuses the target session
    /// UUID under a new generation, and an in-place observer rebind keeps the session UUID while
    /// advancing the endpoint's generations. Only a byte-for-byte current pairing may mutate.
    func mutateAutoWakeSnooze(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference,
        command: AgentSessionLinkAutoWakeSnoozeCommand,
        origin: AgentSessionLinkAutoWakeSnoozeOrigin
    ) async -> Result<AgentSessionLinkAutoWakeSnoozeMutationOutcome, AgentSessionLinkAutoWakeSnoozeFailure> {
        let host: AgentSessionLinkEndpointHost
        switch await resolveAutoWakeSnoozeHost(
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID,
            expectedReference: expectedReference,
            operation: .snoozeMutate
        ) {
        case let .failure(failure):
            return .failure(failure)
        case let .success(resolved):
            host = resolved
        }
        // The repaint is deliberately *not* requested here. Set, extend, clear, expiry, and pruning
        // all change the same map, and only one of them arrives through this method; owning the
        // refresh here would have left the other three silently stale. The coordinator requests it
        // from its single map-change commit instead.
        return host.agentSessionLinkMutateAutoWakeSnooze(
            for: observerEndpoint,
            targetSessionID: targetSessionID,
            expectedReference: expectedReference,
            command: command,
            origin: origin
        )
    }

    /// Republishes one exact observer's own monitor rows after its local Auto-wake policy changed.
    ///
    /// Nothing installs an observation on an *observer's* session — observations are installed per
    /// overseen target — so no target event will ever carry this change, and `requestUIRefresh` alone
    /// only re-renders the cached props. Presentation only: it republishes rows and moves no
    /// authority, reads no target, and never re-enters the wake pipeline.
    func requestObserverLocalPolicyRepaint(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        requestMonitorProjectionRefresh(forExactObserverEndpoints: [endpoint])
    }

    /// The shared fence both snooze entry points cross.
    ///
    /// Re-proved *after* the authority hop as well as before it, because a tab that closed or rebound
    /// while this was suspended must not have policy read or written for the incarnation that
    /// replaced it.
    private func resolveAutoWakeSnoozeHost(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference,
        operation: AgentSessionLinkAutoWakeDiagnostics.WakePolicyOperation
    ) async -> Result<AgentSessionLinkEndpointHost, AgentSessionLinkAutoWakeSnoozeFailure> {
        guard !isFrozenForTermination else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeFrozen)
            return .failure(.shuttingDown)
        }
        guard let host else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeHostMissing)
            return .failure(.observerUnavailable)
        }
        guard host.agentSessionLinkCandidate(for: observerEndpoint, includeLocation: false)?.domainEndpoint == observerEndpoint else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeCandidateMissingPreHop)
            return .failure(.observerUnavailable)
        }
        guard await revalidateObserver(endpoint: observerEndpoint) else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeObserverRevalidationFailed)
            return .failure(.observerUnavailable)
        }
        let outbound = await authority.projectionInputs(forEndpoint: observerEndpoint).outbound
        guard outbound.items.contains(where: {
            $0.linkID == expectedReference.linkID
                && $0.generation == expectedReference.generation
                && $0.targetSessionID == targetSessionID
        }) else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeStaleReference)
            return .failure(.staleReference)
        }
        guard !isFrozenForTermination else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeFrozen)
            return .failure(.observerUnavailable)
        }
        guard let host = self.host else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeHostMissing)
            return .failure(.observerUnavailable)
        }
        guard host.agentSessionLinkCandidate(for: observerEndpoint, includeLocation: false)?.domainEndpoint == observerEndpoint else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: operation, reason: .bridgeCandidateMissingPostHop)
            return .failure(.observerUnavailable)
        }
        return .success(host)
    }

    /// Claim-time pull over baseline-selected status entries only. No transcript/global census.
    func localInputDecoration(
        observer: DomainAgentSessionLinkEndpointIdentity,
        inventory: AgentSessionLinkPromptInventory,
        baseline: AgentSessionLinkPromptRenderResult
    ) -> AgentSessionLinkLocalInputDecoration? {
        guard !isFrozenForTermination, let host,
              let observerCandidate = host.agentSessionLinkCandidate(for: observer, includeLocation: false),
              Self.passiveDeliveryIsPermitted(for: observerCandidate),
              var notices = passiveNoticesByObserver[observer],
              let entries = baseline.passiveBatch?.entries else { return nil }
        var offers: [AgentSessionLinkPassiveStatusNotices.LocalInputOffer] = []
        for entry in entries {
            guard inventory.items.contains(where: {
                $0.reference == entry.reference && $0.targetSessionID == entry.targetSessionID && $0.capabilityNames.contains("read")
            }) else { continue }
            let source = AgentSessionLinkPassiveStatusNotices.LocalInputSource(
                reference: entry.reference, target: entry.targetEndpoint,
                snapshot: host.agentSessionLinkLocalInputSnapshot(for: entry.targetEndpoint, includeRecords: true)
            )
            if let offer = notices.localInputOffer(for: source) { offers.append(offer) }
        }
        passiveNoticesByObserver[observer] = notices
        return AgentSessionLinkPrompts.decorateLocalInputs(baseline, offers: offers)
    }

    /// Exact endpoints, content and captured frontier. Safe both before and after authority await.
    func localInputContentIsCurrent(_ decoration: AgentSessionLinkLocalInputDecoration, observer: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard !isFrozenForTermination, let host,
              let candidate = host.agentSessionLinkCandidate(for: observer, includeLocation: false),
              Self.passiveDeliveryIsPermitted(for: candidate),
              let notices = passiveNoticesByObserver[observer],
              notices.canConsumeLocalInputs(decoration.requirements.map(\.offer.range)) else { return false }
        return decoration.requirements.allSatisfy { requirement in
            let range = requirement.offer.range
            guard let snapshot = host.agentSessionLinkLocalInputSnapshot(for: range.target, includeRecords: true),
                  snapshot.epoch == range.indexEpoch, snapshot.producedThrough >= range.throughOrdinal else { return false }
            return requirement.renderedRecords.allSatisfy { frozen in
                snapshot.records.contains(where: {
                    $0.itemID == frozen.itemID && $0.ordinal == frozen.ordinal && $0.contentVersion == frozen.contentVersion && $0.content == frozen.content
                })
            }
        }
    }

    /// Use the same live consent/elevation owner as other managed handoffs.
    func reconcileManagedMetadataAuthority() {
        delegationScopes.reconcileGlobalAutoApprove()
    }

    func proveManagedMetadata(
        observer: DomainAgentSessionLinkEndpointIdentity,
        requirements: [DomainAgentSessionManagedObservationRequirement]
    ) async -> [DomainAgentSessionLinkCommitAuthorization]? {
        reconcileManagedMetadataAuthority()
        guard !isFrozenForTermination, let host,
              let candidate = host.agentSessionLinkCandidate(for: observer, includeLocation: false),
              Self.passiveDeliveryIsPermitted(for: candidate) else { return nil }
        return await authority.managedObservationAuthorizations(observer: observer, requirements: requirements)
    }

    func proveLocalInputRead(_ decoration: AgentSessionLinkLocalInputDecoration, observer: DomainAgentSessionLinkEndpointIdentity) async -> Bool {
        guard localInputContentIsCurrent(decoration, observer: observer) else { return false }
        let requirements = decoration.requirements.map {
            DomainAgentSessionReadDisclosureRequirement(observer: observer, target: $0.offer.range.target, reference: $0.offer.range.reference)
        }
        return await authority.validateReadDisclosures(requirements)
    }

    /// Synchronous final handoff consumption; no publication, acceptance or wake state mutation.
    func consumeLocalInputHandoff(_ decoration: AgentSessionLinkLocalInputDecoration, observer: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard localInputContentIsCurrent(decoration, observer: observer), var notices = passiveNoticesByObserver[observer],
              notices.consumeLocalInputs(decoration.requirements.map(\.offer.range)) else { return false }
        passiveNoticesByObserver[observer] = notices
        return true
    }

    func applyPassiveMonitorNoticeReceipt(
        _ receipt: AgentSessionLinkPassiveStatusNotices.Receipt,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        guard var notices = passiveNoticesByObserver[observerEndpoint] else { return }
        let previousRevision = notices.queueRevision
        notices.apply(receipt)
        guard notices.queueRevision != previousRevision else { return }
        passiveNoticesByObserver[observerEndpoint] = notices
        // No row repaint: the dashboard renders live status, never queue contents.
        publishPassiveNotices(notices.snapshot, to: observerEndpoint)
    }

    /// Reconciles one observer's queue against the authoritative sample set for this pass.
    ///
    /// Collection is an always-on property of a live, eligible, direct oversight relationship rather
    /// than something the user switches on: a reducer is created and silently baselined the first
    /// time an observer resolves a direct outbound target, and is torn down after one terminal empty
    /// snapshot when its last link goes away. Returns `nil` only for an endpoint that has never had
    /// one and still has nothing to collect, so an unrelated observer publishes nothing at all.
    private func reconcilePassiveNotices(
        for candidate: AgentSessionLinkEndpointCandidate,
        samples: [AgentSessionLinkPassiveStatusNotices.Sample],
        linkSetRevision: UInt64,
        currentCandidate current: AgentSessionLinkEndpointCandidate?,
        localInputSources: [AgentSessionLinkPassiveStatusNotices.LocalInputSource]
    ) -> AgentSessionLinkPassiveStatusNotices.Snapshot? {
        let endpoint = candidate.domainEndpoint
        let existing = passiveNoticesByObserver[endpoint]
        guard existing != nil || !samples.isEmpty else { return nil }
        // Eligibility is re-read after this pass's authority hop rather than taken from the candidate
        // captured before it. Eligibility produces no authority event and no revision to compare, so
        // a suppression that landed during the hop has nothing else to catch it — and an observer that
        // cannot be told anything must stop accumulating rather than keep a backlog. Fails closed: an
        // endpoint that vanished during the hop is not deliverable.
        // The caller supplies the fresh post-hop exact candidate; nil is an authoritative absence,
        // never a request to reconstruct candidates or reuse the pre-hop presentation snapshot.
        let deliverable = current.map(Self.passiveDeliveryIsPermitted) ?? false
        var notices = existing
            ?? AgentSessionLinkPassiveStatusNotices(observerEndpoint: endpoint)
        // One clock value per reconciliation, so a single sample set cannot stamp two edges with two
        // different "now"s, and so the timestamp names the status edge rather than render time.
        let observedAt = now()
        notices.enable(
            samples: samples,
            linkSetRevision: linkSetRevision,
            deliverable: deliverable,
            observedAt: observedAt
        )
        let masterEnabled = current.map {
            host?.agentSessionLinkAutoWakeOnUpdatesEnabled(for: $0) ?? false
        } ?? false
        let selectedTargetIDs = current.map {
            host?.agentSessionLinkAutoWakeTargetSessionIDs(for: $0) ?? []
        } ?? []
        let autoWakeLanes = samples.map { sample in
            AgentSessionLinkPassiveStatusNotices.AutoWakeLane(
                reference: sample.reference,
                targetEndpoint: sample.targetEndpoint,
                targetSessionID: sample.targetSessionID,
                isEffectivelySelected: masterEnabled || selectedTargetIDs.contains(sample.targetSessionID)
            )
        }
        notices.setAutoWakeLanes(autoWakeLanes)
        notices.reconcileLocalInputSources(localInputSources)
        let snapshot = notices.snapshot
        if samples.isEmpty {
            // The last direct link went away. Publish one terminal empty snapshot so the view model
            // cannot keep serving deliverable content, then drop the reducer: a later re-add gets a
            // fresh queue epoch and a silent baseline rather than resuming this one's history.
            passiveNoticesByObserver.removeValue(forKey: endpoint)
        } else {
            passiveNoticesByObserver[endpoint] = notices
        }
        // The reducer already owns the last exact endpoint value. Compare only its bounded queue
        // projection, not source history or a second publication cache. Equal authoritative passes
        // must not enqueue another UI/wake publication; lifecycle/readiness has its own hooks.
        return existing?.snapshot == snapshot ? nil : snapshot
    }

    private func publishPassiveNotices(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        guard !isFrozenForTermination, let host else { return }
        host.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
    }

    /// Drops queues whose exact observer incarnation is gone.
    ///
    /// Endpoint-scoped because a rebound tab keeps its session UUID, and a preference that survived
    /// the rebind would resume narrating targets the replacement incarnation was never granted.
    private func prunePassiveNotices(liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>) {
        for endpoint in passiveNoticesByObserver.keys where !liveEndpoints.contains(endpoint) {
            passiveNoticesByObserver.removeValue(forKey: endpoint)
        }
    }

    /// Whether this observer incarnation may currently be handed an oversight supplement at all.
    ///
    /// Reuses the prompt eligibility predicate rather than inventing a second rule, so a suspended
    /// observer stops accumulating a backlog for exactly as long as it could not be told about it.
    private static func passiveDeliveryIsPermitted(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> Bool {
        AgentSessionLinkPromptEligibility.allowsSupplement(
            AgentSessionLinkPromptEligibility.Input(
                isChildSession: !candidate.isTopLevel,
                isMCPControlled: candidate.isMCPControlled,
                isMCPOriginated: candidate.isMCPOriginated,
                roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
            )
        )
    }

    // MARK: - Operation-time authorization

    /// One authorized oversight target: the authority's short-lived lease plus the live candidate whose
    /// identity was just revalidated byte-for-byte against the grant endpoint.
    struct AuthorizedTarget {
        let lease: DomainAgentSessionLinkLease
        let candidate: AgentSessionLinkEndpointCandidate
    }

    enum AuthorizationFailure: Error, Equatable {
        /// Indistinguishable denial. Never reveals whether an ungranted UUID exists.
        case denied
        case shuttingDown
        /// The caller is the exact observer of a live grant to this target, but the user has not
        /// delegated management over it. Only a management operation can produce this, and only
        /// after a watch operation on the same target was authorized, so it discloses nothing about a
        /// session the caller does not already oversee.
        case managementNotGranted

        init(_ error: DomainAgentSessionLinkError) {
            self = error == .runtimeShuttingDown ? .shuttingDown : .denied
        }
    }

    struct AttentionObserverCandidate: Equatable {
        let sessionID: UUID
        let displayName: String?
    }

    enum AttentionRequestDisposition: Equatable {
        case accepted(hasWaitingOn: Bool)
        case atCapacity
        /// Candidate UUIDs are present only when the caller omitted `observer_session_id`.
        case ambiguous(candidates: [AttentionObserverCandidate]?, omittedCandidateCount: Int)
        case denied
        case shuttingDown
    }

    /// Enqueues one target-originated attention occurrence under an exact inverse grant.
    ///
    /// The authority proof is capability-free because this is not an observer operation. Stale exact
    /// endpoints are pruned before selector cardinality, the selected observer's delivery eligibility
    /// is checked without changing the target's role requirements, and final proof validation is the
    /// last suspension point before the already-baselined reducer mutates.
    func requestAttention(
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        observerSessionID: UUID?
    ) async -> AttentionRequestDisposition {
        guard !isFrozenForTermination else { return .shuttingDown }
        guard let initialCandidates = await attentionCandidatesAfterPruning(
            targetEndpoint: targetEndpoint
        ) else {
            return .denied
        }
        let initialLiveEndpoints = Set(initialCandidates.map(\.domainEndpoint))

        let authorization: DomainAgentSessionLinkAuthority.RequestAttentionAuthorization
        switch await authority.authorizeRequestAttention(
            requesterEndpoint: targetEndpoint,
            observerSessionID: observerSessionID,
            liveEndpoints: initialLiveEndpoints
        ) {
        case let .success(value):
            authorization = value
        case let .failure(error):
            return attentionDisposition(
                for: error,
                selectorWasOmitted: observerSessionID == nil,
                liveEndpoints: initialLiveEndpoints
            )
        }

        // An active inverse grant can precede this bridge's observer-local baseline publication.
        // Reconcile through the ordinary authoritative owner, never synthesize a one-lane reducer
        // from the attention call. Every endpoint, eligibility, revision and generation fence below
        // still runs after this additional suspension before anything is enqueued.
        await requestProjectionRefresh(.sessions([authorization.observer.sessionID]))
        guard !isFrozenForTermination else { return .shuttingDown }
        guard let host else { return .denied }
        let registry = AgentSessionDeletionRegistry.shared
        if registry.isPermanentlyDeleted(sessionID: authorization.target.sessionID) {
            await invalidate(endpoint: authorization.target, reason: .sessionDeleted)
            return .denied
        }
        if registry.isPermanentlyDeleted(sessionID: authorization.observer.sessionID) {
            await invalidate(endpoint: authorization.observer, reason: .sessionDeleted)
            return .denied
        }
        if registry.isDeletionInProgress(sessionID: authorization.target.sessionID)
            || registry.isDeletionInProgress(sessionID: authorization.observer.sessionID)
        {
            return .denied
        }

        var currentCandidates = host.agentSessionLinkCandidates()
        guard currentCandidates.contains(where: { $0.domainEndpoint == authorization.target }) else {
            await invalidate(endpoint: authorization.target, reason: .targetIdentityDrift)
            return .denied
        }
        guard let observer = currentCandidates.first(where: {
            $0.domainEndpoint == authorization.observer
        }) else {
            await invalidate(endpoint: authorization.observer, reason: .observerIdentityDrift)
            return .denied
        }
        guard await revalidateObserverCapability(observer) else { return .denied }

        // Capability revalidation may revoke the link and may itself allow topology to move. Re-read
        // exact endpoints, then make the authority's validator the final suspension point.
        currentCandidates = host.agentSessionLinkCandidates()
        let currentLiveEndpoints = Set(currentCandidates.map(\.domainEndpoint))
        guard currentLiveEndpoints.contains(authorization.target),
              currentLiveEndpoints.contains(authorization.observer),
              let currentObserver = currentCandidates.first(where: {
                  $0.domainEndpoint == authorization.observer
              }),
              Self.passiveDeliveryIsPermitted(for: currentObserver)
        else {
            return .denied
        }
        guard !isFrozenForTermination else { return .shuttingDown }
        if let error = await authority.validateRequestAttentionAuthorization(
            authorization,
            liveEndpoints: currentLiveEndpoints
        ) {
            return attentionDisposition(
                for: error,
                selectorWasOmitted: observerSessionID == nil,
                liveEndpoints: currentLiveEndpoints
            )
        }
        guard !isFrozenForTermination else { return .shuttingDown }

        // The authority hop above releases MainActor. Fence the host-owned half of the proof too:
        // endpoint routing, selector-cardinality inputs, deletion state, and passive eligibility can
        // all move without changing the authority record that just validated. Any topology change is
        // a conservative denial; a retry will resolve the new stable cardinality truthfully.
        let finalCandidates = host.agentSessionLinkCandidates()
        let finalLiveEndpoints = Set(finalCandidates.map(\.domainEndpoint))
        guard finalLiveEndpoints == currentLiveEndpoints,
              let finalTarget = finalCandidates.first(where: {
                  $0.domainEndpoint == authorization.target
              }),
              let finalObserver = finalCandidates.first(where: {
                  $0.domainEndpoint == authorization.observer
              }),
              Self.passiveDeliveryIsPermitted(for: finalObserver),
              !registry.isPermanentlyDeleted(sessionID: authorization.target.sessionID),
              !registry.isPermanentlyDeleted(sessionID: authorization.observer.sessionID),
              !registry.isDeletionInProgress(sessionID: authorization.target.sessionID),
              !registry.isDeletionInProgress(sessionID: authorization.observer.sessionID)
        else {
            return .denied
        }

        // No `await` below this line: the proof, reducer revision, exact link generation, mutation,
        // storage, and publication form one MainActor pass.
        guard var notices = passiveNoticesByObserver[authorization.observer] else {
            return .denied
        }
        let previousQueueRevision = notices.snapshot.queueRevision
        let requestedAt = now()
        let result = notices.requestAttention(
            reference: authorization.reference,
            targetEndpoint: authorization.target,
            targetSessionID: authorization.target.sessionID,
            linkSetRevision: authorization.observerLinkSetRevision,
            requestedAt: requestedAt
        )
        switch result {
        case .accepted:
            activityRecorder?.record(.attention, links: [.init(
                id: authorization.reference.linkID,
                generation: authorization.reference.generation,
                observer: authorization.observer.sessionID,
                target: authorization.target.sessionID
            )], at: requestedAt)
            passiveNoticesByObserver[authorization.observer] = notices
            if notices.snapshot.queueRevision != previousQueueRevision {
                publishPassiveNotices(notices.snapshot, to: authorization.observer)
            }
            let hasWaitingOn = host.agentSessionLinkObservationSnapshot(for: finalTarget).waitingOn != nil
            return .accepted(hasWaitingOn: hasWaitingOn)
        case .atCapacity:
            return .atCapacity
        case .unavailable:
            return .denied
        }
    }

    /// Removes stale exact endpoints before inverse selector cardinality is evaluated.
    ///
    /// Transiently ineligible or deletion-in-progress observers remain in the cardinality set and
    /// cause the request to deny rather than silently selecting a sibling. Only an endpoint that is
    /// actually absent or permanently deleted is pruned from authority.
    private func attentionCandidatesAfterPruning(
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> [AgentSessionLinkEndpointCandidate]? {
        guard let host else { return nil }
        let registry = AgentSessionDeletionRegistry.shared
        var candidates = host.agentSessionLinkCandidates()
        guard candidates.contains(where: { $0.domainEndpoint == targetEndpoint }) else {
            await invalidate(endpoint: targetEndpoint, reason: .targetIdentityDrift)
            return nil
        }
        if registry.isPermanentlyDeleted(sessionID: targetEndpoint.sessionID) {
            await invalidate(endpoint: targetEndpoint, reason: .sessionDeleted)
            return nil
        }
        if registry.isDeletionInProgress(sessionID: targetEndpoint.sessionID) { return nil }

        let liveEndpoints = Set(candidates.map(\.domainEndpoint))
        let projection = await authority.projectionInputs(forEndpoint: targetEndpoint)
        let staleObservers = Set(projection.inboundObserverEndpoints.values).filter { endpoint in
            !liveEndpoints.contains(endpoint)
                || registry.isPermanentlyDeleted(sessionID: endpoint.sessionID)
        }
        for endpoint in staleObservers {
            await invalidate(
                endpoint: endpoint,
                reason: registry.isPermanentlyDeleted(sessionID: endpoint.sessionID)
                    ? .sessionDeleted
                    : .observerIdentityDrift
            )
        }
        if !staleObservers.isEmpty {
            candidates = host.agentSessionLinkCandidates()
        }
        return candidates
    }

    private func attentionDisposition(
        for error: DomainAgentSessionLinkAuthority.RequestAttentionAuthorizationError,
        selectorWasOmitted: Bool,
        liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) -> AttentionRequestDisposition {
        switch error {
        case .denied:
            return .denied
        case let .ambiguousObserver(candidateObserverSessionIDs, omittedCandidateCount):
            guard selectorWasOmitted else {
                return .ambiguous(candidates: nil, omittedCandidateCount: 0)
            }
            let endpointsBySessionID = Dictionary(grouping: liveEndpoints, by: \.sessionID)
            let candidates = candidateObserverSessionIDs.map { sessionID in
                // A UUID shared by multiple live endpoints cannot identify the authorized name source.
                guard let endpoints = endpointsBySessionID[sessionID], endpoints.count == 1,
                      let endpoint = endpoints.first,
                      let candidate = host?.agentSessionLinkCandidate(for: endpoint, includeLocation: false),
                      candidate.domainEndpoint == endpoint,
                      let name = DomainAgentSessionLinkTextBudget.normalized(
                          candidate.displayName,
                          maxBytes: DomainAgentSessionLinkTextBudget.displayNameMaxBytes
                      ), !name.isEmpty
                else { return AttentionObserverCandidate(sessionID: sessionID, displayName: nil) }
                return AttentionObserverCandidate(sessionID: sessionID, displayName: name)
            }
            return .ambiguous(candidates: candidates, omittedCandidateCount: omittedCandidateCount)
        case .runtimeShuttingDown:
            return .shuttingDown
        }
    }

    /// Authorizes one target operation and revalidates both live endpoint incarnations.
    ///
    /// The lease alone is not durable authority: a link can outlive a lifecycle notification this
    /// process missed. Any drift atomically revokes the link *before* the denial is returned, so a
    /// stale endpoint can never be operated on twice.
    func authorizeTarget(
        operation: DomainAgentSessionTargetOperation,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        allowLinkEstablishment: Bool = true
    ) async -> Result<AuthorizedTarget, AuthorizationFailure> {
        // Off means off: a full-access grant left from an earlier "on" never elevates or sources a link.
        delegationScopes.reconcileGlobalAutoApprove()
        var leaseResult = await authority.authorize(
            operation: operation,
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID
        )
        // Full access: a stored link capability is not a ceiling (`linkCapabilityCeiling`). Ensuring the
        // observer's full-access grant elevates its links in the authority; the stored link is unchanged.
        if case .failure(.capabilityDenied) = leaseResult,
           delegationScopes.authorization.elevatesLinkCapabilities(observerSessionID: observerEndpoint.sessionID)
        {
            _ = await ensureScopedLinkConsent()
            leaseResult = await authority.authorize(
                operation: operation, observerEndpoint: observerEndpoint, targetSessionID: targetSessionID
            )
        }
        let lease: DomainAgentSessionLinkLease
        switch leaseResult {
        case let .success(value):
            lease = value
        case .failure(.noActiveLink):
            guard allowLinkEstablishment else { return .failure(.denied) }
            // `linkRequired` is a permission gate: full access establishes the ordinary managed link.
            guard let established = await establishFullAccessLink(
                operation: operation, observerEndpoint: observerEndpoint, targetSessionID: targetSessionID
            ) else { return .failure(.denied) }
            lease = established
        case let .failure(error):
            if error == .capabilityDenied, operation.requiredMonitorCapability == .manage {
                if operation == .monitorSetModel {
                    guard case let .success(watch) = await authority.authorize(
                        operation: .monitorPoll, observerEndpoint: observerEndpoint,
                        targetSessionID: targetSessionID
                    ), modelEndpoints(for: watch) != nil else { return .failure(.denied) }
                    return .failure(.managementNotGranted)
                }
                return await managementNotGrantedOrDenied(
                    observerEndpoint: observerEndpoint,
                    targetSessionID: targetSessionID
                )
            }
            return .failure(AuthorizationFailure(error))
        }
        if operation == .monitorSetModel {
            guard let candidate = modelEndpoints(for: lease) else { return .failure(.denied) }
            return .success(AuthorizedTarget(lease: lease, candidate: candidate))
        }
        guard let candidate = await revalidateEndpoints(for: lease) else {
            return .failure(.denied)
        }
        return .success(AuthorizedTarget(lease: lease, candidate: candidate))
    }

    /// Full access (`OverseerAuthorizationEngine.fullAccessLinkSource`): a missing link is not a
    /// permission barrier. Establishes the ordinary managed link through the delegated durable Add, with
    /// the full-access grant as its source scope (turning full access off revokes the grant and, with it,
    /// this link), then authorizes the operation normally. Transport integrity still applies: exactly one
    /// live target endpoint, a live observer endpoint, no self-link, and every Add commit fence.
    private func establishFullAccessLink(
        operation: DomainAgentSessionTargetOperation,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID
    ) async -> DomainAgentSessionLinkLease? {
        let engine = delegationScopes.authorization
        guard let host, targetSessionID != observerEndpoint.sessionID,
              let source = engine.fullAccessLinkSource(observerSessionID: observerEndpoint.sessionID)
        else { return nil }
        let candidates = host.agentSessionLinkCandidates()
        let targets = candidates.filter { $0.sessionID == targetSessionID }
        guard targets.count == 1, let target = targets.first,
              candidates.contains(where: { $0.domainEndpoint == observerEndpoint })
        else { return nil }
        let sourceScopeID = source.id
        switch await addDelegatedMonitorLink(
            observerEndpoint: observerEndpoint,
            targetEndpoint: target.domainEndpoint,
            authorization: AgentSessionLinkDelegatedAddAuthorization(
                sourceScopeID: sourceScopeID,
                isCurrent: { engine.isFullAccessLinkSourceCurrent(sourceScopeID) }
            )
        ) {
        case .added, .alreadyLinked:
            break
        default:
            return nil
        }
        guard case let .success(lease) = await authority.authorize(
            operation: operation, observerEndpoint: observerEndpoint, targetSessionID: targetSessionID
        ) else { return nil }
        return lease
    }

    /// Tells "linked, but management was not granted" apart from "not linked" for one management
    /// operation, by proving the plain watch grant through the ordinary path. A link that is gone or
    /// drifted keeps the indistinguishable denial.
    private func managementNotGrantedOrDenied(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID
    ) async -> Result<AuthorizedTarget, AuthorizationFailure> {
        switch await authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID
        ) {
        case .success:
            .failure(.managementNotGranted)
        case let .failure(failure):
            .failure(failure)
        }
    }

    /// All-or-nothing authorization for a multi-target request.
    ///
    /// Every requested target is authorized and revalidated before any snapshot is returned, so a
    /// response can never mix authorized rows with a denial for another requested UUID.
    func authorizeTargets(
        operation: DomainAgentSessionTargetOperation,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionIDs: [UUID]
    ) async -> Result<[AuthorizedTarget], AuthorizationFailure> {
        var authorized: [AuthorizedTarget] = []
        authorized.reserveCapacity(targetSessionIDs.count)
        for targetSessionID in targetSessionIDs {
            switch await authorizeTarget(
                operation: operation,
                observerEndpoint: observerEndpoint,
                targetSessionID: targetSessionID
            ) {
            case let .success(target):
                authorized.append(target)
            case let .failure(failure):
                return .failure(failure)
            }
        }
        return .success(authorized)
    }

    /// Byte-for-byte, generation-for-generation revalidation of both endpoints of one lease, plus a
    /// re-check of the observer's *current* capability to oversee.
    ///
    /// Identity equality alone is not enough. A session keeps the same endpoint incarnation when it
    /// is attached to external MCP control or when its effective role/tool policy changes, so an
    /// identity-only check would let a session that can no longer be granted oversight keep
    /// exercising a grant it was given earlier.
    ///
    /// - Returns: the live target candidate, or `nil` after revoking whatever became invalid.
    func revalidateEndpoints(
        for lease: DomainAgentSessionLinkLease
    ) async -> AgentSessionLinkEndpointCandidate? {
        guard let host else { return nil }
        // A deleted transcript is not operable, whatever the candidate sweep still says. The tombstone
        // outlives the tab, so this check also covers the window between the file being removed and
        // the view model tearing the endpoint down.
        let registry = AgentSessionDeletionRegistry.shared
        if registry.isPermanentlyDeleted(sessionID: lease.target.sessionID) {
            await invalidate(endpoint: lease.target, reason: .sessionDeleted)
            return nil
        }
        if registry.isPermanentlyDeleted(sessionID: lease.observer.sessionID) {
            await invalidate(endpoint: lease.observer, reason: .sessionDeleted)
            return nil
        }
        // A deletion that is only running denies this operation and leaves the grant alone. Invalidating
        // here would revoke the link — and delete its saved row — for an attempt that can still fail.
        if registry.isDeletionInProgress(sessionID: lease.target.sessionID)
            || registry.isDeletionInProgress(sessionID: lease.observer.sessionID)
        {
            return nil
        }
        let candidates = host.agentSessionLinkCandidates()
        let liveTarget = candidates.first { $0.domainEndpoint == lease.target }
        let liveObserver = candidates.first { $0.domainEndpoint == lease.observer }

        // Fail closed and eagerly: a missed lifecycle hook must not leave an operable grant behind.
        if liveObserver == nil {
            await invalidate(endpoint: lease.observer, reason: .observerIdentityDrift)
        }
        if liveTarget == nil {
            await invalidate(endpoint: lease.target, reason: .targetIdentityDrift)
        }
        guard let liveTarget, let liveObserver else { return nil }

        guard await revalidateObserverCapability(liveObserver), self.host === host,
              let current = host.agentSessionLinkCandidate(for: liveTarget.domainEndpoint, includeLocation: false),
              targetResolveFailure(for: current, observerSessionID: lease.observer.sessionID) == nil
        else { return nil }
        return current
    }

    /// Re-checks one live observer's capability, revoking its outbound grants on permanent loss.
    ///
    /// - Returns: `true` when the observer may proceed.
    @discardableResult
    private func revalidateObserverCapability(
        _ observer: AgentSessionLinkEndpointCandidate
    ) async -> Bool {
        switch AgentSessionLinkEndpointEligibility.observerOperationEligibility(
            observer.eligibilityInput,
            roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
        ) {
        case .eligible:
            return true
        case .transientlyUnavailable:
            // Same session, momentary state: deny this operation but keep the grant.
            return false
        case .disqualified:
            await revokeOutboundLinks(
                observerEndpoint: observer.domainEndpoint,
                reason: .observerNoLongerEligible
            )
            return false
        }
    }

    /// Revokes only the links this exact endpoint incarnation *observes through*.
    ///
    /// Deliberately not `invalidate(endpoint:)`: that would also drop links where this session is the
    /// target, and being observed requires no outbound eligibility at all. An incarnation that loses
    /// the ability to oversee must keep being overseeable and must not revoke a live sibling's grants.
    private func revokeOutboundLinks(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        reason: DomainAgentSessionLinkRevocationReason
    ) async {
        let capturedBookkeeping = bookkeepingByReference
        let inventory = await authority.links(forObserverEndpoint: observerEndpoint)
        guard !inventory.isEmpty else { return }
        var notices: [DomainAgentSessionLinkRevocationNotice] = []
        for item in inventory.items {
            if case let .revoked(notice) = await authority.revoke(
                linkID: item.linkID,
                generation: item.generation,
                reason: reason
            ) {
                notices.append(notice)
            }
        }
        await reconcile(after: notices, capturedBookkeeping: capturedBookkeeping)
    }

    /// Synchronous endpoint fence for preparation and commits that already own consent.
    func exactOverseeRequesterIsCurrent(_ endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard !isFrozenForTermination, !Task.isCancelled,
              let candidate = host?.agentSessionLinkCandidate(for: endpoint, includeLocation: false),
              candidate.domainEndpoint == endpoint else { return false }
        return AgentSessionLinkEndpointEligibility.addDisabledReason(
            candidate.eligibilityInput, roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
        ) == nil
    }

    /// Resolves and re-checks the caller for a targetless operation.
    ///
    /// `list` presents no per-target proof, so without this it would remain callable by an observer
    /// that had already lost the capability. The lookup is by exact endpoint rather than by session
    /// UUID: a duplicate live incarnation must not satisfy the check on the granted one's behalf.
    func revalidateObserver(
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> Bool {
        guard let host else { return false }
        let registry = AgentSessionDeletionRegistry.shared
        if registry.isPermanentlyDeleted(sessionID: endpoint.sessionID) {
            await invalidate(endpoint: endpoint, reason: .sessionDeleted)
            return false
        }
        if registry.isDeletionInProgress(sessionID: endpoint.sessionID) { return false }
        guard let observer = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false),
              observer.domainEndpoint == endpoint
        else {
            await invalidate(endpoint: endpoint, reason: .observerIdentityDrift)
            return false
        }
        return await revalidateObserverCapability(observer)
    }

    /// Authoritative outbound inventory for a targetless `list`.
    ///
    /// Linked observers list their own grant set. An explicitly activated eligible caller may also
    /// inspect its own empty set; activation never supplies authority over a target.
    func inventory(
        forObserverEndpoint observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> Result<DomainAgentSessionLinkInventory, AuthorizationFailure> {
        guard await revalidateObserver(endpoint: observerEndpoint) else {
            return .failure(.denied)
        }
        let result = await authority.authorizeInventory(observerEndpoint: observerEndpoint)
        if case .failure(.noActiveLink) = result,
           let activation = overseerBootstrapState(for: observerEndpoint)?.activation,
           activation.endpoint == observerEndpoint
        {
            // Activation admits discovery of the caller's own empty set, never any target action.
            // Keep the domain's link-only authorization unchanged for unactivated inbound callers.
            let inventory = await authority.links(forObserverEndpoint: observerEndpoint)
            guard await revalidateObserver(endpoint: observerEndpoint),
                  overseerBootstrapState(for: observerEndpoint)?.activation == activation,
                  !isFrozenForTermination else { return .failure(.denied) }
            return .success(inventory)
        }
        return result.mapError(AuthorizationFailure.init)
    }

    func setWaitingOn(
        summary: String?,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> Bool {
        guard let host,
              host.agentSessionLinkCandidates().contains(where: { $0.domainEndpoint == endpoint }),
              await authority.hasActiveLink(endpoint: endpoint)
        else { return false }
        let value: DomainAgentSessionWaitingOn?
        if let summary {
            guard let waitingOn = DomainAgentSessionWaitingOn(summary: summary, declaredAt: now()) else {
                return false
            }
            value = waitingOn
        } else {
            value = nil
        }
        return host.agentSessionLinkSetWaitingOn(value, for: endpoint)
    }

    /// Current sanitized target state plus a freshly minted successor wait cursor.
    /// Whether the exact grant behind `lease` currently carries the user's management delegation.
    ///
    /// Presentation for the observer's own results only; every management operation still proves
    /// management through its own lease and fence. A stale generation or drifted endpoint answers
    /// `false`, never another grant's state.
    func managementIsGranted(for lease: DomainAgentSessionLinkLease) async -> Bool {
        guard let grant = await authority.activeGrant(for: lease.reference),
              grant.observer == lease.observer,
              grant.target == lease.target
        else { return false }
        return grant.capabilities.contains(.manage)
            || delegationScopes.authorization.elevatesLinkCapabilities(observerSessionID: lease.observer.sessionID, issue: false)
    }

    /// Loads durable child metadata once for the batch, then publishes the resulting target
    /// snapshots before a poll or wait reads the authority. Each captured owner gets one exact read.
    func refreshLaneBoardCensus(for targets: [AuthorizedTarget]) async {
        guard let host, !targets.isEmpty else { return }
        let owners = targets.compactMap { target -> TargetPublicationChain? in
            guard let chain = chains[target.lease.target.sessionID],
                  chain.endpoint == target.lease.target else { return nil }
            return chain
        }
        await host.agentSessionLinkRefreshSubagentCensus(for: targets.map(\.candidate))
        let publications = owners.compactMap { chain -> Task<Void, Never>? in
            guard chains[chain.endpoint.sessionID] === chain else { return nil }
            let candidate = host.agentSessionLinkCandidate(for: chain.endpoint, includeLocation: false)
            // No suspension between the exact host read and ownership-guarded sampling.
            publishTargetSnapshot(endpoint: chain.endpoint, originatingChain: chain, lookup: .resolved(candidate))
            return chain.tail
        }
        for publication in publications {
            await publication.value
        }
    }

    func targetState(
        for lease: DomainAgentSessionLinkLease
    ) async -> DomainAgentSessionLinkTargetState? {
        await authority.targetState(for: lease)
    }

    /// Clear only genuinely gone incarnations after their input forwarding has settled.
    private func retireLocalInput(for endpoints: [DomainAgentSessionLinkEndpointIdentity]) async {
        for endpoint in endpoints {
            while let forwarding = localInputReleaseTasks[endpoint] {
                await forwarding.value
            }
            guard let generation = localInputGenerations[endpoint],
                  host?.agentSessionLinkCandidates().contains(where: {
                      $0.domainEndpoint == endpoint && !$0.isClosing
                  }) != true,
                  await authority.forgetLocalInput(.init(endpoint: endpoint, generation: generation)),
                  localInputGenerations[endpoint] == generation else { continue }
            localInputGenerations.removeValue(forKey: endpoint)
        }
    }

    func captureWaitInput(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> DomainAgentSessionLinkWaitInput {
        .init(endpoint: endpoint, generation: localInputGenerations[endpoint, default: 0])
    }

    /// Called synchronously at composer acceptance, before any host steering drain can start.
    @discardableResult
    func acceptLocalInput(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Task<Void, Never> {
        let generation = localInputGenerations[endpoint, default: 0] + 1
        localInputGenerations[endpoint] = generation
        let previous = localInputReleaseTasks[endpoint]
        let authority = authority
        let task = Task { [weak self] in
            await previous?.value
            await authority.acceptLocalInput(.init(endpoint: endpoint, generation: generation))
            if self?.localInputGenerations[endpoint] == generation {
                self?.localInputReleaseTasks.removeValue(forKey: endpoint)
            }
        }
        localInputReleaseTasks[endpoint] = task
        return task
    }

    func resolveWaitCursorTargets(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        cursors: [String]
    ) async -> Result<[UUID], DomainAgentSessionLinkError> {
        await authority.resolveWaitCursorTargets(observerEndpoint: observerEndpoint, cursors: cursors)
    }

    /// Bounded, event-driven wait. The authority owns one-waiter admission and atomic multi-target
    /// slot reservation; record the observation only once the authority admits it.
    func wait(
        requests: [DomainAgentSessionLinkWaitRequest],
        until predicate: DomainAgentSessionLinkWaitPredicate,
        timeoutSeconds: TimeInterval,
        observerInput: DomainAgentSessionLinkWaitInput? = nil
    ) async -> DomainAgentSessionLinkWaitResult {
        if let observerInput {
            // A post-acceptance request must not overtake the already-installed actor forwarding.
            await localInputReleaseTasks[observerInput.endpoint]?.value
        }
        let onAdmission: (@Sendable () -> Void)? = activityRecorder.map { recorder in
            { @Sendable in
                recorder.record(.watch, links: requests.map(\.lease.activityLink))
            }
        }
        return await authority.wait(
            requests: requests, until: predicate, timeoutSeconds: timeoutSeconds,
            observerInput: observerInput, onAdmission: onAdmission
        )
    }

    func openReadCursor(
        lease: DomainAgentSessionLinkLease,
        anchor: DomainAgentSessionLinkReadAnchor,
        direction: DomainAgentSessionLinkReadDirection
    ) async -> Result<DomainAgentSessionLinkReadCursorState, DomainAgentSessionLinkError> {
        await authority.openReadCursor(lease: lease, anchor: anchor, direction: direction)
    }

    func resolveReadCursor(
        lease: DomainAgentSessionLinkLease,
        opaqueCursor: String
    ) async -> DomainAgentSessionLinkReadCursorDisposition {
        await authority.resolveReadCursor(lease: lease, opaqueCursor: opaqueCursor)
    }

    /// Whether the exact caller endpoint incarnation currently holds at least one outbound link.
    ///
    /// This remains the live readiness and authorization input for observer operations. Dynamic tool
    /// visibility uses the separate exact-link predicate below, so an inbound-only caller can reach
    /// its narrow inverse operation without acquiring outbound oversight.
    func hasActiveOutboundLink(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> Bool {
        await authority.hasActiveOutboundLink(observerEndpoint: observerEndpoint)
    }

    /// Whether the exact caller endpoint holds any inbound or outbound grant.
    ///
    /// Catalog visibility only. Observer operations continue to authorize through the outbound-only
    /// paths above, and `request_attention` continues to authorize through its exact inverse proof.
    func hasActiveLink(endpoint: DomainAgentSessionLinkEndpointIdentity) async -> Bool {
        await authority.hasActiveLink(endpoint: endpoint)
    }

    /// Exact-pair active link for delegation-scope `link` (report as-is, never upgrade) and `unlink`
    /// (reference for the ordinary Stop). Bookkeeping only: the scope authority already authorized
    /// the operation, and Add/Stop below remain the only mutation paths.
    func delegationActiveLink(observerSessionID: UUID, targetSessionID: UUID) async -> DomainAgentSessionLinkInventoryItem? {
        await authority.links(forObserver: observerSessionID).items.first { $0.targetSessionID == targetSessionID }
    }

    // MARK: - Sanitized read

    /// Reads one sanitized transcript page for an already-authorized, already-revalidated target.
    func transcriptPage(
        for target: AuthorizedTarget,
        anchor: AgentSessionLinkTranscriptAnchor?,
        direction: AgentSessionLinkReadDirectionInput,
        maxItems: Int,
        maxOutputBytes: Int
    ) async -> Result<AgentSessionLinkTranscriptPage, AgentSessionLinkReadUnavailableReason> {
        guard let host else { return .failure(.endpointInvalidated) }
        return await host.agentSessionLinkTranscriptPage(
            for: target.candidate,
            anchor: anchor,
            direction: direction,
            maxItems: maxItems,
            maxOutputBytes: maxOutputBytes,
            readerSessionID: target.lease.observer.sessionID
        )
    }

    // MARK: - Atomic idle-only send

    /// Why a send never reached the delivery transaction at all.
    ///
    /// These are distinct from `AgentSessionLinkSendFailure`: they are decided by the authority's
    /// ledger before the target is touched, so no target state was ever inspected or mutated.
    enum SendRejection: String, Equatable {
        case idempotencyConflict = "idempotency_conflict"
        case sendAlreadyInProgress = "send_already_in_progress"
        /// Transient saturation of the in-flight send limit. Keeps the original wire string because
        /// this is the case its "try again shortly" wording was always true for.
        case deliveryLedgerFull = "delivery_ledger_full"
        /// Exhaustion of the retained settled-outcome limit. A separate result because it is not
        /// transient: only revoking a link generation or restarting the runtime releases retained
        /// outcomes, so a caller that treats it as a retry signal spins forever.
        case deliveryLedgerExhausted = "delivery_ledger_exhausted"
        case shuttingDown = "shutting_down"
        case denied
    }

    enum SendOutcome: Equatable {
        /// A durably accepted delivery, or the exact stored receipt for a duplicate retry.
        case receipt(DomainAgentSessionLinkSendReceipt)
        /// The transaction ran and refused without delivering.
        case blocked(AgentSessionLinkSendFailure)
        /// The ledger refused before the transaction started.
        case rejected(SendRejection)
        /// The caller named a workflow nothing currently answers to. A caller mistake rather than an
        /// operational state, so the service raises it as an invalid parameter; the reservation it
        /// was resolving for is abandoned, leaving the key free for a corrected retry.
        case workflowUnavailable(reference: String)
    }

    enum StopOutcome: Equatable {
        case receipt(DomainAgentSessionLinkStopReceipt)
        case blocked(AgentSessionLinkSendFailure)
        case indeterminate
        case rejected(SendRejection)
    }

    /// How the one-shot workflow for one delivery is supplied.
    private enum SendWorkflowInput {
        /// An immediate send: the caller's reference, resolved only after the ledger has answered.
        case unresolved(AgentWorkflowReference?)
        /// A queued drain: resolved and frozen when the entry was admitted, never re-read. Re-reading
        /// the store at delivery time would let a rename or delete change what the user authorized.
        case resolved(AgentWorkflowDefinition?)
    }

    /// Which delivery one ledger-backed call performs.
    private enum DeliveryKind {
        /// Ordinary attributed coordination (`send`): idle-only, coordination framing.
        case attributedSend
        /// The user-delegated `steer`: management framing, active or idle target, and a commit fence
        /// that also re-proves the management delegation.
        case managedSteer
    }

    /// Main-actor hooks a queued drain installs around the authority commit fence.
    ///
    /// Immediate sends pass none: there is no pending entry to invalidate, so the fence is the
    /// authority's alone.
    private struct SendCommitFence {
        /// Runs immediately before the authority hop. `false` abandons the delivery with no target
        /// mutation; `true` closes the cancellation window for good.
        let willCommit: @MainActor () -> Bool
        /// Runs immediately after a successful commit, still on the main actor.
        let didCommit: @MainActor () -> Void
    }

    /// Orchestrates one attributed send across the authority ledger and the target's MainActor.
    ///
    /// The reservation is settled on exactly one path: a delivered outcome retains a stable receipt,
    /// and every refusal abandons the reservation so a later retry with the same key may proceed.
    /// A retry after a *delivered* send replays the stored receipt instead of delivering twice.
    ///
    /// A named workflow is resolved *after* the ledger answers, never before. An already-settled key
    /// replays its stored receipt without a workflow lookup, so a retry stays idempotent even if the
    /// workflow it originally named has since been renamed or deleted.
    func send(
        target: AuthorizedTarget,
        message: String,
        idempotencyKey: String,
        workflowReference: AgentWorkflowReference?
    ) async -> SendOutcome {
        await performSend(
            target: target,
            message: message,
            idempotencyKey: idempotencyKey,
            messageDigest: AgentSessionLinkMessageDigest.digest(
                message: message,
                workflowSelector: AgentWorkflowReference.canonicalSelector(for: workflowReference)
            ),
            workflow: .unresolved(workflowReference),
            commitFence: nil
        )
    }

    /// One managed steer: the user's management delegation, the shared exactly-once ledger, and the
    /// target's own provider routing.
    ///
    /// `target` must have been authorized for `.monitorSteer`; its `.manage` lease is what the ledger
    /// reserves under, and the commit fence re-proves management at the linearization point, so a
    /// withdrawal that wins the race delivers nothing. A retry with the same key replays the stored
    /// receipt instead of steering twice.
    func steer(
        target: AuthorizedTarget,
        message: String,
        idempotencyKey: String
    ) async -> SendOutcome {
        await performSend(
            target: target,
            message: message,
            idempotencyKey: idempotencyKey,
            messageDigest: AgentSessionLinkMessageDigest.steerDigest(message: message),
            workflow: .resolved(nil),
            commitFence: nil,
            delivery: .managedSteer
        )
    }

    /// The single delivery path an immediate `send`, a queued drain, and a managed `steer` run
    /// through.
    ///
    /// - Parameters:
    ///   - messageDigest: the caller's canonical request identity. Passed in rather than derived so a
    ///     queued entry commits under the digest it was admitted with, not one recomputed from a
    ///     workflow selector it no longer holds.
    private func performSend(
        target: AuthorizedTarget,
        message: String,
        idempotencyKey: String,
        messageDigest: String,
        workflow workflowInput: SendWorkflowInput,
        commitFence: SendCommitFence?,
        startStopFence: AgentRunStartStopFence? = nil,
        delivery: DeliveryKind = .attributedSend
    ) async -> SendOutcome {
        guard let host else { return .rejected(.denied) }
        // The observer's own live candidate supplies the attribution name. Requiring an exact
        // identity match here means a drifted observer cannot have its send attributed to the
        // incarnation that was granted the link.
        guard let observer = await authorizedObserver(target: target, host: host) else { return .rejected(.denied) }

        // Managed task assignment includes idle sends and create_lane's first task, not just
        // steer. Sample exact management authority and require it again at the final dispatch fence.
        let managedTargets = await authority.managedObservationTargetsIfValid(leases: [target.lease])
        let requiresManagement = delivery == .managedSteer || managedTargets?.contains(target.candidate.sessionID) == true
        let disposition = await authority.beginSend(
            lease: target.lease,
            idempotencyKey: idempotencyKey,
            messageDigest: messageDigest
        )
        let reservation: DomainAgentSessionLinkSendReservation
        switch admitSendReservation(disposition) {
        case let .reserved(value): reservation = value
        case let .settled(outcome): return outcome
        }

        // Only a *fresh* reservation resolves a workflow, and only after the link was authorized:
        // resolving earlier would let an unauthorized caller learn which workflows exist, and
        // resolving on the duplicate path would fail a legitimate retry over a workflow the user
        // edited away. Resolution is a synchronous read of the main-actor store, so it introduces no
        // new suspension point between the reservation and the transaction's own fences.
        var workflow: AgentWorkflowDefinition?
        switch workflowInput {
        case let .resolved(value):
            workflow = value
        case let .unresolved(workflowReference):
            if let workflowReference {
                guard let resolved = workflowReference.resolved() else {
                    // Nothing is staged yet, so releasing the reservation is the whole rollback: no
                    // row, no transcript mutation, and the same key may be retried with a valid
                    // reference.
                    await authority.abandonSend(reservation: reservation)
                    // Releasing a reservation is a ledger settlement like any other. Skipping the
                    // trigger here would strand every entry parked on this link's in-flight send or
                    // on authority-wide saturation, because the slot this call just freed produced
                    // no other event.
                    notePendingSendLedgerSettled(on: target.lease.reference)
                    return .workflowUnavailable(reference: workflowReference.reference)
                }
                workflow = resolved
            }
        }

        var request = AgentSessionLinkSendRequest(
            linkID: target.lease.linkID,
            linkGeneration: target.lease.linkGeneration,
            // The exact granted incarnation, not its session UUID. The transaction crosses two awaits
            // after this point, and only the full identity can prove the observer that was
            // authorized is still the observer that exists.
            observerEndpoint: target.lease.observer,
            observerDisplayName: observer.resolvedDisplayName,
            message: message,
            workflow: workflow,
            framing: requiresManagement ? .management : .coordination
        )
        request.startStopFence = startStopFence
        // Keep the host that supplied this exact candidate through the send transaction. The
        // host itself still fences window teardown and both endpoint incarnations at every probe.
        let liveness: AgentSessionLinkSendLivenessProbe = {
            host.agentSessionLinkSendLiveness(
                observer: request.observerEndpoint,
                target: target.lease.target
            )
        }
        let authority = authority
        let commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome = {
            // A queued drain's cancellation cutoff, taken synchronously on the bridge's main
            // actor immediately before the authority hop. Refusing here is indistinguishable
            // from losing the authority race: nothing is staged yet, so the delivery unwinds
            // with no transcript mutation at all.
            if let commitFence, !commitFence.willCommit() {
                return .linkRevoked
            }
            let outcome = await AgentSessionLinkSendCommitOutcome(
                authority.commitSendAuthorization(
                    reservation: reservation,
                    linkGeneration: reservation.linkGeneration,
                    requiresManagement: requiresManagement
                )
            )
            if outcome == .committed {
                commitFence?.didCommit()
            }
            return outcome
        }
        let outcome: AgentSessionLinkSendTransactionOutcome = switch delivery {
        case .attributedSend:
            await host.agentSessionLinkPerformSend(
                to: target.candidate,
                request: request,
                liveness: liveness,
                commitAuthorization: commitAuthorization
            )
        case .managedSteer:
            await host.agentSessionLinkPerformSteer(
                to: target.candidate,
                request: request,
                liveness: liveness,
                commitAuthorization: commitAuthorization
            )
        }

        return await settleSendOutcome(outcome, target: target, reservation: reservation, includeCompactionStatus: false)
    }

    // MARK: - Configuration-only model selection

    nonisolated static var invalidModelIDMessage: String {
        AgentModelCatalogRuntime.AdmissionError.invalidID.message
    }

    nonisolated static func isValidModelID(_ raw: String) -> Bool {
        guard let id = AgentModelSelectionID.parse(raw), id.rawValue == raw,
              AgentProviderKind(rawValue: id.agentRaw) != nil else { return false }
        return true
    }

    private func modelEndpoints(for lease: DomainAgentSessionLinkLease) -> AgentSessionLinkEndpointCandidate? {
        guard !isFrozenForTermination, !Task.isCancelled, let host,
              let observer = host.agentSessionLinkModelCandidate(for: lease.observer),
              let target = host.agentSessionLinkModelCandidate(for: lease.target),
              observer.domainEndpoint == lease.observer, target.domainEndpoint == lease.target,
              !observer.isClosing, !target.isClosing,
              targetResolveFailure(for: target, observerSessionID: lease.observer.sessionID) == nil,
              !observer.isDeletionInProgress, !target.isDeletionInProgress,
              AgentSessionLinkEndpointEligibility.observerOperationEligibility(
                  observer.eligibilityInput,
                  roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
              ) == .eligible
        else { return nil }
        return target
    }

    func setModel(target: AuthorizedTarget, modelID: String) async -> AgentSessionLinkModelOutcome {
        guard let host, target.lease.capability == .manage,
              modelEndpoints(for: target.lease) != nil else { return .blocked(.linkRevoked) }
        // Retain the host and the ORIGINAL lease through routing. The only final authority hop
        // occurs inside the target transaction; never reacquire a grant after revoke/relink.
        return await host.agentSessionLinkPerformSetModel(
            to: target.candidate, modelID: modelID,
            liveness: { [self] in
                let live = modelEndpoints(for: target.lease) != nil
                return AgentSessionLinkSendLiveness(
                    observerEndpointIsLive: live, targetEndpointIsLive: live,
                    targetWindowIsClosing: isFrozenForTermination
                )
            },
            reauthorize: { [self] in
                guard !isFrozenForTermination, !Task.isCancelled else { return .shuttingDown }
                let error = await authority.validate(lease: target.lease)
                guard !isFrozenForTermination, !Task.isCancelled else { return .shuttingDown }
                switch error {
                case nil: return .committed
                case .capabilityDenied?: return .managementRevoked
                case .runtimeShuttingDown?: return .shuttingDown
                default: return .linkRevoked
                }
            }
        )
    }

    // MARK: - Overseer compaction

    private func settleSendOutcome(
        _ outcome: AgentSessionLinkSendTransactionOutcome,
        target: AuthorizedTarget,
        reservation: DomainAgentSessionLinkSendReservation,
        includeCompactionStatus: Bool
    ) async -> SendOutcome {
        switch outcome {
        case let .delivered(delivery):
            let receipt = DomainAgentSessionLinkSendReceipt(
                targetSessionID: target.lease.target.sessionID,
                targetItemID: delivery.targetItemID.uuidString,
                acceptedAt: delivery.acceptedAt,
                deliveryState: delivery.deliveryState,
                resultingRunState: delivery.resultingRunState,
                compactionRunsInBackground: includeCompactionStatus ? delivery.compactionRunsInBackground : false
            )
            await authority.completeSend(reservation: reservation, receipt: receipt)
            if delivery.deliveryState != .runStartFailed {
                recordInstruction(target.lease, at: delivery.acceptedAt)
            }
            publishTargetSnapshot(forTargetSession: target.lease.target.sessionID)
            notePendingSendLedgerSettled(on: target.lease.reference)
            return .receipt(receipt)
        case let .blocked(failure):
            if failure.isDeliveryIndeterminate {
                await authority.settleIndeterminateSend(reservation: reservation)
            } else {
                await authority.abandonSend(reservation: reservation)
            }
            notePendingSendLedgerSettled(on: target.lease.reference)
            return .blocked(failure)
        }
    }

    private enum SendReservationAdmission {
        case reserved(DomainAgentSessionLinkSendReservation)
        case settled(SendOutcome)
    }

    private func admitSendReservation(_ disposition: DomainAgentSessionLinkSendReservationDisposition) -> SendReservationAdmission {
        switch disposition {
        case let .reserved(value):
            .reserved(value)
        case let .duplicate(receipt):
            .settled(.receipt(receipt))
        case .inProgress:
            .settled(.rejected(.sendAlreadyInProgress))
        case .indeterminate:
            // A spent key whose durable outcome was never established. Replaying the same terminal
            // answer is the only safe response: there is no receipt to return and re-delivering could
            // duplicate a row that did commit.
            .settled(.blocked(.persistenceIndeterminate))
        case .conflict:
            .settled(.rejected(.idempotencyConflict))
        case .inFlightLimitReached:
            .settled(.rejected(.deliveryLedgerFull))
        case .retainedOutcomeLimitReached:
            .settled(.rejected(.deliveryLedgerExhausted))
        case let .rejected(error):
            .settled(.rejected(error == .runtimeShuttingDown ? .shuttingDown : .denied))
        }
    }

    private func authorizedObserver(
        target: AuthorizedTarget, host: AgentSessionLinkEndpointHost
    ) async -> AgentSessionLinkEndpointCandidate? {
        guard let observer = host.agentSessionLinkCandidates()
            .first(where: { $0.domainEndpoint == target.lease.observer })
        else {
            await invalidate(endpoint: target.lease.observer, reason: .observerIdentityDrift)
            return nil
        }
        return observer
    }

    /// Orchestrates one overseer compaction across the authority ledger and the target's MainActor.
    ///
    /// The send ledger is reused as-is: the lease carries the same `send_when_idle` capability, and
    /// the domain-separated compact digest makes a key already spent on a send an
    /// `idempotency_conflict` rather than a replay. A duplicate retry replays the stored receipt
    /// without reaching the target, and every settlement re-drives parked queued sends, because a
    /// compaction occupies the same authority-wide in-flight slots.
    func compact(target: AuthorizedTarget, idempotencyKey: String) async -> SendOutcome {
        guard let host else { return .rejected(.denied) }
        guard let observer = await authorizedObserver(target: target, host: host) else { return .rejected(.denied) }

        let reservation: DomainAgentSessionLinkSendReservation
        switch await admitSendReservation(authority.beginSend(
            lease: target.lease,
            idempotencyKey: idempotencyKey,
            messageDigest: AgentSessionLinkMessageDigest.compactDigest()
        )) {
        case let .reserved(value): reservation = value
        case let .settled(outcome): return outcome
        }

        let request = AgentSessionLinkCompactRequest(
            linkID: target.lease.linkID,
            linkGeneration: target.lease.linkGeneration,
            observerEndpoint: target.lease.observer,
            observerDisplayName: observer.resolvedDisplayName
        )
        // Keep the host that supplied this candidate through the same persistence and provider
        // suspensions as send. The host still re-proves both exact endpoints on every probe.
        let liveness: AgentSessionLinkSendLivenessProbe = {
            host.agentSessionLinkSendLiveness(
                observer: request.observerEndpoint,
                target: target.lease.target
            )
        }
        let authority = authority
        let outcome = await host.agentSessionLinkPerformCompact(
            to: target.candidate,
            request: request,
            liveness: liveness,
            commitAuthorization: {
                await AgentSessionLinkSendCommitOutcome(
                    authority.commitSendAuthorization(
                        reservation: reservation,
                        linkGeneration: reservation.linkGeneration
                    )
                )
            }
        )

        return await settleSendOutcome(outcome, target: target, reservation: reservation, includeCompactionStatus: true)
    }

    // MARK: - Overseer Stop

    func stop(target: AuthorizedTarget, idempotencyKey: String) async -> StopOutcome {
        guard let host else { return .rejected(.denied) }
        guard let observer = await authorizedObserver(target: target, host: host) else { return .rejected(.denied) }
        let reservation: DomainAgentSessionLinkSendReservation
        switch await authority.beginStop(lease: target.lease, idempotencyKey: idempotencyKey) {
        case let .reserved(value): reservation = value
        case let .duplicate(receipt): return .receipt(receipt)
        case .inProgress: return .rejected(.sendAlreadyInProgress)
        case .indeterminate: return .indeterminate
        case .conflict: return .rejected(.idempotencyConflict)
        case .inFlightLimitReached: return .rejected(.deliveryLedgerFull)
        case .retainedOutcomeLimitReached: return .rejected(.deliveryLedgerExhausted)
        case let .rejected(error):
            return .rejected(error == .runtimeShuttingDown ? .shuttingDown : .denied)
        }
        if Task.isCancelled {
            await authority.abandonSend(reservation: reservation)
            notePendingSendLedgerSettled(on: target.lease.reference)
            return .blocked(.targetBusy)
        }
        let request = AgentSessionLinkStopRequest(
            requestID: reservation.id,
            linkID: target.lease.linkID,
            linkGeneration: target.lease.linkGeneration,
            observerEndpoint: target.lease.observer,
            observerDisplayName: DomainAgentSessionLinkTextBudget.normalized(
                observer.resolvedDisplayName,
                maxBytes: DomainAgentSessionLinkTextBudget.displayNameMaxBytes
            )
        )
        let targetEndpoint = target.lease.target
        // Keep the validated host across Stop's authorization suspension, just as for send.
        // Its probe still re-proves both exact endpoints and the target window's closing state.
        let liveness: AgentSessionLinkSendLivenessProbe = {
            host.agentSessionLinkSendLiveness(
                observer: request.observerEndpoint, target: targetEndpoint
            )
        }
        let authority = authority
        let outcome = await host.agentSessionLinkPerformStop(
            to: target.candidate,
            request: request,
            liveness: liveness,
            queueHasCommittedDrain: { [weak self] in
                self?.hasCommittedInboundPendingSend(to: targetEndpoint) ?? true
            },
            withdrawInbound: { [weak self] in
                self?.withdrawCancellableInboundPendingSends(to: targetEndpoint) ?? false
            },
            commitAuthorization: {
                guard !Task.isCancelled else { return .unknownReservation }
                return await AgentSessionLinkSendCommitOutcome(authority.commitSendAuthorization(
                    reservation: reservation,
                    linkGeneration: reservation.linkGeneration,
                    requiresManagement: true
                ))
            }
        )
        switch outcome {
        case let .settled(receipt):
            await authority.completeStop(reservation: reservation, receipt: receipt)
            if receipt.result == .stopped {
                recordInstruction(target.lease, at: receipt.settledAt)
            }
            publishTargetSnapshot(forTargetSession: targetEndpoint.sessionID)
            notePendingSendLedgerSettled(on: target.lease.reference)
            return .receipt(receipt)
        case let .blocked(failure):
            await authority.abandonSend(reservation: reservation)
            notePendingSendLedgerSettled(on: target.lease.reference)
            return .blocked(failure)
        }
    }

    // MARK: - One pending send per link generation

    /// What a queue admission or cancellation produced.
    enum QueueOutcome: Equatable {
        /// The entry is now pending. `replaced` reports that it displaced a different key;
        /// `duplicate` reports an idempotent same-key, same-payload retry.
        case queued(replaced: Bool, duplicate: Bool)
        /// A queue-state result with no delivery attempt: `pending_send_exists`, `cancelled`,
        /// `not_pending`, `pending_send_mismatch`, or `too_late`.
        case result(AgentSessionLinkQueueResult)
        /// The ordinary send path answered: the entry drained immediately, the ledger replayed a
        /// settled outcome for its key, or admission itself was refused.
        case send(SendOutcome)
    }

    /// Admits one pre-authorized send for delivery when the target next becomes sendable.
    ///
    /// Admission carries no proof about the caller's own turn. The user's exact direct grant is the
    /// delegation, and the observer is responsible under the trusted prompt contract for queueing
    /// only in service of an explicit current or standing instruction from its own user. Everything
    /// structural — the link, both endpoint incarnations, the target's readiness — is proven again
    /// at every drain, because those facts genuinely can change.
    ///
    /// The order below is the contract. The slot is arbitrated before anything is resolved, so an
    /// idempotent retry never re-resolves a workflow; the ledger is consulted before the workflow is
    /// resolved, so an already-settled key replays even if the workflow it named is gone; and the
    /// slot is arbitrated a second time after those awaits, because both of them suspend.
    func queueSend(
        target: AuthorizedTarget,
        message: String,
        idempotencyKey: String,
        workflowReference: AgentWorkflowReference?,
        replacePending: Bool
    ) async -> QueueOutcome {
        guard !isFrozenForTermination else { return .send(.rejected(.shuttingDown)) }
        guard let host else { return .send(.rejected(.denied)) }
        // Exact granted incarnation only: a stale or duplicate live incarnation of the same session
        // UUID must not install an entry against a lease it was never granted.
        guard await authorizedObserver(target: target, host: host) != nil else { return .send(.rejected(.denied)) }

        let reference = target.lease.reference
        let digest = AgentSessionLinkMessageDigest.digest(
            message: message,
            workflowSelector: AgentWorkflowReference.canonicalSelector(for: workflowReference)
        )

        // First arbitration: short-circuits everything that needs no lookup at all.
        enum SlotArbitration {
            case install(replaced: Bool)
            case settled(QueueOutcome)
        }
        @MainActor func arbitrateSlot() async -> SlotArbitration {
            switch AgentSessionLinkPendingSend.slotDecision(
                current: pendingSendsByReference[reference],
                idempotencyKey: idempotencyKey,
                requestDigest: digest,
                replacePending: replacePending
            ) {
            case let .replay(revision):
                await .settled(drainAndReport(
                    reference: reference,
                    revision: revision,
                    replaced: false,
                    duplicate: true
                ))
            case .conflict:
                .settled(.send(.rejected(.idempotencyConflict)))
            case .occupied:
                .settled(.result(.pendingSendExists))
            case .tooLate:
                .settled(.result(.tooLate))
            case let .install(replaced):
                .install(replaced: replaced)
            }
        }
        switch await arbitrateSlot() {
        case .install: break
        case let .settled(outcome): return outcome
        }

        // Consulted before the workflow is resolved: a key whose delivery already settled has to
        // replay its stored outcome even when the workflow it originally named has since been
        // renamed or deleted. This reserves nothing, so no in-flight slot is held while the message
        // waits for the target.
        switch await authority.probeSend(
            lease: target.lease,
            idempotencyKey: idempotencyKey,
            messageDigest: digest
        ) {
        case .unused:
            break
        case let .duplicate(receipt):
            return .send(.receipt(receipt))
        case .inProgress:
            return .send(.rejected(.sendAlreadyInProgress))
        case .indeterminate:
            return .send(.blocked(.persistenceIndeterminate))
        case .conflict:
            return .send(.rejected(.idempotencyConflict))
        case let .rejected(error):
            return .send(.rejected(error == .runtimeShuttingDown ? .shuttingDown : .denied))
        }

        // Resolved before the slot is touched. A reference nothing answers to therefore leaves any
        // existing entry exactly as it was, which is the whole point of validating the replacement
        // in full before installing it.
        var workflow: AgentWorkflowDefinition?
        if let workflowReference {
            guard let resolved = workflowReference.resolved() else {
                return .send(.workflowUnavailable(reference: workflowReference.reference))
            }
            workflow = resolved
        }

        // Second arbitration. The probe suspended, so the entry this call decided to displace may
        // have drained, been cancelled, or been replaced meanwhile.
        let replaced: Bool
        switch await arbitrateSlot() {
        case let .install(wasReplaced): replaced = wasReplaced
        case let .settled(outcome): return outcome
        }

        // Atomic on the main actor: the old entry stops existing and the new one starts in the same
        // synchronous step, so no drain can ever observe a slot that is momentarily empty or doubly
        // occupied. A drain already suspended on the old revision compares out at its next fence.
        guard let startStopFence = host.agentSessionLinkStartStopFence(for: target.candidate) else {
            return .send(.blocked(.endpointStopFence))
        }
        if let workflow, !host.agentSessionLinkAdmitsWorkflow(workflow, for: target.candidate) {
            return .send(.blocked(.workflowUnavailable))
        }
        let entry = AgentSessionLinkPendingSend(
            revision: UUID(),
            reference: reference,
            observerEndpoint: target.lease.observer,
            targetSessionID: target.lease.target.sessionID,
            targetEndpoint: target.lease.target,
            startStopFence: startStopFence,
            message: message,
            idempotencyKey: idempotencyKey,
            requestDigest: digest,
            workflow: workflow,
            queuedAt: now()
        )
        pendingSendsByReference[reference] = entry
        pendingSendResultsByReference.removeValue(forKey: reference)
        return await drainAndReport(
            reference: reference,
            revision: entry.revision,
            replaced: replaced,
            duplicate: false
        )
    }

    /// Removes this link's pending entry, if the caller still identifies it and it has not crossed
    /// its commit cutoff.
    ///
    /// Four exact checks, and nothing at all about what started the caller's turn. The caller must
    /// present the exact granted observer incarnation — a drifted or duplicate one invalidates the
    /// endpoint instead of mutating a queue it does not hold the lease for. The entry must exist under
    /// this link's current reference, so a cancel aimed at a replaced generation removes nothing. Its
    /// `idempotency_key` must match the queued message, so a stale cancel cannot discard a newer
    /// replacement that took the slot. And the entry must still be in a cancellable phase: past the
    /// commit fence the send is no longer stoppable, and `too_late` is the only honest answer.
    func cancelPendingSend(
        target: AuthorizedTarget,
        idempotencyKey: String
    ) async -> QueueOutcome {
        guard let host else { return .send(.rejected(.denied)) }
        // Exact granted incarnation only, for the same reason admission requires it: a drifted or
        // duplicate incarnation must not mutate a queue it does not hold the lease for.
        guard await authorizedObserver(target: target, host: host) != nil else { return .send(.rejected(.denied)) }
        let reference = target.lease.reference
        guard let entry = pendingSendsByReference[reference] else { return .result(.notPending) }
        // Matched on both the current link reference and the key, so a stale cancel issued against an
        // entry that has since been replaced removes nothing.
        guard entry.idempotencyKey == idempotencyKey else { return .result(.pendingSendMismatch) }
        guard entry.phase.isCancellable else { return .result(.tooLate) }
        pendingSendsByReference.removeValue(forKey: reference)
        // A cancellation is a queue mutation like any other, so the outcome the slot was retaining
        // stops being current with it.
        pendingSendResultsByReference.removeValue(forKey: reference)
        return .result(.cancelled)
    }

    /// A committed inbound drain cannot be withdrawn and must win before Stop admission.
    func hasCommittedInboundPendingSend(to targetEndpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        pendingSendsByReference.values.contains {
            $0.addresses(targetEndpoint) && !$0.phase.isCancellable
        }
    }

    /// Synchronous post-fence arbitration for one exact target incarnation.
    /// A committed drain is past the withdrawal cutoff, so the caller must refuse Stop instead.
    @discardableResult
    func withdrawCancellableInboundPendingSends(
        to targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        requiringNoCommittedDrain: Bool = true
    ) -> Bool {
        let matching = pendingSendsByReference.filter { $0.value.addresses(targetEndpoint) }
        if requiringNoCommittedDrain, matching.values.contains(where: { !$0.phase.isCancellable }) {
            return false
        }
        for (reference, entry) in matching where entry.phase.isCancellable {
            clearPendingSend(
                reference: reference,
                revision: entry.revision,
                idempotencyKey: entry.idempotencyKey,
                retaining: .failed(.targetStopped)
            )
        }
        return true
    }

    /// This link's observer-facing queue state.
    func pendingSendProjection(
        for lease: DomainAgentSessionLinkLease
    ) -> AgentSessionLinkPendingSendProjection {
        AgentSessionLinkPendingSendProjection(
            pending: pendingSendsByReference[lease.reference],
            lastResult: pendingSendResultsByReference[lease.reference]
        )
    }

    /// Queue state for several leases at once, keyed by target session UUID.
    ///
    /// Exists for `wait`, which resumes off the main actor and needs one hop rather than one per
    /// target. Keyed by target session because that is how the response addresses its rows; the
    /// lookup itself is still generation-exact, so a lease whose link was revoked while the wait was
    /// parked simply contributes nothing.
    func pendingSendProjections(
        for leases: [DomainAgentSessionLinkLease]
    ) -> [UUID: AgentSessionLinkPendingSendProjection] {
        var result: [UUID: AgentSessionLinkPendingSendProjection] = [:]
        for lease in leases {
            let projection = pendingSendProjection(for: lease)
            guard !projection.isEmpty else { continue }
            result[lease.target.sessionID] = projection
        }
        return result
    }

    // MARK: Drain

    /// Runs one drain for a freshly installed or replayed entry and reports what it produced.
    ///
    /// A busy target leaves the entry pending and answers `queued`; an already-sendable one delivers
    /// through the ordinary send path and answers with that receipt, which is what makes
    /// `when_sendable` degrade to an immediate send rather than an extra round trip.
    private func drainAndReport(
        reference: DomainAgentSessionLinkReference,
        revision: UUID,
        replaced: Bool,
        duplicate: Bool
    ) async -> QueueOutcome {
        await drainPendingSend(reference: reference)
        if pendingSendsByReference[reference]?.revision == revision {
            return .queued(replaced: replaced, duplicate: duplicate)
        }
        guard let result = pendingSendResultsByReference[reference], result.revision == revision else {
            // Cleared with no retained outcome: the link ended underneath the entry, which is the
            // same answer every other operation on a dead link gives.
            return .send(.rejected(.denied))
        }
        return .send(sendOutcome(for: result.outcome))
    }

    /// Delivers one pending entry, if it is still the current one and the target now accepts it.
    ///
    /// Every drain reauthorizes from scratch. Queue-time authorization proved the *user* asked for
    /// this message; it never proved the link, the endpoint incarnations, or the target's readiness
    /// are still what they were, and all three are re-proven here and again inside the transaction
    /// after every await it crosses.
    private func drainPendingSend(reference: DomainAgentSessionLinkReference) async {
        guard !isFrozenForTermination else {
            pendingSendsByReference.removeValue(forKey: reference)
            return
        }
        guard var entry = pendingSendsByReference[reference], entry.phase == .pending else { return }
        let revision = entry.revision
        // Opening the window also discards whatever it recorded earlier: this drain is about to
        // observe the target and the ledger for itself, so only edges that land from here on are
        // ones it can miss.
        entry.beginDrainWindow()
        pendingSendsByReference[reference] = entry

        let authorization = await authorizeTarget(
            operation: .monitorSend,
            observerEndpoint: entry.observerEndpoint,
            targetSessionID: entry.targetSessionID
        )
        // The authorization suspended; a replacement or cancellation may have landed in that window.
        guard pendingSendsByReference[reference]?.revision == revision else { return }
        guard case let .success(target) = authorization, target.lease.reference == reference else {
            // Either the grant is gone, or a *new* generation now owns this pair. A queued message
            // belongs to the exact generation that admitted it, so it is dropped rather than migrated
            // onto authority the user granted separately.
            clearPendingSend(
                reference: reference,
                revision: revision,
                idempotencyKey: entry.idempotencyKey,
                retaining: nil
            )
            return
        }

        let outcome = await performSend(
            target: target,
            message: entry.message,
            idempotencyKey: entry.idempotencyKey,
            messageDigest: entry.requestDigest,
            workflow: .resolved(entry.workflow),
            commitFence: SendCommitFence(
                willCommit: { [weak self] in
                    self?.beginPendingSendCommit(reference: reference, revision: revision) ?? false
                },
                didCommit: { [weak self] in
                    self?.notePendingSendCommitted(reference: reference, revision: revision)
                }
            ),
            startStopFence: entry.startStopFence
        )
        settlePendingSend(
            reference: reference,
            revision: revision,
            idempotencyKey: entry.idempotencyKey,
            outcome: outcome
        )
    }

    /// The cancellation cutoff.
    ///
    /// Taken synchronously on the main actor immediately before the authority commit hop, and never
    /// re-taken. Everything before it may still be invalidated by replace, cancel, or unlink; nothing
    /// after it may be. That is what makes `too_late` a truthful answer rather than a race: the entry
    /// is already past the point where refusing it would leave the transaction with nothing to do.
    ///
    /// - Returns: `false` when the entry was superseded, in which case the delivery unwinds with no
    ///   transcript mutation at all.
    private func beginPendingSendCommit(
        reference: DomainAgentSessionLinkReference,
        revision: UUID
    ) -> Bool {
        guard var entry = pendingSendsByReference[reference],
              entry.revision == revision,
              entry.phase == .draining
        else { return false }
        entry.phase = .committing
        pendingSendsByReference[reference] = entry
        return true
    }

    private func notePendingSendCommitted(
        reference: DomainAgentSessionLinkReference,
        revision: UUID
    ) {
        guard var entry = pendingSendsByReference[reference], entry.revision == revision else { return }
        entry.phase = .committed
        pendingSendsByReference[reference] = entry
    }

    /// Files one drain's outcome: park the entry for a later event, or end it and retain the single
    /// terminal result the observer can poll.
    private func settlePendingSend(
        reference: DomainAgentSessionLinkReference,
        revision: UUID,
        idempotencyKey: String,
        outcome: SendOutcome
    ) {
        // Past the cutoff the entry has to reach a terminal state. Re-parking it would resurrect a
        // delivery that already answered `too_late` to a cancel, and deliver a message the user
        // asked to stop.
        let crossedCutoff = pendingSendsByReference[reference]
            .map { $0.revision == revision && !$0.phase.isCancellable } ?? false

        func park(_ reason: AgentSessionLinkPendingSend.ParkReason, failure: AgentSessionLinkSendFailure?) {
            guard !crossedCutoff else {
                clearPendingSend(
                    reference: reference,
                    revision: revision,
                    idempotencyKey: idempotencyKey,
                    retaining: failure.map { .failed($0) }
                )
                return
            }
            guard var entry = pendingSendsByReference[reference], entry.revision == revision else { return }
            let releasedMidDrain = entry.park(reason: reason)
            pendingSendsByReference[reference] = entry
            guard releasedMidDrain else { return }
            // The only edge this park waits for already passed, inside the drain that just ended.
            // Re-driving it here is what makes the trigger lossless without a timer: the event is
            // still the sole cause, it is simply consumed one step later than it arrived.
            Task { [weak self] in await self?.drainPendingSend(reference: reference) }
        }

        func clear(_ retained: AgentSessionLinkPendingSendOutcome?) {
            clearPendingSend(
                reference: reference,
                revision: revision,
                idempotencyKey: idempotencyKey,
                retaining: retained
            )
        }

        switch outcome {
        case let .receipt(receipt):
            clear(.delivered(receipt))
        case let .blocked(failure):
            switch failure {
            case .targetNotIdle, .targetLoading, .providerSwitchUnconfirmed:
                // The target became busy or is still hydrating. Nothing was mutated, so the entry
                // waits for the next accepted readiness publication rather than retrying on a timer.
                park(.targetReadiness, failure: failure)
            case .workflowUnavailable, .persistenceFailed, .persistenceIndeterminate, .targetRestoreUnavailable, .targetCreationIncomplete,
                 .providerHandoverDoesNotFit, .providerHandoverNeedsReview, .targetSubscriptionReadOnly:
                // Terminal for this entry. `persistence_failed` is retryable by the caller, but only
                // by explicitly queuing again — never by a background loop over failing storage.
                clear(.failed(failure))
            case .notSupported, .noProviderSession:
                assertionFailure("A queued send cannot produce a compaction-only outcome.")
                clear(.failed(failure))
            case .managementRevoked, .targetAwaitingInteraction, .targetBusy, .targetStopped,
                 .steerUnavailable, .steerNotAccepted, .steerUnconfirmed:
                // Steer-only outcomes: a queued `send` never produces them. Settle rather than loop.
                clear(.failed(failure))
            case .endpointClaim:
                // The local claim can disappear without losing the grant or either endpoint.
                // Keep its terminal refusal visible in poll instead of dropping the diagnosis.
                clear(.failed(failure))
            case .endpointInvalidated, .endpointHost, .endpointProbeHost, .endpointSession, .endpointObserver,
                 .endpointTarget, .endpointWindow, .endpointWorkspace,
                 .endpointMissingWorkspace, .endpointReadiness, .endpointStopFence,
                 .endpointPostSession, .endpointPostObserver, .endpointPostTarget,
                 .endpointPostWindow, .endpointPostReadiness, .linkRevoked, .shuttingDown:
                // The link, an endpoint, or the process is gone, so there is no surviving `poll` a
                // retained result could ever be read through. This also covers the cutoff refusal:
                // the entry was already replaced or cancelled, and the guard below drops the write.
                clear(nil)
            }
        case let .rejected(rejection):
            switch rejection {
            case .sendAlreadyInProgress:
                park(.sendInProgress, failure: nil)
            case .deliveryLedgerFull:
                park(.ledgerSaturated, failure: nil)
            case .idempotencyConflict:
                clear(.rejected(.idempotencyConflict))
            case .deliveryLedgerExhausted:
                // Permanent for this generation: retained outcomes are released only by revoking a
                // link or restarting, so waiting cannot clear it and retrying only re-rejects.
                clear(.rejected(.deliveryLedgerExhausted))
            case .denied, .shuttingDown:
                clear(nil)
            }
        case .workflowUnavailable:
            // Unreachable: a queued drain hands the transaction an already-resolved workflow and
            // never performs a lookup. Fail closed rather than leave the entry pending forever on an
            // outcome this path cannot produce.
            assertionFailure("A queued oversight send resolved a workflow reference at delivery time.")
            clear(nil)
        }
    }

    private func clearPendingSend(
        reference: DomainAgentSessionLinkReference,
        revision: UUID,
        idempotencyKey: String,
        retaining outcome: AgentSessionLinkPendingSendOutcome?
    ) {
        guard pendingSendsByReference[reference]?.revision == revision else { return }
        pendingSendsByReference.removeValue(forKey: reference)
        guard let outcome else { return }
        pendingSendResultsByReference[reference] = AgentSessionLinkPendingSendResult(
            revision: revision,
            idempotencyKey: idempotencyKey,
            outcome: outcome,
            settledAt: now()
        )
    }

    private func sendOutcome(for outcome: AgentSessionLinkPendingSendOutcome) -> SendOutcome {
        switch outcome {
        case let .delivered(receipt):
            .receipt(receipt)
        case let .failed(failure):
            .blocked(failure)
        case let .rejected(rejection):
            .rejected(rejection.sendRejection)
        }
    }

    // MARK: Drain triggers

    /// A changed target publication can resume delivery or settle input when a target becomes read-only.
    private func notePendingSendReadiness(forTargetSession sessionID: UUID) {
        let references = pendingSendsByReference
            .filter { $0.value.targetSessionID == sessionID }
            .map(\.key)
        for reference in references {
            notePendingSendTrigger(
                on: reference,
                releasing: AgentSessionLinkPendingSend.parkReasonsReleasedByTargetReadiness
            )
        }
    }

    /// Settlement trigger.
    ///
    /// Same-link settlement releases an entry parked on `send_already_in_progress`; settlement on
    /// *any* link may free an authority-wide in-flight slot, so entries parked by that saturation are
    /// retried across links. Detached rather than awaited so one settlement cannot recurse into the
    /// call stack of the send that produced it.
    private func notePendingSendLedgerSettled(on reference: DomainAgentSessionLinkReference) {
        for candidate in Array(pendingSendsByReference.keys) {
            notePendingSendTrigger(
                on: candidate,
                releasing: AgentSessionLinkPendingSend.parkReasonsReleased(
                    bySendSettlementOn: reference,
                    forEntryOn: candidate
                )
            )
        }
    }

    /// Delivers one drain trigger to one entry, losslessly.
    ///
    /// A parked entry is drained now. An entry whose drain is already in flight cannot be scheduled
    /// — and is exactly the entry that can lose the edge, because the drain reads its inputs before
    /// the event and decides how to park after it — so the trigger is recorded on it instead and
    /// consumed by that drain's own park. Past the cancellation cutoff there is nothing to deliver:
    /// the entry must reach a terminal state and can never park again.
    private func notePendingSendTrigger(
        on reference: DomainAgentSessionLinkReference,
        releasing reasons: Set<AgentSessionLinkPendingSend.ParkReason>
    ) {
        guard var entry = pendingSendsByReference[reference] else { return }
        switch entry.phase {
        case .pending:
            guard reasons.contains(entry.parkReason) else { return }
            Task { [weak self] in await self?.drainPendingSend(reference: reference) }
        case .draining:
            entry.noteMissedDrainTriggers(reasons)
            pendingSendsByReference[reference] = entry
        case .committing, .committed:
            break
        }
    }

    // MARK: Lifecycle release

    /// Drops every entry and retained outcome a set of revocations ended.
    private func releasePendingSends(after notices: [DomainAgentSessionLinkRevocationNotice]) {
        for notice in notices {
            let reference = DomainAgentSessionLinkReference(
                linkID: notice.linkID,
                generation: notice.generation
            )
            pendingSendsByReference.removeValue(forKey: reference)
            pendingSendResultsByReference.removeValue(forKey: reference)
        }
    }

    /// Reconciles the map against authoritative membership.
    ///
    /// Revocation notices reach `reconcile(after:)` on every in-process path, but the change feed
    /// that backs some of them is lossy by design, so a stranded entry has to be impossible rather
    /// than merely unlikely. Each entry is re-checked against the authority directly rather than
    /// against a membership set captured earlier in the pass: a set read before an admission would
    /// drop the entry that admission had just installed.
    private func reconcilePendingSends() async {
        // Snapshotted before the authority reads below, and only these entries are eligible to be
        // dropped. An entry admitted *during* those reads belongs to a link this pass never asked
        // about, so judging it by the membership this pass collected would delete the message a
        // caller was just told is queued.
        let audited = pendingSendsByReference
        guard !audited.isEmpty else { return }
        var active: Set<DomainAgentSessionLinkReference> = []
        var queried: Set<UUID> = []
        for entry in audited.values {
            guard queried.insert(entry.observerEndpoint.sessionID).inserted else { continue }
            for item in await authority.links(forObserver: entry.observerEndpoint.sessionID).items {
                active.insert(DomainAgentSessionLinkReference(
                    linkID: item.linkID,
                    generation: item.generation
                ))
            }
        }
        for (reference, entry) in audited where !active.contains(reference) {
            // Revision-checked as well, so a replacement installed during the reads survives even
            // though its predecessor was the entry this pass audited.
            guard pendingSendsByReference[reference]?.revision == entry.revision else { continue }
            pendingSendsByReference.removeValue(forKey: reference)
            pendingSendResultsByReference.removeValue(forKey: reference)
        }
    }

    // MARK: - Overseer-created lane transactions

    private func isRetiringTarget(_ sessionID: UUID) -> Bool {
        retiringTargets.contains { $0.sessionID == sessionID }
    }

    private func isRetiringEndpoint(in pair: AgentSessionOversightIntent) -> Bool {
        isRetiringTarget(pair.observerSessionID) || isRetiringTarget(pair.targetSessionID)
    }

    private func isRetiringEndpoint(
        _ observer: DomainAgentSessionLinkEndpointIdentity,
        _ target: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        isRetiringTarget(observer.sessionID) || isRetiringTarget(target.sessionID)
    }

    private func linkedCreatedLaneIDs(creatorSessionID: UUID) async -> (ids: Set<UUID>, revision: UInt64) {
        let snapshot = await authority.linkedTargetEndpoints(forObserverSessionID: creatorSessionID)
        let ids = Set(snapshot.endpoints.compactMap { endpoint -> UUID? in
            (
                host?.agentSessionLinkLaneProvenance(for: endpoint) == creatorSessionID
                    || host?.agentSessionLinkWasCreatedBy(
                        sessionID: endpoint.sessionID, creatorSessionID: creatorSessionID
                    ) == true
            )
                ? endpoint.sessionID : nil
        })
        return (ids, snapshot.authorityRevision)
    }

    private func admittedLaneCount(creatorSessionID: UUID, linkedIDs: Set<UUID>) -> Int {
        let tickets = laneCreationCapReservations[creatorSessionID]?.values ?? [:].values
        var pending = 0
        var represented = linkedIDs
        for ticket in tickets {
            switch ticket {
            case .pending: pending += 1
            case let .session(sessionID): _ = represented.insert(sessionID)
            }
        }
        return represented.count + pending
    }

    private func assignLaneReservation(_ ticket: UUID, creatorSessionID: UUID, targetSessionID: UUID) {
        laneCreationCapReservations[creatorSessionID]?[ticket] = .session(targetSessionID)
        laneCreationCapGeneration[creatorSessionID, default: 0] &+= 1
    }

    /// Memory-only catalog fact, qualified by the current eligible session object and binding.
    func overseerBootstrapState(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionOverseerBootstrapState? {
        guard !isFrozenForTermination else { return nil }
        return host?.agentSessionLinkBootstrapState(for: endpoint)
    }

    /// Catalog listing and refusal text only; never admits activation.
    func overseerBootstrapRefusal(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionOverseerBootstrapRefusal? {
        guard !isFrozenForTermination else { return .terminating }
        guard let host else { return .notLoaded }
        return host.agentSessionLinkBootstrapRefusal(for: endpoint)
    }

    /// Direct user consent from the dashboard, not an Agent/MCP invocation. Capture the displayed
    /// incarnation and compare it synchronously at commit; the tool's route-proof path stays separate.
    /// Intentionally gates on agent_session_link only: direct user consent is not the become_overseer
    /// MCP tool. MCP bootstrap additionally requires become_overseer availability and its route proof.
    func enableOverseerFromToolbar(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        expected: AgentSessionOverseerBootstrapState,
        isEnabled: @MainActor () -> Bool = { ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.agentSessionLink) }
    ) async -> Bool {
        guard !isFrozenForTermination, !Task.isCancelled, isEnabled(), let host,
              host.agentSessionLinkBootstrapState(for: endpoint) == expected,
              await !(authority.hasActiveLink(endpoint: endpoint))
        else { return false }
        // Like tool bootstrap, consent linearizes at the no-link authority sample. Any relationship
        // committed after that sample is independently ordered; re-fence the captured incarnation.
        guard !isFrozenForTermination, !Task.isCancelled, isEnabled(), self.host === host,
              host.agentSessionLinkActivateOverseer(for: endpoint, expected: expected)
        else { return false }
        // Consent is already committed. Catalog publication neither grants links nor starts a turn.
        await invalidateToolAdvertisement(forObserverSession: endpoint.sessionID)
        return true
    }

    func becomeOverseer(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        isEnabled: @escaping @MainActor () -> Bool,
        revalidateRoute: @MainActor () async -> Bool,
        commitIfCurrent: @MainActor (_ commit: () -> Bool) -> Bool,
        continuingTargetedRequest: Bool = false
    ) async -> AgentProviderKind? {
        guard !isFrozenForTermination, !Task.isCancelled, isEnabled(), let host,
              let initial = host.agentSessionLinkBootstrapState(for: endpoint),
              continuingTargetedRequest || initial.activation == nil
        else { return nil }
        if !continuingTargetedRequest, await authority.hasActiveLink(endpoint: endpoint) { return nil }
        guard await revalidateRoute() else { return nil }
        #if DEBUG
            await test_afterBootstrapRouteValidation?()
        #endif
        // Bootstrap may linearize at this no-link sample while the route proof is valid. A grant
        // committed after the sample is an independently ordered inbound/outbound relationship;
        // activation plus inbound is supported. This is not physical cross-actor atomicity.
        if !continuingTargetedRequest, await authority.hasActiveLink(endpoint: endpoint) { return nil }
        guard commitIfCurrent({
            guard !isFrozenForTermination, !Task.isCancelled, isEnabled(), self.host === host,
                  host.agentSessionLinkBootstrapState(for: endpoint) == initial
            else { return false }
            return initial.activation != nil || host.agentSessionLinkActivateOverseer(for: endpoint, expected: initial)
        }) else { return nil }
        await invalidateToolAdvertisement(forObserverSession: endpoint.sessionID)
        return initial.provider
    }

    private func laneCreationCallerIsCurrent(
        _ endpoint: DomainAgentSessionLinkEndpointIdentity,
        basis: LaneCreationCallerBasis
    ) async -> Bool {
        guard !isFrozenForTermination, !Task.isCancelled, host != nil else { return false }
        // Global Overseer full access: an eligible caller creates lanes without activation or a link.
        if case .linked = basis, delegationScopes.authorization.laneCreatorRequiresActiveLink {
            guard await authority.hasActiveLink(endpoint: endpoint) else { return false }
        }
        return laneCreationCallerEndpointIsCurrent(endpoint, basis: basis)
    }

    /// Synchronous incarnation/eligibility fence after the last authority suspension.
    private func laneCreationCallerEndpointIsCurrent(
        _ endpoint: DomainAgentSessionLinkEndpointIdentity,
        basis: LaneCreationCallerBasis
    ) -> Bool {
        guard !isFrozenForTermination, !Task.isCancelled, let host else { return false }
        if case let .activated(activation) = basis {
            guard host.agentSessionLinkBootstrapState(for: endpoint)?.activation == activation else { return false }
        }
        guard let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false) else { return false }
        return AgentSessionLinkEndpointEligibility.addDisabledReason(
            candidate.eligibilityInput, roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
        ) == nil
    }

    private func laneCreationCallerBasis(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> LaneCreationCallerBasis {
        if let activation = host?.agentSessionLinkBootstrapState(for: endpoint)?.activation { return .activated(activation) }
        return .linked
    }

    /// An activation-backed establishment exposes its indexed grant before final validation. A caller
    /// without its own activation must not promote that provisional grant into an unrelated linked
    /// creation. An independently indexed exact grant bypasses the wait. Otherwise wait for the
    /// existing pair owner (including validation and compensation), not just the inner authority
    /// task. These are exact-endpoint dependencies, never a creator-wide lock.
    /// Called only before allocating this creation's target, so it cannot wait on itself or a child.
    private func settledLaneCreationCallerBasis(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        initialBasis: LaneCreationCallerBasis
    ) async -> LaneCreationCallerBasis? {
        if case .activated = initialBasis { return initialBasis }
        // Match the existing cap-admission stability budget. Churn cannot keep this gate retrying
        // forever, and the generation survives removal of the last reservation/task entry.
        for _ in 0 ..< 32 {
            guard !isFrozenForTermination, !Task.isCancelled else { return nil }
            let generation = laneCreationCapGeneration[endpoint.sessionID, default: 0]
            let basis = laneCreationCallerBasis(for: endpoint)
            if case .activated = basis { return basis }
            let pending = laneCreationBootstrapEstablishments(for: endpoint)
            guard !pending.isEmpty else { return basis }
            #if DEBUG
                await test_beforeLaneCreationIndependentGrantSample?(Set(pending.compactMap(\.expectedEndpoints.target)))
            #endif
            let independent = await authority.activeDirectGrant(
                endpoint: endpoint,
                excludingOutboundTargets: Set(pending.compactMap(\.expectedEndpoints.target))
            )
            #if DEBUG
                await test_afterLaneCreationIndependentGrantSample?(independent)
            #endif
            guard !isFrozenForTermination, !Task.isCancelled else { return nil }
            // A provisional generation may have entered and fully rolled back during the actor
            // hop. Its absence from today's task table is not proof of independent authority.
            guard generation == laneCreationCapGeneration[endpoint.sessionID, default: 0] else { continue }
            let current = laneCreationBootstrapEstablishments(for: endpoint)
            if let independent,
               independent.target == endpoint || !current.contains(where: { $0.expectedEndpoints.target == independent.target })
            {
                return laneCreationCallerBasis(for: endpoint)
            }
            let pairs = Set(current.map(\.pair))
            let owners = pairs.compactMap { pairEstablishmentBarriers[$0]?.task }
            guard owners.count == pairs.count else { return nil }
            guard !owners.isEmpty else { return laneCreationCallerBasis(for: endpoint) }
            #if DEBUG
                test_beforeLaneCreationBootstrapSettlement?()
            #endif
            guard await awaitLaneCreationBootstrapSettlement(owners) else { return nil }
            // A new exact bootstrap establishment may have entered while the previous owner settled.
            // Re-read only the bounded in-flight task table; no host census or catalog mutation.
        }
        return nil
    }

    /// Cancellation abandons only this wait, never the independently owned first-lane transaction.
    /// As with shutdown settlement, the losing completion branch has no side effects after release.
    private func awaitLaneCreationBootstrapSettlement(_ owners: [Task<Void, Never>]) async -> Bool {
        let gate = TransactionSettlementGate()
        Task { @MainActor in
            for owner in owners {
                await owner.value
            }
            gate.finish(true)
        }
        return await withTaskCancellationHandler {
            if Task.isCancelled { gate.finish(false) }
            return await gate.wait()
        } onCancel: {
            Task { @MainActor in gate.finish(false) }
        }
    }

    private func laneCreationBootstrapEstablishments(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> [EstablishmentKey] {
        establishmentTasks.keys.filter {
            $0.expectedEndpoints.observer == endpoint && $0.expectedEndpoints.laneCreationActivation != nil
        }
    }

    /// Early service gate so workspace resolution cannot disclose destinations to an unauthorized caller.
    func laneCreationCallerPreflight(
        _ endpoint: DomainAgentSessionLinkEndpointIdentity,
        idempotencyKey: String? = nil
    ) async -> AgentSessionLaneCreateReceipt.Reason? {
        guard !isFrozenForTermination else { return .shuttingDown }
        // This exact endpoint already owns the claim. The normal parser/digest check and createLane
        // join remain authoritative; a replay cannot start a new transaction or resolve a new basis.
        if let idempotencyKey,
           laneCreationTasks[LaneCreationKey(endpoint: endpoint, idempotencyKey: idempotencyKey)] != nil
        { return nil }
        guard let basis = await settledLaneCreationCallerBasis(
            for: endpoint, initialBasis: laneCreationCallerBasis(for: endpoint)
        ) else { return .denied }
        return await laneCreationCallerIsCurrent(endpoint, basis: basis) ? nil : .denied
    }

    func createLane(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        request: AgentSessionLaneCreateRequest,
        resolveDestination: @escaping @MainActor () -> AgentSessionLaneDestinationResolution
    ) async -> AgentSessionLaneCreateReceipt {
        guard !isFrozenForTermination else { return .refused(.shuttingDown) }
        let key = LaneCreationKey(endpoint: observerEndpoint, idempotencyKey: request.idempotencyKey)
        let digest = request.digest
        if let settled = laneCreationReceipts[key] {
            guard settled.digest == digest else { return .refused(.idempotencyConflict) }
            var replay = settled.receipt
            replay.duplicate = true
            return replay
        }
        if let tombstone = laneCreationTombstones[key] {
            guard tombstone.digest == digest else { return .refused(.idempotencyConflict) }
            var replay = tombstone.receipt
            replay.duplicate = true
            return replay
        }
        if let pending = laneCreationTasks[key] {
            guard pending.digest == digest else { return .refused(.idempotencyConflict) }
            var joined = await pending.task.value
            joined.duplicate = true
            return joined
        }
        let endpointReceiptCount = laneCreationReceipts.keys.count(where: { $0.endpoint == observerEndpoint })
            + laneCreationTombstones.keys.count(where: { $0.endpoint == observerEndpoint })
        // Global in-flight creation pressure remains capped at eight, independently of per-creator lane capacity.
        guard endpointReceiptCount + laneCreationTasks.keys.count(where: { $0.endpoint == observerEndpoint }) < 256,
              laneCreationTasks.count < 8
        else {
            return .refused(.ledgerFull)
        }
        // The claim is MainActor-local and happens before the first suspension. Replays join this
        // exact task even while authorization, persistence, or destination discovery is suspended.
        let claimID = UUID()
        let callerBasis = laneCreationCallerBasis(for: observerEndpoint)
        let task = Task { @MainActor [weak self] in
            guard let self else { return AgentSessionLaneCreateReceipt.refused(.denied) }
            #if DEBUG
                await test_afterLaneCreationClaim?()
            #endif
            let transaction = registerTransaction()
            defer { finishTransaction(transaction) }
            guard let settledBasis = await settledLaneCreationCallerBasis(
                for: observerEndpoint, initialBasis: callerBasis
            ) else {
                return .refused(isFrozenForTermination || Task.isCancelled ? .shuttingDown : .denied)
            }
            return await performClaimedLaneCreation(
                observerEndpoint: observerEndpoint,
                callerBasis: settledBasis,
                request: request,
                resolveDestination: resolveDestination
            )
        }
        laneCreationTasks[key] = LaneCreationEntry(id: claimID, digest: digest, task: task)
        let receipt = await task.value
        if laneCreationTasks[key]?.id == claimID {
            laneCreationTasks.removeValue(forKey: key)
            if !isFrozenForTermination {
                switch receipt.result {
                case .created: laneCreationReceipts[key] = (digest, receipt)
                case .creationIncomplete: laneCreationTombstones[key] = (digest, receipt)
                case .refused: break // No session was allocated; same-key retry may re-attempt.
                }
            }
        }
        return receipt
    }

    private func performClaimedLaneCreation(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        callerBasis: LaneCreationCallerBasis,
        request: AgentSessionLaneCreateRequest,
        resolveDestination: @escaping @MainActor () -> AgentSessionLaneDestinationResolution
    ) async -> AgentSessionLaneCreateReceipt {
        guard !isFrozenForTermination, !Task.isCancelled else { return .refused(.shuttingDown) }
        guard let host, await laneCreationCallerIsCurrent(observerEndpoint, basis: callerBasis)
        else { return .refused(.denied) }
        guard !isFrozenForTermination, !Task.isCancelled else { return .refused(.shuttingDown) }
        guard await laneCreationCallerIsCurrent(observerEndpoint, basis: callerBasis) else { return .refused(.denied) }
        let destination: AgentSessionLaneDestination
        switch resolveDestination() {
        case let .available(value): destination = value
        case let .unavailable(failure):
            var receipt = AgentSessionLaneCreateReceipt.refused(.destinationUnavailable)
            receipt.destinationFailure = failure
            receipt.refusalStage = "destination_resolution"
            return receipt
        }
        let selection: AgentSessionLanePolicy.RoleSelection
        do {
            if let modelID = request.modelID {
                guard request.role == nil else { return .refused(.modelUnavailable) }
                selection = try AgentSessionLanePolicy.resolveModel(
                    modelID, availability: host.agentSessionLinkModelAvailability(windowID: destination.windowID)
                )
            } else {
                // Role/default selections retain persisted-catalog warming. Explicit selections never warm.
                await AgentModelCatalogRuntime.shared.acpRegistry.warmStandardStoreIfNeeded()
                selection = try AgentSessionLanePolicy.resolveRole(
                    request.role,
                    availability: host.agentSessionLinkModelAvailability(windowID: destination.windowID),
                    workspaceID: destination.workspaceID
                )
            }
        } catch { return .refused(request.modelID == nil ? .roleUnavailable : .modelUnavailable) }
        guard await laneCreationCallerIsCurrent(observerEndpoint, basis: callerBasis) else { return .refused(.denied) }
        // Admission is creator-scoped and counts active lanes plus pending allocations. The final
        // authorization must be inside the stability fence: it can suspend while a competing
        // reservation becomes a linked lane and is released.
        let creatorID = observerEndpoint.sessionID
        var linkedIDs: Set<UUID>
        var stabilityAttempts = 0
        while true {
            guard !isFrozenForTermination, !Task.isCancelled else { return .refused(.shuttingDown) }
            guard stabilityAttempts < 32 else { return .refused(.admissionUnstable) }
            stabilityAttempts += 1
            let generation = laneCreationCapGeneration[creatorID, default: 0]
            let snapshot = await linkedCreatedLaneIDs(creatorSessionID: creatorID)
            #if DEBUG
                await test_afterLaneCapInventoryBeforeRevision?()
            #endif
            #if DEBUG
                await test_beforeLaneCapCallerValidation?()
            #endif
            guard !isFrozenForTermination, !Task.isCancelled else { return .refused(.shuttingDown) }
            guard await laneCreationCallerIsCurrent(observerEndpoint, basis: callerBasis) else { return .refused(.denied) }
            let currentRevision = await authority.snapshot().authorityRevision
            guard !isFrozenForTermination, !Task.isCancelled else { return .refused(.shuttingDown) }
            guard laneCreationCallerEndpointIsCurrent(observerEndpoint, basis: callerBasis) else { return .refused(.denied) }
            if generation == laneCreationCapGeneration[creatorID, default: 0],
               snapshot.revision == currentRevision
            {
                linkedIDs = snapshot.ids
                break
            }
        }
        // No suspension from the stable inventory/authorization fence through count and reserve.
        let ticket = UUID()
        let admittedCount = admittedLaneCount(creatorSessionID: creatorID, linkedIDs: linkedIDs)
        let laneAdmission = delegationScopes.authorization.laneAdmissionDecision(admittedLaneCount: admittedCount)
        guard laneAdmission.admitted
        else { return .refused(.laneLimitReached, laneCount: admittedCount) }
        laneCreationCapReservations[creatorID, default: [:]][ticket] = .pending
        laneCreationCapGeneration[creatorID, default: 0] &+= 1
        defer {
            laneCreationCapReservations[creatorID]?.removeValue(forKey: ticket)
            laneCreationCapGeneration[creatorID, default: 0] &+= 1
            if laneCreationCapReservations[creatorID]?.isEmpty == true {
                laneCreationCapReservations.removeValue(forKey: creatorID)
            }
        }
        return await performLaneCreation(
            observerEndpoint: observerEndpoint, callerBasis: callerBasis, request: request, selection: selection,
            destinationWindowID: destination.windowID, workspaceID: destination.workspaceID,
            workspaceName: destination.workspaceName, reservationTicket: ticket,
            laneQuotaWaived: laneAdmission.quotaWaived
        )
    }

    private func performLaneCreation(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        callerBasis: LaneCreationCallerBasis,
        request: AgentSessionLaneCreateRequest,
        selection: AgentSessionLanePolicy.RoleSelection,
        destinationWindowID: Int,
        workspaceID: UUID,
        workspaceName: String,
        reservationTicket: UUID,
        laneQuotaWaived: Bool
    ) async -> AgentSessionLaneCreateReceipt {
        guard !isFrozenForTermination, !Task.isCancelled, let host else {
            return .refused(.shuttingDown)
        }
        guard await laneCreationCallerIsCurrent(observerEndpoint, basis: callerBasis) else {
            return .refused(.denied)
        }
        guard !isFrozenForTermination, !Task.isCancelled else { return .refused(.shuttingDown) }
        let creation: AgentSessionLaneHostCreationOutcome
        do {
            if let modelID = request.modelID {
                guard try AgentSessionLanePolicy.resolveModel(
                    modelID, availability: host.agentSessionLinkModelAvailability(windowID: destinationWindowID)
                ) == selection else { return .refused(.modelUnavailable) }
            }
        } catch { return .refused(.modelUnavailable) }
        let workflow = request.workflowReference?.resolved()
        if request.workflowReference != nil, workflow == nil { return .refused(.workflowUnavailable) }
        do {
            creation = try await host.agentSessionLinkCreateLane(
                destinationWindowID: destinationWindowID,
                workspaceID: workspaceID,
                creatorSessionID: observerEndpoint.sessionID,
                sessionName: request.sessionName,
                selection: selection, workflow: workflow,
                authorizesPublication: { [weak self] in
                    await self?.laneCreationCallerIsCurrent(observerEndpoint, basis: callerBasis) == true
                }
            )
        } catch let reason as AgentWorkflowAvailability.Reason {
            var receipt = AgentSessionLaneCreateReceipt.refused(.workflowUnavailable)
            receipt.refusalDetail = reason.message
            return receipt
        } catch is AgentSessionLaneHostUnavailable {
            return .refused(.hostUnavailable)
        } catch let failure as AgentSessionLaneSpawnAdmissionFailure {
            var receipt = AgentSessionLaneCreateReceipt.refused(.scopeDenied)
            receipt.refusalDetail = failure.detail
            receipt.admissionSubreason = failure.subreason
            receipt.refusalStage = "scope_admission"
            return receipt
        } catch let failure as AgentSessionLaneDestinationFailure {
            let reason: AgentSessionLaneCreateReceipt.Reason = if case .admissionRejected = failure {
                .workspaceAdmissionRejected
            } else { .destinationUnavailable }
            var receipt: AgentSessionLaneCreateReceipt
            if case let .admissionRejected(admission) = failure, let retained = admission.retainedAdmission {
                // Recovery has not proved removal of this exact provisional identity. Retain the
                // request in the existing incomplete ledger, including when admission was cancelled.
                receipt = await AgentSessionLaneCreateReceipt(
                    result: .creationIncomplete, sessionID: retained.identity.sessionID,
                    sessionName: request.sessionName, linked: false, reason: reason, firstTask: .none,
                    laneCount: linkedCreatedLaneIDs(creatorSessionID: observerEndpoint.sessionID).ids.count
                )
                receipt.laneQuotaWaived = laneQuotaWaived
                receipt.workspaceName = workspaceName
            } else {
                receipt = .refused(reason)
            }
            receipt.destinationFailure = failure
            receipt.refusalStage = "host_allocation"
            if case let .creationRejected(detail) = failure { receipt.refusalDetail = detail }
            if case let .admissionRejected(admission) = failure {
                receipt.refusalDetail = admission.detail
                receipt.refusalStage = "workspace_admission"
            }
            return receipt
        } catch {
            var receipt = AgentSessionLaneCreateReceipt.refused(.destinationUnavailable)
            let type = String(describing: Swift.type(of: error)).filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }
            receipt.destinationFailure = .hostError(String(type.prefix(120)))
            receipt.refusalStage = "host_allocation"
            // The type alone is not actionable. Only agent-facing invalid-params text is
            // forwarded; internal error text stays private.
            receipt.refusalDetail = Self.laneHostAgentFacingDetail(error)
            return receipt
        }
        let sessionID: UUID
        let tabID: UUID
        let bindingToken: AgentSessionRestorationBindingToken?
        let saved: Bool
        switch creation {
        case let .created(id, tab, token):
            (sessionID, tabID, bindingToken, saved) = (id, tab, token, true)
        case let .creationIncomplete(id, tab):
            (sessionID, tabID, bindingToken, saved) = (id, tab, nil, false)
        }
        assignLaneReservation(
            reservationTicket, creatorSessionID: observerEndpoint.sessionID, targetSessionID: sessionID
        )
        func receipt(
            _ linked: Bool,
            _ reason: AgentSessionLaneCreateReceipt.Reason?,
            _ firstTask: AgentSessionLaneCreateReceipt.FirstTask = .none,
            _ firstTaskReason: String? = nil
        ) async -> AgentSessionLaneCreateReceipt {
            let candidates = host.agentSessionLinkCandidates()
            let matchingNames = candidates.filter { $0.sessionID == sessionID }
            let count = await linkedCreatedLaneIDs(creatorSessionID: observerEndpoint.sessionID).ids.count
            var value = AgentSessionLaneCreateReceipt(
                result: saved && linked ? .created : .creationIncomplete,
                sessionID: sessionID,
                sessionName: matchingNames.count == 1 ? matchingNames[0].resolvedDisplayName : nil,
                linked: linked,
                reason: reason, firstTask: firstTask, laneCount: count
            )
            value.firstTaskReason = firstTaskReason
            value.laneQuotaWaived = laneQuotaWaived
            value.workspaceName = workspaceName
            return value
        }
        guard saved else { return await receipt(false, .saveFailed) }
        guard !isFrozenForTermination, !Task.isCancelled else {
            return await receipt(false, .shuttingDown)
        }
        guard await laneCreationCallerIsCurrent(observerEndpoint, basis: callerBasis) else { return await receipt(false, .denied) }
        let matches = host.agentSessionLinkCandidates().filter { $0.sessionID == sessionID }
        guard matches.count == 1, matches[0].tabID == tabID,
              let bindingToken,
              matches[0].restorationReadiness == .authoritative(
                  bindingToken, .freshBindingDurablyCreated
              ),
              host.agentSessionLinkLaneProvenance(for: matches[0].domainEndpoint) == observerEndpoint.sessionID
        else {
            restorePerfRecorder.laneCreationAddFailed(branch: .targetBindingOrProvenance)
            return await receipt(false, .addFailed)
        }
        let laneEndpoint = matches[0].domainEndpoint
        guard let observer = host.agentSessionLinkCandidates().first(where: {
            $0.domainEndpoint == observerEndpoint
        }),
            let proof = AgentSessionOversightRestorationProof(
                observer: observer, target: matches[0], requireObserverAuthoritative: false
            )
        else {
            restorePerfRecorder.laneCreationAddFailed(branch: .restorationProof)
            return await receipt(false, .addFailed)
        }
        let activationBasis: LaneCreationActivationBasis? = switch callerBasis {
        case .linked: nil
        case let .activated(activation):
            LaneCreationActivationBasis(activation: activation, target: laneEndpoint, bindingToken: bindingToken)
        }
        let add = await addMonitorLink(
            pair: AgentSessionOversightIntent(
                observerSessionID: observerEndpoint.sessionID, targetSessionID: sessionID
            ),
            expectedEndpoints: AddEndpointExpectations(
                observer: observerEndpoint,
                target: laneEndpoint,
                requiresExistingDirectLink: activationBasis == nil,
                laneCreationActivation: activationBasis
            ),
            proof: proof
        )
        switch add {
        case .added, .alreadyLinked: break
        case let .failed(reason):
            restorePerfRecorder.laneCreationAddFailed(branch: .addFailed, reason: reason.rawValue)
            return await receipt(false, isFrozenForTermination ? .shuttingDown : .addFailed)
        case .rejected:
            restorePerfRecorder.laneCreationAddFailed(branch: .addRejected)
            return await receipt(false, isFrozenForTermination ? .shuttingDown : .addFailed)
        }
        guard let message = request.message else { return await receipt(true, nil) }
        guard !isFrozenForTermination else { return await receipt(true, nil, .failed, "shutdown") }
        guard case let .success(target) = await authorizeTarget(
            operation: .monitorSend,
            observerEndpoint: observerEndpoint,
            targetSessionID: sessionID
        ) else { return await receipt(true, nil, .failed, "authorize") }
        guard !isFrozenForTermination else { return await receipt(true, nil, .failed, "shutdown") }
        guard target.candidate.domainEndpoint == laneEndpoint else {
            return await receipt(true, nil, .failed, "endpoint")
        }
        let (firstTask, firstTaskReason): (AgentSessionLaneCreateReceipt.FirstTask, String?) = switch await send(
            target: target,
            message: message,
            idempotencyKey: request.idempotencyKey,
            workflowReference: request.workflowReference
        ) {
        case .receipt: (.delivered, nil)
        case .blocked(.targetNotIdle), .blocked(.targetLoading):
            switch await queueSend(
                target: target, message: message, idempotencyKey: request.idempotencyKey,
                workflowReference: request.workflowReference, replacePending: false
            ) {
            case .queued: (.queued, nil)
            case .send(.receipt): (.delivered, nil)
            case let .send(.blocked(failure)): (.failed, failure.subreason ?? failure.wireResult)
            case let .send(.rejected(rejection)): (.failed, rejection.rawValue)
            case .send(.workflowUnavailable): (.failed, "workflow")
            case let .result(result): (.failed, result.rawValue)
            }
        case let .blocked(failure): (.failed, failure.subreason ?? failure.wireResult)
        case let .rejected(rejection): (.failed, rejection.rawValue)
        case .workflowUnavailable: (.failed, "workflow")
        }
        return await receipt(true, nil, firstTask, firstTaskReason)
    }

    /// Exact-inventory proof that the granted link is still the target's only live relationship and
    /// no send is in flight on it. Runs before preflight and again immediately before unlinking.
    private func retireRelationshipFence(
        targetSessionID: UUID,
        lease: DomainAgentSessionLinkLease
    ) async -> AgentSessionLaneRetireOutcome.Reason? {
        let relationships = await authority.relationshipInventories(forSessionID: targetSessionID)
        guard relationships.inbound.items.count == 1 else { return .laneInUseInboundCount }
        guard relationships.inbound.items[0].linkID == lease.linkID else { return .laneInUseInboundLink }
        guard relationships.inbound.items[0].generation == lease.linkGeneration else {
            return .laneInUseInboundGeneration
        }
        guard relationships.outbound.items.isEmpty else { return .laneInUseOutbound }
        guard pendingSendsByReference[lease.reference] == nil else { return .laneInUsePending }
        return nil
    }

    func retireLane(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID
    ) async -> AgentSessionLaneRetireOutcome {
        guard !isFrozenForTermination else {
            return .notRetired(sessionID: targetSessionID, reason: .shuttingDown)
        }
        guard targetSessionID != observerEndpoint.sessionID else {
            return .notRetired(sessionID: targetSessionID, reason: .notRetirable)
        }
        let transaction = registerTransaction()
        defer { finishTransaction(transaction) }
        let authorized = await authorizeTarget(
            operation: .monitorRetireLane,
            observerEndpoint: observerEndpoint,
            targetSessionID: targetSessionID
        )
        let target: AuthorizedTarget
        switch authorized {
        case let .success(value): target = value
        case .failure(.managementNotGranted):
            return .notRetired(sessionID: targetSessionID, reason: .managementNotGranted)
        case .failure(.shuttingDown):
            return .notRetired(sessionID: targetSessionID, reason: .shuttingDown)
        case .failure(.denied):
            return .notRetired(sessionID: targetSessionID, reason: .denied)
        }
        guard let host else { return .notRetired(sessionID: targetSessionID, reason: .denied) }
        let endpoint = target.candidate.domainEndpoint
        guard host.agentSessionLinkLaneProvenance(for: endpoint) == observerEndpoint.sessionID else {
            return .notRetired(sessionID: targetSessionID, reason: .notRetirable)
        }
        #if DEBUG
            await test_afterRetireAuthorizationBeforeFence?()
        #endif
        guard let retirementClaim = host.agentSessionLinkClaimLaneRetirement(endpoint: endpoint) else {
            return .notRetired(sessionID: targetSessionID, reason: .laneInUse)
        }
        let preparedOwner = (host as? any PreparedAgentSessionRuntimeRegistry).flatMap { registry in
            registry.hasPreparedRuntime(targetSessionID) ? registry : nil
        }
        // Unlinking the last relationship must not retire a saved host before the archive settles.
        preparedOwner?.beginPreparedOversightPreparation(targetSessionID)
        defer {
            host.agentSessionLinkReleaseLaneRetirement(endpoint: endpoint, claimID: retirementClaim)
            preparedOwner?.endPreparedOversightPreparation(targetSessionID)
        }
        guard host.agentSessionLinkRetirementBindingIsUnique(endpoint: endpoint) else {
            return .notRetired(sessionID: targetSessionID, reason: .laneInUseBindings)
        }
        guard !host.agentSessionLinkHasBlockingLiveLaneDescendants(endpoint: endpoint) else {
            return .notRetired(sessionID: targetSessionID, reason: .laneInUseChildren)
        }
        guard await !(host.agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: endpoint))
        else { return .notRetired(sessionID: targetSessionID, reason: .laneInUseDiskChild) }
        // Install the fence before the relationship snapshot. New Adds in either direction now
        // fail at preflight, reservation, activation and caller completion.
        guard !isFrozenForTermination else {
            return .notRetired(sessionID: targetSessionID, reason: .shuttingDown)
        }
        guard !isRetiringTarget(targetSessionID) else {
            return .notRetired(sessionID: targetSessionID, reason: .laneBusy)
        }
        retiringTargets.insert(endpoint)
        defer { retiringTargets.remove(endpoint) }
        if let refusal = await retireRelationshipFence(targetSessionID: targetSessionID, lease: target.lease) {
            return .notRetired(sessionID: targetSessionID, reason: refusal)
        }
        #if DEBUG
            await test_afterRetireRelationshipPrecheck?()
        #endif
        let stillRetirable: @MainActor () -> Bool = { [weak self, weak host] in
            guard let self, let host, !self.isFrozenForTermination,
                  retiringTargets.contains(endpoint),
                  !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: targetSessionID),
                  host.agentSessionLinkLaneProvenance(for: endpoint) == observerEndpoint.sessionID
            else { return false }
            guard host.agentSessionLinkRetirementBindingIsUnique(endpoint: endpoint) else {
                return false
            }
            guard !host.agentSessionLinkHasBlockingLiveLaneDescendants(endpoint: endpoint) else {
                return false
            }
            let live = host.agentSessionLinkCandidates(
                forSessionIDs: [targetSessionID], includeLocation: false
            )[targetSessionID] ?? []
            return live.count == 1 && live[0].domainEndpoint == endpoint
        }
        // Preflight performs the required-session flush, the stash cascade's claim checks, and the
        // workspace-save admission probe without mutating anything; a refusal leaves link and tab.
        guard await host.agentSessionLinkRetireLane(
            endpoint: endpoint, commit: false, isStillRetirable: stillRetirable
        ) else { return .notRetired(sessionID: targetSessionID, reason: .laneBusy) }
        // The flush may have settled a stale persisted child header; rescan before unlinking.
        guard await !(host.agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: endpoint))
        else { return .notRetired(sessionID: targetSessionID, reason: .laneInUseDiskChild) }
        // Preflight's awaits kept the grant live: re-run the cheap fence immediately before unlink.
        guard !isFrozenForTermination else {
            return .notRetired(sessionID: targetSessionID, reason: .shuttingDown)
        }
        guard stillRetirable() else {
            return .notRetired(sessionID: targetSessionID, reason: .laneBusy)
        }
        if let refusal = await retireRelationshipFence(targetSessionID: targetSessionID, lease: target.lease) {
            return .notRetired(sessionID: targetSessionID, reason: refusal)
        }
        // The fence's awaits kept the grant live, so revalidate synchronously before unlinking.
        // The residual window inside stopMonitorLink stays covered by post-unlink revalidation.
        guard !isFrozenForTermination else {
            return .notRetired(sessionID: targetSessionID, reason: .shuttingDown)
        }
        guard stillRetirable(), host.agentSessionLinkRetirementReadiness(endpoint: endpoint)
        else { return .notRetired(sessionID: targetSessionID, reason: .laneBusy) }
        // Stop owns the pair-retirement lane. Wrapping it here would wait on our own barrier.
        let stop = await stopMonitorLink(
            observerEndpoint: observerEndpoint,
            targetEndpoint: endpoint,
            expectedReference: target.lease.reference
        )
        switch stop {
        case .failed: return .notRetired(sessionID: targetSessionID, reason: .stopFailed)
        case .alreadyStopped: return .notRetired(sessionID: targetSessionID, reason: .alreadyStopped)
        case .stopped: break
        }
        let remaining = await authority.relationshipInventories(forSessionID: targetSessionID)
        guard await !(host.agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: endpoint))
        else { return .unlinkedNotStashed(sessionID: targetSessionID) }
        guard !isFrozenForTermination, stillRetirable(),
              remaining.inbound.items.isEmpty,
              remaining.outbound.items.isEmpty
        else { return .unlinkedNotStashed(sessionID: targetSessionID) }
        return await host.agentSessionLinkRetireLane(
            endpoint: endpoint, commit: true, isStillRetirable: stillRetirable
        ) ? .retired(sessionID: targetSessionID) : .unlinkedNotStashed(sessionID: targetSessionID)
    }

    // MARK: - Resolution preview

    /// Resolves a pasted target UUID to its exact live candidate. Resolution never focuses,
    /// activates, or switches the target window, and knowing a UUID still grants nothing.
    func resolveTargetCandidate(
        observerSessionID: UUID?,
        rawTargetSessionID: String,
        existingOutboundTargetIDs: Set<UUID>
    ) -> Result<AgentSessionLinkEndpointCandidate, AgentSessionLinkResolveFailure> {
        guard let host else { return .failure(.notFound) }
        guard let targetSessionID = AgentSessionLinkEndpointResolver.parseSessionID(rawTargetSessionID) else {
            return .failure(.malformedIdentifier)
        }
        if let observerSessionID, targetSessionID == observerSessionID {
            return .failure(.selfMonitor)
        }
        if existingOutboundTargetIDs.contains(targetSessionID) {
            return .failure(.alreadyMonitoring)
        }
        return resolveAddCandidate(
            sessionID: targetSessionID, expectedEndpoint: nil,
            candidates: host.agentSessionLinkCandidates(), observerSessionID: observerSessionID
        )
    }

    /// Builds the pre-authorization preview. Resolution never focuses, activates, or switches the
    /// target window, and knowing a UUID still grants nothing.
    func resolvePreview(
        observerSessionID: UUID?,
        rawTargetSessionID: String,
        existingOutboundTargetIDs: Set<UUID>
    ) -> Result<AgentMonitorResolvedPreview, AgentSessionLinkResolveFailure> {
        resolveTargetCandidate(
            observerSessionID: observerSessionID,
            rawTargetSessionID: rawTargetSessionID,
            existingOutboundTargetIDs: existingOutboundTargetIDs
        ).map { candidate in
            AgentMonitorResolvedPreview(
                sessionID: candidate.sessionID,
                displayName: candidate.resolvedDisplayName,
                providerDisplayName: candidate.providerDisplayName,
                locationLabel: candidate.locationLabel,
                status: targetPresentation(
                    for: candidate,
                    exactEndpoint: candidate.domainEndpoint
                ).status
            )
        }
    }

    /// Resolves a pasted Session ID for the *inbound* direction: the pasted session is the
    /// prospective overseer of the row's target. Unlike the "Link overseer" menu list — which only
    /// offers sessions that already hold an outbound link — the pasted-ID path accepts any
    /// eligible session, so a session can be linked as overseer before it holds its first link.
    /// Returns user-facing message text on failure.
    ///
    /// New links require observer eligibility via `addDisabledReason` (child/MCP-controlled/
    /// MCP-originated sessions, and a role policy that denies outbound monitoring, can never
    /// observe); an existing exact link resolves as `.alreadyLinked` before that check.
    func resolveSidebarOverseerCandidate(
        rawSessionID: String,
        excludingTargetSessionID: UUID
    ) async -> Result<AgentOversightSessionIDResolution, AgentOversightResolutionMessage> {
        guard let host else {
            return .failure(AgentOversightResolutionMessage(message: Self.unavailableMessage))
        }
        guard let sessionID = AgentSessionLinkEndpointResolver.parseSessionID(rawSessionID) else {
            return .failure(AgentOversightResolutionMessage(
                message: AgentSessionLinkResolveFailure.malformedIdentifier.uiMessage
            ))
        }
        guard sessionID != excludingTargetSessionID else {
            return .failure(AgentOversightResolutionMessage(
                message: AgentSessionLinkResolveFailure.selfMonitor.uiMessage
            ))
        }
        let matches = host.agentSessionLinkCandidates().filter { $0.sessionID == sessionID }
        guard !matches.isEmpty else {
            return .failure(AgentOversightResolutionMessage(
                message: AgentSessionLinkResolveFailure.notFound.uiMessage
            ))
        }
        guard matches.count == 1 else {
            return .failure(AgentOversightResolutionMessage(
                message: AgentSessionLinkResolveFailure.ambiguous.uiMessage
            ))
        }
        let candidate = matches[0]
        // An already-linked pair resolves as done before eligibility is even consulted: the sheet
        // closes silently rather than showing confirm-then-no-op or a transient eligibility error.
        let inventory = await authority.links(forObserverEndpoint: candidate.domainEndpoint)
        if inventory.items.contains(where: { $0.targetSessionID == excludingTargetSessionID }) {
            return .success(.alreadyLinked)
        }
        if let reason = AgentSessionLinkEndpointEligibility.addDisabledReason(
            candidate.eligibilityInput,
            roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
        ) {
            return .failure(AgentOversightResolutionMessage(message: reason))
        }
        return .success(.candidate(candidate))
    }

    /// UI-only display name for one exact live endpoint, used by the link-confirmation dialog so it
    /// can name the observer without routing through a session UUID.
    func liveCandidateDisplayName(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> String? {
        host?.agentSessionLinkCandidates()
            .first(where: { $0.domainEndpoint == endpoint })?
            .resolvedDisplayName
    }

    // MARK: - References

    /// Reference for a reservation that has not activated yet.
    ///
    /// Built here rather than added to the domain DTOs: `DomainAgentSessionLinkModels` is an
    /// unchanged boundary, and this mapping is app-side bookkeeping.
    private static func reference(
        for reservation: DomainAgentSessionLinkPendingReservation
    ) -> DomainAgentSessionLinkReference {
        DomainAgentSessionLinkReference(linkID: reservation.linkID, generation: reservation.generation)
    }

    private static func reference(
        for grant: DomainAgentSessionLinkGrant
    ) -> DomainAgentSessionLinkReference {
        DomainAgentSessionLinkReference(linkID: grant.id, generation: grant.generation)
    }

    // MARK: - Messages

    static let unavailableMessage = "Oversight is unavailable right now."

    /// Shown when an establishment discovers its own durable token was retired underneath it.
    ///
    /// From the user's side the link they asked for did not start, and the reason is that the same
    /// pair was stopped in the meantime — so the honest phrasing is that it was stopped, not that
    /// something failed.
    static let retiredMessage = "Oversight for that session was unlinked before it could start."

    static let existingOverseerRequiredMessage =
        "That Agent session is no longer available as an overseer."

    /// Observer-side resolution message.
    ///
    /// Lifecycle reasons stay specific so the user can act on them ("still loading", "changing its
    /// binding", "closing"), while every role/eligibility reason collapses to one generic sentence so
    /// a denied observer learns nothing about why it was refused.
    private static func observerMessage(for failure: AgentSessionLinkResolveFailure) -> String {
        switch failure {
        case .loading, .rebinding, .closing, .bindingUnresolved, .ambiguous:
            failure.uiMessage
        case .childSession, .notFound, .malformedIdentifier, .selfMonitor, .alreadyMonitoring:
            AgentSessionLinkEndpointEligibility.roleDeniedReason
        }
    }

    private static func message(for rejection: DomainAgentSessionLinkReservationRejection) -> String {
        switch rejection {
        case .sourceScopeUnavailable:
            "source_scope_unavailable: Exact-target consent is revoked, expired, or not restored. Call session_admin scope_status; nothing was linked."
        case .shuttingDown:
            "RepoPrompt is shutting down."
        case .selfMonitor:
            AgentSessionLinkResolveFailure.selfMonitor.uiMessage
        case .observerBindingUnresolved:
            AgentSessionLinkEndpointEligibility.noDurableBindingReason
        case .targetBindingUnresolved:
            AgentSessionLinkResolveFailure.bindingUnresolved.uiMessage
        case .reservationAlreadyPending:
            "That session is already being added."
        case .observerHasNoActiveOutboundLink, .observerHasNoActiveLink:
            existingOverseerRequiredMessage
        }
    }

    private static func message(for rejection: DomainAgentSessionLinkActivationRejection) -> String {
        switch rejection {
        case .sourceScopeUnavailable:
            "source_scope_unavailable: Exact-target consent ended before activation. Call session_admin scope_status; nothing was linked."
        case .shuttingDown:
            "RepoPrompt is shutting down."
        case .unknownReservation:
            "Oversight could not be started. Try again."
        case .endpointDrift:
            AgentSessionLinkResolveFailure.rebinding.uiMessage
        case .snapshotSessionMismatch:
            "That session changed while it was being added. Try again."
        case .observerHasNoActiveOutboundLink, .observerHasNoActiveLink:
            existingOverseerRequiredMessage
        }
    }
}

// MARK: - Launch coordinator delegate

/// The bridge is the coordinator's only route to authority and disk.
///
/// Keeping the conformance here — rather than giving the coordinator its own store and authority
/// handles — is what guarantees automatic restoration cannot bypass the shared establishment path,
/// the pair retirement barrier, or expected-token removal.
extension AgentSessionLinkRuntimeBridge: AgentSessionOversightLaunchCoordinatorDelegate {
    func launchCoordinatorTargetFailure(for candidate: AgentSessionLinkEndpointCandidate, observerSessionID: UUID) -> AgentSessionLinkResolveFailure? {
        targetResolveFailure(for: candidate, observerSessionID: observerSessionID)
    }

    var launchCoordinatorHost: AgentSessionLinkEndpointHost? {
        host
    }

    var launchCoordinatorIsFrozen: Bool {
        isFrozenForTermination
    }

    func launchCoordinatorPrepareSavedTargets(_ pairs: [AgentSessionOversightIntent]) async -> Set<UUID> {
        guard let host, let windows = host.preparedSessionRuntimes, let intentStore, !isFrozenForTermination else { return [] }
        launchPreparationWindowHost = windows
        var uncertain: Set<UUID> = []
        for pair in pairs {
            guard !isFrozenForTermination,
                  host.agentSessionLinkCandidates(forSessionIDs: [pair.targetSessionID], includeLocation: false)[pair.targetSessionID]?.isEmpty != false,
                  host.agentSessionLinkCandidates(forSessionIDs: [pair.observerSessionID], includeLocation: false)[pair.observerSessionID]?.count == 1,
                  let token = await intentStore.token(for: pair),
                  let scopeID = token.pair.sourceScopeID,
                  delegationScopes.record(id: scopeID)?.grant.kind == .session(targetSessionID: pair.targetSessionID) else { continue }
            let currentPair = token.pair
            let consent = delegationScopes.linkConsent
            let stillPermitted: @MainActor () -> Bool = { [weak self] in
                guard self?.isFrozenForTermination == false else { return false }
                guard let scopeID = currentPair.sourceScopeID else { return true }
                return consent.permits(scopeID: scopeID, observer: currentPair.observerSessionID, target: currentPair.targetSessionID, at: Date())
            }
            guard stillPermitted() else { continue }
            if launchPreparedTargetIDs.insert(pair.targetSessionID).inserted {
                windows.beginPreparedOversightPreparation(pair.targetSessionID)
            }
            let prepared = await windows.prepareScopedSavedTarget(pair.targetSessionID, isStillAuthorized: stillPermitted)
            // Keep this owner alive across the actor hops that establish the restored link. Cleanup
            // must not retire an unlinked prepared runtime in the prepare-to-establish interval.
            // Preparation grants nothing. Establishment below still rechecks the current token,
            // consent provenance, exact endpoint, ambiguity, deletion and restoration proof.
            if !prepared {
                uncertain.insert(pair.targetSessionID)
            }
        }
        return uncertain
    }

    func launchCoordinatorFinishSavedTargetPreparation() {
        let ids = launchPreparedTargetIDs
        launchPreparedTargetIDs.removeAll()
        let windows = launchPreparationWindowHost
        launchPreparationWindowHost = nil
        for id in ids {
            windows?.endPreparedOversightPreparation(id)
        }
    }

    func launchCoordinatorEstablish(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?,
        assertedAt generation: UInt64?,
        proof: AgentSessionOversightRestorationProof?
    ) async -> EstablishmentResult {
        guard !isFrozenForTermination else {
            return EstablishmentResult(
                outcome: .rejected(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
            )
        }
        // Restoration takes the same lane a manual Add does: a user Stop in flight for this pair must
        // settle before the automatic entry may reserve.
        await awaitPairRetirement(pair)
        guard !isFrozenForTermination else {
            return EstablishmentResult(
                outcome: .rejected(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
            )
        }
        return await withPairEstablishmentLane(pair) { [weak self] in
            guard let self else {
                return EstablishmentResult(outcome: .rejected(message: Self.unavailableMessage))
            }
            guard !isFrozenForTermination else {
                return EstablishmentResult(
                    outcome: .rejected(message: AgentSessionOversightPersistenceCopy.shutdownBeforeInsert)
                )
            }
            if let generation, let intentStore,
               await intentStore.assertionGeneration(for: pair) != generation
            {
                return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
            }
            // Coordinator dictionary keys identify the pair, not its mutable consent provenance.
            // Re-read the current row inside its lane; never establish from a first-seen stale key.
            var currentPair = pair
            var currentToken = token
            if let intentStore {
                guard let saved = await intentStore.token(for: pair), saved == token else {
                    return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
                }
                currentPair = saved.pair
                currentToken = saved
            }
            // Still inside the pair lane, so a concurrent Add or Stop cannot interleave with restore.
            return await establish(
                pair: currentPair,
                token: currentToken,
                assertedAt: generation,
                proof: proof,
                preservingActivity: true
            )
        }
    }

    func launchCoordinatorRemoveIntent(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64?
    ) async -> AgentSessionOversightIntentMutationReceipt {
        guard let intentStore else {
            return AgentSessionOversightIntentMutationReceipt(
                outcome: .absent,
                storeRevisionBefore: 0,
                storeRevisionAfter: 0,
                transitions: [],
                wroteFile: false
            )
        }
        // The same lane a user Stop and a user Add take. Launch retirement and **Retry saving** are
        // durable removals like any other, and running them outside the lane is what would let a
        // cleanup already suspended on the store actor delete a token an explicit Add just reused.
        return await withPairRetirementLane(pair) { [self, intentStore, pair, token, generation] in
            guard launchCoordinator?.permitsRemoval(pair: pair, token: token) == true else {
                return AgentSessionOversightIntentMutationReceipt(
                    outcome: .tokenMismatch, storeRevisionBefore: 0, storeRevisionAfter: 0,
                    transitions: [], wroteFile: false
                )
            }
            for (reference, bookkeeping) in bookkeepingByReference
                where bookkeeping.pair == pair && bookkeeping.token == token
                && bookkeeping.assertionGeneration == generation
            {
                bookkeepingByReference.removeValue(forKey: reference)
            }
            return await intentStore.remove(pair, ifCurrent: token, assertedAt: generation)
        }
    }

    func launchCoordinatorRevoke(reference: DomainAgentSessionLinkReference) async {
        #if DEBUG
            await test_beforeLaunchAuditRevocation?()
        #endif
        await revoke(reference: reference, settlesDurableIntent: false)
    }

    func launchCoordinatorReportWarning(id: String, message: String) {
        reportPersistenceWarning(id: id, message: message)
    }

    func launchCoordinatorClearWarning(id: String) {
        dismissPersistenceWarnings(ids: [id])
    }

    func launchCoordinatorRequestHydration(sessionIDs: Set<UUID>) {
        guard !isFrozenForTermination, !sessionIDs.isEmpty else { return }
        host?.agentSessionLinkRequestRestorationHydration(sessionIDs: sessionIDs)
    }
}

// MARK: - Passive status vocabulary

private extension AgentSessionLinkPassiveStatusNotices.Status {
    /// The accepted private envelope carries domain status, not an independently rendered row.
    init(_ status: DomainAgentSessionLinkStatus) {
        switch status {
        case .idle: self = .idle
        case .running: self = .running
        case .awaitingUser: self = .waiting
        }
    }

    /// Maps the rendered row status onto the queue's vocabulary.
    ///
    /// Declared here rather than on the reducer so the reducer stays free of UI models, and written
    /// as an exhaustive switch so a new status has to be classified rather than silently narrated as
    /// something else.
    init(_ status: AgentMonitorLinkStatus) {
        switch status {
        case .idle: self = .idle
        case .running: self = .running
        case .awaitingUser: self = .waiting
        case .unavailable: self = .unavailable
        }
    }
}

// MARK: - Result helper

private extension Result {
    var success: Success? {
        guard case let .success(value) = self else { return nil }
        return value
    }
}
