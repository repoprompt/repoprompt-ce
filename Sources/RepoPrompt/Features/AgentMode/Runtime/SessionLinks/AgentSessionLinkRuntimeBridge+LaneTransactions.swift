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
    // MARK: - Overseer-created lane transactions

    private func isRetiringTarget(_ sessionID: UUID) -> Bool {
        retiringTargets.contains { $0.sessionID == sessionID }
    }

    func isRetiringEndpoint(in pair: AgentSessionOversightIntent) -> Bool {
        isRetiringTarget(pair.observerSessionID) || isRetiringTarget(pair.targetSessionID)
    }

    func isRetiringEndpoint(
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
        } catch {
            if request.modelID != nil, let admission = error as? AgentModelCatalogRuntime.AdmissionError {
                AgentSessionLaneModelRefusalDiagnostic.record(stage: .initialResolution, reason: .admission(admission))
            }
            return .refused(request.modelID == nil ? .roleUnavailable : .modelUnavailable)
        }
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
                ) == selection else {
                    AgentSessionLaneModelRefusalDiagnostic.record(stage: .preAllocationRevalidation, reason: .selectionChanged)
                    return .refused(.modelUnavailable)
                }
            }
        } catch let error as AgentModelCatalogRuntime.AdmissionError {
            AgentSessionLaneModelRefusalDiagnostic.record(stage: .preAllocationRevalidation, reason: .admission(error))
            return .refused(.modelUnavailable)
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
                receipt.targetWorkspaceID = retained.identity.workspaceID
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
            value.targetWorkspaceID = workspaceID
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
        guard !hasPendingSend(on: lease.reference) else { return .laneInUsePending }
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
    static func reference(
        for reservation: DomainAgentSessionLinkPendingReservation
    ) -> DomainAgentSessionLinkReference {
        DomainAgentSessionLinkReference(linkID: reservation.linkID, generation: reservation.generation)
    }

    static func reference(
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
    static func observerMessage(for failure: AgentSessionLinkResolveFailure) -> String {
        switch failure {
        case .loading, .rebinding, .closing, .bindingUnresolved, .ambiguous:
            failure.uiMessage
        case .childSession, .notFound, .malformedIdentifier, .selfMonitor, .alreadyMonitoring:
            AgentSessionLinkEndpointEligibility.roleDeniedReason
        }
    }

    static func message(for rejection: DomainAgentSessionLinkReservationRejection) -> String {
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

    static func message(for rejection: DomainAgentSessionLinkActivationRejection) -> String {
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

    var launchCoordinatorHost: (any AgentSessionOversightLaunchHost)? {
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
