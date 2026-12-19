import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPServer

extension AgentSessionLinkExecutionRuntime {
    enum ProviderInputRouteReadiness: Equatable {
        case notRequired
        case ready(AgentSessionLinkRunCatalogRouteToken)
        case unavailable
        case superseded
        case cancelled

        var allowsDispatch: Bool {
            switch self {
            case .notRequired, .ready: true
            case .unavailable, .superseded, .cancelled: false
            }
        }
    }

    /// A bounded wait for the exact route of a provider process the caller has just launched.
    ///
    /// Only the route token is awaited, never catalog freshness. `isCurrent` lets the caller abandon
    /// the wait as soon as its own intent or controller ownership is lost; it is rechecked between
    /// short wait slices alongside the qualifier's own supersession checks.
    struct ProviderInputRouteWait {
        let timeout: TimeInterval
        let isCurrent: @MainActor () -> Bool
    }

    private static let providerInputRouteWaitSlice: TimeInterval = 0.25

    private func requiresExactSessionLinkProviderInputRoute(_ agent: AgentProviderKind) -> Bool {
        agent == .codexExec || agent.usesClaudeNativeRuntime
    }

    /// Qualify the exact server-owned route, independently of whether a client has refreshed tools.
    /// Carry this immutable token to the final mapping fence; catalog observations are discovery
    /// facts, never authority to dispatch (or reasons to wait or recycle a healthy controller).
    ///
    /// `routeWait` is honored only after the active-outbound-link check has required a route: a
    /// freshly launched provider's MCP child may still be connecting, so the server-owned route token
    /// (and nothing weaker) is awaited for at most `routeWait.timeout`.
    func qualifyProviderInputRoute(
        for session: TabSession,
        routeWait: ProviderInputRouteWait? = nil
    ) async -> ProviderInputRouteReadiness {
        guard commands.isAvailable() else { return .unavailable }
        guard requiresExactSessionLinkProviderInputRoute(session.selectedAgent) else { return .notRequired }
        guard sessions[session.tabID] === session,
              let runID = session.runID
        else { return .unavailable }
        guard let endpoint = agentSessionLinkObserverEndpoint(tabID: session.tabID) else { return .notRequired }
        guard endpoint.sessionID == session.activeAgentSessionID else { return .unavailable }

        let isRequired = await agentSessionLinkHasActiveOutboundLink(endpoint)
        if Task.isCancelled { return .cancelled }
        guard sessions[session.tabID] === session else { return .unavailable }
        guard session.runID == runID,
              agentSessionLinkObserverEndpoint(tabID: session.tabID) == endpoint
        else { return .superseded }
        guard isRequired else { return .notRequired }

        var token = await agentSessionLinkAuthoritativeRunCatalogRouteToken(
            runID: runID,
            windowID: endpoint.windowID,
            tabID: session.tabID
        )
        if token == nil, let routeWait, routeWait.timeout > 0 {
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(routeWait.timeout * 1000)))
            while token == nil {
                if Task.isCancelled { return .cancelled }
                guard sessions[session.tabID] === session else { return .unavailable }
                guard session.runID == runID,
                      agentSessionLinkObserverEndpoint(tabID: session.tabID) == endpoint,
                      routeWait.isCurrent()
                else { return .superseded }
                let remaining = deadline - ContinuousClock.now
                guard remaining > .zero else { break }
                let remainingSeconds = Double(remaining.components.seconds)
                    + Double(remaining.components.attoseconds) / 1e18
                token = await agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken(
                    runID: runID,
                    windowID: endpoint.windowID,
                    tabID: session.tabID,
                    timeout: min(remainingSeconds, Self.providerInputRouteWaitSlice)
                )
            }
        }
        if Task.isCancelled { return .cancelled }
        guard sessions[session.tabID] === session else { return .unavailable }
        guard session.runID == runID,
              agentSessionLinkObserverEndpoint(tabID: session.tabID) == endpoint
        else { return .superseded }
        guard let token, token.runID == runID, token.observerEndpoint == endpoint else { return .unavailable }
        return .ready(token)
    }

    func agentSessionLinkHasActiveOutboundLink(
        _ endpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> Bool {
        #if DEBUG
            if let test_agentSessionLinkHasActiveOutboundLink {
                return await test_agentSessionLinkHasActiveOutboundLink(endpoint)
            }
        #endif
        return await AgentSessionLinkRuntimeBridge.shared.hasActiveOutboundLink(
            observerEndpoint: endpoint
        )
    }

    /// Keep the shared negative outbound-link fence across projections. In-progress
    /// membership writers withhold the same endpoint's inventory before their authority hop.
    func mcpRequireResidentLinkFence(
        _ endpoint: DomainAgentSessionLinkEndpointIdentity, authoritativeHasLinks: Bool = false
    ) throws {
        guard agentSessionLinkPromptInventoryHoldsByEndpoint[endpoint] == nil else {
            throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
        }
        let published = agentSessionLinkPromptInventoryBySessionID[endpoint.sessionID]
        let publishedLinks = published?.endpoint == endpoint && published?.inventory.isEmpty == false
        if authoritativeHasLinks || publishedLinks {
            throw MCPError.invalidParams(
                "Session \(endpoint.sessionID.uuidString) is app-owned and oversees other sessions. MCP activation would revoke its oversight links. Use agent_run.steer with wait=false, agent_run.poll, and agent_manage.get_log."
            )
        }
    }

    /// Counts only published rows whose link IDs and generations agree with the endpoint's
    /// current inventory. The caller separately re-proves its exact authorization.
    func mcpResidentLaneStateCounts(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, hasOutboundLinks: Bool, props: AgentMonitorPillProps?
    ) throws -> (idle: Int, running: Int, awaitingUser: Int, unavailable: Int) {
        let notReady = MCPError.invalidParams("Live status is not ready for this session binding. Retry agent_run.poll.")
        guard agentSessionLinkPromptInventoryHoldsByEndpoint[endpoint] == nil else { throw notReady }
        let published = agentSessionLinkPromptInventoryBySessionID[endpoint.sessionID]
        guard hasOutboundLinks else {
            // A grant can finish between the authority hop and the publication read.
            guard published?.endpoint != endpoint || published?.inventory.isEmpty == true else { throw notReady }
            return (0, 0, 0, 0)
        }
        guard let props, props.endpoint == endpoint, let published, published.endpoint == endpoint else { throw notReady }
        let references = published.inventory.items.compactMap(\.reference)
        let rows = props.outbound
        guard references.count == published.inventory.items.count,
              !rows.isEmpty, rows.count == references.count,
              Set(references) == Set(rows.map { DomainAgentSessionLinkReference(linkID: $0.linkID, generation: $0.generation) })
        else { throw notReady }
        var counts = (idle: 0, running: 0, awaitingUser: 0, unavailable: 0)
        for row in rows {
            switch row.status {
            case .idle: counts.idle += 1
            case .running: counts.running += 1
            case .awaitingUser: counts.awaitingUser += 1
            case .unavailable: counts.unavailable += 1
            }
        }
        return counts
    }

    private func agentSessionLinkAuthoritativeRunCatalogRouteToken(
        runID: UUID,
        windowID: Int,
        tabID: UUID
    ) async -> AgentSessionLinkRunCatalogRouteToken? {
        #if DEBUG
            if let test_agentSessionLinkAuthoritativeRunCatalogRouteToken {
                return await test_agentSessionLinkAuthoritativeRunCatalogRouteToken(runID, windowID, tabID)
            }
        #endif
        return await ServerNetworkManager.shared.authoritativeRunCatalogRouteToken(
            runID: runID,
            windowID: windowID,
            tabID: tabID
        )
    }

    /// One wait slice over the same strict route query. Returns nil on timeout or cancellation.
    private func agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken(
        runID: UUID,
        windowID: Int,
        tabID: UUID,
        timeout: TimeInterval
    ) async -> AgentSessionLinkRunCatalogRouteToken? {
        #if DEBUG
            if let test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken {
                return await test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken(
                    runID,
                    windowID,
                    tabID,
                    timeout
                )
            }
            if let test_agentSessionLinkAuthoritativeRunCatalogRouteToken {
                // Mirror the production wait over the synthetic token: re-check until it is ready.
                let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(max(0, timeout) * 1000)))
                while !Task.isCancelled {
                    if let token = await test_agentSessionLinkAuthoritativeRunCatalogRouteToken(runID, windowID, tabID) {
                        return token
                    }
                    guard ContinuousClock.now < deadline else { return nil }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return nil
            }
        #endif
        return await ServerNetworkManager.shared.awaitAuthoritativeRunCatalogRouteToken(
            runID: runID,
            windowID: windowID,
            tabID: tabID,
            timeout: timeout
        )
    }

    /// The async query proves route/policy authority; this synchronous final fence checks that
    /// the qualified connection is still live, not removing, and owns both mapping directions.
    func agentSessionLinkHasCurrentProviderInputRoute(
        for session: TabSession,
        qualification: ProviderInputRouteReadiness
    ) -> Bool {
        guard commands.isAvailable() else { return false }
        if qualification == .notRequired {
            // A first link may land while configuration or hook review suspends. Never let the
            // earlier negative result authorize a newly owed native oversight supplement.
            return !requiresExactSessionLinkProviderInputRoute(session.selectedAgent)
                || agentSessionLinkEffectivePromptInventory(for: session)?.items.isEmpty != false
        }
        guard case let .ready(routeToken) = qualification,
              sessions[session.tabID] === session,
              session.runID == routeToken.runID,
              session.activeAgentSessionID == routeToken.observerEndpoint.sessionID,
              agentSessionLinkObserverEndpoint(tabID: session.tabID) == routeToken.observerEndpoint
        else { return false }
        #if DEBUG
            if let test_agentSessionLinkCurrentRunCatalogRouteToken {
                return test_agentSessionLinkCurrentRunCatalogRouteToken(routeToken, session.tabID)
            }
            if test_agentSessionLinkAuthoritativeRunCatalogRouteToken != nil {
                return true
            }
        #endif
        return hasCurrentRunCatalogRouteTokenInCurrentMCPServer(routeToken, tabID: session.tabID)
    }

    // MARK: - Inventory publication

    /// Stores the authoritative outbound inventory for one exact endpoint incarnation.
    ///
    /// The ordinary publication path: the runtime bridge's projection refresh, which rebuilds this
    /// alongside Oversee's UI rows. The two are emitted from the same pass, but they are *not* one
    /// atomic update — see `agentSessionLinkWithholdPromptInventory(for:)`: a membership write fences
    /// this value and republishes it from the write's own disposition, ahead of the refresh that
    /// later rebuilds the pill. For a brief interval the prompt inventory can therefore be newer than
    /// the pill. That direction is deliberate: the pill lagging costs one stale row, whereas the
    /// prompt lagging costs a false statement to a model.
    func agentSessionLinkPublishPromptInventory(
        _ inventory: AgentSessionLinkPromptInventory,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        agentSessionLinkWritePromptInventory(inventory, to: endpoint, releasing: nil)
    }

    /// Applies one publication, subject to the two rules every publisher shares.
    ///
    /// 1. **A fenced endpoint stays fenced.** An ordinary publication carries an inventory read from
    ///    the authority at some earlier instant; if a membership write raised the fence after that
    ///    read, the value in hand is already known to be about to stop being true. Only the write
    ///    that raised a fence may publish through it.
    /// 2. **No incarnation moves backwards.** `linkSetRevision` advances on every membership change
    ///    for this observer and is never reset, so a lower revision for the same endpoint is stale by
    ///    construction. Equal revisions are accepted: display names refresh without a membership
    ///    change, and those must still land.
    ///
    /// Rule 2 protects an *already published* value from a stale write, which is exactly what it
    /// cannot do while the endpoint is withheld: the retraction removed the entry there is nothing
    /// left to compare against. Overlapping writes are therefore not made safe here — they are made
    /// safe by the fence outliving all of them and by the highest-revision comparison the hold itself
    /// carries (see `AgentSessionLinkPromptInventoryHold.committed`). Both are comparisons; neither
    /// assumes a resumption order.
    private func agentSessionLinkWritePromptInventory(
        _ inventory: AgentSessionLinkPromptInventory,
        to endpoint: DomainAgentSessionLinkEndpointIdentity,
        releasing token: UInt64?
    ) {
        if token == nil, agentSessionLinkPromptInventoryHoldsByEndpoint[endpoint] != nil { return }
        let existing = agentSessionLinkPromptInventoryBySessionID[endpoint.sessionID]
        if let existing,
           existing.endpoint == endpoint,
           existing.inventory.linkSetRevision > inventory.linkSetRevision
        {
            return
        }
        let published = AgentSessionLinkPublishedPromptInventory(
            endpoint: endpoint,
            inventory: inventory
        )
        if existing == published { return }
        defer { agentSessionLinkPeriodicInventoryDidChange(for: endpoint) }
        agentSessionLinkPromptInventoryBySessionID[endpoint.sessionID] = published
        // An accepted publication names the incarnation this session UUID currently *is*, so a passive
        // queue filed under that UUID for any other incarnation belongs to a retired one. Collected
        // here rather than in the prune sweep because a rebind keeps the UUID alive: the sweep would
        // never drop it, and the replacement incarnation starts with no queue of its own to overwrite
        // it with.
        if let passive = agentSessionLinkPassiveNoticesBySessionID[endpoint.sessionID],
           passive.observerEndpoint != endpoint
        {
            agentSessionLinkPassiveNoticesBySessionID.removeValue(forKey: endpoint.sessionID)
            sessions[endpoint.tabID]?.oversight.reconcileOverseerMessageSuppression(pending: [])
        }
    }

    /// Applies a server-observed catalog projection without allowing a late callback to move backward.
    func agentSessionLinkPublishRunCatalogProjection(
        _ projection: AgentSessionLinkRunCatalogProjection,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        func record(_ outcome: AgentSessionLinkCatalogOutcome) {
            catalogDiagnosticsSink.record(.projectionEvaluated(
                runID: projection.runID,
                tabID: endpoint.tabID,
                revision: projection.projectionRevision,
                catalog: projection.hasAgentSessionLink,
                outbound: projection.hasActiveOutboundLink,
                outcome: outcome
            ))
        }

        guard projection.routeToken?.observerEndpoint == endpoint else {
            record(.rejectedEndpointMismatch)
            return
        }
        guard let session = sessions[endpoint.tabID] else {
            record(.rejectedMissingSession)
            return
        }
        guard agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint else {
            record(.rejectedEndpointRebind)
            return
        }
        guard session.runID == projection.runID else {
            record(.rejectedRunMismatch)
            return
        }

        let existing = agentSessionLinkRunCatalogProjectionByEndpoint[endpoint]
        if let existing,
           existing.runID == projection.runID,
           existing.projectionRevision > projection.projectionRevision
        {
            record(.rejectedStaleRevision)
            return
        }
        if existing == projection {
            record(.coalescedDuplicate)
            return
        }

        record(.accepted)
        let becameReady = projection.isReady && !(existing?.runID == projection.runID && existing?.isReady == true)
        agentSessionLinkRunCatalogProjectionByEndpoint[endpoint] = projection
        if projection.isReady {
            requestUIRefresh(tabID: endpoint.tabID, urgent: true)
        }
        if becameReady,
           let passive = agentSessionLinkPassiveNoticesBySessionID[endpoint.sessionID],
           passive.observerEndpoint == endpoint
        {
            agentSessionLinkNoteAutoWakeOpportunity(passive, endpoint: endpoint)
        }
        agentSessionLinkReconcileCodexCatalogRepair(projection, session: session)
    }

    /// Opens, holds, or closes the Codex session-link catalog-repair cycle for one exact accepted
    /// projection.
    ///
    /// The exact client-shaped expected and returned oversight surfaces disagree. Invalidation
    /// preserves returned evidence, so activation without links and same-name schema transitions
    /// are discovered here without treating catalog state as prompt or target authority.
    ///
    /// Opening belongs here rather than in the coordinator because this is the only frame where the
    /// mismatch and the projection storage that produced it are visible in one synchronous MainActor
    /// step. Writing the cycle *before* invoking the coordinator is what makes the open atomic: a
    /// nested or reentrant publication cannot reopen the same cycle.
    ///
    /// Route currency is deliberately not re-derived, and `projection.isReady` is deliberately not
    /// used — the state being recognized is intentionally unready. What the publish guard above
    /// actually proves is *identity*: the projection carries a route token naming this tab's current
    /// endpoint, for this session object's current run, at a revision no lower than the stored one.
    /// It does not prove that the observing connection still owns the authoritative route at the
    /// moment this side effect runs; only `hasCurrentRunCatalogRouteTokenInCurrentMCPServer` proves
    /// that, and it additionally requires the positive catalog presence this state by definition
    /// lacks.
    ///
    /// The accepted bound is therefore that a projection published for the current endpoint and run
    /// may already be one connection generation stale by the time the repair runs. The cost is
    /// bounded to one controller replacement for a session that was going to reconnect anyway, and
    /// the cycle prevents it from repeating; the alternative — an authority round trip on every
    /// unready publication — buys a fresher answer that can go stale the same way.
    private func agentSessionLinkReconcileCodexCatalogRepair(
        _ projection: AgentSessionLinkRunCatalogProjection,
        session: TabSession
    ) {
        if AgentSessionLinkCodexCatalogRepair.projectionResolvesCycle(projection) {
            let hadCycle = session.codexSessionLinkCatalogRepairCycle != nil
            session.codexSessionLinkCatalogRepairCycle = nil
            if hadCycle {
                catalogDiagnosticsSink.record(.repairTransition(
                    runID: projection.runID,
                    tabID: session.tabID,
                    outcome: projection.hasAgentSessionLink == true ? .closedCatalogPresent : .closedLinksLost
                ))
            }
            return
        }
        guard session.selectedAgent == .codexExec,
              AgentSessionLinkCodexCatalogRepair.isStuckProjection(projection),
              session.codexController != nil,
              agentSessionLinkCatalogRepairIsEnabled(for: session)
        else {
            return
        }
        if session.codexSessionLinkCatalogRepairCycle == nil {
            session.codexSessionLinkCatalogRepairCycle = AgentSessionLinkCodexCatalogRepair.Cycle(
                observedControllerGeneration: session.codexControllerGeneration
            )
            catalogDiagnosticsSink.record(.repairTransition(
                runID: projection.runID,
                tabID: session.tabID,
                outcome: .opened
            ))
        }
        codexCoordinator?.codexRepairSessionLinkCatalogIfQuiescent(for: session)
    }

    /// Shared by opening and spending a repair cycle, so a later tool disablement is
    /// rechecked. Scope-only administration discovery remains independent of oversight.
    func agentSessionLinkCatalogRepairIsEnabled(for session: TabSession) -> Bool {
        guard commands.isAvailable() else { return false }
        let availability = ToolAvailabilityStore.shared
        if availability.isEnabled(MCPWindowToolName.agentSessionLink) { return true }
        guard availability.isEnabled(MCPWindowToolName.sessionAdmin),
              let endpoint = agentSessionLinkObserverEndpoint(tabID: session.tabID),
              let projection = agentSessionLinkRunCatalogProjectionByEndpoint[endpoint],
              projection.runID == session.runID else { return false }
        return AgentSessionLinkCatalogSurface.differs(
            toolName: MCPWindowToolName.sessionAdmin,
            expected: projection.expectedSurface, returned: projection.returnedSurface
        )
    }

    /// Stores one exact incarnation's passive status-notice queue.
    ///
    /// Endpoint-matched twice, because the snapshot is the input to an agent-facing payload: it has
    /// to name the incarnation it was reduced for, and that incarnation has to still be the one this
    /// tab holds. A rebound tab reusing the same session UUID is therefore refused the previous
    /// incarnation's queue rather than inheriting it.
    ///
    /// Queue revisions are monotonic within one epoch, so a late publication carrying an older
    /// revision of the same epoch is dropped rather than allowed to resurrect entries a receipt has
    /// already removed.
    func agentSessionLinkPublishPassiveStatusNotices(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        guard snapshot.observerEndpoint == endpoint,
              agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint
        else {
            return
        }
        if let existing = agentSessionLinkPassiveNoticesBySessionID[endpoint.sessionID],
           existing.observerEndpoint == endpoint,
           existing.queueEpoch == snapshot.queueEpoch,
           existing.queueRevision > snapshot.queueRevision
        {
            return
        }
        agentSessionLinkPassiveNoticesBySessionID[endpoint.sessionID] = snapshot
        sessions[endpoint.tabID]?.oversight.reconcileOverseerMessageSuppression(pending: snapshot.overseerMessages.map(\.occurrence))
        // This is also the auto-wake scheduling hint. Deliberately the same endpoint-addressed hook
        // rather than a second channel: whatever publishes deliverable content is exactly what a wake
        // would be scheduled against, and whatever clears it is exactly what cancels one.
        agentSessionLinkNoteAutoWakeOpportunity(snapshot, endpoint: endpoint)
        // The dashboard's pending-updates section is derived from this queue, and a receipt changes
        // it without changing any link row, so no projection publication is guaranteed.
        requestUIRefresh(tabID: endpoint.tabID)
    }

    /// Fences one exact incarnation's prompt inventory and retracts its published value.
    ///
    /// The bridge raises this immediately before an authority membership write and lowers it from the
    /// write's own disposition. While it is up, `agentSessionLinkPromptContext` fails its existing
    /// `published` guard and every claim returns `nil` — no new suppression concept, and in
    /// particular nothing that reaches `AgentSessionLinkPromptSupplementDecision`, whose
    /// `isEligibilitySuppressed` stays the sole classifier of *why* an inventory is empty. A window
    /// with no published inventory is not an empty inventory; it is the absence of an answer, and the
    /// supplement simply stays owed to the next dispatch.
    ///
    /// Retraction alone is not the fence, which is the correction this round makes: the map is
    /// repopulated by whichever publisher runs next, and the ordinary projection refresh can be
    /// suspended on the authority hop holding an inventory it read *before* the retraction. Removing
    /// the value fences the reader; the recorded hold is what fences the writers.
    ///
    /// Endpoint-matched before retracting: a stale bridge call naming a superseded incarnation must
    /// not take the current one's inventory. The fence itself is still recorded for the named
    /// endpoint — that endpoint is the one about to gain a grant, and it is the one whose stale
    /// publication would lie.
    func agentSessionLinkWithholdPromptInventory(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> UInt64 {
        agentSessionLinkNextPromptInventoryHoldToken &+= 1
        let token = agentSessionLinkNextPromptInventoryHoldToken
        // An overlapping write *joins* the existing fence rather than replacing it: the baseline to
        // restore is still the value actually published before any of them started, and a sibling's
        // already-recorded commit must not be forgotten by the writer that arrives after it.
        if let existing = agentSessionLinkPromptInventoryHoldsByEndpoint[endpoint] {
            agentSessionLinkPromptInventoryHoldsByEndpoint[endpoint] = AgentSessionLinkPromptInventoryHold(
                outstanding: existing.outstanding.union([token]),
                retracted: existing.retracted,
                committed: existing.committed
            )
            return token
        }
        var retracted: AgentSessionLinkPromptInventory?
        if let published = agentSessionLinkPromptInventoryBySessionID[endpoint.sessionID],
           published.endpoint == endpoint
        {
            retracted = published.inventory
            agentSessionLinkPromptInventoryBySessionID.removeValue(forKey: endpoint.sessionID)
        }
        agentSessionLinkPromptInventoryHoldsByEndpoint[endpoint] = AgentSessionLinkPromptInventoryHold(
            outstanding: [token],
            retracted: retracted,
            committed: nil
        )
        agentSessionLinkPeriodicInventoryDidChange(for: endpoint)
        return token
    }

    /// Settles `token`'s participation in the fence, lowering it only once every participant has
    /// settled.
    ///
    /// `inventory` is the membership the write itself observed, read inside the same actor-isolated
    /// body that committed it; `nil` means the write did not commit.
    ///
    /// The last release decides what the endpoint publishes, and it decides it by revision, not by
    /// arrival: the highest-revision inventory any participant committed, or — if none committed —
    /// the value the first withhold retracted. That is what makes both release orders safe. A
    /// rejection landing *after* a sibling's commit cannot restore the pre-hop inventory, because the
    /// sibling's commit is recorded in the hold; a rejection landing *before* it cannot either,
    /// because the fence stays up and the sibling's own release publishes through it. Neither path
    /// assumes which continuation the MainActor resumes first — Swift guarantees no such order for
    /// resumptions after separate `await`s.
    ///
    /// A release whose token the fence no longer tracks (the endpoint was pruned mid-write, or the
    /// same token is released twice) still publishes a committed inventory, which is exact as of its
    /// own commit and bounded by rule 2 of `agentSessionLinkWritePromptInventory`. It restores
    /// nothing: with no fence left to speak for, its baseline is not the current truth.
    func agentSessionLinkReleasePromptInventoryHold(
        _ token: UInt64?,
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        publishing inventory: AgentSessionLinkPromptInventory?
    ) {
        guard let token else { return }
        guard let hold = agentSessionLinkPromptInventoryHoldsByEndpoint[endpoint],
              hold.outstanding.contains(token)
        else {
            if let inventory {
                agentSessionLinkWritePromptInventory(inventory, to: endpoint, releasing: token)
            }
            return
        }
        var outstanding = hold.outstanding
        outstanding.remove(token)
        let committed = agentSessionLinkNewerCommittedInventory(hold.committed, inventory)
        guard outstanding.isEmpty else {
            agentSessionLinkPromptInventoryHoldsByEndpoint[endpoint] = AgentSessionLinkPromptInventoryHold(
                outstanding: outstanding,
                retracted: hold.retracted,
                committed: committed
            )
            return
        }
        agentSessionLinkPromptInventoryHoldsByEndpoint.removeValue(forKey: endpoint)
        guard let value = committed ?? hold.retracted else { return }
        agentSessionLinkWritePromptInventory(value, to: endpoint, releasing: token)
    }

    /// The committed candidate the fence should carry forward, by revision.
    ///
    /// Ties go to `new`: equal revisions mean the same membership, and the later report of it is the
    /// one whose display names are current — the same reason rule 2 accepts an equal revision.
    private func agentSessionLinkNewerCommittedInventory(
        _ existing: AgentSessionLinkPromptInventory?,
        _ new: AgentSessionLinkPromptInventory?
    ) -> AgentSessionLinkPromptInventory? {
        guard let new else { return existing }
        guard let existing else { return new }
        return new.linkSetRevision >= existing.linkSetRevision ? new : existing
    }

    /// Drops prompt state for sessions whose live binding disappeared.
    ///
    /// A re-opened session reusing the same UUID is a new incarnation: it must start from "never
    /// acknowledged" so it is taught oversight again rather than inheriting a stale acknowledgement.
    func agentSessionLinkPrunePromptState(liveSessionIDs: Set<UUID>) {
        for (sessionID, published) in agentSessionLinkPromptInventoryBySessionID
            where agentSessionLinkObserverEndpoint(tabID: published.endpoint.tabID) != published.endpoint
        {
            agentSessionLinkPromptInventoryBySessionID.removeValue(forKey: sessionID)
        }
        // A fence outlives its writer only if the endpoint died mid-write, where the claim path
        // already fails closed on endpoint resolution. Dropping it keeps a dead endpoint from
        // permanently withholding a supplement from a session that reuses its slot.
        for endpoint in agentSessionLinkPromptInventoryHoldsByEndpoint.keys
            where agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) != endpoint
        {
            agentSessionLinkPromptInventoryHoldsByEndpoint.removeValue(forKey: endpoint)
        }
        for endpoint in agentSessionLinkRunCatalogProjectionByEndpoint.keys
            where agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) != endpoint
        {
            agentSessionLinkRunCatalogProjectionByEndpoint.removeValue(forKey: endpoint)
        }
        // Pruned on the same schedule as the inventory it is joined to: a queue left behind for a
        // dead session would be matched against a later incarnation's revision by coincidence rather
        // than by proof.
        for (sessionID, passive) in agentSessionLinkPassiveNoticesBySessionID
            where agentSessionLinkObserverEndpoint(tabID: passive.observerEndpoint.tabID) != passive.observerEndpoint
        {
            agentSessionLinkPassiveNoticesBySessionID.removeValue(forKey: sessionID)
            let tabID = passive.observerEndpoint.tabID
            if agentSessionLinkObserverEndpoint(tabID: tabID).flatMap(agentSessionLinkCurrentPassiveSnapshot(for:)) == nil {
                sessions[tabID]?.oversight.reconcileOverseerMessageSuppression(pending: [])
            }
        }
        // An endpoint that disappeared or rebound must not keep a reservation: the replacement
        // incarnation starts fresh, and a task still waiting on the dead one would otherwise hold
        // `idle_for_send` false for a session nothing is going to wake.
        for (tabID, session) in sessions {
            guard let attempt = session.oversight.pendingAutoWake else { continue }
            guard !liveSessionIDs.contains(attempt.observerEndpoint.sessionID)
                || agentSessionLinkObserverEndpoint(tabID: tabID) != attempt.observerEndpoint
            else {
                continue
            }
            cancelAgentSessionLinkAutoWake(
                for: attempt.observerEndpoint,
                reason: .endpointInvalidated
            )
        }
        // Snooze state retires on the same schedule and for the same reason: it is keyed by exact
        // observer incarnation, so a rebind, unlink, replacement, or teardown must drop it and
        // invalidate its deadline token rather than let a successor inherit suppression it never
        // asked for. Accepted-provenance-before-receipt ordering is untouched by this.
        agentSessionLinkPruneAutoWakeSnoozeState()
        for session in sessions.values {
            if let endpoint = session.oversight.periodicEndpoint,
               agentSessionLinkObserverEndpoint(tabID: session.tabID) != endpoint
            {
                session.oversight.retirePeriodicScheduling()
            }
        }
        agentSessionLinkPromptClaimStore.retainOnly(observerSessionIDs: liveSessionIDs)
    }

    // MARK: - Effective inventory

    /// The compose tab currently holding *this exact* session object, or `nil`.
    ///
    /// Object identity, not session UUID: the epoch below has to name one exact incarnation, and a
    /// tab whose session was replaced can still carry the same UUID.
    private func agentSessionLinkTabID(for session: TabSession) -> UUID? {
        let tabID = session.tabID
        guard sessions[tabID] === session else { return nil }
        return tabID
    }

    /// The inventory this exact incarnation may be told about, plus the epoch scoping its claims.
    ///
    /// Three fail-closed gates, in order: the tab must still hold this session object, the endpoint
    /// must still resolve, and the published inventory must have been addressed to *that* endpoint.
    /// The last one is what stops a rebound tab from inheriting the previous incarnation's targets
    /// during the window before the bridge republishes.
    ///
    /// A session whose effective role cannot perform outbound observer operations is reported as
    /// having no outbound inventory, even if an inbound link keeps the shared tool visible. The
    /// revision is preserved, which keeps the closing path intact: an observer that already accepted
    /// a real inventory and then lost eligibility still gets exactly one closing notice.
    ///
    /// The eligibility bit travels with the epoch rather than being left implicit in the emptied
    /// inventory, and both are computed from the single `input` below. That pairing is load-bearing:
    /// this function is the layer that collapses a non-empty authoritative membership to an empty
    /// effective one, so without the bit the claim store cannot tell "hidden because ineligible" from
    /// "actually empty" — and it used to guess, from revision movement, that a partial membership
    /// change during a suppressed window meant the observer's last link was gone.
    func agentSessionLinkPromptContext(for session: TabSession) -> AgentSessionLinkPromptContext? {
        guard let sessionID = session.activeAgentSessionID,
              let tabID = agentSessionLinkTabID(for: session),
              let endpoint = agentSessionLinkObserverEndpoint(tabID: tabID),
              endpoint.sessionID == sessionID,
              let published = agentSessionLinkPromptInventoryBySessionID[sessionID],
              published.endpoint == endpoint
        else {
            return nil
        }
        let input = AgentSessionLinkPromptEligibility.Input(
            isChildSession: session.parentSessionID != nil,
            isMCPControlled: session.mcpControlContext != nil,
            isMCPOriginated: session.isMCPOriginated,
            roleAllowsOutboundMonitoring: AgentSessionLinkToolPolicy.allowsOutboundMonitoring(
                taskLabelKind: session.mcpControlContext?.taskLabelKind
            )
        )
        let effectiveInventory = AgentSessionLinkPromptEligibility.effectiveInventory(
            published.inventory,
            input: input
        )
        // Current exact membership and the claim/physical-acquisition fences own supplement
        // authority. Discovery may lag forever; it must not withhold this inventory or its wake.
        // Native dispatch independently qualifies and re-fences the exact server-owned route.
        return AgentSessionLinkPromptContext(
            epoch: AgentSessionLinkPromptEpoch(
                endpoint: endpoint,
                allowsSupplement: AgentSessionLinkPromptEligibility.allowsSupplement(input),
                // Computed once, here, and carried on the epoch: the provider decides the
                // model-visible tool name a fragment must use, and it is also what makes a cached
                // fragment stale when the session is rebound to a different runtime. Deriving it
                // separately at render time is how the two could disagree.
                agentKind: session.selectedAgent
            ),
            inventory: effectiveInventory,
            passiveNotices: agentSessionLinkPassiveNoticesBySessionID[sessionID]
        )
    }

    /// The inventory this session may actually be told about, without its epoch.
    func agentSessionLinkEffectivePromptInventory(
        for session: TabSession
    ) -> AgentSessionLinkPromptInventory? {
        agentSessionLinkPromptContext(for: session)?.inventory
    }

    // MARK: - Claim and acceptance

    /// Reserves the supplement owed to `session` for one logical dispatch, rendering it against the
    /// **current** membership revision.
    ///
    /// A revision-stable retry of the same `dispatchID` gets its existing claim back; a membership
    /// change since the claim was made abandons it and renders the current one instead.
    /// A dispatch made *by* an auto-wake claims under that wake's own identity.
    ///
    /// This substitution is the single provider-neutral seam: the wake decides to start a turn before
    /// it knows which route that turn will take, and each family mints its own dispatch ID inside the
    /// run. Rewriting the ID here means Codex, Claude native, ACP, and headless all produce a claim
    /// stamped `lane.autowake:<wakeID>` without any of them learning what a lane update is — and it is
    /// that stamp, not mutable session state, that later decides what the acceptance signal settles.
    ///
    /// Substituting rather than adding a parallel ID is what keeps a transport retry idempotent: the
    /// provider re-presents its own ID, this maps it back to the same wake, and the store returns the
    /// already-reserved claim instead of rendering a second one.
    func agentSessionLinkPromptClaim(
        for session: TabSession,
        dispatchID: AgentSessionLinkPromptDispatchID
    ) -> AgentSessionLinkOutboundPromptClaim? {
        agentSessionLinkPromptClaimOutcome(for: session, dispatchID: dispatchID).claim
    }

    /// The same reservation, with the wake's hard refusal still distinguishable.
    ///
    /// Every provider family goes through this rather than the optional-returning form above, because
    /// the one decision only this can express — "a required lane batch is unavailable, so make no
    /// physical call" — has to be made *before* the transport, and it has to be made identically by
    /// Codex, Claude native, ACP, and headless alike.
    func agentSessionLinkPromptClaimOutcome(
        for session: TabSession,
        dispatchID: AgentSessionLinkPromptDispatchID
    ) -> AgentSessionLinkPromptClaimOutcome {
        agentSessionLinkPromptClaimOutcome(
            for: session, dispatchID: dispatchID,
            routineQuietMode: AgentSessionLinkPromptProviderContext(agentKind: session.selectedAgent).quietMode
        )
    }

    private func agentSessionLinkPromptClaimOutcome(
        for session: TabSession,
        dispatchID: AgentSessionLinkPromptDispatchID,
        routineQuietMode proposedMode: AgentQuietCheckInMode?
    ) -> AgentSessionLinkPromptClaimOutcome {
        guard commands.isAvailable() else {
            return Self.dispatchRequiresLaneBatch(session, dispatchID) ? .requiredLaneBatchUnavailable : .nothingOwed
        }
        let effectiveID = agentSessionLinkEffectiveDispatchID(for: session, dispatchID: dispatchID)
        let periodicAttempt = session.oversight.pendingAutoWake.flatMap { attempt in
            attempt.isPeriodic && attempt.wakeID == effectiveID.autoWakeID ? attempt : nil
        }
        if let periodicAttempt {
            guard periodicAttempt.phase != .cancelledBeforeDispatch,
                  agentSessionLinkPeriodicWakeIsEligible(
                      session, endpoint: periodicAttempt.observerEndpoint,
                      ignoresAutomaticWakePause: periodicAttempt.phase == .dispatching
                  )
            else { return .requiredLaneBatchUnavailable }
        }
        guard let context = agentSessionLinkPromptContext(for: session) else {
            if let periodicAttempt,
               agentSessionLinkPromptInventoryHoldsByEndpoint[periodicAttempt.observerEndpoint] == nil,
               agentSessionLinkPromptClaimStore.pendingClaim(
                   dispatchID: effectiveID, observerSessionID: periodicAttempt.observerEndpoint.sessionID
               ) == nil
            {
                // The exact periodic producer already has a message. It needs no fabricated
                // lane claim; withholding inventory or losing a reserved claim still fails closed.
                return .nothingOwed
            }
            // Other wake IDs owe a lane batch. A malformed reserved ID fails closed too.
            return effectiveID.isAutoWakeFamily ? .requiredLaneBatchUnavailable : .nothingOwed
        }
        // Snapshot only this exact observer incarnation's current UI projection. The generation-
        // qualified join remains transient local-display input: it does not enter prompt context,
        // rendering, receipts, or any lookup after this claim is constructed.
        var locationLabelsByReference: [DomainAgentSessionLinkReference: String] = [:]
        if let props = scope?.presentation.monitorProps(for: context.epoch.endpoint),
           props.endpoint == context.epoch.endpoint
        {
            for row in props.outbound {
                guard let locationLabel = row.locationLabel,
                      AgentLaneUpdateDisplayAttribution.sanitizedLabel(locationLabel) != nil
                else {
                    continue
                }
                let reference = DomainAgentSessionLinkReference(
                    linkID: row.linkID,
                    generation: row.generation
                )
                guard locationLabelsByReference[reference] == nil else { continue }
                locationLabelsByReference[reference] = locationLabel
            }
        }
        // Preparation preserves only the original idle-route candidacy. Catalog eligibility is
        // finalized from the actual current-route response before physical acquisition.
        let routineQuietMode: AgentQuietCheckInMode? = if let proposedMode, proposedMode == context.epoch.providerContext.quietMode, let attempt = session.oversight.pendingAutoWake, attempt.wakeID == effectiveID.autoWakeID {
            if attempt.phase.ownsTransportBoundary,
               let reserved = agentSessionLinkPromptClaimStore.pendingClaim(dispatchID: effectiveID, observerSessionID: context.epoch.endpoint.sessionID)
            {
                (reserved.routineQuietMode != nil || (attempt.phase == .preparingDispatch && attempt.routineQuietCandidate))
                    && quietModeIsCurrent(for: session, provider: context.epoch.providerContext) ? context.epoch.providerContext.quietMode : nil
            } else {
                attempt.admissionBasis == .routineStatusOrOverflow
                    && agentSessionLinkAutoWakeRoute(session) == .idleFollowUp
                    && context.epoch.providerContext.quietMode != nil
                    && quietModeIsCurrent(for: session, provider: context.epoch.providerContext) ? context.epoch.providerContext.quietMode : nil
            }
        } else {
            nil
        }
        return agentSessionLinkPromptClaimStore.claimOutcome(
            dispatchID: effectiveID,
            epoch: context.epoch,
            inventory: context.inventory,
            passiveNotices: context.passiveNotices,
            locationLabelsByReference: locationLabelsByReference,
            allowsClaimlessAutoWake: periodicAttempt != nil,
            routineQuietMode: routineQuietMode,
            requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence(for: session, autoWakeID: effectiveID.autoWakeID),
            allowsOverseerMessages: !session.isExcludedFromOverseerMessages,
            decorateLocalInputs: { baseline in
                #if DEBUG
                    if let decorate = self.test_agentSessionLinkLocalInputDecoration { return decorate(baseline) }
                #endif
                return AgentSessionLinkRuntimeBridge.shared.localInputDecoration(
                    observer: context.epoch.endpoint, inventory: context.inventory, baseline: baseline
                )
            },
            render: AgentSessionLinkPrompts.rendered
        )
    }

    /// Whether managed-auth recovery may reattach an accepted claim to this exact dispatch.
    ///
    /// A missing prompt context is a hard refusal: withholding is authority, not "nothing currently
    /// owed." Non-empty contexts have already passed the exact current-catalog-route fence.
    func agentSessionLinkCanReuseAcceptedPromptClaim(
        _ claim: AgentSessionLinkOutboundPromptClaim,
        for session: TabSession,
        dispatchID: AgentSessionLinkPromptDispatchID
    ) -> Bool {
        let effectiveID = agentSessionLinkEffectiveDispatchID(for: session, dispatchID: dispatchID)
        guard let context = agentSessionLinkPromptContext(for: session) else { return false }
        return agentSessionLinkPromptClaimStore.canReuseAcceptedClaim(
            claim,
            dispatchID: effectiveID,
            epoch: context.epoch,
            inventory: context.inventory
        )
    }

    /// Rewrites an ordinary provider dispatch ID to the in-flight wake's, and nothing else.
    ///
    /// Only a wake that has passed the ownership boundary substitutes: before that it has not started
    /// a run, so any claim being taken belongs to some other dispatch and must keep its own identity.
    ///
    /// "Ordinary" is tested as *not in the reserved Auto-wake family*, not as "carries no wake ID".
    /// A malformed reserved-family value is left exactly as it is: rewriting it would hand the
    /// current wake's identity to a dispatch that never legitimately held one, and the physical fence
    /// refuses it on its own.
    func agentSessionLinkEffectiveDispatchID(
        for session: TabSession,
        dispatchID: AgentSessionLinkPromptDispatchID
    ) -> AgentSessionLinkPromptDispatchID {
        guard !dispatchID.isAutoWakeFamily,
              let attempt = session.oversight.pendingAutoWake,
              attempt.phase.ownsTransportBoundary
        else {
            return dispatchID
        }
        return .autoWake(wakeID: attempt.wakeID)
    }

    /// Whether this dispatch would carry a wake's identity, decided without a live view model.
    ///
    /// The same substitution rule as `agentSessionLinkEffectiveDispatchID`, restated only for the
    /// hook closures that must still answer after the view model is gone. Failing closed there is the
    /// point: a teardown mid-dispatch must not be the one path that lets an empty wake turn through.
    ///
    /// The reserved family is what classifies, exactly as it does at the physical fence: a malformed
    /// Auto-wake identity is never ordinary, so it can never take the no-batch-required path.
    static func dispatchRequiresLaneBatch(
        _ session: TabSession,
        _ dispatchID: AgentSessionLinkPromptDispatchID
    ) -> Bool {
        guard !dispatchID.isAutoWakeFamily else { return true }
        return session.oversight.pendingAutoWakeOwnsTransportBoundary
    }

    /// Re-owes the supplement to a session whose **provider context** is being rebuilt from the app
    /// transcript.
    ///
    /// Called from the non-resuming turn path. That path reconstructs the entire conversation from
    /// transcript items, and the supplement is never one of them, so the context about to be sent has
    /// not been taught oversight regardless of what an earlier context acknowledged. Without this the
    /// claim store stays "acknowledged" for the unchanged endpoint and epoch, and no later turn ever
    /// owes the supplement again.
    ///
    /// A no-op for sessions that never held a claim, so it is safe on every rebuild.
    func agentSessionLinkReoweSupplementForRebuiltProviderContext(for session: TabSession) {
        session.oracleBackgroundAwareness.resetContext()
        guard let sessionID = session.activeAgentSessionID else { return }
        agentSessionLinkPromptClaimStore.invalidateAcknowledgedContext(observerSessionID: sessionID)
    }

    /// Composes the final provider-bound string for one logical dispatch.
    ///
    /// Returns the (possibly unchanged) text plus the claim the caller must acknowledge at its
    /// provider's acceptance signal. When the dispatch fails or its outcome is unknown, the caller
    /// simply does not acknowledge and the still-current claim stays pending for the retry.
    func agentSessionLinkDecoratedProviderText(
        _ providerText: String,
        session: TabSession,
        dispatchID: AgentSessionLinkPromptDispatchID
    ) -> AgentSessionLinkDecoratedProviderText {
        let captured = AgentSessionLinkDispatchContext(session: session, dispatchID: dispatchID)
        let outcome = agentSessionLinkPromptClaimOutcome(for: session, dispatchID: dispatchID)
        guard let claim = outcome.claim else {
            return AgentSessionLinkDecoratedProviderText(
                dispatchContext: captured,
                text: providerText,
                claim: nil,
                mustAbortDispatch: outcome.mustAbortDispatch
            )
        }
        return AgentSessionLinkDecoratedProviderText(
            quietMarkerProducerLifetime: session.retainQuietMarkerProducer(for: claim),
            dispatchContext: captured,
            text: AgentSessionLinkPromptComposer.decorated(providerText, with: claim),
            claim: claim,
            mustAbortDispatch: false
        )
    }

    private func quietModeIsCurrent(for session: TabSession, provider: AgentSessionLinkPromptProviderContext) -> Bool {
        guard commands.isAvailable(), ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.selfNoop),
              sessions[session.tabID] === session,
              let mode = provider.quietMode,
              provider == .init(agentKind: session.selectedAgent),
              agentSessionLinkObserverEndpoint(tabID: session.tabID) != nil else { return false }
        if let owner = session.activeRunOwnership {
            guard session.isCurrentRunAttemptForCurrentBinding(owner), session.quietLedger.provider(owner: owner) == provider,
                  !session.quietLedger.hasOrdinaryOccurrence(owner: owner) else { return false }
            // Legacy declaration proof can arrive during native startup; its baseline and own
            // interaction checks remain at acquisition/terminal rather than suppressing that copy.
            if mode == .exactZeroToolToken, session.quietLedger.baseline(owner: owner) == nil {
                return false
            }
        }
        if mode == .exactZeroToolToken {
            return !session.hasOwnPendingQuietInteraction && (session.acpController?.antigravityToolInventory ?? .empty) == .empty
        }
        return selfNoopHintIsCurrent(for: session)
    }

    func selfNoopHintIsCurrent(for session: TabSession) -> Bool {
        guard commands.isAvailable() else { return false }
        guard ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.selfNoop),
              let endpoint = agentSessionLinkObserverEndpoint(tabID: session.tabID),
              let projection = agentSessionLinkRunCatalogProjectionByEndpoint[endpoint],
              let route = projection.routeToken, route.runID == session.runID,
              route.observerEndpoint == endpoint,
              hasCurrentRunCatalogRouteTokenInCurrentMCPServer(route, tabID: session.tabID),
              projection.hasUnchangedOffer,
              projection.containsReturnedTool(Self.selfNoopCatalogDefinition) else { return false }
        if let owner = session.activeRunOwnership,
           session.quietLedger.hasOrdinaryOccurrence(owner: owner) { return false }
        return true
    }

    static var selfNoopCatalogDefinition: MCP.Tool {
        let definition = AgentSelfNoopTool.definition
        return MCP.Tool(name: definition.name, description: definition.description, inputSchema: definition.inputSchema)
    }

    func agentSessionLinkProveProviderInput(
        for session: TabSession, claim: AgentSessionLinkOutboundPromptClaim?
    ) async -> AgentSessionLinkProviderInputRelease.Proof {
        guard commands.isAvailable() else { return await AgentSessionLinkProviderInputRelease.prove(claim) { _ in false } }
        let owner = session.activeRunOwnership
        let attempt = session.oversight.pendingAutoWake
        let canUpgrade = claim?.dispatchID.autoWakeID == attempt?.wakeID
            && attempt?.phase == .preparingDispatch && attempt?.routineQuietCandidate == true
        let proof = await AgentSessionLinkProviderInputRelease.prove(claim, managedProof: { observer, requirements in
            guard self.sessions[session.tabID] === session else { return nil }
            #if DEBUG
                if let managedProof = self.test_agentSessionLinkManagedMetadataProof { return await managedProof(observer, requirements) }
            #endif
            return await AgentSessionLinkRuntimeBridge.shared.proveManagedMetadata(observer: observer, requirements: requirements)
        }, overseerMessageProof: { message in
            guard self.sessions[session.tabID] === session,
                  !session.isExcludedFromOverseerMessages
            else { return nil }
            #if DEBUG
                if let overseerProof = self.test_agentSessionLinkOverseerMessageProof {
                    let withdrawal = await overseerProof(message)
                    return session.isExcludedFromOverseerMessages ? nil : withdrawal
                }
            #endif
            let withdrawal = await AgentSessionLinkRuntimeBridge.shared.proveOverseerMessageLinkActive(
                observer: message.observerEndpoint,
                reference: message.reference,
                source: message.sourceEndpoint
            )
            guard self.sessions[session.tabID] === session, !session.isExcludedFromOverseerMessages else { return nil }
            return withdrawal
        }) { decoration in
            guard let observer = claim?.observerEndpoint,
                  self.sessions[session.tabID] === session else { return false }
            #if DEBUG
                if let readProof = self.test_agentSessionLinkLocalInputReadProof { return await readProof(decoration) }
            #endif
            return await AgentSessionLinkRuntimeBridge.shared.proveLocalInputRead(decoration, observer: observer)
        }
        // Keep the server's stable-input observation proof the last await: a withdrawal during
        // optional local-read proof must not survive through a lagging MainActor mirror. Its two
        // bounded input collections establish a coherent sample, not a cross-actor atomic send.
        // Mutations after that shared sample point linearize after the proof.
        if let attempt, attempt.isPeriodic, attempt.phase == .preparingDispatch,
           claim == nil || claim?.dispatchID.autoWakeID == attempt.wakeID
        {
            guard let owner else { return proof }
            var result = proof
            result.periodicQuiet = await provePeriodicQuietWake(session, attempt: attempt, owner: owner, claim: claim)
            return result
        }
        let provider = owner.flatMap { session.quietLedger.provider(owner: $0) } ?? .unselected
        let needsDeclarationProof = canUpgrade || claim?.routineQuietMode != nil
        let needsCatalogProof = needsDeclarationProof && provider.quietMode == .selfNoopTool
        let projection = needsCatalogProof ? claim?.observerEndpoint.flatMap { agentSessionLinkRunCatalogProjectionByEndpoint[$0] } : nil
        var supportsDeclaration = !needsCatalogProof
        if needsCatalogProof, let projection, let route = projection.routeToken {
            supportsDeclaration = await ServerNetworkManager.shared.hasCurrentReturnedTool(
                Self.selfNoopCatalogDefinition, routeToken: route, projectionRevision: projection.projectionRevision
            )
        }
        let currentProjection = needsCatalogProof ? claim?.observerEndpoint.flatMap { agentSessionLinkRunCatalogProjectionByEndpoint[$0] } : nil
        guard needsDeclarationProof, let claim, let owner,
              session.isCurrentRunAttemptForCurrentBinding(owner)
        else { return proof }
        let supportHolds = supportsDeclaration && quietModeIsCurrent(for: session, provider: provider)
            && (!needsCatalogProof || (
                currentProjection?.projectionRevision == projection?.projectionRevision
                    && currentProjection?.routeToken == projection?.routeToken
            ))
            && (claim.routineQuietMode == nil || claim.routineQuietMode == provider.quietMode)
        let qualifies = supportHolds && agentSessionLinkPromptClaimStore.isPending(claim)
        var finalized: AgentSessionLinkOutboundPromptClaim? = claim
        let mayUpgrade = session.oversight.pendingAutoWake.map {
            $0.wakeID == claim.dispatchID.autoWakeID && $0.phase == .preparingDispatch
        } == true
        if agentSessionLinkPromptClaimStore.isPending(claim),
           !qualifies && claim.routineQuietMode != nil || qualifies && claim.routineQuietMode == nil && mayUpgrade
        {
            finalized = agentSessionLinkPromptClaimOutcome(
                for: session, dispatchID: claim.dispatchID, routineQuietMode: qualifies ? provider.quietMode : nil
            ).claim
        }
        // Adding the hint cannot select different debt or membership from the reserved batch.
        // If its budget would change that receipt, keep the ordinary rendering instead.
        if finalized?.routineQuietMode != nil,
           finalized?.passive != claim.passive || finalized?.membership != claim.membership
        {
            finalized = agentSessionLinkPromptClaimOutcome(
                for: session, dispatchID: claim.dispatchID, routineQuietMode: nil
            ).claim
        }
        if var current = session.oversight.pendingAutoWake,
           current.wakeID == claim.dispatchID.autoWakeID, current.phase == .preparingDispatch,
           current.routineQuietCandidate
        {
            if needsCatalogProof {
                let definition: AgentSessionLinkReturnedDefinition
                if let catalog = projection?.returnedCatalog {
                    let matches = catalog[MCPWindowToolName.selfNoop] ?? []
                    definition = matches.isEmpty ? .absent : matches.count != 1 ? .ambiguous
                        : matches[0] == Self.selfNoopCatalogDefinition ? .exact : .different
                } else {
                    definition = .unknown
                }
                catalogDiagnosticsSink.record(.quietQualification(
                    tabID: session.tabID, reserved: claim.routineQuietMode != nil, candidate: true,
                    routingGeneration: projection?.routeToken?.routingAuthorityGeneration,
                    definition: definition, serverProof: supportsDeclaration,
                    ordinary: session.quietLedger.hasOrdinaryOccurrence(owner: owner),
                    qualified: supportHolds && finalized?.routineQuietMode != nil
                ))
            }
            current.routineQuietCandidate = false
            session.oversight.pendingAutoWake = current
        }
        if !supportHolds || claim.routineQuietMode != nil && finalized?.routineQuietMode != claim.routineQuietMode {
            session.quietLedger.noteOccurrence(owner: owner, reason: .proof)
        }
        return proof.replacingClaim(finalized)
    }

    private func provePeriodicQuietWake(
        _ session: TabSession, attempt: AgentSessionLinkAutoWakeAttempt, owner: AgentRunOwnership,
        claim: AgentSessionLinkOutboundPromptClaim?
    ) async -> AgentSessionLinkProviderInputRelease.PeriodicQuietProof? {
        guard let producer = attempt.periodicProducerDispatchID, claim?.overseerMessage == nil,
              claim?.passive?.receipt.deliveredAttentionOccurrences.isEmpty != false,
              let provider = session.quietLedger.provider(owner: owner), let mode = provider.quietMode,
              AgentSessionLinkPrompts.periodicQuietSuffix(for: provider, after: claim?.fragment) != nil
        else { return nil }
        let projection = mode == .selfNoopTool ? agentSessionLinkRunCatalogProjectionByEndpoint[attempt.observerEndpoint] : nil
        let proof = AgentSessionLinkProviderInputRelease.PeriodicQuietProof(
            wakeID: attempt.wakeID, owner: owner, producer: producer, provider: provider, endpoint: attempt.observerEndpoint,
            catalogIsCurrent: { [weak self, endpoint = attempt.observerEndpoint, route = projection?.routeToken, revision = projection?.projectionRevision] in
                guard let route, let current = self?.agentSessionLinkRunCatalogProjectionByEndpoint[endpoint] else { return false }
                return current.routeToken == route && current.projectionRevision == revision
            }
        )
        guard periodicQuietProofIsCurrent(proof, for: session, attempt: attempt) else { return nil }
        if mode == .selfNoopTool {
            guard let route = projection?.routeToken, let revision = projection?.projectionRevision,
                  await ServerNetworkManager.shared.hasCurrentReturnedTool(Self.selfNoopCatalogDefinition, routeToken: route, projectionRevision: revision)
            else { return nil }
        }
        guard
            !Task.isCancelled, let current = session.oversight.pendingAutoWake,
            current.wakeID == attempt.wakeID, current.phase == .preparingDispatch,
            periodicQuietProofIsCurrent(proof, for: session, attempt: current)
        else { return nil }
        return proof
    }

    private func periodicQuietProofIsCurrent(
        _ proof: AgentSessionLinkProviderInputRelease.PeriodicQuietProof, for session: TabSession,
        attempt: AgentSessionLinkAutoWakeAttempt
    ) -> Bool {
        sessions[session.tabID] === session
            && attempt.wakeID == proof.wakeID
            && attempt.observerEndpoint == proof.endpoint
            && attempt.periodicProducerDispatchID == proof.producer
            && session.isCurrentRunAttemptForCurrentBinding(proof.owner)
            && session.quietLedger.canStartRoutineWake(owner: proof.owner, sourceRevision: session.sourceItemsRevision)
            && !session.hasOwnPendingQuietInteraction
            && (proof.provider.quietMode == .exactZeroToolToken || proof.catalogIsCurrent())
            && quietModeIsCurrent(for: session, provider: proof.provider)
    }

    func agentSessionLinkHandoffProviderInput(
        for session: TabSession, dispatchID: AgentSessionLinkPromptDispatchID,
        claim: AgentSessionLinkOutboundPromptClaim?, proof: AgentSessionLinkProviderInputRelease.Proof
    ) -> AgentSessionLinkProviderInputRelease.ReleasedDispatchContext {
        guard commands.isAvailable() else {
            return AgentSessionLinkProviderInputRelease.handoff(original: claim, proof: proof, current: { .nothingOwed }, isPending: { _ in false }, consume: { _ in false })
        }
        if claim?.managedMetadataRequirements.isEmpty == false {
            AgentSessionLinkRuntimeBridge.shared.reconcileManagedMetadataAuthority()
        }
        let preparedClaim = proof.claim.flatMap { prepared in
            prepared.dispatchID == claim?.dispatchID && prepared.epochToken == claim?.epochToken
                && prepared.observerEndpoint == claim?.observerEndpoint ? prepared : nil
        }
        let finalized = preparedClaim ?? claim
        let provenMode = preparedClaim?.routineQuietMode
        let released = AgentSessionLinkProviderInputRelease.handoff(
            original: finalized, proof: proof,
            allowsOverseerMessages: sessions[session.tabID] === session && !session.isExcludedFromOverseerMessages,
            isOverseerMessageStillAuthorized: { message in
                session.oversight.overseerMessageOwners[message.occurrence] == nil
                    && self.overseerMessageLinkStillAuthorized(message, for: session)
            },
            wakeClaimSupportsAdmission: { candidate in
                self.agentSessionLinkWakeClaimSupportsAdmission(candidate, for: session)
            },
            current: { self.agentSessionLinkPromptClaimOutcome(for: session, dispatchID: dispatchID, routineQuietMode: provenMode) },
            isPending: { self.agentSessionLinkPromptClaimStore.isPending($0) },
            consume: { decoration in
                guard let observer = claim?.observerEndpoint, self.sessions[session.tabID] === session else { return false }
                return AgentSessionLinkRuntimeBridge.shared.consumeLocalInputHandoff(decoration, observer: observer)
            }
        )
        if !released.mustAbortDispatch, let message = released.claim?.overseerMessage {
            session.oversight.overseerMessageOwners[message.occurrence] = dispatchID
        }
        agentSessionLinkReconcileReleasedWakeMessages(for: session, dispatchID: dispatchID, finalized: finalized, released: released)
        // Callers retain their transport fences around proof. Synchronous handoff may only
        // remove qualification, including qualification first gained by this proof.
        if finalized?.routineQuietMode != nil, released.claim?.routineQuietMode != finalized?.routineQuietMode,
           let owner = session.activeRunOwnership, session.isCurrentRunAttemptForCurrentBinding(owner)
        {
            session.quietLedger.noteOccurrence(owner: owner, reason: .handoff)
        }
        if let attempt = session.oversight.pendingAutoWake, attempt.isPeriodic,
           attempt.phase == .dispatching, attempt.periodicProducerDispatchID == dispatchID
        {
            if let periodicProof = proof.periodicQuiet,
               periodicQuietProofIsCurrent(periodicProof, for: session, attempt: attempt),
               let decorated = released.appendingPeriodicQuietInstruction(for: periodicProof.provider)
            {
                session.quietLedger.recordPhysicalDispatch(
                    owner: periodicProof.owner, wakeID: attempt.wakeID, routineQuietMode: periodicProof.provider.quietMode,
                    alreadyAcquired: false, sourceRevision: session.sourceItemsRevision
                )
                // Periodic acceptance never emits the lane-update provenance marker.
                session.quietLedger.retireUnmaterializedWake(attempt.wakeID)
                return decorated
            }
            session.noteAcceptedTaskInput()
        }
        return released
    }

    /// Shared physical boundary used by native Codex (including fallback/auth replay), Claude,
    /// ACP and headless callers. Keep switch proof before the existing wake acquisition.
    @discardableResult
    func agentSessionLinkAcquirePhysicalDispatch(for session: TabSession, dispatchID: AgentSessionLinkPromptDispatchID) -> Bool {
        guard commands.isAvailable() else { return !Self.dispatchRequiresLaneBatch(session, dispatchID) }
        return providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: dispatchID)
            && agentSessionLinkAcquireAutoWakePhysicalDispatch(for: session, dispatchID: dispatchID)
    }

    /// A rejected RPC did not pay its receipt. Retry the released baseline only, never a new
    /// claim or optional Read decoration. The caller settles exactly the returned claim.
    func agentSessionLinkRetryPendingBaseline(
        for session: TabSession, dispatchID: AgentSessionLinkPromptDispatchID,
        claim: AgentSessionLinkOutboundPromptClaim, proof: AgentSessionLinkProviderInputRelease.Proof?
    ) throws -> AgentSessionLinkOutboundPromptClaim? {
        var retainsMessage = false
        defer {
            // A veto or a stripped retry cannot pay the first attempt's pending receipt.
            if !retainsMessage, claim.overseerMessage != nil {
                session.oversight.releaseOverseerMessages(for: dispatchID)
            }
        }
        if !claim.managedMetadataRequirements.isEmpty {
            AgentSessionLinkRuntimeBridge.shared.reconcileManagedMetadataAuthority()
        }
        guard commands.isAvailable(), sessions[session.tabID] === session,
              agentSessionLinkEffectiveDispatchID(for: session, dispatchID: dispatchID) == claim.dispatchID
        else { throw CancellationError() }
        let context = agentSessionLinkPromptContext(for: session)
        let current = context.map { agentSessionLinkPromptClaimStore.canRetryPendingClaim(claim, context: $0) } ?? false
        // Only an already acquired periodic turn has independent input after losing its lane batch.
        var requiresLaneBatch = claim.dispatchID.isAutoWakeFamily
        if let attempt = session.oversight.pendingAutoWake, attempt.isPeriodic, attempt.wakeID == claim.dispatchID.autoWakeID {
            guard attempt.phase == .dispatching, attempt.periodicProducerDispatchID == dispatchID,
                  attempt.observerEndpoint == claim.observerEndpoint,
                  agentSessionLinkPeriodicWakeIsEligible(
                      session, endpoint: attempt.observerEndpoint, ignoresAutomaticWakePause: true
                  )
            else { throw CancellationError() }
            requiresLaneBatch = false
        }
        let released = handoffLinkBaseline(
            for: session, claim: claim.baselineOnly, proof: proof, isCurrent: current,
            requiresLaneBatch: requiresLaneBatch, accepted: false, retrying: dispatchID
        )
        guard !released.mustAbortDispatch else { throw CancellationError() }
        retainsMessage = released.claim?.overseerMessage != nil
        return released.claim
    }

    /// Auth recovery has already paid its receipt. Preserve those immutable bytes rather than
    /// claiming a new batch, while still requiring current exact Manage at the final handoff.
    func agentSessionLinkHandoffAcceptedReplay(
        for session: TabSession, claim: AgentSessionLinkOutboundPromptClaim?,
        proof: AgentSessionLinkProviderInputRelease.Proof?, requiresLaneBatch: Bool
    ) -> AgentSessionLinkProviderInputRelease.ReleasedDispatchContext {
        if claim?.managedMetadataRequirements.isEmpty == false {
            AgentSessionLinkRuntimeBridge.shared.reconcileManagedMetadataAuthority()
        }
        if claim?.routineQuietMode == .exactZeroToolToken {
            session.noteAcceptedTaskInput()
        }
        let isCurrent = claim.map {
            agentSessionLinkCanReuseAcceptedPromptClaim($0, for: session, dispatchID: $0.dispatchID)
        } ?? false
        return handoffLinkBaseline(
            for: session, claim: claim, proof: proof, isCurrent: isCurrent,
            requiresLaneBatch: requiresLaneBatch, accepted: true
        )
    }

    private func handoffLinkBaseline(
        for session: TabSession, claim: AgentSessionLinkOutboundPromptClaim?,
        proof: AgentSessionLinkProviderInputRelease.Proof?, isCurrent: Bool,
        requiresLaneBatch: Bool, accepted: Bool, retrying dispatchID: AgentSessionLinkPromptDispatchID? = nil
    ) -> AgentSessionLinkProviderInputRelease.ReleasedDispatchContext {
        let allowsOverseerMessages = sessions[session.tabID] === session && !session.isExcludedFromOverseerMessages
        return AgentSessionLinkProviderInputRelease.handoffAcceptedReplay(
            claim, proof: proof, isCurrent: isCurrent, requiresLaneBatch: requiresLaneBatch,
            allowsOverseerMessages: allowsOverseerMessages,
            isOverseerMessageStillAuthorized: { message in
                guard self.overseerMessageLinkStillAuthorized(message, for: session) else { return false }
                // An accepted replay has already removed this occurrence from the queue.
                if accepted { return true }
                guard let dispatchID, session.oversight.overseerMessageOwners[message.occurrence] == dispatchID else { return false }
                return self.agentSessionLinkCurrentPassiveSnapshot(for: message.observerEndpoint)?
                    .overseerMessages.contains { $0.occurrence == message.occurrence && $0.sourceEndpoint == message.sourceEndpoint } == true
            },
            wakeClaimSupportsAdmission: { candidate in
                self.agentSessionLinkWakeClaimSupportsAdmission(
                    candidate,
                    for: session,
                    isAcceptedReplay: accepted,
                    overseerMessageWasStripped: claim?.overseerMessage != nil && candidate.overseerMessage == nil
                )
            }
        )
    }

    private func overseerMessageLinkStillAuthorized(
        _ message: AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent,
        for session: TabSession
    ) -> Bool {
        guard commands.isAvailable(), !AgentSessionLinkRuntimeBridge.shared.isFrozenForTermination,
              sessions[session.tabID] === session,
              !session.isExcludedFromOverseerMessages,
              let context = agentSessionLinkPromptContext(for: session),
              context.epoch.allowsSupplement,
              context.epoch.endpoint == message.observerEndpoint
        else {
            return false
        }
        return context.inventory.items.contains {
            $0.targetSessionID == message.sourceEndpoint.sessionID && $0.reference == message.reference
        }
    }

    func requiredOverseerMessageOccurrence(
        for session: TabSession,
        autoWakeID: UUID?
    ) -> AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? {
        guard let autoWakeID,
              let attempt = session.oversight.pendingAutoWake,
              attempt.wakeID == autoWakeID
        else { return nil }
        return attempt.requiredOverseerMessageOccurrence
    }

    /// Actual bounded rendered size of the next eligible pending overseer message for `session`,
    /// or `0` when none is pending or Computer Use excludes messages. Shares selection with
    /// `AgentSessionLinkPrompts.rendered(_:)`.
    func pendingOverseerMessageRenderedBytes(
        for session: TabSession,
        requiredOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? = nil
    ) -> Int {
        guard !session.isExcludedFromOverseerMessages,
              let context = agentSessionLinkPromptContext(for: session),
              let passive = context.passiveNotices,
              passive.isEnabled, passive.isDeliverable,
              let selected = AgentSessionLinkPrompts.selectedOverseerMessage(
                  in: passive,
                  requiredOccurrence: requiredOccurrence
              )
        else { return 0 }
        return min(
            AgentSessionLinkPrompts.overseerMessageBlock(selected).utf8.count,
            AgentSessionLinkPrompts.maximumOverseerMessageRenderedBytes
        )
    }

    /// Acknowledges one accepted dispatch. Idempotent and safe with `nil`.
    ///
    /// The two components settle with their own owners and neither can block the other. Membership
    /// goes to the claim store, which refuses a claim minted in a superseded epoch. The passive
    /// receipt goes to the bridge-owned queue, which is deliberately *not* epoch-token gated: the
    /// provider physically accepted that batch, and the queue's own epoch/revision fencing is what
    /// decides whether it still applies. Gating it on the store's token instead would re-deliver a
    /// batch the model already holds whenever a provider or eligibility flip raced the acceptance.
    ///
    /// Ordering is load-bearing for an accepted auto-wake: the wake's visible provenance row is
    /// recorded *before* the receipt is applied, so the queue republication the receipt triggers
    /// already sees the settled attempt rather than a still-pending one.
    func acceptAgentSessionLinkDispatch(
        session: TabSession,
        context: AgentSessionLinkDispatchContext?,
        claim: AgentSessionLinkOutboundPromptClaim?
    ) {
        guard commands.isAvailable() else { return }
        providerSwitchRecordPhysicalAcceptance(session: session, context: context)
        guard context?.isPeriodic == true else {
            acceptAgentSessionLinkPromptClaim(claim, markerPlacement: context?.markerPlacement)
            return
        }
        if let attempt = session.oversight.pendingAutoWake,
           attempt.isPeriodic, attempt.wakeID == context?.dispatchID.autoWakeID
        {
            attempt.task?.cancel()
            session.oversight.pendingAutoWake = nil
            if sessions[session.tabID] === session,
               agentSessionLinkObserverEndpoint(tabID: session.tabID) == attempt.observerEndpoint
            {
                agentSessionLinkClearWaitingOnAfterAcceptedTurn(session)
            }
            session.noteMonitorObservationInputsChanged()
        }
        acceptAgentSessionLinkReceipt(claim)
        agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
    }

    /// Settle the captured claim without touching the session now occupying the tab.
    func acceptAgentSessionLinkReceipt(_ claim: AgentSessionLinkOutboundPromptClaim?) {
        guard commands.isAvailable(), let claim else { return }
        agentSessionLinkPromptClaimStore.accept(claim)
        if let passive = claim.passive {
            AgentSessionLinkRuntimeBridge.shared.applyPassiveMonitorNoticeReceipt(
                passive.receipt, observerEndpoint: passive.observerEndpoint
            )
        }
    }

    func acceptAgentSessionLinkPromptClaim(_ claim: AgentSessionLinkOutboundPromptClaim?, markerPlacement: AgentSessionLinkHostMarkerPlacement? = nil) {
        guard commands.isAvailable() else { return }
        guard let claim else { return }
        agentSessionLinkPromptClaimStore.accept(claim)
        guard let passive = claim.passive else { return }
        agentSessionLinkRecordAcceptedAutoWake(claim, markerPlacement: markerPlacement)
        AgentSessionLinkRuntimeBridge.shared.applyPassiveMonitorNoticeReceipt(
            passive.receipt,
            observerEndpoint: passive.observerEndpoint
        )
    }

    /// Releases the claim of a definitively terminal logical dispatch. Idempotent and safe with
    /// `nil`.
    ///
    /// This is *not* an acknowledgement: the supplement stays owed to the next dispatch. Use it only
    /// when the dispatch will never be retried under the same logical ID, so its rendered fragment
    /// is not retained until some unrelated dispatch happens to be accepted.
    ///
    /// A passive batch the claim carried stays queued for exactly the same reason: an abandoned or
    /// ambiguous pre-acceptance outcome acknowledges nothing at all.
    func abandonAgentSessionLinkPromptClaim(_ claim: AgentSessionLinkOutboundPromptClaim?) {
        guard let claim else { return }
        agentSessionLinkPromptClaimStore.abandon(claim)
    }
}
