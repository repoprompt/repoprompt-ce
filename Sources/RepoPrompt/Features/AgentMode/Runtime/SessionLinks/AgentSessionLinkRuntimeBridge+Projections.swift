import Combine
import Foundation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptSettingsCore

/// One endpoint's refreshed projections: the Oversee rows the user sees and the inventory the
/// observing agent may be told about. Built together from one authority read so the two can never
/// be sourced from different membership snapshots.
private struct EndpointProjection {
    let props: AgentMonitorPillProps
    let promptInventory: AgentSessionLinkPromptInventory
    /// Present for every observer that currently holds — or has just stopped holding — a
    /// collectable direct outbound link.
    let passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot?

    /// Publish the pair only if the same endpoint still owns this projection.
    @MainActor
    func publish(
        to endpoint: DomainAgentSessionLinkEndpointIdentity,
        through host: any AgentSessionLinkEndpointQueryHost & AgentSessionLinkPublicationHost
    ) -> Bool {
        guard host.agentSessionLinkCandidate(for: endpoint, includeLocation: false) != nil else { return false }
        host.agentSessionLinkPublishProjection(props, to: endpoint)
        // Membership holds and inventory revisions remain the publication fence.
        host.agentSessionLinkPublishPromptInventory(promptInventory, to: endpoint)
        if let passiveNotices {
            host.agentSessionLinkPublishPassiveStatusNotices(passiveNotices, to: endpoint)
        }
        return true
    }
}

@MainActor
extension AgentSessionLinkRuntimeBridge {
    // MARK: - Observation and serial publication

    func installObservation(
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
    func removeChain(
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

    enum CandidateLookup {
        case unqueried
        /// nil is authoritative absence, not permission to rediscover candidates.
        case resolved(AgentSessionLinkEndpointCandidate?)
    }

    /// Builds the sanitized snapshot on MainActor, allocates its source publication sequence
    /// synchronously, then appends the publish to this target's retained serial chain.
    ///
    /// Sequence allocation happens before the actor hop, so ordering is decided by MainActor order
    /// rather than by task scheduling; the authority's high-water rule is the second line of defence.
    func publishTargetSnapshot(forTargetSession sessionID: UUID) {
        guard let chain = chains[sessionID] else { return }
        publishTargetSnapshot(endpoint: chain.endpoint, originatingChain: chain)
    }

    func publishTargetSnapshot(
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

    func allocateSourcePublicationSequence(for sessionID: UUID) -> UInt64 {
        let next = (nextSourcePublicationSequenceBySession[sessionID] ?? 0) &+ 1
        nextSourcePublicationSequenceBySession[sessionID] = next
        return next
    }

    // MARK: - Projections

    /// Coalesces refreshes so a burst of authority events produces one projection pass.
    ///
    /// Scopes merge rather than overwrite: a status-only refresh queued behind a membership change
    /// must not narrow that pending full rebuild.
    func refreshWakeSettingsProjection(for endpoint: DomainAgentSessionLinkEndpointIdentity) async {
        await requestProjectionRefresh(.sessions([endpoint.sessionID]))
    }

    func requestProjectionRefresh(_ scope: ProjectionRefreshScope = .full) async {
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

    func performProjectionRefresh(_ scope: ProjectionRefreshScope) async {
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
            guard let projection, projection.publish(to: endpoint, through: host) else { continue }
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

    func invalidateMenuCatalog() {
        guard menuCatalog != nil else { return }
        menuCatalog = nil
        sidebarObserverIndex = nil
        notifyCandidateAvailabilityChanged()
    }

    /// Payload-free shared availability invalidation, always after catalog storage. It is not a
    /// status event and never runs for ordinary target snapshots.
    func notifyCandidateAvailabilityChanged() {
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
    func laneAnnotatedPromptInventory(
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
        props.readOnlyAutoApprovalEnabled = isReadOnlyAutoApprovalEnabled(for: endpoint)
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

    struct MonitorTargetPresentation {
        let status: AgentMonitorLinkStatus
        let lastActivityAt: Date?
    }

    /// Cheap live status plus the monotonic activity high-water for one exact target incarnation.
    func targetPresentation(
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
    func requestMonitorProjectionRefresh(
        forExactObserverEndpoints endpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) {
        guard !isFrozenForTermination else { return }
        pendingMonitorObserverEndpoints.formUnion(endpoints)
        scheduleMonitorProjectionRefresh()
    }

    /// Repaints every exact observer of the supplied targets through the same presentation-only lane.
    func requestMonitorProjectionRefresh(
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
    func requestCandidatePresentationRefresh() {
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
}
