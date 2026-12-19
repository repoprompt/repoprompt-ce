import Combine
import Foundation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptSettingsCore

@MainActor
extension AgentSessionLinkRuntimeBridge {
    /// Explicit UI-only opt-in, exact-incarnation scoped and intentionally not persisted.
    @MainActor
    final class ReadOnlyApprovalState {
        fileprivate var tokens: [DomainAgentSessionLinkEndpointIdentity: UUID] = [:]
        fileprivate var tasks: Set<DomainAgentSessionLinkEndpointIdentity> = []
    }

    // MARK: - Lane status notices

    private func autoWakeConfigurationTarget(
        _ observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        operation: AgentSessionLinkAutoWakeDiagnostics.WakePolicyOperation
    ) async -> (any AgentSessionLinkWakePolicyHost, AgentSessionLinkEndpointCandidate, Int)? {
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
        host: any AgentSessionOversightLaunchHost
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

    /// Synchronous projection for the just-authorized poll batch only. The observation may
    /// have moved during authorization; missing proof omits the hint, never the poll result.
    func statusWakeReferences(
        leases: [DomainAgentSessionLinkLease], states: [DomainAgentSessionLinkTargetState]
    ) -> Set<DomainAgentSessionLinkReference> {
        guard !isFrozenForTermination, let host, let observer = leases.first?.observer,
              let notices = passiveNoticesByObserver[observer], leases.count == states.count else { return [] }
        let lanes = host.agentSessionLinkStatusWakeLanes(
            for: observer, queueEpoch: notices.queueEpoch, queueRevision: notices.queueRevision
        )
        var references = Set<DomainAgentSessionLinkReference>()
        for (lease, state) in zip(leases, states) {
            let reference = DomainAgentSessionLinkReference(linkID: lease.linkID, generation: lease.linkGeneration)
            guard lease.observer == observer, lease.target.sessionID == state.sessionID,
                  lease.linkID == state.linkID, lease.linkGeneration == state.linkGeneration,
                  lanes[reference] == lease.target, chains[state.sessionID]?.endpoint == lease.target,
                  state.snapshot.status == .running, !state.snapshot.hasPendingInteraction,
                  lastPublishedSnapshotBySession[state.sessionID] == state.snapshot,
                  notices.hasRunningBaseline(reference, target: lease.target) else { continue }
            references.insert(reference)
        }
        return references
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
                          readOnlyApprovalState.tokens[lease.observer] == readOnlyApprovalToken else { return false }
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

    func isReadOnlyAutoApprovalEnabled(for observer: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        readOnlyApprovalState.tokens[observer] != nil
    }

    /// User consent only: this method has no MCP surface and changes no grant or wake setting.
    @discardableResult
    func setReadOnlyAutoApproval(_ enabled: Bool, observer: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard !isFrozenForTermination,
              host?.agentSessionLinkCandidate(for: observer, includeLocation: false) != nil else { return false }
        if enabled {
            if readOnlyApprovalState.tokens[observer] == nil { readOnlyApprovalState.tokens[observer] = UUID() }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let links = await authority.links(forObserver: observer.sessionID)
                scheduleReadOnlyApprovals(observer: observer, targetIDs: links.items.map(\.targetSessionID))
            }
        } else {
            readOnlyApprovalState.tokens.removeValue(forKey: observer)
        }
        requestObserverLocalPolicyRepaint(for: observer)
        return true
    }

    func scheduleReadOnlyApprovals(observer: DomainAgentSessionLinkEndpointIdentity, targetIDs: [UUID]) {
        guard let token = readOnlyApprovalState.tokens[observer], !readOnlyApprovalState.tasks.contains(observer) else { return }
        readOnlyApprovalState.tasks.insert(observer)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { readOnlyApprovalState.tasks.remove(observer) }
            for targetID in targetIDs {
                guard readOnlyApprovalState.tokens[observer] == token, !isFrozenForTermination else { return }
                guard case let .success(target) = await authorizeTarget(
                    operation: .monitorRespond, observerEndpoint: observer, targetSessionID: targetID
                ), readOnlyApprovalState.tokens[observer] == token,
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

    /// The writer owns both the current preference and whether this action opts into standalone wakes.
    @discardableResult
    func setPeriodicIdleWake(
        _ change: AgentSessionLinkExecutionRuntime.PeriodicIdleWakeChange,
        observerEndpoint endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        guard isPeriodicWakeObserverLive(for: endpoint), let host else {
            let reason: AgentSessionLinkAutoWakeDiagnostics.WakePolicyFailureReason = isFrozenForTermination
                ? .bridgeFrozen : (host == nil ? .bridgeHostMissing : .bridgeCandidateMissingPreHop)
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .periodicIdle, reason: reason)
            return false
        }
        return host.agentSessionLinkSetPeriodicIdleWake(change, for: endpoint)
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
        let host: any AgentSessionLinkWakePolicyHost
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
    ) async -> Result<any AgentSessionLinkWakePolicyHost, AgentSessionLinkAutoWakeSnoozeFailure> {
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
    func reconcilePassiveNotices(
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

    func publishPassiveNotices(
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
    func prunePassiveNotices(liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>) {
        for endpoint in passiveNoticesByObserver.keys where !liveEndpoints.contains(endpoint) {
            passiveNoticesByObserver.removeValue(forKey: endpoint)
        }
    }

    /// Whether this observer incarnation may currently be handed an oversight supplement at all.
    ///
    /// Reuses the prompt eligibility predicate rather than inventing a second rule, so a suspended
    /// observer stops accumulating a backlog for exactly as long as it could not be told about it.
    static func passiveDeliveryIsPermitted(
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
}

// MARK: - Passive status vocabulary

extension AgentSessionLinkPassiveStatusNotices.Status {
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
