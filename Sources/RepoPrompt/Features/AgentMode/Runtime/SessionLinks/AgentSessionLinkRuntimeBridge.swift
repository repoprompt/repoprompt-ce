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
    typealias DurableIntentPolicy = AgentSessionLinkDurableIntentPolicy
    typealias AuthorizationFailure = AgentSessionLinkAuthorizationFailure
    typealias AttentionObserverCandidate = AgentSessionLinkAttentionObserverCandidate
    typealias AttentionRequestDisposition = AgentSessionLinkAttentionRequestDisposition
    typealias SendRejection = AgentSessionLinkSendRejection
    typealias SendOutcome = AgentSessionLinkSendOutcome
    typealias StopOutcome = AgentSessionLinkStopOutcome
    typealias QueueOutcome = AgentSessionLinkQueueOutcome

    /// The same immutable authority reference used to construct `shared`. Pure membership
    /// queries can reach its actor directly without a presentation/MainActor forwarding hop.
    nonisolated static let sharedLinkAuthority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
    static let shared = AgentSessionLinkRuntimeBridge(
        authority: sharedLinkAuthority
    )

    let readOnlyApprovalState = ReadOnlyApprovalState()

    var restorePerfRecorder: any WorkspaceRestorePerfRecording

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
    enum ProjectionRefreshScope {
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

    struct TargetPublicationFrame {
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let sourceSequence: UInt64
        let snapshot: DomainAgentSessionObservationSnapshot
        let runFacts: AgentRunQuietFacts?
    }

    final class TargetPublicationChain {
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
    struct MonitorSeenRecord: Equatable {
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
    struct LaneCreationActivationBasis: Hashable {
        let activation: AgentSessionOverseerActivation
        let target: DomainAgentSessionLinkEndpointIdentity
        let bindingToken: AgentSessionRestorationBindingToken
    }

    enum LaneCreationCallerBasis {
        case linked
        case activated(AgentSessionOverseerActivation)
    }

    struct AddEndpointExpectations: Equatable, Hashable {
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
    struct EstablishmentKey: Hashable {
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
    struct ReferenceBookkeeping: Equatable {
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

    enum IntentContinuityLookup {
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
    struct PairRetirementLane {
        let id: UUID
        let task: Task<Void, Never>
    }

    /// One complete Add or restoration transaction for a semantic UUID pair.
    ///
    /// Durable intent is pair-keyed, while authority grants are exact-endpoint-keyed. Serializing the
    /// complete transaction prevents two incarnations of the same UUID pair from
    /// activating sibling grants against one durable token.
    struct PairEstablishmentLane {
        let id: UUID
        let task: Task<Void, Never>
    }

    /// One-shot gate shared by transaction settlement and its cancellation/deadline branch.
    ///
    /// MainActor-confined, so the single-resume guarantee is a plain flag rather than a lock, and the
    /// losing branch is abandoned rather than awaited.
    @MainActor
    final class TransactionSettlementGate {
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

    let authority: DomainAgentSessionLinkAuthority
    var localInputGenerations: [DomainAgentSessionLinkEndpointIdentity: UInt64] = [:]
    var localInputReleaseTasks: [DomainAgentSessionLinkEndpointIdentity: Task<Void, Never>] = [:]
    private(set) weak var host: AgentSessionLinkEndpointHost?
    var creatorNames = AgentSessionCreatorNames()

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

    func settleCreatorNames(_ candidates: [AgentSessionLinkEndpointCandidate]) {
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
    private(set) var intentStore: AgentSessionOversightIntentStore?
    private var didFinishInitialIntentLoad = false
    private var didSeedLaunchEntries = false
    /// Bounded automatic reauthorization of the launch snapshot. Created lazily so a bridge with no
    /// durable layer never allocates one.
    private(set) var launchCoordinator: AgentSessionOversightLaunchCoordinator?
    var launchPreparedTargetIDs: Set<UUID> = []
    weak var launchPreparationWindowHost: (any PreparedAgentSessionRuntimeRegistry)?
    var overseeWatchNow: @MainActor () -> Date = Date.init
    #if DEBUG
        var test_activeOverseeWatches = 0
    #endif
    /// The single process-wide durable-oversight level every window renders.
    var persistencePresentation = AgentSessionOversightPersistencePresentation.noDurableLayer
    /// Termination freeze. Set synchronously, before any async shutdown work, and never cleared:
    /// after it, no Add/Stop/cleanup is admitted and no teardown callback may delete durable intent.
    private(set) var isFrozenForTermination = false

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
        discardPendingSendsForTermination()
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

    /// Bridge-registered pre-freeze transactions. Bounded settlement waits only for these.
    var registeredTransactionIDs: Set<UUID> = []
    /// Resumed by whichever of "last transaction finished" and "deadline elapsed" happens first.
    /// Both branches run on MainActor, so nilling it here is a sufficient one-shot guard.
    var intentSettlementContinuation: CheckedContinuation<Bool, Never>?
    /// In-flight fresh establishments. Same-key callers join rather than racing a second reservation.
    var establishmentTasks: [EstablishmentKey: Task<EstablishmentResult, Never>] = [:]
    struct LaneCreationKey: Hashable {
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let idempotencyKey: String
    }

    struct LaneCreationEntry {
        let id: UUID
        let digest: String
        let task: Task<AgentSessionLaneCreateReceipt, Never>
    }

    var laneCreationTasks: [LaneCreationKey: LaneCreationEntry] = [:]
    /// Only successfully linked creations have replayable terminal receipts.
    var laneCreationReceipts: [LaneCreationKey: (digest: String, receipt: AgentSessionLaneCreateReceipt)] = [:]
    /// An allocated but unlinked lane spends its key permanently; retrying must not allocate again.
    /// A user may recover the retained ordinary session through the normal link flow.
    var laneCreationTombstones: [LaneCreationKey: (digest: String, receipt: AgentSessionLaneCreateReceipt)] = [:]
    /// Creator-scoped admission tickets. A settled target is the same slot as its active grant.
    enum LaneCreationReservation { case pending, session(UUID) }
    var laneCreationCapReservations: [UUID: [UUID: LaneCreationReservation]] = [:]
    /// Versions reservations and exact activation-backed task membership, including outer compensation gaps.
    var laneCreationCapGeneration: [UUID: UInt64] = [:]
    var retiringTargets: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// One retirement lane per pair. Every durable removal for a pair — user Stop, launch
    /// retirement, and cleanup retry alike — runs in it, and an Add holds it across its own insert,
    /// so a stale cleanup can never commit between the reassertion and the state change that would
    /// have retired it.
    var pairRetirementBarriers: [AgentSessionOversightIntent: PairRetirementLane] = [:]
    /// Adds and restoration are serialized by semantic UUID pair across preflight, durable assertion,
    /// establishment, and compensation. This is distinct from the retirement lane so Stop can still
    /// settle an in-flight establishment without deadlocking its rollback.
    var pairEstablishmentBarriers: [AgentSessionOversightIntent: PairEstablishmentLane] = [:]
    var bookkeepingByReference: [DomainAgentSessionLinkReference: ReferenceBookkeeping] = [:]
    /// Process-memory, observer-local unread baselines. Never persisted and never agent-visible.
    var monitorSeenByReference: [DomainAgentSessionLinkReference: MonitorSeenRecord] = [:]

    /// Lane status-change queues, one per **exact observer incarnation**.
    ///
    /// Created automatically for any observer that resolves at least one direct outbound target, and
    /// dropped again after one terminal empty snapshot when its last link goes away. Keyed by
    /// endpoint rather than session UUID so a rebound or re-added observer baselines fresh instead
    /// of resuming a backlog its previous incarnation collected under authority it no longer holds.
    var passiveNoticesByObserver:
        [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPassiveStatusNotices] = [:]
    /// Read-only exact-incarnation count. No reducer, publication or receipt is created by a read.
    func pendingAttentionOccurrenceCount(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Int {
        passiveNoticesByObserver[endpoint]?.pendingAttentionOccurrenceCount ?? 0
    }

    var chains: [UUID: TargetPublicationChain] = [:]
    /// Never reset per target record. A re-installed chain therefore continues above any high-water
    /// mark a previous incarnation left behind, so its first publication is never rejected as stale.
    var nextSourcePublicationSequenceBySession: [UUID: UInt64] = [:]
    /// Endpoint incarnations this bridge has activated links for, split by the role they played.
    ///
    /// Eager lifecycle hooks can always be missed, so every projection refresh sweeps these against
    /// the live candidate set and revokes anything that no longer exists byte-for-byte. Splitting the
    /// sets keeps the revocation reason accurate at each end of the link.
    var knownObserverEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    var knownTargetEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// Last snapshot accepted for each observed target.
    ///
    /// `@Published` inputs replay their current value to every new subscriber, so installing an
    /// observation immediately produces a burst of identical rebuilds. Publishing those would advance
    /// the authority's `change_sequence` and wake waiters for a state that never changed.
    var lastPublishedSnapshotBySession: [UUID: DomainAgentSessionObservationSnapshot] = [:]
    let pendingSendState = PendingSendState()
    /// Injected so the bridge never imports the MCP connection actor in tests.
    let toolAdvertisementInvalidator: @Sendable (UUID) async -> Void
    /// Reconciliation clock for status-edge timestamps. Injected so a test can assert that the
    /// stamped time is the status edge rather than render time.
    let now: @Sendable () -> Date
    private var changeFeedTask: Task<Void, Never>?
    private var inboundAdvertisementCountByTargetSession: [UUID: Int] = [:]
    var refreshTask: Task<Void, Never>?
    /// Derived UI inputs only. The coalesced authoritative refresh lane is the sole installer.
    var menuCatalog: DomainAgentSessionLinkPresentationSnapshot?
    /// UI-only observer census shared by closed rows, never consulted by authority or Add.
    /// Invalidation contract: every eligibility OR existence input must synchronously emit a
    /// candidate-readiness change after mutation, or advance the authority revision. This includes
    /// durable binding/incarnation, hydration, parentage, MCP control/origin, role policy, binding
    /// transitions, deletion, closing windows and live-session removal. An async teardown hop or
    /// a pre-mutation notification cannot substitute for the post-mutation presentation fence.
    struct SidebarObserverIndex {
        let authorityRevision: UInt64
        let eligibleEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>
        let eligibleCountBySession: [UUID: Int]
    }

    var sidebarObserverIndex: SidebarObserverIndex?
    var projectedEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    var candidateAvailabilityNotificationPending = false
    /// Collapses readiness bursts into one queued settle.
    var candidatePresentationRefreshPending = false
    var pendingRefreshScope: ProjectionRefreshScope?
    /// Exact target incarnations whose effective location label changed and whose observers still
    /// have to be repainted. Coalesced: a burst of worktree/branch/workspace edits costs one pass.
    var pendingMonitorTargetEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// Exact observers already known to need a presentation-only projection repaint for location,
    /// Seen, settings, sidebar-menu eligibility, or observer-role presentation.
    var pendingMonitorObserverEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    var monitorProjectionRefreshTask: Task<Void, Never>?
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
        func test_drainPresentationPipelines(maxYields: Int) async -> Bool {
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
    func scope(for event: DomainAgentSessionLinkChangeEvent) async -> ProjectionRefreshScope {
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
    func invalidateToolAdvertisement(for event: DomainAgentSessionLinkChangeEvent) async {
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
    func invalidateToolAdvertisement(forObserverSession sessionID: UUID) async {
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

    func recordInstruction(_ lease: DomainAgentSessionLinkLease, at acceptedAt: Date) {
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

    func launchCoordinatorIfNeeded() -> AgentSessionOversightLaunchCoordinator {
        if let launchCoordinator { return launchCoordinator }
        let coordinator = AgentSessionOversightLaunchCoordinator(delegate: self, restorePerfRecorder: restorePerfRecorder)
        // Born frozen when the process already is. The freeze is a one-way latch on the bridge, so a
        // coordinator created afterwards has to inherit it rather than start a reconciliation drain
        // that quitting has no way to stop.
        if isFrozenForTermination { coordinator.freeze() }
        launchCoordinator = coordinator
        return coordinator
    }
}
