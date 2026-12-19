import Combine
import Foundation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptSettingsCore

/// Which delivery one ledger-backed call performs.
enum AgentSessionLinkCommandDelivery {
    /// Ordinary attributed coordination (`send`): idle-only, coordination framing.
    case attributedSend
    /// The user-delegated `steer`: management framing, active or idle target, and a commit fence
    /// that also re-proves the management delegation.
    case managedSteer

    @MainActor
    func deliver(
        through host: any AgentSessionLinkCommandHost,
        to candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkSendRequest,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        switch self {
        case .attributedSend:
            await host.agentSessionLinkPerformSend(
                to: candidate,
                request: request,
                liveness: liveness,
                commitAuthorization: commitAuthorization
            )
        case .managedSteer:
            await host.agentSessionLinkPerformSteer(
                to: candidate,
                request: request,
                liveness: liveness,
                commitAuthorization: commitAuthorization
            )
        }
    }
}

@MainActor
extension AgentSessionLinkRuntimeBridge {
    // MARK: - Operation-time authorization

    /// One authorized oversight target: the authority's short-lived lease plus the live candidate whose
    /// identity was just revalidated byte-for-byte against the grant endpoint.
    struct AuthorizedTarget {
        let lease: DomainAgentSessionLinkLease
        let candidate: AgentSessionLinkEndpointCandidate
    }

    enum OverseerMessageDisposition: Equatable {
        case accepted
        case messagePending
        case messageQueueFull
        case rateLimited
        case ambiguous(candidates: [AttentionObserverCandidate]?, omittedCandidateCount: Int)
        case denied
        case shuttingDown
    }

    private enum InversePassiveAuthorizationResult {
        case authorized(
            authorization: DomainAgentSessionLinkAuthority.RequestAttentionAuthorization,
            targetCandidate: AgentSessionLinkEndpointCandidate,
            observerCandidate: AgentSessionLinkEndpointCandidate
        )
        case ambiguous(candidates: [AttentionObserverCandidate]?, omittedCandidateCount: Int)
        case denied
        case shuttingDown
    }

    /// Shared inverse authorization and projection-refresh sequence for `request_attention` and
    /// `message_overseer`. Returns only after final authority validation and synchronous MainActor
    /// topology/deletion/eligibility recheck; callers perform their own reducer mutation without
    /// any intervening suspension.
    private func authorizeInverseLinkForPassiveEnqueue(
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        observerSessionID: UUID?
    ) async -> InversePassiveAuthorizationResult {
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
            return inverseAuthorizationFailure(
                for: error,
                selectorWasOmitted: observerSessionID == nil,
                liveEndpoints: initialLiveEndpoints
            )
        }

        // An active inverse grant can precede this bridge's observer-local baseline publication.
        // Reconcile through the ordinary authoritative owner, never synthesize a one-lane reducer
        // from the inverse call. Every endpoint, eligibility, revision and generation fence below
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
            return inverseAuthorizationFailure(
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

        return .authorized(
            authorization: authorization,
            targetCandidate: finalTarget,
            observerCandidate: finalObserver
        )
    }

    private func inverseAuthorizationFailure(
        for error: DomainAgentSessionLinkAuthority.RequestAttentionAuthorizationError,
        selectorWasOmitted: Bool,
        liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) -> InversePassiveAuthorizationResult {
        switch attentionDisposition(
            for: error,
            selectorWasOmitted: selectorWasOmitted,
            liveEndpoints: liveEndpoints
        ) {
        case let .ambiguous(candidates, omittedCandidateCount):
            .ambiguous(candidates: candidates, omittedCandidateCount: omittedCandidateCount)
        case .shuttingDown:
            .shuttingDown
        default:
            .denied
        }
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
        let authorization: DomainAgentSessionLinkAuthority.RequestAttentionAuthorization
        let finalTarget: AgentSessionLinkEndpointCandidate
        switch await authorizeInverseLinkForPassiveEnqueue(
            targetEndpoint: targetEndpoint,
            observerSessionID: observerSessionID
        ) {
        case let .authorized(auth, target, _):
            authorization = auth
            finalTarget = target
        case let .ambiguous(candidates, omittedCandidateCount):
            return .ambiguous(candidates: candidates, omittedCandidateCount: omittedCandidateCount)
        case .denied:
            return .denied
        case .shuttingDown:
            return .shuttingDown
        }
        guard let host else { return .denied }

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

    /// Enqueues one target-originated substantive message under an exact inverse grant.
    ///
    /// Enforces the hard Computer Use wall, 1 pending message per exact link, 10s monotonic
    /// producer spacing, and observer-wide count/byte bounds atomically without any intervening
    /// suspension after final authority validation.
    func messageOverseer(
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        observerSessionID: UUID?,
        message: String,
        originIsCurrent: @MainActor (DomainAgentSessionLinkEndpointIdentity) -> Bool
    ) async -> OverseerMessageDisposition {
        let authorization: DomainAgentSessionLinkAuthority.RequestAttentionAuthorization
        switch await authorizeInverseLinkForPassiveEnqueue(
            targetEndpoint: targetEndpoint,
            observerSessionID: observerSessionID
        ) {
        case let .authorized(auth, _, _):
            authorization = auth
        case let .ambiguous(candidates, omittedCandidateCount):
            return .ambiguous(candidates: candidates, omittedCandidateCount: omittedCandidateCount)
        case .denied:
            return .denied
        case .shuttingDown:
            return .shuttingDown
        }
        guard let host,
              !host.agentSessionLinkIsExcludedFromOverseerMessages(for: authorization.observer)
        else {
            return .denied
        }

        // No `await` below this line: Computer Use wall, proof, reducer revision, exact link
        // generation, capacity/rate bounds, storage, and publication form one MainActor pass.
        guard var notices = passiveNoticesByObserver[authorization.observer] else {
            return .denied
        }
        let previousQueueRevision = notices.snapshot.queueRevision
        let queuedAt = now()
        guard !Task.isCancelled, originIsCurrent(authorization.target) else { return .denied }
        let result = notices.enqueueOverseerMessage(
            reference: authorization.reference,
            sourceEndpoint: authorization.target,
            linkSetRevision: authorization.observerLinkSetRevision,
            body: message,
            queuedAt: queuedAt,
            nowMonotonic: monotonicNow()
        )
        switch result {
        case .accepted:
            passiveNoticesByObserver[authorization.observer] = notices
            if notices.snapshot.queueRevision != previousQueueRevision {
                publishPassiveNotices(notices.snapshot, to: authorization.observer)
            }
            return .accepted
        case .messagePending:
            return .messagePending
        case .queueFull:
            return .messageQueueFull
        case .rateLimited:
            return .rateLimited
        case .unavailable:
            return .denied
        }
    }

    /// Verifies that an exact overseer message link grant is still live in authority.
    func proveOverseerMessageLinkActive(
        observer: DomainAgentSessionLinkEndpointIdentity,
        reference: DomainAgentSessionLinkReference,
        source: DomainAgentSessionLinkEndpointIdentity
    ) async -> DomainOverseerMessageWithdrawal? {
        guard !isFrozenForTermination else { return nil }
        return await authority.overseerMessageWithdrawal(observer: observer, reference: reference, source: source)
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
    func revokeOutboundLinks(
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
    func retireLocalInput(for endpoints: [DomainAgentSessionLinkEndpointIdentity]) async {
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
        deadline: ContinuousClock.Instant? = nil,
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
            requests: requests, until: predicate, timeoutSeconds: timeoutSeconds, deadline: deadline,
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

    /// Only question presentation uses this sample. The ordinary response still requires its
    /// own exact interaction and live management authorization.
    func hasIncomingManagerForQuestion(targetEndpoint: DomainAgentSessionLinkEndpointIdentity) async -> Bool {
        guard !isFrozenForTermination, let host else { return false }
        let proofs = await authority.inboundManagePresentationProofs(targetEndpoint: targetEndpoint)
        guard !proofs.isEmpty, !isFrozenForTermination, self.host === host,
              let target = host.agentSessionLinkCandidate(for: targetEndpoint, includeLocation: false),
              target.domainEndpoint == targetEndpoint,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: targetEndpoint.sessionID),
              AgentSessionLinkEndpointEligibility.targetResolveFailure(for: target, permitsChildTarget: true) == nil
        else { return false }
        return proofs.contains { proof in
            let observerEndpoint = proof.lease.observer
            guard delegationScopes.authorization.permitsLinkSourceForPresentation(scopeID: proof.lease.sourceScopeID),
                  let observer = host.agentSessionLinkCandidate(for: observerEndpoint, includeLocation: false),
                  observer.domainEndpoint == observerEndpoint,
                  !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: observerEndpoint.sessionID),
                  AgentSessionLinkEndpointEligibility.observerOperationEligibility(
                      observer.eligibilityInput, roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
                  ) == .eligible else { return false }
            let permitsChildTarget = target.eligibilityInput.isChildSession
                && target.parentSessionID != observerEndpoint.sessionID
                && target.createdByOverseerSessionID != observerEndpoint.sessionID
                && delegationScopes.authorization.permitsChildLinkTarget(
                    observerSessionID: observerEndpoint.sessionID, targetSessionID: targetEndpoint.sessionID,
                    at: now(), readOnly: true
                )
            guard AgentSessionLinkEndpointEligibility.targetResolveFailure(
                for: target, observerSessionID: observerEndpoint.sessionID, permitsChildTarget: permitsChildTarget
            ) == nil else { return false }
            return (try? proof.withAuthorization { true }) == true
        }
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

    // Why a send never reached the delivery transaction at all.
    //

    /// How the one-shot workflow for one delivery is supplied.
    enum SendWorkflowInput {
        /// An immediate send: the caller's reference, resolved only after the ledger has answered.
        case unresolved(AgentWorkflowReference?)
        /// A queued drain: resolved and frozen when the entry was admitted, never re-read. Re-reading
        /// the store at delivery time would let a rename or delete change what the user authorized.
        case resolved(AgentWorkflowDefinition?)
    }

    /// Main-actor hooks a queued drain installs around the authority commit fence.
    ///
    /// Immediate sends pass none: there is no pending entry to invalidate, so the fence is the
    /// authority's alone.
    struct SendCommitFence {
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
    func performSend(
        target: AuthorizedTarget,
        message: String,
        idempotencyKey: String,
        messageDigest: String,
        workflow workflowInput: SendWorkflowInput,
        commitFence: SendCommitFence?,
        startStopFence: AgentRunStartStopFence? = nil,
        delivery: AgentSessionLinkCommandDelivery = .attributedSend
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
        let outcome = await delivery.deliver(
            through: host,
            to: target.candidate,
            request: request,
            liveness: liveness,
            commitAuthorization: commitAuthorization
        )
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

    func authorizedObserver(
        target: AuthorizedTarget, host: any AgentSessionOversightLaunchHost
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
}
