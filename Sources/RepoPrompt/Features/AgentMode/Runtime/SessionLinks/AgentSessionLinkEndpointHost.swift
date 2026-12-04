import AppKit
import Combine
import Foundation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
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
// MARK: - Endpoint host

/// The narrow app-side surface the bridge needs. Keeping it a protocol means the bridge never
/// imports `WindowState`/`AgentModeViewModel`, and the whole lifecycle can be exercised in tests
/// without constructing windows.
///
/// Every method must be side-effect free with respect to focus: resolving, snapshotting, and
/// observing a target must never switch, activate, or focus its window.
@MainActor
protocol PreparedAgentSessionRuntimeRegistry: AnyObject {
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
