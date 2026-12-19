import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

private struct AgentSessionLaneBindingLocation: Hashable {
    let workspaceID: UUID
    let tabID: UUID
}

private struct AgentSessionLaneBindingCensus {
    #if DEBUG
        @MainActor static var observer: ((Set<UUID>, Int) -> Void)?
    #endif
    var locations: Set<AgentSessionLaneBindingLocation> = []
    var projectionOwners: [AgentSessionLaneBindingLocation: Set<Int>] = [:]
    var activeOwners: [AgentSessionLaneBindingLocation: Set<Int>] = [:]
    var ephemeralLocations: Set<AgentSessionLaneBindingLocation> = []
    var duplicateWithinWindow = false

    mutating func record(
        location: AgentSessionLaneBindingLocation, windowID: Int, duplicate: Bool, ephemeral: Bool, active: Bool
    ) {
        duplicateWithinWindow = duplicateWithinWindow || duplicate
        locations.insert(location)
        projectionOwners[location, default: []].insert(windowID)
        if ephemeral { ephemeralLocations.insert(location) }
        if active { activeOwners[location, default: []].insert(windowID) }
    }

    var count: Int {
        // Inactive durable projections reload from disk; ephemeral projections cannot.
        // Distinct locations, multiple active owners and duplicate rows fail closed.
        let total = locations.reduce(0) { count, location in
            let owners = ephemeralLocations.contains(location)
                ? projectionOwners[location]?.count ?? 0
                : activeOwners[location]?.count ?? 0
            return count + max(owners, 1)
        }
        return duplicateWithinWindow ? max(total, 2) : total
    }
}

extension AppAgentSessionLinkHost {
    func agentSessionLinkWasCreatedBy(sessionID: UUID, creatorSessionID: UUID) -> Bool {
        guard !isTerminating else { return false }
        if case let .unique(writer) = agentRuntimeStore.resolveWriter(sessionID: sessionID),
           writer.session.createdByOverseerSessionID == creatorSessionID
        {
            return true
        }
        return allWindows.contains { window in
            !window.isClosing && window.agentModeViewModel.agentSessionLinkWasCreatedBy(
                sessionID: sessionID, creatorSessionID: creatorSessionID
            )
        }
    }

    func agentSessionLinkHasActiveChildSessions(parentSessionID: UUID) -> Bool {
        guard !isTerminating else { return true }
        return AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
            of: parentSessionID, in: agentSessionLinkLiveChildRetirementRecords()
        )
    }

    private func agentSessionLinkLiveChildRetirementRecords() -> [AgentSessionLaneChildRetirementRecord] {
        let runtimeRecords = agentRuntimeStore.retainedExecutionHosts.flatMap {
            AgentSessionLaneRetirement.liveChildRecords(in: $0.scope)
        }
        let localRecords = allWindows.filter {
            !$0.isClosing && $0.agentModeViewModel.runtimeHost.route.identity.kind != .independent
        }.flatMap {
            $0.agentModeViewModel.agentSessionLinkChildRetirementRecords()
        }
        return runtimeRecords + localRecords
    }

    func agentSessionLinkHasPersistedActiveChildSessions(parentSessionID: UUID) async -> Bool {
        do {
            let records = try await agentSessionLinkPersistedChildRetirementRecords()
            return isTerminating || AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
                of: parentSessionID, in: agentSessionLinkMergedChildRetirementRecords(persisted: records)
            )
        } catch { return true }
    }

    /// A hydrated session's live quiescence is newer than its unflushed disk header, so hydrated
    /// records may shadow persisted or index rows for the same session ID under coherent lineage;
    /// index and unhydrated records can only add evidence.
    /// `AgentSessionLaneChildRetirementRecord.merging` owns the per-session verdict, including
    /// ambiguous-lineage fail-closed handling.
    private func agentSessionLinkMergedChildRetirementRecords(
        persisted: [AgentSessionLaneChildRetirementRecord]
    ) -> [AgentSessionLaneChildRetirementRecord] {
        AgentSessionLaneChildRetirementRecord.merge(live: agentSessionLinkLiveChildRetirementRecords(), persisted: persisted)
    }

    private func agentSessionLinkPersistedChildRetirementRecords() async throws -> [AgentSessionLaneChildRetirementRecord] {
        var visited: Set<UUID> = []
        var records: [AgentSessionLaneChildRetirementRecord] = []
        for window in allWindows where !window.isClosing {
            for workspace in window.workspaceManager.workspaces where visited.insert(workspace.id).inserted {
                try await records.append(contentsOf: AgentSessionDataService.shared.persistedChildRetirementRecords(
                    workspace: workspace
                ))
            }
        }
        return records
    }

    func agentSessionLinkBindingCount(sessionID: UUID) -> Int {
        agentSessionLinkBindingCounts(sessionIDs: [sessionID]).counts[sessionID, default: 0]
    }

    /// Counts every requested session in one physical-window walk. The visit count supports
    /// deterministic scaling tests; it does not include closed windows.
    func agentSessionLinkBindingCounts(sessionIDs: Set<UUID>) -> (counts: [UUID: Int], tabVisits: Int) {
        guard !isTerminating, !sessionIDs.isEmpty else { return ([:], 0) }
        var bindings: [UUID: AgentSessionLaneBindingCensus] = [:]
        var tabVisits = 0
        for window in allWindows where !window.isClosing {
            var seenInWindow: [UUID: Set<AgentSessionLaneBindingLocation>] = [:]
            for workspace in window.workspaceManager.workspaces {
                for tab in workspace.composeTabs {
                    tabVisits += 1
                    guard let sessionID = tab.activeAgentSessionID, sessionIDs.contains(sessionID) else { continue }
                    let location = AgentSessionLaneBindingLocation(workspaceID: workspace.id, tabID: tab.id)
                    let duplicate = !seenInWindow[sessionID, default: []].insert(location).inserted
                    bindings[sessionID, default: AgentSessionLaneBindingCensus()].record(
                        location: location, windowID: window.windowID, duplicate: duplicate,
                        ephemeral: workspace.isEphemeral,
                        active: window.workspaceManager.activeWorkspaceID == workspace.id
                    )
                }
            }
        }
        #if DEBUG
            AgentSessionLaneBindingCensus.observer?(sessionIDs, tabVisits)
        #endif
        return (bindings.mapValues(\.count), tabVisits)
    }

    #if DEBUG
        func test_setBindingCensusObserver(_ observer: ((Set<UUID>, Int) -> Void)?) {
            AgentSessionLaneBindingCensus.observer = observer
        }
    #endif

    private func canonicalLaneRetirement(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionLaneRetirement? {
        independentLinkRuntime(for: endpoint).flatMap { runtime in
            AgentSessionLaneRetirement(
                runtime: runtime, endpoint: endpoint,
                reservePresentation: { [workspaceActivityCoordinator] tabIDs in
                    workspaceActivityCoordinator.fenceLaneRetirementPresentation(workspaceID: endpoint.workspaceID, tabIDs: tabIDs)
                },
                editorsMatch: { [workspaceActivityCoordinator] tabs in
                    workspaceActivityCoordinator.archiveTabsMatchPublishedEdits(workspaceID: endpoint.workspaceID, tabs: tabs)
                }
            )
        }
    }

    func agentSessionLinkRetirementBindingIsUnique(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        if canonicalLaneRetirement(for: endpoint) != nil { return true }
        #if DEBUG
            return agentSessionLinkBindingCount(sessionID: endpoint.sessionID) == 1
        #else
            return false
        #endif
    }

    func agentSessionLinkHasBlockingLiveLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        if canonicalLaneRetirement(for: endpoint) != nil {
            return AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
                of: endpoint.sessionID, in: agentRuntimeStore.liveLaneChildRetirementRecords()
            )
        }
        #if DEBUG
            return agentSessionLinkHasActiveChildSessions(parentSessionID: endpoint.sessionID)
        #else
            return true
        #endif
    }

    func agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) async -> Bool {
        if let retirement = canonicalLaneRetirement(for: endpoint) {
            return await retirement.hasBlockingPersistedDescendant(live: agentRuntimeStore.liveLaneChildRetirementRecords)
        }
        #if DEBUG
            return await agentSessionLinkHasPersistedActiveChildSessions(parentSessionID: endpoint.sessionID)
        #else
            return true
        #endif
    }

    func agentSessionLinkClaimLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity) -> UUID? {
        if let retirement = canonicalLaneRetirement(for: endpoint) {
            guard retirement.isReady, !workspaceActivityCoordinator.hasPresentedComposeTab(
                workspaceID: endpoint.workspaceID, tabIDs: [endpoint.tabID]
            ) else { return nil }
            return workspaceActivityCoordinator.claimLaneRetirement(workspaceID: endpoint.workspaceID)
        }
        #if DEBUG
            guard !isTerminating,
                  let window = window(withID: endpoint.windowID),
                  !window.isClosing,
                  window.workspaceManager.activeWorkspace?.id == endpoint.workspaceID,
                  window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint
            else { return nil }
            return workspaceActivityCoordinator.claimLaneRetirement(workspaceID: endpoint.workspaceID)
        #else
            return nil
        #endif
    }

    func agentSessionLinkReleaseLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity, claimID: UUID) {
        workspaceActivityCoordinator.releaseLaneRetirement(workspaceID: endpoint.workspaceID, claimID: claimID)
    }

    /// Capture an existing workspace authority by its runtime route. A retained saved/child
    /// host owns a single carrier and cannot become a general destination for future lanes.
    func canonicalLaneHost(routeID: Int, workspaceID: UUID) -> AgentSessionRuntimeHost? {
        guard !isTerminating else { return nil }
        let hosts = agentRuntimeStore.retainedExecutionHosts.filter { host in
            guard host.routeID == routeID, let activation = host.workspaceActivation,
                  activation.key.owner.workspaceID == workspaceID, activation.retainedCarrierSessionID == nil,
                  activation.workspaceLease?.snapshot.document.metadata.isEphemeral == false,
                  activation.owns(scope: host.scope, route: host.route), !host.scope.isRetiring
            else { return false }
            return true
        }
        return hosts.count == 1 ? hosts.first : nil
    }

    func agentSessionLinkCreateLane(
        destinationWindowID: Int,
        workspaceID: UUID,
        creatorSessionID: UUID,
        sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition?,
        authorizesPublication: @escaping @MainActor () async -> Bool
    ) async throws -> AgentSessionLaneHostCreationOutcome {
        guard !isTerminating else { throw AgentSessionLaneHostUnavailable.unavailable }
        if let host = canonicalLaneHost(routeID: destinationWindowID, workspaceID: workspaceID) {
            return try await host.createManagedLane(
                workspaceID: workspaceID, creatorSessionID: creatorSessionID, sessionName: sessionName,
                selection: selection, workflow: workflow, authorizesPublication: authorizesPublication
            )
        }
        // Named destinations may still come from the compatibility window list. Capture that
        // workspace's host once; model transactions need only the retained activation after this.
        guard let window = window(withID: destinationWindowID), !window.isClosing,
              window.workspaceManager.activeWorkspaceID == workspaceID,
              let workspace = window.workspaceManager.activeWorkspace, workspace.id == workspaceID
        else { throw AgentSessionLaneDestinationFailure.destinationChanged }
        let host = window.agentModeViewModel.runtimeHost
        if !workspace.isEphemeral, host.workspaceActivation != nil {
            return try await host.createManagedLane(
                workspaceID: workspaceID, creatorSessionID: creatorSessionID, sessionName: sessionName,
                selection: selection, workflow: workflow, authorizesPublication: authorizesPublication
            )
        }
        // Only workspaces explicitly owned by the local store can use this route. An
        // unavailable runtime activation never grants a second writer for a canonical workspace.
        guard await authorizesPublication(), !window.isClosing,
              window.workspaceManager.ownsLocalPersistence(forActiveWorkspace: workspaceID)
        else { throw AgentSessionLaneDestinationFailure.destinationChanged }
        return try await agentSessionLinkCreateLane(
            destinationWindowID: destinationWindowID, workspaceID: workspaceID, creatorSessionID: creatorSessionID,
            sessionName: sessionName, selection: selection, workflow: workflow
        )
    }

    /// Route only to a registered, non-closing window whose requested workspace is already active.
    /// No window focus or workspace switch is performed on the overseer's behalf.
    func agentSessionLinkCreateLane(
        destinationWindowID: Int,
        workspaceID: UUID,
        creatorSessionID: UUID,
        sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition? = nil
    ) async throws -> AgentSessionLaneHostCreationOutcome {
        guard !isTerminating,
              let window = window(withID: destinationWindowID),
              !window.isClosing,
              window.workspaceManager.activeWorkspaceID == workspaceID,
              window.workspaceManager.activeWorkspace?.id == workspaceID
        else {
            throw AgentSessionLaneDestinationFailure.destinationChanged
        }
        let outcome = try await window.agentModeViewModel.mcpCreateOversightLane(
            creatorSessionID: creatorSessionID,
            sessionName: sessionName,
            selection: selection, workflow: workflow,
            expectedWorkspaceID: workspaceID
        )
        switch outcome {
        case let .created(sessionID, tabID, bindingToken):
            return .created(sessionID: sessionID, tabID: tabID, bindingToken: bindingToken)
        case let .creationIncomplete(sessionID, tabID):
            return .creationIncomplete(sessionID: sessionID, tabID: tabID)
        }
    }

    func agentSessionLinkRetireLane(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        commit: Bool,
        isStillRetirable: @escaping @MainActor () -> Bool
    ) async -> Bool {
        if let retirement = canonicalLaneRetirement(for: endpoint) {
            guard workspaceActivityCoordinator.hasLaneRetirementClaim(workspaceID: endpoint.workspaceID) else { return false }
            return await retirement.run(
                commit: commit, live: agentRuntimeStore.liveLaneChildRetirementRecords, isStillRetirable: isStillRetirable,
                didArchive: { canonical, archived, revision in
                    for window in allWindows where !window.isClosing {
                        window.workspaceManager.projectCommittedLaneArchive(canonical: canonical, archived: archived, revision: revision)
                    }
                }, retireDedicatedHost: { host, sessionID in
                    _ = startSavedHostRetirement(host, sessionID: sessionID, destructive: false, committedLaneArchive: true)
                }
            )
        }
        guard !isTerminating,
              let window = window(withID: endpoint.windowID),
              !window.isClosing,
              window.workspaceManager.activeWorkspaceID == endpoint.workspaceID,
              window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint
        else { return false }
        let persisted: [AgentSessionLaneChildRetirementRecord]
        do { persisted = try await agentSessionLinkPersistedChildRetirementRecords() }
        catch { return false }
        let descendants = AgentSessionLaneChildRetirementRecord.descendantIDs(
            of: endpoint.sessionID, in: agentSessionLinkMergedChildRetirementRecords(persisted: persisted)
        )
        let subtreeIsRetirable: @MainActor () -> Bool = { [weak self, weak window] in
            guard let self, let window, !self.isTerminating, !window.isClosing, isStillRetirable() else { return false }
            let records = agentSessionLinkMergedChildRetirementRecords(persisted: persisted)
            guard !AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(of: endpoint.sessionID, in: records),
                  AgentSessionLaneChildRetirementRecord.descendantIDs(of: endpoint.sessionID, in: records) == descendants
            else { return false }
            // Cascade removal owns only this window's bindings. Other active owners must keep their tabs.
            let bindingCounts = agentSessionLinkBindingCounts(sessionIDs: descendants).counts
            for peer in allWindows where !peer.isClosing {
                for workspace in peer.workspaceManager.workspaces {
                    for tab in workspace.composeTabs {
                        guard let sessionID = tab.activeAgentSessionID, descendants.contains(sessionID) else { continue }
                        guard workspace.id == endpoint.workspaceID,
                              bindingCounts[sessionID, default: 0] == 1,
                              peer === window || (!workspace.isEphemeral && peer.workspaceManager.activeWorkspaceID != workspace.id)
                        else { return false }
                    }
                }
            }
            return true
        }
        var removedTabIDs: Set<UUID> = []
        let retired = await window.agentModeViewModel.agentSessionLinkRetireLane(
            endpoint: endpoint,
            commit: commit,
            isStillRetirable: subtreeIsRetirable,
            descendantSessionIDs: descendants,
            didStash: { removedTabIDs = $0 }
        )
        guard retired else { return false }
        guard commit else { return true }
        guard let workspace = window.workspaceManager.activeWorkspace,
              workspace.stashedTabs.contains(where: { $0.tab.id == endpoint.tabID })
        else { return false }
        let stashedSubtree = workspace.stashedTabs.filter { removedTabIDs.contains($0.tab.id) }

        // The bridge holds the workspace activation claim. Reconcile the whole stashed subtree
        // before a peer can activate its old projection.
        for peer in allWindows where peer !== window && !peer.isClosing {
            let manager = peer.workspaceManager
            var projected = manager.workspaces
            var changed = false
            for index in projected.indices where projected[index].id == endpoint.workspaceID
                && manager.activeWorkspaceID != endpoint.workspaceID
            {
                for stashed in stashedSubtree {
                    guard let tabIndex = projected[index].composeTabs.firstIndex(where: {
                        $0.id == stashed.tab.id && $0.activeAgentSessionID == stashed.tab.activeAgentSessionID
                    }) else { continue }
                    projected[index].composeTabs.remove(at: tabIndex)
                    if let stashedIndex = projected[index].stashedTabs.firstIndex(where: {
                        $0.tab.id == stashed.tab.id
                    }) {
                        projected[index].stashedTabs[stashedIndex] = stashed
                    } else {
                        projected[index].stashedTabs.append(stashed)
                    }
                    if projected[index].activeComposeTabID == stashed.tab.id {
                        projected[index].activeComposeTabID = projected[index].composeTabs.first?.id
                    }
                    changed = true
                }
            }
            if changed { manager.workspaces = projected }
        }
        return true
    }

    func agentSessionLinkRetirementReadiness(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        if let retirement = canonicalLaneRetirement(for: endpoint) { return retirement.isReady }
        #if DEBUG
            guard !isTerminating,
                  let window = window(withID: endpoint.windowID),
                  !window.isClosing
            else { return false }
            return window.agentModeViewModel.agentSessionLinkRetirementReadiness(endpoint: endpoint)
        #else
            return false
        #endif
    }

    func agentSessionLinkLaneProvenance(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> UUID? {
        if let runtime = independentLinkRuntime(for: endpoint) {
            return runtime.sessions[endpoint.tabID]?.createdByOverseerSessionID
        }
        #if DEBUG
            guard !isTerminating,
                  let window = window(withID: endpoint.windowID),
                  !window.isClosing
            else { return nil }
            return window.agentModeViewModel.agentSessionLinkLaneProvenance(for: endpoint)
        #else
            return nil
        #endif
    }

    func agentSessionLinkLaneCreatorLabel(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> String? {
        guard !isTerminating,
              let window = window(withID: endpoint.windowID),
              !window.isClosing
        else { return nil }
        return window.agentModeViewModel.agentSessionLinkLaneCreatorLabel(for: endpoint)
    }
}
