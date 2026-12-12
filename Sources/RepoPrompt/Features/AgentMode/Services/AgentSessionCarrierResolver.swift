import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// One synchronous view of presented identities and every physical claim touching them. This is
/// request-local evidence, never a cache or authority retained across an await or mutation.
@MainActor
enum AgentSessionCarrierResolver {
    /// Evidence for projecting an already acknowledged workspace group-order edit. Only the exact
    /// before/after rank may differ; every other carrier and placement conflict remains visible.
    struct AcknowledgedGroupOrder {
        let workspaceID: UUID
        let tabID: UUID
        let group: String
        let before: Int?
        let after: Int?
    }

    struct Observation {
        let window: WindowState
        let workspaceID: UUID
        let workspaceName: String
        let sessionID: UUID
        let tab: ComposeTabState
        let stashedTabID: UUID?
        let entry: AgentSessionIndexEntry?
        let hasCurrentMetadataOwner: Bool
    }

    struct MetadataObservation {
        let window: WindowState
        let workspaceID: UUID
        let entry: AgentSessionIndexEntry
    }

    @MainActor
    struct RuntimeOwner {
        let location: Observation
        let writer: AgentSessionRuntimeStore.Writer
        var session: AgentTabSession {
            writer.session
        }

        var binding: AgentSessionRestorationBindingToken {
            writer.restoration
        }

        func matches(_ other: Self) -> Bool {
            writer.isCurrent && other.writer.isCurrent
                && location.window === other.location.window && session === other.session
                && location.workspaceID == other.location.workspaceID
                && location.tab.id == other.location.tab.id && binding == other.binding
        }
    }

    enum RuntimeWriterRejection: Equatable {
        case unavailable(AgentSessionRuntimeStore.Unavailable)
        case conflicting
    }

    struct Snapshot {
        var rows: [Observation] = []
        var ambiguousSessionIDs: Set<UUID> = []
        var contradictoryCarrierSessionIDs: Set<UUID> = []
        var placementConflictSessionIDs: Set<UUID> = []
        var metadata: [UUID: [MetadataObservation]] = [:]
        var uniqueLocations: [UUID: Observation] = [:]
        /// Equal replicas are readable, but no synchronous canonical write owner is established.
        var replicatedSessionIDs: Set<UUID> = []
        /// One exact bound payload owner; agreeing presentation replicas remain replicated.
        var uniqueRuntimeOwners: [UUID: RuntimeOwner] = [:]
        /// Live claims rejected by the writer authority are not absence. A cold-mutation fallback
        /// must not use a readable metadata location to route around these refusals.
        var runtimeWriterRejections: [UUID: RuntimeWriterRejection] = [:]
        /// Liveness states from the same per-window binding census that proved `uniqueRuntimeOwners`,
        /// so a caller needing both never builds a second census in the same synchronous read.
        var runtimeStatesByWindow: [ObjectIdentifier: [UUID: AgentModeViewModel.AuthoritativeLiveSessionState]] = [:]
        var claimedWorkspaceIDs: [UUID: Set<UUID>] = [:]
        var sessionIDs: Set<UUID> = []
        var bindingClaimDescriptions: [UUID: Set<String>] = [:]
        fileprivate var fences: [WindowFence] = []

        /// Agreement across windows is useful evidence for reads. It never confers
        /// write access. Only the current runtime binding can identify a presenter.
        @MainActor
        func agrees(sessionID: UUID, workspaceID: UUID) -> Bool {
            !ambiguousSessionIDs.contains(sessionID) && runtimeWriterRejections[sessionID] == nil
                && affectedWorkspaceIDs(for: sessionID).allSatisfy { $0 == workspaceID }
                && isCurrent()
        }

        @MainActor
        func presenter(sessionID: UUID, workspaceID: UUID, tabID: UUID? = nil) -> RuntimeOwner? {
            guard agrees(sessionID: sessionID, workspaceID: workspaceID),
                  let owner = uniqueRuntimeOwners[sessionID], owner.writer.isCurrent,
                  owner.location.workspaceID == workspaceID,
                  tabID == nil || owner.location.tab.id == tabID,
                  !owner.location.window.isClosing,
                  owner.location.window.workspaceManager.activeWorkspaceID == workspaceID
            else { return nil }
            return owner
        }

        func bindingConflictDetail(for sessionID: UUID) -> String? {
            if runtimeWriterRejections[sessionID] == .conflicting {
                return "More than one runtime claim or a mismatched workspace prevents selecting a writer."
            }
            guard ambiguousSessionIDs.contains(sessionID) else { return nil }
            let claims = bindingClaimDescriptions[sessionID, default: []].sorted()
            guard !claims.isEmpty else { return "More than one physical or runtime binding claims this session." }
            let suffix = claims.count > 8 ? "; plus \(claims.count - 8) additional claims" : ""
            return "More than one physical or runtime binding claims this session. Competing carriers: "
                + claims.prefix(8).joined(separator: "; ") + suffix
        }

        func affectedWorkspaceIDs(for sessionID: UUID) -> Set<UUID> {
            Set(metadata[sessionID, default: []].map(\.workspaceID))
                .union(claimedWorkspaceIDs[sessionID] ?? [])
        }

        @MainActor
        func isCurrent() -> Bool {
            fences.allSatisfy { fence in
                let viewModel = fence.window.agentModeViewModel
                let store = viewModel.sessionIndexStore
                return !fence.window.isClosing
                    && fence.window.workspaceManager.activeWorkspaceID == fence.workspaceID
                    && store.sessionIndexOwner == fence.owner
                    && store.latestSessionIndexOwner == fence.latestOwner
                    && viewModel.isAwaitingWorkspaceAdoption == fence.isAwaitingWorkspaceAdoption
                    && store.ownerValidatedSessionListCacheReady == fence.sessionListCacheReady
            }
        }
    }

    fileprivate struct WindowFence {
        let window: WindowState
        let workspaceID: UUID?
        let owner: AgentModeViewModel.SessionIndexOwner?
        let latestOwner: AgentModeViewModel.SessionIndexOwner?
        let isAwaitingWorkspaceAdoption: Bool
        let sessionListCacheReady: Bool
    }

    private struct PhysicalKey: Hashable {
        let workspaceID: UUID
        let tabID: UUID
        let stashedTabID: UUID?
    }

    private struct LiveAddress: Hashable {
        let workspaceID: UUID?
        let tabID: UUID
    }

    private struct Placement: Equatable {
        let workspaceID: UUID
        let parentSessionID: UUID?
        let createdByOverseerSessionID: UUID?
        let organizationalParentID: UUID?
        let delegationScopeID: UUID?

        init(_ observation: MetadataObservation) {
            workspaceID = observation.workspaceID
            parentSessionID = observation.entry.parentSessionID
            createdByOverseerSessionID = observation.entry.createdByOverseerSessionID
            organizationalParentID = observation.entry.organizationalParentID
            delegationScopeID = observation.entry.delegationScopeID
        }
    }

    private struct Presentation: Equatable {
        let name: String
        let workspaceName: String?
        let isPinned: Bool
        let pinnedOrder: Int?
        let group: String?
        var groupOrder: Int?

        init(_ tab: ComposeTabState, workspaceName: String?) {
            name = tab.name
            self.workspaceName = workspaceName
            isPinned = tab.isPinned
            pinnedOrder = tab.pinnedOrder
            group = tab.sidebarGroup
            groupOrder = tab.sidebarGroupOrder
        }
    }

    private struct PhysicalEvidence {
        let key: PhysicalKey
        let presentation: Presentation
        var sourceWindows: Set<ObjectIdentifier>
    }

    private struct WindowCapture {
        let window: WindowState
        let workspace: WorkspaceModel?
        let entries: [UUID: AgentSessionIndexEntry]
        let hasCurrentOwner: Bool
        let sessionListCacheReady: Bool
        let directCarriers: [WorkspaceManagerViewModel.SessionCarrier]
    }

    static func capture(
        windows: [WindowState], sessionIDs requestedIDs: Set<UUID>? = nil,
        acknowledgedGroupOrders: [UUID: AcknowledgedGroupOrder] = [:],
        includeRuntimeOwners: Bool = false
    ) -> Snapshot {
        var seenWindows: Set<ObjectIdentifier> = []
        let windows = windows.filter { !$0.isClosing && seenWindows.insert(ObjectIdentifier($0)).inserted }
        // A census intentionally enumerates owners. Point reads never enumerate dictionary keys,
        // unrelated workspaces, or unrelated live sessions to discover their candidate identities.
        let ids: Set<UUID>
        if let requestedIDs {
            ids = requestedIDs
        } else {
            var discovered: Set<UUID> = []
            for window in windows {
                discovered.formUnion(window.agentModeViewModel.ownerValidatedSessionIndex.keys)
                for session in window.agentModeViewModel.sessions.values {
                    if let id = session.activeAgentSessionID { discovered.insert(id) }
                }
                // Inactive-only sessions are not loaded census members. Their claims are still
                // discovered below through the exact identity/address closure of loaded members.
                if let workspace = window.workspaceManager.activeWorkspace {
                    for tab in workspace.composeTabs {
                        if let id = tab.activeAgentSessionID { discovered.insert(id) }
                    }
                    for stash in workspace.stashedTabs {
                        if let id = stash.tab.activeAgentSessionID { discovered.insert(id) }
                    }
                }
            }
            ids = discovered
        }

        var snapshot = Snapshot()
        var captures: [WindowCapture] = []
        var tabIDs: Set<UUID> = []
        var liveAddresses: [UUID: Set<LiveAddress>] = [:]
        var identitiesByTabID: [UUID: Set<UUID>] = [:]
        var claimDescriptionsByTabID: [UUID: Set<String>] = [:]
        for window in windows {
            let manager = window.workspaceManager
            let workspace = manager.activeWorkspace
            let vm = window.agentModeViewModel
            let store = vm.sessionIndexStore
            let owner = store.sessionIndexOwner
            let isAwaitingWorkspaceAdoption = vm.isAwaitingWorkspaceAdoption
            let sessionListCacheReady = store.ownerValidatedSessionListCacheReady
            let validOwner = !isAwaitingWorkspaceAdoption
                && (owner.map { $0.workspaceID == workspace?.id && store.isOwnerCurrent($0) } ?? false)
            snapshot.fences.append(WindowFence(
                window: window, workspaceID: workspace?.id, owner: owner, latestOwner: store.latestSessionIndexOwner,
                isAwaitingWorkspaceAdoption: isAwaitingWorkspaceAdoption,
                sessionListCacheReady: sessionListCacheReady
            ))
            let ownerEntries = validOwner ? store.ownerValidatedSessionIndex : [:]
            var entries: [UUID: AgentSessionIndexEntry] = [:]
            for id in ids {
                if let entry = ownerEntries[id], let workspace {
                    entries[id] = entry
                    tabIDs.insert(entry.tabID)
                    snapshot.metadata[id, default: []].append(MetadataObservation(window: window, workspaceID: workspace.id, entry: entry))
                    snapshot.sessionIDs.insert(id)
                }
                let liveTabIDs = vm.runtimeSessionStore.liveSessionTabIDs(for: id)
                tabIDs.formUnion(liveTabIDs)
                for tabID in liveTabIDs {
                    // Re-read the live object after the maintained reverse lookup.
                    guard let session = vm.runtimeSessionStore.sessions[tabID], session.activeAgentSessionID == id else { continue }
                    let executionWorkspaceID = session.persistentSessionBindingIdentity?.workspaceID
                    identitiesByTabID[tabID, default: []].insert(id)
                    snapshot.sessionIDs.insert(id)
                    liveAddresses[id, default: []].insert(LiveAddress(workspaceID: executionWorkspaceID, tabID: tabID))
                    snapshot.bindingClaimDescriptions[id, default: []].insert(
                        "live window \(window.windowID), workspace \(executionWorkspaceID?.uuidString ?? "unavailable"), tab \(tabID)"
                    )
                }
            }
            let direct = manager.sessionCarriers(sessionIDs: ids)
            tabIDs.formUnion(direct.map(\.tab.id))
            captures.append(WindowCapture(
                window: window, workspace: workspace, entries: entries, hasCurrentOwner: validOwner,
                sessionListCacheReady: sessionListCacheReady,
                directCarriers: direct
            ))
        }

        // Read competing live identities at every discovered address, even when the physical
        // carrier there belongs to an inactive workspace or another requested identity.
        for capture in captures {
            for tabID in tabIDs {
                if let session = capture.window.agentModeViewModel.runtimeSessionStore.sessions[tabID],
                   let id = session.activeAgentSessionID
                {
                    let executionWorkspaceID = session.persistentSessionBindingIdentity?.workspaceID
                    identitiesByTabID[tabID, default: []].insert(id)
                    claimDescriptionsByTabID[tabID, default: []].insert(
                        "live window \(capture.window.windowID), workspace \(executionWorkspaceID?.uuidString ?? "unavailable"), tab \(tabID)"
                    )
                }
            }
        }

        let activeWorkspaceIDs = Set(captures.compactMap { $0.workspace?.id })
        var physical: [UUID: PhysicalEvidence] = [:]
        var physicalKeys: [UUID: Set<PhysicalKey>] = [:]
        for capture in captures {
            let window = capture.window
            let vm = window.agentModeViewModel
            let activeWorkspaceID = capture.workspace?.id
            // Address closure spans windows as well as workspaces: a requested identity cannot
            // ignore another owner's explicit claim on the address through which it will mutate.
            // Capture is synchronous: reuse this manager's direct physical rows within this
            // request, retaining every duplicate. This is not a cache across awaits or mutations.
            let additionalCarriers = window.workspaceManager.sessionCarriers(
                sessionIDs: [], tabIDs: tabIDs, excludingSessionIDs: ids
            )
            for carrier in capture.directCarriers + additionalCarriers {
                let tab = carrier.tab
                let isActiveWorkspace = carrier.workspaceID == activeWorkspaceID
                // Another window's inactive catalog copy is not a second physical owner of a
                // currently open workspace. Its stale title or active/archive projection must
                // not poison the real owner's next read or undo. Other workspace identities
                // still contribute conflict evidence through the indexed address closure.
                if !isActiveWorkspace, activeWorkspaceIDs.contains(carrier.workspaceID) { continue }
                let key = PhysicalKey(workspaceID: carrier.workspaceID, tabID: tab.id, stashedTabID: carrier.stashedTabID)
                var claims: Set<UUID> = []
                if let persistedID = tab.activeAgentSessionID { claims.insert(persistedID) }
                let effectiveID: UUID?
                if isActiveWorkspace {
                    if carrier.stashedTabID == nil {
                        let session = vm.runtimeSessionStore.sessions[tab.id]
                        let liveID = session?.persistentSessionBindingIdentity?.workspaceID == carrier.workspaceID
                            ? session?.activeAgentSessionID : nil
                        effectiveID = liveID ?? tab.activeAgentSessionID ?? (capture.hasCurrentOwner ? vm.preferredActiveSidebarEntry(
                            for: tab.id, tabName: tab.name, workspaceID: carrier.workspaceID
                        )?.id : nil)
                        if let liveID { claims.insert(liveID) }
                    } else {
                        effectiveID = tab.activeAgentSessionID
                            ?? (capture.hasCurrentOwner ? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tab.id, tabName: tab.name, entries: vm.sessionIndexStore.ownerValidatedEntries(forTabID: tab.id))?.id : nil)
                    }
                    if let effectiveID { claims.insert(effectiveID) }
                } else {
                    // An inactive workspace contributes persisted conflict evidence only. Its
                    // tab UUID does not authorize borrowing the active workspace's live/fallback ID.
                    effectiveID = nil
                }
                identitiesByTabID[tab.id, default: []].formUnion(claims)
                let workspaceName = window.workspaceManager.workspace(withID: carrier.workspaceID)?.name
                let description = "window \(window.windowID), workspace '\(workspaceName ?? "Unknown")' (\(carrier.workspaceID)), "
                    + "\(carrier.stashedTabID == nil ? "compose" : "stashed") tab \(tab.id)"
                claimDescriptionsByTabID[tab.id, default: []].insert(description)
                for id in claims where ids.contains(id) {
                    snapshot.bindingClaimDescriptions[id, default: []].insert(description)
                    snapshot.sessionIDs.insert(id)
                    snapshot.claimedWorkspaceIDs[id, default: []].insert(carrier.workspaceID)
                    physicalKeys[id, default: []].insert(key)
                    var presentation = Presentation(tab, workspaceName: workspaceName)
                    if let acknowledged = acknowledgedGroupOrders[id] {
                        guard carrier.workspaceID == acknowledged.workspaceID, tab.id == acknowledged.tabID,
                              carrier.stashedTabID == nil, tab.sidebarGroup == acknowledged.group,
                              tab.sidebarGroupOrder == acknowledged.before || tab.sidebarGroupOrder == acknowledged.after
                        else {
                            snapshot.ambiguousSessionIDs.insert(id)
                            continue
                        }
                        presentation.groupOrder = acknowledged.after
                    }
                    let sourceWindow = ObjectIdentifier(window)
                    if var existing = physical[id] {
                        let duplicateInSource = !existing.sourceWindows.insert(sourceWindow).inserted
                        if existing.key != key || duplicateInSource {
                            snapshot.contradictoryCarrierSessionIDs.insert(id)
                            snapshot.ambiguousSessionIDs.insert(id)
                        } else if existing.presentation != presentation {
                            snapshot.ambiguousSessionIDs.insert(id)
                        }
                        physical[id] = existing
                    } else {
                        physical[id] = PhysicalEvidence(key: key, presentation: presentation, sourceWindows: [sourceWindow])
                    }
                }
                // A historical candidate that loses fallback selection stays metadata-only.
                guard let effectiveID, ids.contains(effectiveID), let workspace = capture.workspace else { continue }
                let entry = capture.entries[effectiveID]
                snapshot.rows.append(Observation(
                    window: window, workspaceID: workspace.id, workspaceName: workspace.name,
                    sessionID: effectiveID, tab: tab, stashedTabID: carrier.stashedTabID,
                    entry: entry,
                    hasCurrentMetadataOwner: capture.hasCurrentOwner && (capture.sessionListCacheReady || entry != nil)
                ))
            }
        }
        for (tabID, claims) in identitiesByTabID where claims.count > 1 {
            let affected = claims.intersection(ids)
            snapshot.contradictoryCarrierSessionIDs.formUnion(affected)
            snapshot.ambiguousSessionIDs.formUnion(affected)
            for id in affected {
                snapshot.bindingClaimDescriptions[id, default: []].formUnion(claimDescriptionsByTabID[tabID] ?? [])
            }
        }
        for (id, addresses) in liveAddresses {
            // Keep an ownerless live address too: lack of a workspace must not erase a second
            // binding. A singleton orphan remains metadata-only and supplies no mutation location.
            let keys = physicalKeys[id] ?? []
            let hasUnmatchedAddress = !keys.isEmpty && addresses.contains { address in
                !keys.contains { key in
                    key.workspaceID == address.workspaceID && key.tabID == address.tabID
                }
            }
            if addresses.count > 1 || hasUnmatchedAddress {
                snapshot.contradictoryCarrierSessionIDs.insert(id)
                snapshot.ambiguousSessionIDs.insert(id)
            }
        }
        for (id, observations) in snapshot.metadata {
            guard let first = observations.first else { continue }
            let placement = Placement(first)
            let hasMetadataConflict = observations.contains { Placement($0) != placement }
            let hasCarrierConflict = snapshot.claimedWorkspaceIDs[id]?.contains { $0 != placement.workspaceID } == true
            if hasMetadataConflict || hasCarrierConflict {
                snapshot.placementConflictSessionIDs.insert(id)
                snapshot.ambiguousSessionIDs.insert(id)
            }
        }
        for row in snapshot.rows where !snapshot.ambiguousSessionIDs.contains(row.sessionID) {
            if snapshot.uniqueLocations[row.sessionID] == nil {
                snapshot.uniqueLocations[row.sessionID] = row
            } else {
                snapshot.replicatedSessionIDs.insert(row.sessionID)
            }
        }
        if includeRuntimeOwners {
            let ownerIDs = requestedIDs ?? snapshot.sessionIDs
            // One binding census per window serves both the runtime owners and liveness states.
            let censuses = windows.map { ($0, $0.agentModeViewModel.authoritativeLiveSessionCensus(for: ownerIDs)) }
            let runtimeOwners = runtimeOwners(in: &snapshot, sessionIDs: ownerIDs)
            snapshot.uniqueRuntimeOwners = runtimeOwners
            snapshot.runtimeStatesByWindow = Dictionary(
                censuses.map { (ObjectIdentifier($0.0), $0.1.states) }, uniquingKeysWith: { first, _ in first }
            )
        }
        return snapshot
    }

    private static func runtimeOwners(
        in snapshot: inout Snapshot,
        sessionIDs: Set<UUID>
    ) -> [UUID: RuntimeOwner] {
        var owners: [UUID: RuntimeOwner] = [:]
        for id in sessionIDs {
            let writer: AgentSessionRuntimeStore.Writer
            switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: id) {
            case let .unique(resolved): writer = resolved
            case .unavailable(.absent): continue
            case let .unavailable(reason):
                snapshot.runtimeWriterRejections[id] = .unavailable(reason)
                continue
            case .conflicting:
                snapshot.runtimeWriterRejections[id] = .conflicting
                continue
            }
            guard snapshot.affectedWorkspaceIDs(for: id).allSatisfy({ $0 == writer.identity.workspaceID }) else {
                snapshot.runtimeWriterRejections[id] = .conflicting
                continue
            }
            guard !snapshot.ambiguousSessionIDs.contains(id), writer.session.permitsBoundOperationAndSave,
                  let row = snapshot.rows.first(where: {
                      $0.sessionID == id && $0.workspaceID == writer.identity.workspaceID
                          && $0.tab.id == writer.session.tabID && $0.stashedTabID == nil
                          && $0.window.agentModeViewModel.sessions[$0.tab.id] === writer.session
                          && $0.hasCurrentMetadataOwner && $0.entry?.id == id
                  }) else { continue }
            // Presentation is attached after runtime selection, never used to break a tie.
            owners[id] = RuntimeOwner(location: row, writer: writer)
        }
        return owners
    }
}
