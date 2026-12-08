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

@MainActor
extension AgentSessionLinkRuntimeBridge {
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

    func addMonitorLink(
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

    func resolveAddCandidate(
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
    func performFreshEstablishment(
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
        if let proof,
           !proof.matches(observer: observer, target: target) || launchCoordinator?.isPausedForWorkspaceSwitch(pair: pair) == true
        {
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
        if let proof,
           !proof.matches(observer: liveObserver, target: liveTarget) || launchCoordinator?.isPausedForWorkspaceSwitch(pair: pair) == true
        {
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
    func liveCandidatesStillMatch(_ proof: AgentSessionOversightRestorationProof) -> Bool {
        let pair = AgentSessionOversightIntent(
            observerSessionID: proof.observerEndpoint.sessionID,
            targetSessionID: proof.targetEndpoint.sessionID
        )
        guard launchCoordinator?.isPausedForWorkspaceSwitch(pair: pair) != true,
              let host,
              let observer = host.agentSessionLinkCandidate(for: proof.observerEndpoint, includeLocation: true),
              let target = host.agentSessionLinkCandidate(for: proof.targetEndpoint, includeLocation: true)
        else { return false }
        return proof.matches(observer: observer, target: target)
    }

    func liveCandidatesStillMatch(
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
    func revoke(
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
    func sweepStaleEndpoints(liveCandidates: [AgentSessionLinkEndpointCandidate]) async {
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
    func reconcile(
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

    func reconcile(afterTargetSessions sessionIDs: Set<UUID>) async {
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
}
