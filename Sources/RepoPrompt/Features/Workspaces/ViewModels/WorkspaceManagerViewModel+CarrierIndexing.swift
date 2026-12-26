import CryptoKit
import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension WorkspaceManagerViewModel {
    static let logger = Logger(subsystem: "com.repoprompt.workspace", category: "WorkspaceSwitch")
    static let agentAdmissionLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "RepoPrompt",
        category: "AgentAdmissionPersistence"
    )
    private func rebuildSessionCarrierIndexes() {
        // Workspace IDs should be unique, but a corrupted index or
        // migration bug must not SIGTRAP every workspace assignment.
        // Last-wins matches the array-order lookup semantics below.
        workspaceIndexMap = Dictionary(
            workspaces.enumerated().map { ($1.id, $0) },
            uniquingKeysWith: { _, last in last }
        )
        // Derived only on mutation; exact model-routing reads never sweep or repair state.
        // An ambiguous workspace or tab is deliberately unresolvable, not last-wins.
        modelRoutingTabIndexes = Dictionary(
            workspaces.map { workspace in
                (workspace.id, Dictionary(
                    workspace.composeTabs.enumerated().map { index, tab in
                        #if DEBUG
                            test_sessionCarrierIndexMaintenanceRowsVisited += 1
                        #endif
                        return (tab.id, index)
                    },
                    uniquingKeysWith: { _, _ in -1 }
                ))
            },
            uniquingKeysWith: { _, _ in [:] }
        )
        // Lifecycle lookup has different duplicate semantics from model routing: preserve the
        // first exact tab/session match in array order, including across duplicate workspace IDs.
        // These positions are derived alongside the routing indexes, never a second authority.
        lifecycleBindingPositions.removeAll(keepingCapacity: true)
        lifecycleSessionPositions.removeAll(keepingCapacity: true)
        for (workspaceIndex, workspace) in workspaces.enumerated() where workspace.consolidatedIntoWorkspaceID == nil {
            for (tabIndex, tab) in workspace.composeTabs.enumerated() {
                #if DEBUG
                    test_sessionCarrierIndexMaintenanceRowsVisited += 1
                #endif
                guard let sessionID = tab.activeAgentSessionID else { continue }
                lifecycleSessionPositions[workspace.id, default: [:]][sessionID, default: []].append((workspaceIndex, tabIndex))
                let key = LifecycleBindingKey(tabID: tab.id, sessionID: sessionID)
                if lifecycleBindingPositions[key] == nil {
                    lifecycleBindingPositions[key] = (workspaceIndex, tabIndex)
                }
            }
        }
        sessionCarrierPositionsByTabID.removeAll(keepingCapacity: true)
        sessionCarrierPositionsBySessionID.removeAll(keepingCapacity: true)
        for (workspaceIndex, workspace) in workspaces.enumerated() where workspace.consolidatedIntoWorkspaceID == nil {
            for (tabIndex, tab) in workspace.composeTabs.enumerated() {
                indexSessionCarrier(tab, position: .init(workspace: workspaceIndex, tab: tabIndex, isStashed: false))
            }
            for (tabIndex, stash) in workspace.stashedTabs.enumerated() {
                indexSessionCarrier(stash.tab, position: .init(workspace: workspaceIndex, tab: tabIndex, isStashed: true))
            }
        }
        #if DEBUG
            test_sessionCarrierIndexRebuildCount += 1
        #endif
    }

    func installDomainCatalogRefresh(
        request: @escaping (_ isRetry: Bool) -> Void,
        cancel: @escaping () -> Void,
        awaitRefresh: (() async -> Bool)? = nil
    ) {
        domainCatalogRefreshRequest = request
        domainCatalogRefreshCancellation = cancel
        domainCatalogRefreshAwaiter = awaitRefresh
    }

    /// The chooser's Retry: delegates to the Bridge's sole refresh task (`reloadExternalChanges`).
    func retryWorkspaceChooser() {
        guard !isPreparingForWindowClose, workspaceChooserPresentation.failure != nil else { return }
        refreshWorkspaceOpeningAvailability()
        domainCatalogRefreshRequest?(true)
    }

    #if DEBUG
        func setWorkspaceChooserConsumptionHandlerForTesting(_ handler: ((WorkspaceChooserConsumption) -> Void)?) {
            precondition(
                workspaceChooserConsumptionHandlerForTesting == nil || handler == nil,
                "Workspace chooser consumption supports only one test recorder"
            )
            workspaceChooserConsumptionHandlerForTesting = handler
        }

        func didConsumeWorkspaceChooserForTesting(_ value: WorkspaceChooserConsumption) {
            workspaceChooserConsumptionHandlerForTesting?(value)
        }
    #endif

    func refreshAgentCreatorNameSource(leavingWorkspaceID: UUID? = nil) {
        // Capture descriptor-only links before publishing the departing workspace's topology.
        if let leavingWorkspaceID, activeWorkspaceID != nil, promptViewModel.windowID > 0,
           !isPreparingForWindowClose, !workspaceActivityCoordinator.isDeleting(workspaceID: leavingWorkspaceID)
        {
            AgentSessionLinkRuntimeBridge.shared.noteOversightWorkspaceSwitching(
                windowID: promptViewModel.windowID,
                workspaceID: leavingWorkspaceID
            )
        }
        let sources = Dictionary(
            (activeWorkspace?.composeTabs ?? []).compactMap { tab -> (UUID, AgentSessionCreatorNames.Source)? in
                guard let workspaceID = activeWorkspaceID, let sessionID = tab.activeAgentSessionID else { return nil }
                return (tab.id, .init(workspaceID: workspaceID, sessionID: sessionID, name: tab.name))
            },
            uniquingKeysWith: { first, _ in first }
        )
        guard sources != agentCreatorNameSource else { return }
        let oldIdentities = agentCreatorNameSource.mapValues { [$0.workspaceID, $0.sessionID] }
        let newIdentities = sources.mapValues { [$0.workspaceID, $0.sessionID] }
        agentCreatorNameSource = sources
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.noteCreatorNameSourceChanged(windowID: promptViewModel.windowID, sources: sources)
        if oldIdentities != newIdentities {
            bridge.noteTopologyMayHaveChanged()
        }
    }

    private func refreshAgentCreatorNames(workspaceID: UUID, tabIDs: Set<UUID>) {
        guard activeWorkspaceID == workspaceID else { return }
        var changed = false
        for tabID in tabIDs {
            guard let tab = modelRoutingTab(workspaceID: workspaceID, tabID: tabID),
                  let sessionID = tab.activeAgentSessionID else { continue }
            let source = AgentSessionCreatorNames.Source(workspaceID: workspaceID, sessionID: sessionID, name: tab.name)
            if agentCreatorNameSource[tabID] != source {
                agentCreatorNameSource[tabID] = source
                changed = true
            }
        }
        if changed {
            AgentSessionLinkRuntimeBridge.shared.noteCreatorNameSourceChanged(
                windowID: promptViewModel.windowID, sources: agentCreatorNameSource
            )
        }
    }

    struct SessionCarrier {
        let workspaceID: UUID
        let tab: ComposeTabState
        let stashedTabID: UUID?
    }

    func beginWorkspacePublication(_ next: [WorkspaceModel]) {
        workspacePublicationSerial &+= 1
        let presentation = composeTabPresentationPublication
        let carriers = composeTabCarrierPublication
        // willSet runs before the Published setter can notify synchronous subscribers. A nested
        // generic assignment must get its own empty frame, never borrow the outer owner's marker.
        composeTabPresentationPublication = nil
        composeTabCarrierPublication = nil
        let publication: WorkspacePublication? = if let carriers, presentation == nil {
            carriers
        } else if let presentation, carriers == nil,
                  let index = workspaceIndexMap[presentation.workspaceID],
                  workspaces.indices.contains(index), next.indices.contains(index),
                  workspaces.count == next.count,
                  workspaces[index].id == presentation.workspaceID,
                  next[index].id == presentation.workspaceID
        {
            WorkspacePublication(
                kind: .presentation(tabIDs: presentation.tabIDs), index: index, count: next.count,
                previous: workspaces[index], replacement: next[index]
            )
        } else {
            nil
        }
        workspacePublicationFrames.append(.init(serial: workspacePublicationSerial, publication: publication))
    }

    func finishWorkspacePublication(previous: [WorkspaceModel]) {
        // Pop before any manual observer can re-enter. A newer serial also invalidates an outer
        // owner's proof after an inner setter completed, even when the workspace ID stayed equal.
        let frame = workspacePublicationFrames.popLast()
        guard let frame, frame.serial == workspacePublicationSerial,
              let publication = frame.publication,
              previous.count == publication.count, workspaces.count == publication.count,
              previous.indices.contains(publication.index), workspaces.indices.contains(publication.index),
              previous[publication.index] == publication.previous,
              workspaces[publication.index] == publication.replacement
        else {
            rebuildSessionCarrierIndexes()
            pruneUnpublishedComposeTabEdits()
            pruneLocalUnpublishedComposeTabs()
            refreshSelectionMirrorContextRevision()
            refreshChooserRowsAfterLocalMutation(from: previous)
            refreshAgentCreatorNameSource()
            return
        }
        switch publication.kind {
        case let .presentation(tabIDs):
            if publication.previous.activeComposeTabID != publication.replacement.activeComposeTabID {
                refreshSelectionMirrorContextRevision()
            }
            refreshChooserRowsAfterLocalMutation(from: previous)
            refreshAgentCreatorNames(workspaceID: publication.replacement.id, tabIDs: tabIDs)
        case .carriers:
            replaceSessionCarrierIndexes(publication)
            pruneUnpublishedComposeTabEdits()
            pruneLocalUnpublishedComposeTabs()
            refreshSelectionMirrorContextRevision()
            refreshChooserRowsAfterLocalMutation(from: previous)
            refreshAgentCreatorNameSource()
        }
    }

    /// A nonempty routing map proves workspace-ID uniqueness: generic rebuilds collapse duplicate
    /// workspace IDs to an empty map. Empty workspaces use an ID-only scan, never other tab arrays.
    private func uniqueWorkspaceIndexForCarrierPublication(_ workspaceID: UUID) -> Int? {
        guard let index = workspaceIndexMap[workspaceID], workspaces.indices.contains(index),
              workspaces[index].id == workspaceID else { return nil }
        if let tabs = modelRoutingTabIndexes[workspaceID], !tabs.isEmpty { return index }
        var found = false
        for workspace in workspaces where workspace.id == workspaceID {
            guard !found else { return nil }
            found = true
        }
        return found ? index : nil
    }

    /// Point-in-time current unique carrier workspace. Reacquire after callbacks or awaits;
    /// this model/index pair proves neither operation authority nor durable persistence.
    func composeTabCarrierWorkspace(workspaceID: UUID) -> (index: Int, workspace: WorkspaceModel)? {
        guard let index = uniqueWorkspaceIndexForCarrierPublication(workspaceID) else { return nil }
        return (index, workspaces[index])
    }

    /// Commits one owner's carrier arrays synchronously. Authorization and draft capture remain
    /// with the caller. True means publication was admitted, even if a synchronous observer then
    /// superseded it; durable completion still requires the caller's fresh owner readback.
    @discardableResult
    func replaceComposeTabCarriers(
        workspaceID: UUID, composeTabs: [ComposeTabState], stashedTabs: [StashedTab],
        dateModified: Date? = nil
    ) -> Bool {
        guard let index = uniqueWorkspaceIndexForCarrierPublication(workspaceID) else { return false }
        let previous = workspaces[index]
        var replacement = previous
        replacement.composeTabs = composeTabs
        replacement.stashedTabs = stashedTabs
        if let dateModified { replacement.dateModified = dateModified }
        if replacement == previous { return true }
        composeTabCarrierPublication = WorkspacePublication(
            kind: .carriers, index: index, count: workspaces.count,
            previous: previous, replacement: replacement
        )
        workspaces[index] = replacement
        return true
    }

    /// Selection changes no physical carrier. Preserve the caller's existing optional-ID policy.
    /// As with carrier publication, true acknowledges admission rather than a durable postcondition.
    @discardableResult
    func updateActiveComposeTabSelection(
        workspaceID: UUID, activeComposeTabID: UUID?, dateModified: Date? = nil
    ) -> Bool {
        guard canPresentComposeTab(workspaceID: workspaceID, tabID: activeComposeTabID),
              let index = uniqueWorkspaceIndexForCarrierPublication(workspaceID)
        else { return false }
        if workspaces[index].activeComposeTabID == activeComposeTabID,
           dateModified == nil || workspaces[index].dateModified == dateModified { return true }
        var replacement = workspaces[index]
        replacement.activeComposeTabID = activeComposeTabID
        if let dateModified { replacement.dateModified = dateModified }
        composeTabPresentationPublication = (workspaceID, [])
        workspaces[index] = replacement
        return true
    }

    private func replaceSessionCarrierIndexes(_ publication: WorkspacePublication) {
        let workspaceIndex = publication.index
        let workspaceID = publication.replacement.id
        var tabIDs: Set<UUID> = []
        var sessionIDs: Set<UUID> = []
        var lifecycleKeys: Set<LifecycleBindingKey> = []
        var nextTabPositions: [UUID: [SessionCarrierPosition]] = [:]
        var nextSessionPositions: [UUID: [SessionCarrierPosition]] = [:]
        var nextLifecyclePositions: [UUID: [(workspace: Int, tab: Int)]] = [:]
        var nextRouting: [UUID: Int] = [:]

        for tab in publication.previous.composeTabs {
            #if DEBUG
                test_sessionCarrierIndexMaintenanceRowsVisited += 1
            #endif
            tabIDs.insert(tab.id)
            if let sessionID = tab.activeAgentSessionID {
                sessionIDs.insert(sessionID)
                lifecycleKeys.insert(.init(tabID: tab.id, sessionID: sessionID))
            }
        }
        for stash in publication.previous.stashedTabs {
            #if DEBUG
                test_sessionCarrierIndexMaintenanceRowsVisited += 1
            #endif
            tabIDs.insert(stash.tab.id)
            if let sessionID = stash.tab.activeAgentSessionID { sessionIDs.insert(sessionID) }
        }
        for (tabIndex, tab) in publication.replacement.composeTabs.enumerated() {
            #if DEBUG
                test_sessionCarrierIndexMaintenanceRowsVisited += 1
            #endif
            tabIDs.insert(tab.id)
            let position = SessionCarrierPosition(workspace: workspaceIndex, tab: tabIndex, isStashed: false)
            if publication.replacement.consolidatedIntoWorkspaceID == nil {
                nextTabPositions[tab.id, default: []].append(position)
            }
            nextRouting[tab.id] = nextRouting[tab.id] == nil ? tabIndex : -1
            if let sessionID = tab.activeAgentSessionID {
                sessionIDs.insert(sessionID)
                lifecycleKeys.insert(.init(tabID: tab.id, sessionID: sessionID))
                if publication.replacement.consolidatedIntoWorkspaceID == nil {
                    nextSessionPositions[sessionID, default: []].append(position)
                    nextLifecyclePositions[sessionID, default: []].append((workspaceIndex, tabIndex))
                }
            }
        }
        for (tabIndex, stash) in publication.replacement.stashedTabs.enumerated() {
            #if DEBUG
                test_sessionCarrierIndexMaintenanceRowsVisited += 1
            #endif
            tabIDs.insert(stash.tab.id)
            let position = SessionCarrierPosition(workspace: workspaceIndex, tab: tabIndex, isStashed: true)
            if publication.replacement.consolidatedIntoWorkspaceID == nil {
                nextTabPositions[stash.tab.id, default: []].append(position)
            }
            if let sessionID = stash.tab.activeAgentSessionID {
                sessionIDs.insert(sessionID)
                if publication.replacement.consolidatedIntoWorkspaceID == nil {
                    nextSessionPositions[sessionID, default: []].append(position)
                }
            }
        }
        for tabID in tabIDs {
            var positions = (sessionCarrierPositionsByTabID[tabID] ?? []).filter { position in
                #if DEBUG
                    test_sessionCarrierIndexMaintenanceRowsVisited += 1
                #endif
                return position.workspace != workspaceIndex
            }
            positions.append(contentsOf: nextTabPositions[tabID] ?? [])
            sessionCarrierPositionsByTabID[tabID] = positions.isEmpty ? nil : positions
        }
        for sessionID in sessionIDs {
            var positions = (sessionCarrierPositionsBySessionID[sessionID] ?? []).filter { position in
                #if DEBUG
                    test_sessionCarrierIndexMaintenanceRowsVisited += 1
                #endif
                return position.workspace != workspaceIndex
            }
            positions.append(contentsOf: nextSessionPositions[sessionID] ?? [])
            sessionCarrierPositionsBySessionID[sessionID] = positions.isEmpty ? nil : positions
        }
        modelRoutingTabIndexes[workspaceID] = nextRouting
        lifecycleSessionPositions[workspaceID] = nextLifecyclePositions

        // Updated buckets need not be in physical order. Reduce each touched tab bucket once;
        // reducing separately for each tab/session pair would multiply duplicate-claim work.
        var firstLifecyclePositions: [LifecycleBindingKey: (workspace: Int, tab: Int)] = [:]
        for tabID in Set(lifecycleKeys.map(\.tabID)) {
            for position in sessionCarrierPositionsByTabID[tabID] ?? [] {
                #if DEBUG
                    test_sessionCarrierIndexMaintenanceRowsVisited += 1
                #endif
                guard !position.isStashed, workspaces.indices.contains(position.workspace),
                      workspaces[position.workspace].composeTabs.indices.contains(position.tab)
                else { continue }
                let tab = workspaces[position.workspace].composeTabs[position.tab]
                guard tab.id == tabID, let sessionID = tab.activeAgentSessionID else { continue }
                let key = LifecycleBindingKey(tabID: tabID, sessionID: sessionID)
                guard lifecycleKeys.contains(key) else { continue }
                if let first = firstLifecyclePositions[key],
                   first.workspace < position.workspace
                   || first.workspace == position.workspace && first.tab < position.tab
                {
                    continue
                }
                firstLifecyclePositions[key] = (position.workspace, position.tab)
            }
        }
        for key in lifecycleKeys {
            lifecycleBindingPositions[key] = firstLifecyclePositions[key]
        }
    }

    private func indexSessionCarrier(_ tab: ComposeTabState, position: SessionCarrierPosition) {
        #if DEBUG
            test_sessionCarrierIndexMaintenanceRowsVisited += 1
        #endif
        sessionCarrierPositionsByTabID[tab.id, default: []].append(position)
        if let sessionID = tab.activeAgentSessionID {
            sessionCarrierPositionsBySessionID[sessionID, default: []].append(position)
        }
    }

    private func sessionCarrier(at position: SessionCarrierPosition) -> SessionCarrier? {
        guard workspaces.indices.contains(position.workspace) else { return nil }
        let workspace = workspaces[position.workspace]
        // Consolidation keeps these tabs for recovery, not as a second live binding owner.
        guard workspace.consolidatedIntoWorkspaceID == nil else { return nil }
        #if DEBUG
            test_sessionCarrierRowsVisited += 1
        #endif
        if position.isStashed {
            guard workspace.stashedTabs.indices.contains(position.tab) else { return nil }
            let stash = workspace.stashedTabs[position.tab]
            return SessionCarrier(workspaceID: workspace.id, tab: stash.tab, stashedTabID: stash.id)
        }
        guard workspace.composeTabs.indices.contains(position.tab) else { return nil }
        return SessionCarrier(workspaceID: workspace.id, tab: workspace.composeTabs[position.tab], stashedTabID: nil)
    }

    /// Physical claims from unconsolidated workspaces, preserving duplicates and conflicting
    /// identities. Recovery copies retain their data but confer no binding ownership.
    /// Reads never rebuild the
    /// index; generic model replacement and the identity mutation owner maintain it synchronously.
    func sessionCarriers(
        sessionIDs: Set<UUID>, tabIDs: Set<UUID> = [], excludingSessionIDs: Set<UUID> = []
    ) -> [SessionCarrier] {
        var positions: Set<SessionCarrierPosition> = []
        for id in sessionIDs {
            positions.formUnion(sessionCarrierPositionsBySessionID[id] ?? [])
        }
        for id in tabIDs {
            positions.formUnion(sessionCarrierPositionsByTabID[id] ?? [])
        }
        // A synchronous caller retaining the direct rows can expand their address closure
        // without materializing those same positions again. Competing positions remain included.
        for id in excludingSessionIDs {
            positions.subtract(sessionCarrierPositionsBySessionID[id] ?? [])
        }
        return positions.sorted {
            if $0.workspace != $1.workspace { return $0.workspace < $1.workspace }
            if $0.isStashed != $1.isStashed { return !$0.isStashed }
            return $0.tab < $1.tab
        }.compactMap { sessionCarrier(at: $0) }
    }

    /// A runtime binding requires a single physical owner. The carrier index excludes retired
    /// recovery copies but includes hidden workspaces and stashes. Selection is never a tie-breaker.
    func uniqueSessionCarrier(tabID: UUID, workspaceID: UUID? = nil) -> SessionCarrier? {
        guard let positions = sessionCarrierPositionsByTabID[tabID] else { return nil }
        if positions.count == 1, let position = positions.first, let carrier = sessionCarrier(at: position) {
            return workspaceID == nil || workspaceID == carrier.workspaceID ? carrier : nil
        }
        guard let workspaceID else { return nil }
        let matches = positions.compactMap(sessionCarrier(at:)).filter { $0.workspaceID == workspaceID }
        return matches.count == 1 ? matches.first : nil
    }

    /// Legacy display and stored-edit APIs retain array order for duplicate IDs. Never
    /// let a retired workspace supply the displayed tab or receive a subsequent edit.
    func firstTabCarrier(tabID: UUID, workspaceID: UUID? = nil, includeStashed: Bool = false) -> SessionCarrier? {
        if let positions = sessionCarrierPositionsByTabID[tabID], positions.count == 1 {
            guard let carrier = uniqueSessionCarrier(tabID: tabID, workspaceID: workspaceID),
                  includeStashed || carrier.stashedTabID == nil else { return nil }
            return carrier
        }
        return sessionCarriers(sessionIDs: [], tabIDs: [tabID]).first {
            (includeStashed || $0.stashedTabID == nil) && (workspaceID == nil || $0.workspaceID == workspaceID)
        }
    }

    /// Reads every persisted claim touching the requested identities and all competing claims on
    /// their tab IDs. This is the same conflict closure as a full binding census, bounded by targets.
    func sessionBindingCarrierSnapshot(
        sessionIDs: Set<UUID>, additionalTabIDs: Set<UUID>
    ) -> (claims: [UUID: Set<UUID>], composeTabIDs: Set<UUID>) {
        let direct = sessionCarriers(sessionIDs: sessionIDs)
        let tabIDs = additionalTabIDs.union(direct.map(\.tab.id))
        var claims: [UUID: Set<UUID>] = [:]
        var composeTabIDs: Set<UUID> = []
        for carrier in sessionCarriers(sessionIDs: [], tabIDs: tabIDs) {
            if carrier.stashedTabID == nil { composeTabIDs.insert(carrier.tab.id) }
            if let id = carrier.tab.activeAgentSessionID { claims[carrier.tab.id, default: []].insert(id) }
        }
        return (claims, composeTabIDs)
    }

    /// Presentation-only values. The API cannot edit a carrier identity or array membership, so
    /// routing/binding indexes remain valid without an unrelated-carrier traversal.
    struct ComposeTabPresentation: Equatable {
        let id: UUID
        var name: String
        var lastModified: Date
        var isPinned: Bool
        var pinnedOrder: Int?
        var sidebarGroup: String?
        var sidebarGroupOrder: Int?
        var sidebarGroupItemOrder: Int?
        var color: String?

        init(_ tab: ComposeTabState) {
            id = tab.id
            name = tab.name
            lastModified = tab.lastModified
            isPinned = tab.isPinned
            pinnedOrder = tab.pinnedOrder
            sidebarGroup = tab.sidebarGroup
            sidebarGroupOrder = tab.sidebarGroupOrder
            sidebarGroupItemOrder = tab.sidebarGroupItemOrder
            color = tab.color
        }

        func apply(to tab: inout ComposeTabState) {
            tab.name = name
            tab.lastModified = lastModified
            tab.isPinned = isPinned
            tab.pinnedOrder = pinnedOrder
            tab.sidebarGroup = sidebarGroup
            tab.sidebarGroupOrder = sidebarGroupOrder
            tab.sidebarGroupItemOrder = sidebarGroupItemOrder
            tab.color = color
        }
    }

    @discardableResult
    func updateComposeTabPresentation(
        workspaceID: UUID, tabIDs: Set<UUID>,
        _ update: (UUID, inout ComposeTabPresentation) -> Void
    ) -> Set<UUID> {
        guard let index = workspaceIndexMap[workspaceID], workspaces.indices.contains(index),
              workspaces[index].id == workspaceID else { return [] }
        var updates: [(Int, ComposeTabPresentation)] = []
        var changed: Set<UUID> = []
        for id in tabIDs {
            guard canPresentComposeTab(workspaceID: workspaceID, tabID: id),
                  let tabIndex = modelRoutingTabIndexes[workspaceID]?[id],
                  workspaces[index].composeTabs.indices.contains(tabIndex) else { continue }
            let tab = workspaces[index].composeTabs[tabIndex]
            guard tab.id == id else { continue }
            var value = ComposeTabPresentation(tab)
            update(id, &value)
            guard value != ComposeTabPresentation(tab) else { continue }
            updates.append((tabIndex, value))
            changed.insert(id)
        }
        guard !updates.isEmpty else { return [] }
        var workspace = workspaces[index]
        for (tabIndex, value) in updates {
            let previous = workspace.composeTabs[tabIndex]
            value.apply(to: &workspace.composeTabs[tabIndex])
            recordDraftPresentation(workspace.composeTabs[tabIndex], replacing: previous, workspaceID: workspaceID)
            recordUnpublishedComposeTabEdit(workspace.composeTabs[tabIndex], replacing: previous, workspaceID: workspaceID)
        }
        composeTabPresentationPublication = (workspaceID, changed)
        workspaces[index] = workspace
        return changed
    }

    /// Active-editor snapshots may change arbitrary tab content, but an unchanged persistent
    /// identity cannot invalidate any routing/carrier index. Identity edits still take the full path.
    @discardableResult
    func updateStoredComposeTabSnapshot(_ tab: ComposeTabState, workspaceID: UUID) -> Bool {
        guard canPresentComposeTab(workspaceID: workspaceID, tabID: tab.id),
              let index = workspaceIndexMap[workspaceID], workspaces.indices.contains(index),
              let tabIndex = modelRoutingTabIndexes[workspaceID]?[tab.id],
              workspaces[index].composeTabs.indices.contains(tabIndex) else { return false }
        let previous = workspaces[index].composeTabs[tabIndex]
        guard previous.id == tab.id else { return false }
        if previous == tab { return true }
        if previous.activeAgentSessionID == tab.activeAgentSessionID {
            composeTabPresentationPublication = (workspaceID, [tab.id])
        }
        recordUnpublishedComposeTabEdit(tab, replacing: previous, workspaceID: workspaceID)
        workspaces[index].composeTabs[tabIndex] = tab
        return true
    }

    /// O(1) first exact model binding. Nested tab edits and projection replacement rebuild the
    /// positions synchronously in `workspaces.didSet`; reads validate the current model and never
    /// repair or sweep. Live session generations remain the Agent Mode lifecycle adapter's concern.
    func agentSessionLifecycleWorkspaceID(tabID: UUID, sessionID: UUID) -> UUID? {
        let key = LifecycleBindingKey(tabID: tabID, sessionID: sessionID)
        guard let position = lifecycleBindingPositions[key],
              workspaces.indices.contains(position.workspace),
              workspaces[position.workspace].composeTabs.indices.contains(position.tab)
        else { return nil }
        #if DEBUG
            test_lifecycleBindingTabValidationCount += 1
        #endif
        let tab = workspaces[position.workspace].composeTabs[position.tab]
        guard tab.id == tabID, tab.activeAgentSessionID == sessionID else { return nil }
        return workspaces[position.workspace].id
    }

    func agentSessionLifecycleTabs(workspaceID: UUID, sessionID: UUID) -> [ComposeTabState] {
        guard activeWorkspaceID == workspaceID else { return [] }
        return (lifecycleSessionPositions[workspaceID]?[sessionID] ?? []).compactMap { position in
            guard workspaces.indices.contains(position.workspace),
                  workspaces[position.workspace].id == workspaceID,
                  workspaces[position.workspace].composeTabs.indices.contains(position.tab)
            else { return nil }
            let tab = workspaces[position.workspace].composeTabs[position.tab]
            return tab.activeAgentSessionID == sessionID ? tab : nil
        }
    }

    /// Exact active-workspace binding. Missing, ambiguous, or stale indexes fail closed.
    func modelRoutingTab(workspaceID: UUID, tabID: UUID) -> ComposeTabState? {
        guard activeWorkspaceID == workspaceID,
              let workspaceIndex = workspaceIndexMap[workspaceID],
              workspaces.indices.contains(workspaceIndex),
              workspaces[workspaceIndex].id == workspaceID,
              let tabIndex = modelRoutingTabIndexes[workspaceID]?[tabID],
              workspaces[workspaceIndex].composeTabs.indices.contains(tabIndex),
              workspaces[workspaceIndex].composeTabs[tabIndex].id == tabID
        else { return nil }
        return workspaces[workspaceIndex].composeTabs[tabIndex]
    }
}
