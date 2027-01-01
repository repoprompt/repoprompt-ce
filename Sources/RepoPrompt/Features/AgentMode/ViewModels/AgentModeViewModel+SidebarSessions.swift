import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

@MainActor
extension AgentModeViewModel {
    /// Side-effect-free sort date used by the session sidebar.
    /// Uses only the timestamp of the last sent agent-mode message.
    func sessionListSortDate(for tabID: UUID) -> Date? {
        if let session = sessions[tabID] {
            if let lastUserMessageAt = session.lastUserMessageAt {
                return lastUserMessageAt
            }
            if let computed = session.lastUserInteractionDate {
                return computed
            }
        }
        return ownerValidatedSessionListSortDates[tabID]
    }

    struct SidebarSessionDateInfo: Equatable {
        let lastEngagementAt: Date?
        let activityDate: Date?
    }

    struct ArchivedSidebarSessionTabsSnapshot {
        let filteredTabs: [StashedTab]
        let sortedTabs: [StashedTab]
        let dateInfoByStashedTabID: [UUID: SidebarSessionDateInfo]
        let sessionIDByStashedTabID: [UUID: UUID]
    }

    struct ArchivedHUDSessionDescriptor {
        let stashedTab: StashedTab
        let entry: AgentSessionIndexEntry?
        let dateInfo: SidebarSessionDateInfo
        let searchFields: AgentSessionSearchFields
    }

    private struct ArchivedSidebarSessionMetadata {
        let dateInfoByStashedTabID: [UUID: SidebarSessionDateInfo]
        let sessionIDByStashedTabID: [UUID: UUID]
    }

    private struct ArchivedSidebarSessionLookup {
        let entriesByExplicitSessionID: [UUID: AgentSessionIndexEntry]
        let entriesByTabID: [UUID: [AgentSessionIndexEntry]]

        init(sessionIndex: [UUID: AgentSessionIndexEntry]) {
            entriesByExplicitSessionID = sessionIndex
            entriesByTabID = Dictionary(grouping: sessionIndex.values, by: \.tabID)
        }

        func explicitEntry(for sessionID: UUID?) -> AgentSessionIndexEntry? {
            guard let sessionID else { return nil }
            return entriesByExplicitSessionID[sessionID]
        }

        func entries(for tabID: UUID) -> [AgentSessionIndexEntry] {
            entriesByTabID[tabID] ?? []
        }

        func hasEntries(for tabID: UUID) -> Bool {
            entriesByTabID[tabID]?.isEmpty == false
        }
    }

    private func archivedSidebarSessionLookup() -> ArchivedSidebarSessionLookup {
        ArchivedSidebarSessionLookup(sessionIndex: ownerValidatedSessionIndex)
    }

    private func archivedSidebarEntry(
        for stashedTab: StashedTab,
        lookup: ArchivedSidebarSessionLookup
    ) -> AgentSessionIndexEntry? {
        lookup.explicitEntry(for: stashedTab.tab.activeAgentSessionID)
            ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: stashedTab.tab.id, tabName: stashedTab.tab.name, entries: lookup.entries(for: stashedTab.tab.id))
    }

    private func archivedSidebarSearchFields(
        for stashedTab: StashedTab,
        entry: AgentSessionIndexEntry?
    ) -> AgentSessionSearchFields {
        AgentModeSidebarSessionBuilder.searchFields(
            title: AgentSessionRestoreSupport.normalizedSessionTitle(entry?.name ?? stashedTab.tab.name),
            entry: entry,
            runState: sidebarWriters.archivedState(for: stashedTab.tab, entry: entry, in: self),
            isMCPControlled: entry?.isMCPOriginated == true,
            worktree: nil,
            mergeAttention: nil,
            sessionID: stashedTab.tab.activeAgentSessionID ?? entry?.id,
            tabID: stashedTab.tab.id
        )
        // Archived tabs keep their pin and group, so `is:pinned` / `group:` match them too.
        .withFacets(isPinned: stashedTab.tab.isPinned, group: stashedTab.tab.sidebarGroup)
    }

    /// Matches active-sidebar fallback identity without visiting unrelated tabs or metadata.
    /// A candidate already presented by another active tab is unavailable here. Re-read live
    /// bindings after the indexed lookup: a live override can supersede a persisted claim.
    func preferredActiveSidebarEntry(
        for tabID: UUID,
        tabName: String? = nil,
        workspaceID: UUID
    ) -> AgentSessionIndexEntry? {
        guard let workspaceManager, workspaceManager.activeWorkspaceID == workspaceID else { return nil }
        let entries = sessionIndexStore.ownerValidatedEntries(forTabID: tabID)
        let candidateIDs = Set(entries.map(\.id))
        var liveTabIDs: Set<UUID> = []
        for id in candidateIDs {
            liveTabIDs.formUnion(runtimeSessionStore.liveSessionTabIDs(for: id))
        }
        var presentedElsewhere: Set<UUID> = []
        for carrier in workspaceManager.sessionCarriers(sessionIDs: candidateIDs, tabIDs: liveTabIDs) {
            guard carrier.workspaceID == workspaceID,
                  carrier.stashedTabID == nil,
                  carrier.tab.id != tabID,
                  let sessionID = authoritativeSessionID(for: carrier.tab),
                  candidateIDs.contains(sessionID)
            else { continue }
            presentedElsewhere.insert(sessionID)
        }
        return AgentModeSidebarSessionBuilder.preferredSidebarEntry(
            for: tabID,
            tabName: tabName,
            entries: entries.filter { !presentedElsewhere.contains($0.id) }
        )
    }

    func shouldShowArchivedSession(for stashedTab: StashedTab) -> Bool {
        shouldShowArchivedSession(for: stashedTab, lookup: archivedSidebarSessionLookup())
    }

    private func shouldShowArchivedSession(
        for stashedTab: StashedTab,
        lookup: ArchivedSidebarSessionLookup
    ) -> Bool {
        // A bound tab can carry saved Chat history even when its Agent payload is
        // missing or the index still contains only its initial configuration.
        if stashedTab.tab.activeAgentSessionID != nil { return true }
        guard lookup.hasEntries(for: stashedTab.tab.id),
              let entry = archivedSidebarEntry(for: stashedTab, lookup: lookup)
        else { return false }
        return AgentModeSidebarSessionBuilder.sessionIndexEntryHasConversationContent(entry)
    }

    func archivedSessionDateInfo(for stashedTab: StashedTab) -> SidebarSessionDateInfo {
        archivedSessionDateInfo(for: stashedTab, lookup: archivedSidebarSessionLookup())
    }

    func archivedHUDSessionDescriptors(_ stashedTabs: [StashedTab]) -> [ArchivedHUDSessionDescriptor] {
        let lookup = archivedSidebarSessionLookup()
        let filteredTabs = filteredArchivedSessionTabs(
            stashedTabs,
            searchText: nil,
            lookup: lookup
        )
        let dateInfoByID = archivedSessionDateInfoByID(for: filteredTabs, lookup: lookup)
        let sortedTabs = sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: stashedTabs.count,
            diagnosticSearchActive: false,
            dateInfoByID: dateInfoByID
        )
        return sortedTabs.map { stashedTab in
            let entry = archivedSidebarEntry(for: stashedTab, lookup: lookup)
            return ArchivedHUDSessionDescriptor(
                stashedTab: stashedTab,
                entry: entry,
                dateInfo: dateInfoByID[stashedTab.id] ?? archivedSessionDateInfo(for: stashedTab, lookup: lookup),
                searchFields: archivedSidebarSearchFields(for: stashedTab, entry: entry)
            )
        }
    }

    private func archivedSessionDateInfo(
        for stashedTab: StashedTab,
        lookup: ArchivedSidebarSessionLookup
    ) -> SidebarSessionDateInfo {
        archivedSessionDateInfo(
            for: stashedTab,
            entry: archivedSidebarEntry(for: stashedTab, lookup: lookup)
        )
    }

    private func archivedSessionDateInfo(
        for stashedTab: StashedTab,
        entry: AgentSessionIndexEntry?
    ) -> SidebarSessionDateInfo {
        SidebarSessionDateInfo(
            lastEngagementAt: entry?.lastUserMessageAt,
            activityDate: entry.map(AgentSessionRestoreSupport.sidebarActivityDate(for:)) ?? stashedTab.tab.lastModified
        )
    }

    private func archivedSidebarSessionMetadata(
        for stashedTabs: [StashedTab],
        lookup: ArchivedSidebarSessionLookup
    ) -> ArchivedSidebarSessionMetadata {
        var dateInfoByStashedTabID: [UUID: SidebarSessionDateInfo] = [:]
        var sessionIDByStashedTabID: [UUID: UUID] = [:]
        dateInfoByStashedTabID.reserveCapacity(stashedTabs.count)
        sessionIDByStashedTabID.reserveCapacity(stashedTabs.count)

        for stashedTab in stashedTabs {
            let entry = archivedSidebarEntry(for: stashedTab, lookup: lookup)
            dateInfoByStashedTabID[stashedTab.id] = archivedSessionDateInfo(for: stashedTab, entry: entry)
            sessionIDByStashedTabID[stashedTab.id] = stashedTab.tab.activeAgentSessionID ?? entry?.id
        }

        return ArchivedSidebarSessionMetadata(
            dateInfoByStashedTabID: dateInfoByStashedTabID,
            sessionIDByStashedTabID: sessionIDByStashedTabID
        )
    }

    func archivedSessionTabsForSidebarSnapshot(
        _ stashedTabs: [StashedTab],
        searchText: String? = nil,
        prepareSortedRows: Bool
    ) -> ArchivedSidebarSessionTabsSnapshot {
        guard !stashedTabs.isEmpty else {
            return ArchivedSidebarSessionTabsSnapshot(
                filteredTabs: [],
                sortedTabs: [],
                dateInfoByStashedTabID: [:],
                sessionIDByStashedTabID: [:]
            )
        }
        let lookup = archivedSidebarSessionLookup()
        let trimmedSearch = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filteredTabs = filteredArchivedSessionTabs(
            stashedTabs,
            searchText: searchText,
            lookup: lookup
        )
        guard prepareSortedRows else {
            return ArchivedSidebarSessionTabsSnapshot(
                filteredTabs: filteredTabs,
                sortedTabs: [],
                dateInfoByStashedTabID: [:],
                sessionIDByStashedTabID: [:]
            )
        }
        let metadata = archivedSidebarSessionMetadata(for: filteredTabs, lookup: lookup)
        let sortedTabs = sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: stashedTabs.count,
            diagnosticSearchActive: !trimmedSearch.isEmpty,
            dateInfoByID: metadata.dateInfoByStashedTabID
        )
        return ArchivedSidebarSessionTabsSnapshot(
            filteredTabs: filteredTabs,
            sortedTabs: sortedTabs,
            dateInfoByStashedTabID: metadata.dateInfoByStashedTabID,
            sessionIDByStashedTabID: metadata.sessionIDByStashedTabID
        )
    }

    func filteredArchivedSessionTabs(
        _ stashedTabs: [StashedTab],
        searchText: String? = nil
    ) -> [StashedTab] {
        filteredArchivedSessionTabs(
            stashedTabs,
            searchText: searchText,
            lookup: archivedSidebarSessionLookup()
        )
    }

    private func filteredArchivedSessionTabs(
        _ stashedTabs: [StashedTab],
        searchText: String?,
        lookup: ArchivedSidebarSessionLookup
    ) -> [StashedTab] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let trimmedSearch = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let query = AgentSessionSearchQuery.parse(trimmedSearch)
        let filteredTabs = stashedTabs.filter { stashed in
            guard shouldShowArchivedSession(for: stashed, lookup: lookup) else { return false }
            guard !query.isEmpty else { return true }
            let entry = archivedSidebarEntry(for: stashed, lookup: lookup)
            return AgentSessionSearchMatcher.matches(
                query: query,
                fields: archivedSidebarSearchFields(for: stashed, entry: entry)
            )
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.filteredArchivedTabs",
                startMS: startMS,
                fields: [
                    "filteredCount": String(filteredTabs.count),
                    "inputStashedCount": String(stashedTabs.count),
                    "searchActive": String(!trimmedSearch.isEmpty)
                ]
            )
        #endif
        return filteredTabs
    }

    /// Sorts archived tabs that have already been filtered by `filteredArchivedSessionTabs(_:searchText:)`.
    /// Use `sortedArchivedSessionTabs(_:searchText:)` when callers need the full filter + sort behavior.
    func sortedFilteredArchivedSessionTabs(_ filteredTabs: [StashedTab]) -> [StashedTab] {
        sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: filteredTabs.count,
            diagnosticSearchActive: nil,
            lookup: archivedSidebarSessionLookup()
        )
    }

    /// Sorts archived tabs that have already been filtered, preserving search attribution for DEBUG metrics.
    func sortedFilteredArchivedSessionTabs(_ filteredTabs: [StashedTab], searchActive: Bool) -> [StashedTab] {
        sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: filteredTabs.count,
            diagnosticSearchActive: searchActive,
            lookup: archivedSidebarSessionLookup()
        )
    }

    private func archivedSessionDateInfoByID(
        for filteredTabs: [StashedTab],
        lookup: ArchivedSidebarSessionLookup
    ) -> [UUID: SidebarSessionDateInfo] {
        Dictionary(
            filteredTabs.map { stashed in
                (stashed.id, archivedSessionDateInfo(for: stashed, lookup: lookup))
            },
            uniquingKeysWith: { existing, _ in existing }
        )
    }

    private func sortedFilteredArchivedSessionTabs(
        _ filteredTabs: [StashedTab],
        diagnosticInputStashedCount: Int,
        diagnosticSearchActive: Bool?,
        lookup: ArchivedSidebarSessionLookup
    ) -> [StashedTab] {
        let dateInfoByID = archivedSessionDateInfoByID(for: filteredTabs, lookup: lookup)
        return sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: diagnosticInputStashedCount,
            diagnosticSearchActive: diagnosticSearchActive,
            dateInfoByID: dateInfoByID
        )
    }

    private func sortedFilteredArchivedSessionTabs(
        _ filteredTabs: [StashedTab],
        diagnosticInputStashedCount: Int,
        diagnosticSearchActive: Bool?,
        dateInfoByID: [UUID: SidebarSessionDateInfo]
    ) -> [StashedTab] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let sortedTabs = AgentSidebarProjectionSupport.sortArchivedTabs(
            filteredTabs,
            sortConfig: ui.sessionSidebar.snapshot.sortConfig,
            dateInfoByID: dateInfoByID
        )
        #if DEBUG
            var fields = [
                "filteredCount": String(filteredTabs.count),
                "inputStashedCount": String(diagnosticInputStashedCount)
            ]
            if let diagnosticSearchActive {
                fields["searchActive"] = String(diagnosticSearchActive)
            } else {
                fields["preFiltered"] = "true"
            }
            perfRecorder.durationEvent(
                "sidebar.sortedArchivedTabs",
                startMS: startMS,
                fields: fields
            )
        #endif
        return sortedTabs
    }

    private static let emptyStashedTabSignaturesBox =
        SidebarSignatureBox<AgentSessionSidebarStashedTabSignature>(elements: [])

    private func memoizedStashedTabSignatures(
        for stashedTabs: [StashedTab]
    ) -> SidebarStashedTabSignaturesMemo {
        // Empty input never evicts the retained non-empty workspace stash memo.
        if stashedTabs.isEmpty {
            return SidebarStashedTabSignaturesMemo(
                retainedStashedTabs: [],
                boundSessionIDs: [],
                foreignWriters: [:],
                box: Self.emptyStashedTabSignaturesBox
            )
        }
        let cached = sidebarStashedTabSignaturesMemo.flatMap { memo in
            Self.sharesSidebarStorage(memo.retainedStashedTabs, stashedTabs) ? memo : nil
        }
        let boundSessionIDs = cached?.boundSessionIDs ?? Set(stashedTabs.lazy.compactMap(\.tab.activeAgentSessionID))
        let foreignWriters = sidebarWriters.resolvedForeignWriters(in: self, matching: boundSessionIDs)
        if let cached, cached.foreignWriters == foreignWriters { return cached }

        var signatures: [AgentSessionSidebarStashedTabSignature] = []
        signatures.reserveCapacity(stashedTabs.count)
        for (index, stashedTab) in stashedTabs.enumerated() {
            signatures.append(
                AgentSessionSidebarStashedTabSignature(
                    stashedTabID: stashedTab.id,
                    stashedAt: stashedTab.stashedAt,
                    rawTabName: stashedTab.tab.name,
                    tabMetadata: makeSessionSidebarTabMetadataSignature(
                        for: stashedTab.tab,
                        order: index,
                        foreignWriters: foreignWriters
                    )
                )
            )
        }
        #if DEBUG
            test_sidebarStashedTabSignatureRecomputeCount &+= 1
        #endif
        let box: SidebarSignatureBox<AgentSessionSidebarStashedTabSignature> = if let cached = sidebarStashedTabSignaturesMemo,
                                                                                  cached.signatures == signatures
        {
            cached.box
        } else {
            SidebarSignatureBox(elements: signatures)
        }
        let memo = SidebarStashedTabSignaturesMemo(
            retainedStashedTabs: stashedTabs,
            boundSessionIDs: boundSessionIDs,
            foreignWriters: foreignWriters,
            box: box
        )
        sidebarStashedTabSignaturesMemo = memo
        return memo
    }

    /// Session-linked sidebar data source for runtime behavior and navigation.
    /// Include foreground Agent drafts alongside bound sessions, keeping ordinary compose tabs hidden.
    func sidebarSessions(for tabs: [ComposeTabState]) -> [SidebarSession] {
        #if DEBUG
            test_sidebarSessionRowsRequestCount &+= 1
        #endif
        return buildSidebarSessions(
            for: tabs,
            workspaceID: workspaceManager?.activeWorkspaceID,
            includeComposeTabsWithoutAgentSessions: false
        )
    }

    /// Presentation data source for the active Agent Chats list.
    func agentChatsSidebarSessions(for tabs: [ComposeTabState]) -> [SidebarSession] {
        buildSidebarSessions(
            for: tabs,
            workspaceID: workspaceManager?.activeWorkspaceID,
            includeComposeTabsWithoutAgentSessions: true
        )
    }

    func sidebarRunState(for row: SidebarSession, in projection: SidebarListProjection) -> AgentSessionRunState {
        guard let id = row.sessionID else { return .idle }
        if let local = sessions[row.tabID] {
            return local.activeAgentSessionID == id ? local.runState : .idle
        }
        guard let writer = projection.foreignWriters[row.tabID], writer.identity.sessionID == id,
              writer.identity.workspaceID == sidebarRuntimeWorkspaceID else { return .idle }
        return writer.state
    }

    private func sidebarUnsentForegroundDraftTabIDs(
        for workspaceID: UUID?,
        unboundCandidates: [(id: UUID, isForegroundAgentDraft: Bool)]
    ) -> Set<UUID> {
        guard let workspaceID, sidebarRuntimeWorkspaceID == workspaceID, !unboundCandidates.isEmpty else {
            return []
        }
        var result: Set<UUID> = []
        for candidate in unboundCandidates {
            if let live = sessions[candidate.id] {
                if live.localConversationOrigin == .foregroundDraft {
                    result.insert(candidate.id)
                }
            } else if candidate.isForegroundAgentDraft {
                result.insert(candidate.id)
            }
        }
        return result
    }

    private func buildSidebarSessions(
        for tabs: [ComposeTabState],
        workspaceID: UUID?,
        includeComposeTabsWithoutAgentSessions: Bool,
        precomputedComposeMemo: SidebarComposeTabSignaturesMemo? = nil
    ) -> [SidebarSession] {
        let restorePresentation = sidebarRestorePresentationKey
        let composeMemo = precomputedComposeMemo ?? memoizedComposeTabMetadataSignatures(for: tabs)
        let unsentForegroundDraftTabIDs = sidebarUnsentForegroundDraftTabIDs(
            for: workspaceID,
            unboundCandidates: composeMemo.unboundDraftCandidates
        )
        let cacheKey = SidebarSessionRowsCacheKey(
            workspaceID: workspaceID,
            rowContentRevision: ui.sessionSidebar.snapshot.rowContentRevision,
            tabMetadataSignatures: composeMemo.box,
            restorePresentation: restorePresentation,
            unsentForegroundDraftTabIDs: unsentForegroundDraftTabIDs
        )
        let cachedRows = includeComposeTabsWithoutAgentSessions
            ? agentChatsSidebarRowsCache
            : sidebarSessionRowsCache
        if let cachedRows, cachedRows.key == cacheKey { return cachedRows.rows }
        if !includeComposeTabsWithoutAgentSessions, let superset = agentChatsSidebarRowsCache, superset.key == cacheKey {
            let filtered = AgentModeSidebarSessionBuilder.filterSessionBackedRows(
                superset.rows,
                unsentForegroundDraftTabIDs: unsentForegroundDraftTabIDs
            )
            sidebarSessionRowsCache = (cacheKey, filtered)
            return filtered
        }
        guard !restorePresentation.isOwnerPending else {
            if includeComposeTabsWithoutAgentSessions { agentChatsSidebarRowsCache = (cacheKey, []) } else { sidebarSessionRowsCache = (cacheKey, []) }
            return []
        }

        let currentIndex = ownerValidatedSessionIndex
        let authoritativeSessionIDByTabID = Dictionary(
            uniqueKeysWithValues: tabs.compactMap { tab in
                authoritativeSessionID(for: tab).map { (tab.id, $0) }
            }
        )
        let rowTabs: [ComposeTabState]
        if includeComposeTabsWithoutAgentSessions {
            rowTabs = tabs
        } else {
            let indexEntriesByTabID = Dictionary(grouping: currentIndex.values, by: \.tabID)
            let explicitTabIDBySessionID = Dictionary(
                authoritativeSessionIDByTabID.map { ($0.value, $0.key) },
                uniquingKeysWith: { _, latest in latest }
            )
            rowTabs = tabs.filter { tab in
                if authoritativeSessionIDByTabID[tab.id] != nil
                    || unsentForegroundDraftTabIDs.contains(tab.id)
                {
                    return true
                }
                let candidateEntries = (indexEntriesByTabID[tab.id] ?? []).filter { entry in
                    guard let explicitTabID = explicitTabIDBySessionID[entry.id] else { return true }
                    return explicitTabID == tab.id
                }
                return AgentModeSidebarSessionBuilder.preferredSidebarEntry(
                    for: tab.id,
                    tabName: tab.name,
                    entries: candidateEntries
                ) != nil
            }
        }
        let liveSessions = sidebarRuntimeWorkspaceID == workspaceID ? sessions : [:]
        let foreignWriters: [UUID: AgentSessionRuntimeStore.WriterRunState] = composeMemo.foreignWriters.isEmpty
            ? [:]
            : AgentSidebarWriterObserver.projection(for: composeMemo.signatures, workspaceID: workspaceID)
        let rows = AgentModeSidebarSessionBuilder(
            allTabs: tabs,
            rowTabs: rowTabs,
            sessions: liveSessions,
            foreignWriters: foreignWriters,
            authoritativeSessionIDByTabID: authoritativeSessionIDByTabID,
            sessionIndex: currentIndex,
            sessionListSortDates: ownerValidatedSessionListSortDates,
            restoreBaseline: ownerValidatedSidebarRestoreBaseline,
            mcpControlledTabIDs: mcpControlledTabIDs,
            perfRecorder: perfRecorder
        ).build()
        if includeComposeTabsWithoutAgentSessions {
            agentChatsSidebarRowsCache = (cacheKey, rows)
        } else {
            sidebarSessionRowsCache = (cacheKey, rows)
        }
        #if DEBUG
            test_sidebarSessionRowsBuildCount &+= 1
        #endif
        return rows
    }

    /// Keys the collapse control folds in the selected tab, in that tab's own namespace.
    func collapsibleSidebarThreadKeys(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource _: String? = nil
    ) -> [AgentSidebarThreadKey] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return collapsibleSidebarThreadKeys(
            in: sidebarSessions(for: tabs),
            currentTabID: currentTabID,
            searchText: searchText
        )
    }

    func collapsibleSidebarThreadKeys(
        in canonicalRows: [SidebarSession],
        currentTabID: UUID?,
        searchText: String
    ) -> [AgentSidebarThreadKey] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !canonicalRows.isEmpty
        else { return [] }
        let tab = ui.sessionSidebar.snapshot.sidebarTab
        if tab == .overseers {
            return sidebarOverseerPresentation(
                canonicalRows,
                liveRelations: sidebarLiveOverseerRelations(),
                searchText: "",
                currentTabID: currentTabID
            ).renderedRows.compactMap { $0.session.hasThreadChildren ? $0.session.threadKey : nil }
        }
        let rows = sidebarRows(canonicalRows, in: tab)
        return rows.indices.compactMap { index in
            let nextIndex = rows.index(after: index)
            guard nextIndex < rows.endIndex,
                  rows[nextIndex].depth > rows[index].depth
            else { return nil }
            return sidebarThreadKey(for: rows[index], in: tab)
        }
    }

    /// A row's fold key in `tab`. All uses the shared thread namespace; the filter tabs fold
    /// independently so a thread folded on All cannot hide a match.
    private func sidebarThreadKey(for row: SidebarSession, in tab: AgentSidebarTab) -> AgentSidebarThreadKey {
        switch tab {
        case .pinned, .active:
            .filteredThread(tab: tab, tabID: row.tabID)
        case .all, .overseers:
            .key(sessionID: row.sessionID, tabID: row.tabID)
        }
    }

    func defaultCollapsedSidebarThreadKeys(
        for tabs: [ComposeTabState],
        searchText: String
    ) -> [AgentSidebarThreadKey] {
        defaultCollapsedSidebarThreadKeys(
            in: sidebarSessions(for: tabs),
            searchText: searchText
        )
    }

    private func defaultCollapsedSidebarThreadKeys(
        in rows: [SidebarSession],
        searchText: String
    ) -> [AgentSidebarThreadKey] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return rows.indices.compactMap { index -> AgentSidebarThreadKey? in
            let nextIndex = rows.index(after: index)
            guard rows[index].depth > 0,
                  nextIndex < rows.endIndex,
                  rows[nextIndex].depth > rows[index].depth
            else { return nil }
            return AgentSidebarThreadKey.key(sessionID: rows[index].sessionID, tabID: rows[index].tabID)
        }
    }

    private func archivedSidebarProjection(
        workspaceID: UUID?,
        stashedTabs: [StashedTab],
        stashedTabSignatures: SidebarSignatureBox<AgentSessionSidebarStashedTabSignature>,
        sidebarSnapshot: AgentSessionSidebarSnapshot,
        archivedSessionsExpanded: Bool,
        restorePresentation: SidebarRestorePresentationKey,
        dateSectionNow: Date,
        dateSectionDayBoundaries: AgentSidebarDateSectionBucket.DayBoundaries
    ) -> ArchivedSidebarProjection {
        let isAllTab = sidebarSnapshot.sidebarTab == .all
        let key = ArchivedSidebarProjectionCacheKey(
            workspaceID: workspaceID,
            rowContentRevision: sidebarSnapshot.rowContentRevision,
            searchText: sidebarSnapshot.searchText,
            sortConfig: sidebarSnapshot.sortConfig,
            isAllTab: isAllTab,
            stashedTabSignatures: stashedTabSignatures,
            archivedSessionsExpanded: archivedSessionsExpanded,
            restorePresentation: restorePresentation,
            dateSectionDayBoundaries: dateSectionDayBoundaries
        )
        if let cached = archivedSidebarProjectionCache, cached.key == key {
            return cached.projection
        }

        let archivedTabsInput = restorePresentation.isOwnerPending || !isAllTab ? [] : stashedTabs
        let archivedSessionTabs = archivedSessionTabsForSidebarSnapshot(
            archivedTabsInput,
            searchText: sidebarSnapshot.searchText,
            prepareSortedRows: archivedSessionsExpanded
        )
        let renderedArchivedRows: [AgentSidebarRenderedArchivedRow]
        if archivedSessionsExpanded, !archivedSessionTabs.sortedTabs.isEmpty {
            let dateInfoByID = archivedSessionTabs.dateInfoByStashedTabID
            if sidebarSnapshot.sortConfig.mode.usesDateBuckets {
                let sections = AgentSidebarDateSectionBuilder.archivedSections(
                    for: archivedSessionTabs.sortedTabs,
                    now: dateSectionNow,
                    dateInfo: { dateInfoByID[$0.id] ?? self.archivedSessionDateInfo(for: $0) },
                    perfRecorder: perfRecorder
                )
                renderedArchivedRows = AgentSidebarDateSectionBuilder.renderedArchivedRows(for: sections)
            } else {
                renderedArchivedRows = archivedSessionTabs.sortedTabs.map { stashed in
                    let info = dateInfoByID[stashed.id] ?? self.archivedSessionDateInfo(for: stashed)
                    return AgentSidebarRenderedArchivedRow(
                        row: AgentSidebarArchivedDateRow(stashed: stashed, dateInfo: info),
                        showsHeader: false,
                        isFirstHeader: false,
                        headerTitle: ""
                    )
                }
            }
        } else {
            renderedArchivedRows = []
        }

        let projection = ArchivedSidebarProjection(
            tabsForHeader: archivedSessionTabs.filteredTabs,
            tabsForRows: archivedSessionTabs.sortedTabs,
            dateInfoByStashedTabID: archivedSessionTabs.dateInfoByStashedTabID,
            sessionIDByStashedTabID: archivedSessionTabs.sessionIDByStashedTabID,
            renderedRows: renderedArchivedRows
        )
        archivedSidebarProjectionCache = (key, projection)
        #if DEBUG
            test_archivedSidebarProjectionBuildCount &+= 1
        #endif
        return projection
    }

    /// Memoized projection consumed by the SwiftUI list. The key names every
    /// correctness input that can change rows: authoritative sidebar generation,
    /// search/collapse/attention state, workspace identity, compose/stashed tab state,
    /// archive expansion, and the calendar day boundary.
    func sidebarListProjection(
        workspaceID: UUID?,
        composeTabs: [ComposeTabState],
        stashedTabs: [StashedTab],
        currentTabID: UUID?,
        sidebarSnapshot: AgentSessionSidebarSnapshot,
        archivedSessionsExpanded: Bool,
        showComposeTabsWithoutAgentSessions: Bool
    ) -> SidebarListProjection {
        let isOverseersTab = sidebarSnapshot.sidebarTab == .overseers
        let liveOverseerRelations = isOverseersTab ? sidebarLiveOverseerRelations() : []
        let liveAttentionRunStates: [UUID: AgentSessionRunState] = sidebarSnapshot.sortConfig.mode == .attention
            ? sessions.mapValues(\.runState)
            : [:]
        let composeMemo = memoizedComposeTabMetadataSignatures(for: composeTabs)
        let stashedMemo = memoizedStashedTabSignatures(for: stashedTabs)
        let restorePresentation = sidebarRestorePresentationKey
        let dateSectionNow = sidebarSnapshot.calendarDay
        let dateSectionDayBoundaries = AgentSidebarDateSectionBucket.DayBoundaries(now: dateSectionNow)
        let key = SidebarListProjectionCacheKey(
            workspaceID: workspaceID,
            sidebarSnapshot: sidebarSnapshot,
            composeTabMetadataSignatures: composeMemo.box,
            stashedTabSignatures: stashedMemo.box,
            archivedSessionsExpanded: archivedSessionsExpanded,
            showComposeTabsWithoutAgentSessions: showComposeTabsWithoutAgentSessions,
            restorePresentation: restorePresentation,
            dateSectionDayBoundaries: dateSectionDayBoundaries,
            liveOverseerRelations: liveOverseerRelations,
            liveActiveTabIDs: sidebarSnapshot.sidebarTab == .active ? sidebarLiveActiveTabIDs() : [],
            liveAttentionRunStates: liveAttentionRunStates,
            unsentForegroundDraftTabIDs: sidebarUnsentForegroundDraftTabIDs(
                for: workspaceID,
                unboundCandidates: composeMemo.unboundDraftCandidates
            )
        )
        if let cached = sidebarListProjectionCache,
           cached.key == key,
           cached.currentTabID == currentTabID
           || (
               !cached.currentTabIDAffectsCollapsedPresentation
                   && (currentTabID.map { !cached.collapsedSensitiveTabIDs.contains($0) } ?? true)
           )
        {
            return cached.projection
        }

        let existingSelectionIdentities = Set(
            composeTabs.map { AgentSidebarSelectionIdentity.active(tabID: $0.id) }
                + stashedTabs.map {
                    AgentSidebarSelectionIdentity.archived(stashedTabID: $0.id, tabID: $0.tab.id)
                }
        )
        let canonicalRows = buildSidebarSessions(
            for: composeTabs,
            workspaceID: workspaceID,
            includeComposeTabsWithoutAgentSessions: showComposeTabsWithoutAgentSessions,
            precomputedComposeMemo: composeMemo
        )
        let isRestoringBaseline = restorePresentation.baselineRevision != nil
        // The Overseers tab has its own one-level layout (sessions may appear under several
        // overseers); every other tab keeps the ordinary pipeline below untouched.
        let overseerPresentation = isOverseersTab
            ? sidebarOverseerPresentation(
                canonicalRows,
                liveRelations: liveOverseerRelations,
                searchText: sidebarSnapshot.searchText,
                currentTabID: currentTabID
            )
            : nil
        let filteredSessions: [SidebarSession]
        let renderedActiveRows: [AgentSidebarRenderedActiveRow]
        let sectionSummaries: [AgentSidebarSectionID: AgentSidebarSectionSummary]
        let rootTabIDsBySection: [AgentSidebarSectionID: [UUID]]
        let activeSectionOrder: [AgentSidebarSectionID]
        var currentTabIDAffectsCollapsedPresentation: Bool
        var collapsedSensitiveTabIDs: Set<UUID>

        if let overseerPresentation {
            filteredSessions = overseerPresentation.orderedUniqueSessions
            renderedActiveRows = overseerPresentation.renderedRows
            sectionSummaries = [:]
            rootTabIDsBySection = [:]
            activeSectionOrder = Array(Set(overseerPresentation.renderedRows.compactMap(\.sectionID)))
            currentTabIDAffectsCollapsedPresentation = overseerPresentation.currentTabIDAffectsCollapsedPresentation
            collapsedSensitiveTabIDs = overseerPresentation.collapsedSensitiveTabIDs
        } else {
            let filteredResult = filteredSidebarSessionsWithCollapseMetadata(
                canonicalRows,
                inputTabCount: composeTabs.count,
                currentTabID: currentTabID,
                searchText: sidebarSnapshot.searchText,
                diagnosticSource: "listProjection"
            )
            filteredSessions = filteredResult.sessions
            let sectionPlan = AgentSidebarDateSectionBuilder.renderedSectionPlan(
                for: filteredSessions,
                sortConfig: sidebarSnapshot.sortConfig,
                collapsedSections: sidebarSnapshot.collapsedSections,
                searchText: sidebarSnapshot.searchText,
                currentTabID: currentTabID,
                attentionTabIDs: Set(sidebarSnapshot.attentionRunStateByTabID.keys),
                isRestoringBaseline: isRestoringBaseline,
                now: dateSectionNow,
                perfRecorder: perfRecorder
            )
            renderedActiveRows = sectionPlan.renderedRows
            sectionSummaries = sectionPlan.summaries
            rootTabIDsBySection = sectionPlan.rootTabIDsBySection
            activeSectionOrder = sectionPlan.sectionOrder
            currentTabIDAffectsCollapsedPresentation = filteredResult.currentTabIDForcedOpenCollapsedBranch
                || sectionPlan.collapsedSectionContainsActive
            collapsedSensitiveTabIDs = filteredResult.collapsedHiddenTabIDs.union(sectionPlan.collapsedSectionTabIDs)
        }

        let archivedProjection = archivedSidebarProjection(
            workspaceID: workspaceID,
            stashedTabs: stashedTabs,
            stashedTabSignatures: stashedMemo.box,
            sidebarSnapshot: sidebarSnapshot,
            archivedSessionsExpanded: archivedSessionsExpanded,
            restorePresentation: restorePresentation,
            dateSectionNow: dateSectionNow,
            dateSectionDayBoundaries: dateSectionDayBoundaries
        )
        let displayedActiveTabIDs: [UUID] = if isOverseersTab {
            filteredSessions.map(\.tabID)
        } else {
            renderedActiveRows.compactMap { $0.hidesRow ? nil : $0.session.tabID }
        }
        let renderedSelectionOrder = displayedActiveTabIDs.map {
            AgentSidebarSelectionIdentity.active(tabID: $0)
        } + archivedProjection.tabsForRows.map {
            AgentSidebarSelectionIdentity.archived(stashedTabID: $0.id, tabID: $0.tab.id)
        }
        assert(Set(renderedSelectionOrder).count == renderedSelectionOrder.count)

        let orgMetadata = AgentSidebarProjectionSupport.workspaceOrganizationMetadata(for: composeTabs)
        let projectionForeignWriters: [UUID: AgentSessionRuntimeStore.WriterRunState] = composeMemo.foreignWriters.isEmpty
            ? [:]
            : AgentSidebarWriterObserver.projection(for: composeMemo.signatures, workspaceID: workspaceID)
        let projection = SidebarListProjection(
            workspaceID: workspaceID,
            foreignWriters: projectionForeignWriters,
            isOwnerPending: restorePresentation.isOwnerPending,
            filteredSessions: filteredSessions,
            renderedActiveRows: renderedActiveRows,
            sectionSummaries: sectionSummaries,
            rootTabIDsBySection: rootTabIDsBySection,
            availableSectionIDs: activeSectionOrder + (archivedProjection.tabsForHeader.isEmpty ? [] : [.archived]),
            availableGroupNames: orgMetadata.groupNames,
            hasManualOrder: orgMetadata.hasManualOrder,
            isRestoringBaseline: isRestoringBaseline,
            archivedSessionTabsForHeader: archivedProjection.tabsForHeader,
            archivedSessionTabsForRows: archivedProjection.tabsForRows,
            renderedArchivedRows: archivedProjection.renderedRows,
            archivedDateInfoByStashedTabID: archivedProjection.dateInfoByStashedTabID,
            archivedSessionIDByStashedTabID: archivedProjection.sessionIDByStashedTabID,
            defaultCollapseSeedKeys: isOverseersTab ? [] : defaultCollapsedSidebarThreadKeys(
                in: canonicalRows,
                searchText: sidebarSnapshot.searchText
            ),
            existingSelectionIdentities: existingSelectionIdentities,
            renderedSelectionOrder: renderedSelectionOrder,
            overseerRenderedRows: overseerPresentation?.renderedRows
        )
        sidebarListProjectionCache = SidebarListProjectionCacheEntry(
            key: key,
            currentTabID: currentTabID,
            currentTabIDAffectsCollapsedPresentation: currentTabIDAffectsCollapsedPresentation,
            collapsedSensitiveTabIDs: collapsedSensitiveTabIDs,
            projection: projection
        )
        #if DEBUG
            test_sidebarListProjectionBuildCount &+= 1
        #endif
        return projection
    }

    func sidebarBulkMutationTargets(
        selection: Set<AgentSidebarSelectionIdentity>,
        selectionWorkspaceID: UUID?,
        projection: SidebarListProjection,
        composeTabs: [ComposeTabState],
        stashedTabs: [StashedTab]
    ) -> SidebarBulkMutationTargets? {
        guard let workspaceID = projection.workspaceID,
              selectionWorkspaceID == workspaceID
        else { return nil }
        let validSelection = selection.intersection(projection.renderedSelectionOrder)
        guard validSelection == selection else { return nil }
        let activeRowsByID = Dictionary(uniqueKeysWithValues: projection.filteredSessions.map { ($0.tabID, $0) })
        let composeTabsByID = Dictionary(uniqueKeysWithValues: composeTabs.map { ($0.id, $0) })
        let archivedTabsByID = Dictionary(uniqueKeysWithValues: stashedTabs.map { ($0.id, $0) })
        var activeIDs: Set<UUID> = []
        var archivedTargets: Set<PromptViewModel.ArchivedTabMutationTarget> = []
        var stashIDs: Set<UUID> = []
        var pinIDs: Set<UUID> = []
        var unpinIDs: Set<UUID> = []

        for identity in validSelection {
            switch identity {
            case let .active(tabID):
                guard let row = activeRowsByID[tabID], let tab = composeTabsByID[tabID] else { return nil }
                activeIDs.insert(tabID)
                if row.canStash { stashIDs.insert(tabID) }
                if tab.isPinned { unpinIDs.insert(tabID) } else { pinIDs.insert(tabID) }
            case let .archived(stashedTabID, tabID):
                guard archivedTabsByID[stashedTabID]?.tab.id == tabID else { return nil }
                archivedTargets.insert(.init(stashedTabID: stashedTabID, tabID: tabID))
            }
        }

        return SidebarBulkMutationTargets(
            workspaceID: workspaceID,
            activeDeleteTabIDs: activeIDs,
            archivedDeleteTargets: archivedTargets,
            stashTabIDs: stashIDs,
            pinTabIDs: pinIDs,
            unpinTabIDs: unpinIDs
        )
    }

    func filteredSidebarSessions(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        diagnosticSource: String? = nil
    ) -> [SidebarSession] {
        filteredSidebarSessions(
            sidebarSessions(for: tabs),
            inputTabCount: tabs.count,
            currentTabID: currentTabID,
            searchText: searchText ?? sessionSidebarSearchText,
            diagnosticSource: diagnosticSource ?? "unknown"
        )
    }

    private func filteredSidebarSessions(
        _ canonicalSessions: [SidebarSession],
        inputTabCount: Int,
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource: String
    ) -> [SidebarSession] {
        filteredSidebarSessionsWithCollapseMetadata(
            canonicalSessions,
            inputTabCount: inputTabCount,
            currentTabID: currentTabID,
            searchText: searchText,
            diagnosticSource: diagnosticSource
        ).sessions
    }

    private func filteredSidebarSessionsWithCollapseMetadata(
        _ canonicalSessions: [SidebarSession],
        inputTabCount: Int,
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource: String
    ) -> AgentSidebarProjectionSupport.ThreadCollapseResult {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        if ui.sessionSidebar.snapshot.sidebarTab == .overseers {
            let presentation = sidebarOverseerPresentation(
                canonicalSessions,
                liveRelations: sidebarLiveOverseerRelations(),
                searchText: searchText,
                currentTabID: currentTabID
            )
            return AgentSidebarProjectionSupport.ThreadCollapseResult(
                sessions: presentation.orderedUniqueSessions,
                currentTabIDForcedOpenCollapsedBranch: presentation.currentTabIDAffectsCollapsedPresentation,
                collapsedHiddenTabIDs: presentation.collapsedSensitiveTabIDs
            )
        }
        // The All tab passes rows through untouched; other tabs narrow them before search.
        let sortedSessions = sidebarRows(canonicalSessions, in: ui.sessionSidebar.snapshot.sidebarTab)
        let source = diagnosticSource.isEmpty ? "unknown" : diagnosticSource
        let effectiveSearchText = searchText
        let searchTrimmed = effectiveSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let result: AgentSidebarProjectionSupport.ThreadCollapseResult
        if searchTrimmed.isEmpty {
            // Search normalization is demand-driven. Release the last active
            // query's materialized fields when search deactivates so a large
            // workspace does not retain them indefinitely.
            sidebarSearchFieldsMemo.removeAll(keepingCapacity: true)
            result = sidebarRowsApplyingThreadCollapse(
                sortedSessions,
                currentTabID: currentTabID,
                searchText: effectiveSearchText,
                diagnosticSource: source
            )
        } else {
            // Build session ID lookup for ancestor inclusion
            let sessionByID: [UUID: SidebarSession] = Dictionary(
                sortedSessions.compactMap { s -> (UUID, SidebarSession)? in
                    guard let sid = s.sessionID else { return nil }
                    return (sid, s)
                },
                uniquingKeysWith: { _, new in new }
            )

            let query = AgentSessionSearchQuery.parse(searchTrimmed)
            let materializedSearchFields = sidebarSearchFields(for: sortedSessions)

            // Collect direct matches and include their ancestor chain so matching
            // child sessions remain visible in threaded context. Do not inject
            // the active session unless it is an actual match; otherwise sidebar
            // search presents false positives for arbitrary queries.
            var matchedIDs = Set<UUID>()
            for (session, fields) in zip(sortedSessions, materializedSearchFields) {
                if AgentSessionSearchMatcher.matches(query: query, fields: fields) {
                    matchedIDs.insert(session.id)
                    var cursor = session.parentSessionID
                    var visitedSessionIDs: Set<UUID> = []
                    while let pid = cursor,
                          visitedSessionIDs.insert(pid).inserted,
                          let parent = sessionByID[pid]
                    {
                        matchedIDs.insert(parent.id)
                        cursor = parent.parentSessionID
                    }
                }
            }

            let filtered = sortedSessions.filter { matchedIDs.contains($0.id) }
            result = sidebarRowsApplyingThreadCollapse(
                filtered,
                currentTabID: currentTabID,
                searchText: effectiveSearchText,
                diagnosticSource: source
            )
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.filteredSessions",
                startMS: startMS,
                fields: [
                    "canonicalCount": String(sortedSessions.count),
                    "currentTabID": perfRecorder.shortID(currentTabID),
                    "filteredCount": String(result.sessions.count),
                    "inputTabCount": String(inputTabCount),
                    "searchActive": String(!searchTrimmed.isEmpty),
                    "source": source
                ]
            )
        #endif
        return result
    }

    /// Live oversight pairs in this window, flattened to session IDs. O(links).
    func sidebarLiveOverseerRelations() -> Set<AgentSidebarOverseerRelation> {
        var relations = Set<AgentSidebarOverseerRelation>()
        for props in monitorPillPropsByEndpoint.values {
            guard let localSessionID = props.endpoint?.sessionID ?? props.sessionID else { continue }
            for row in props.outbound where row.targetSessionID != localSessionID {
                relations.insert(.init(overseerSessionID: localSessionID, overseenSessionID: row.targetSessionID))
            }
            for row in props.inbound where row.observerSessionID != localSessionID {
                relations.insert(.init(overseerSessionID: row.observerSessionID, overseenSessionID: localSessionID))
            }
        }
        return relations
    }

    /// Live links plus lane provenance (a lane's creator oversees it), deduplicated.
    func sidebarOverseerRelations(
        for rows: [SidebarSession],
        liveRelations: Set<AgentSidebarOverseerRelation>
    ) -> Set<AgentSidebarOverseerRelation> {
        var relations = liveRelations
        for row in rows {
            guard let sessionID = row.sessionID, let creator = row.createdByOverseerSessionID, creator != sessionID else { continue }
            relations.insert(.init(overseerSessionID: creator, overseenSessionID: sessionID))
        }
        return relations
    }

    /// The Overseers tab: overseer groups one level deep, then "Overseen elsewhere".
    func sidebarOverseerPresentation(
        _ canonicalRows: [SidebarSession],
        liveRelations: Set<AgentSidebarOverseerRelation>,
        searchText: String,
        currentTabID: UUID?
    ) -> AgentSidebarOverseerPresentation {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var matchesSearch: ((SidebarSession) -> Bool)?
        if !trimmed.isEmpty {
            let query = AgentSessionSearchQuery.parse(trimmed)
            let fields = sidebarSearchFields(for: canonicalRows)
            let matched = Set(zip(canonicalRows, fields).compactMap { row, fields in
                AgentSessionSearchMatcher.matches(query: query, fields: fields) ? row.tabID : nil
            })
            matchesSearch = { matched.contains($0.tabID) }
        } else {
            sidebarSearchFieldsMemo.removeAll(keepingCapacity: true)
        }
        let snapshot = ui.sessionSidebar.snapshot
        return AgentSidebarOverseerSectionBuilder.build(
            rows: canonicalRows,
            relations: sidebarOverseerRelations(for: canonicalRows, liveRelations: liveRelations),
            matchesSearch: matchesSearch,
            collapsedKeys: snapshot.collapsedThreadKeys,
            collapsedSections: snapshot.collapsedSections,
            currentTabID: currentTabID,
            attentionTabIDs: Set(snapshot.attentionRunStateByTabID.keys),
            sortConfig: snapshot.sortConfig,
            attentionStates: snapshot.attentionRunStateByTabID,
            liveStates: snapshot.sortConfig.mode == .attention ? sessions.mapValues(\.runState) : [:]
        )
    }

    /// Narrows rows to one filter tab, keeping each match's parent chain for context (as search
    /// does). `.all` returns `rows` unchanged.
    func sidebarRows(_ rows: [SidebarSession], in tab: AgentSidebarTab) -> [SidebarSession] {
        guard tab != .all else { return rows }
        let needsUser: Set<UUID> = tab == .active
            ? Set(ui.sessionSidebar.snapshot.attentionRunStateByTabID.compactMap { tabID, state in
                AgentSessionSidebarUIStore.needsUser(state) ? tabID : nil
            })
            : []
        let overseers: Set<UUID> = tab == .overseers
            ? Set(
                sidebarOverseerRelations(for: rows, liveRelations: sidebarLiveOverseerRelations())
                    .flatMap { [$0.overseerSessionID, $0.overseenSessionID] }
            )
            : []
        return Self.sidebarRows(
            rows,
            in: tab,
            needsUserTabIDs: needsUser,
            overseerSessionIDs: overseers,
            liveRunStateByTabID: tab == .active ? sessions.mapValues(\.runState) : [:]
        )
    }

    /// Tabs whose live session is running or waiting. Rows are not rebuilt on run-state changes,
    /// so the Active tab reads this (and the projection cache keys on it) instead of row snapshots.
    func sidebarLiveActiveTabIDs() -> Set<UUID> {
        Set(sessions.compactMap { tabID, session in session.runState.isActive ? tabID : nil })
    }

    static func sidebarRows(
        _ rows: [SidebarSession],
        in tab: AgentSidebarTab,
        needsUserTabIDs: Set<UUID>,
        overseerSessionIDs: Set<UUID>,
        liveRunStateByTabID: [UUID: AgentSessionRunState] = [:]
    ) -> [SidebarSession] {
        AgentSidebarProjectionSupport.filterRowsByTab(
            rows,
            in: tab,
            needsUserTabIDs: needsUserTabIDs,
            overseerSessionIDs: overseerSessionIDs,
            liveRunStateByTabID: liveRunStateByTabID
        )
    }

    /// Stored collapsed keys plus currently eligible default-collapse keys not yet handled (§5.6). The
    /// first released projection is therefore already collapsed; the view's later seeding task only
    /// persists the handled set and cannot move rows, paging or sections.
    func effectiveCollapsedSidebarThreadKeys(
        in rows: [SidebarSession],
        searchText: String
    ) -> Set<AgentSidebarThreadKey> {
        let snapshot = ui.sessionSidebar.snapshot
        let pendingDefaults = defaultCollapsedSidebarThreadKeys(in: rows, searchText: searchText)
            .filter { !snapshot.defaultCollapsedThreadKeysHandled.contains($0) }
        guard !pendingDefaults.isEmpty else { return snapshot.collapsedThreadKeys }
        return snapshot.collapsedThreadKeys.union(pendingDefaults)
    }

    private func sidebarRowsApplyingThreadCollapse(
        _ rows: [SidebarSession],
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource: String
    ) -> AgentSidebarProjectionSupport.ThreadCollapseResult {
        // Rank whole matched threads before hiding descendants. Expanding a failed or
        // running child must not move its parent to a different attention tier.
        let snapshot = ui.sessionSidebar.snapshot
        let sorted = sidebarRestorePresentationKey.baselineRevision == nil
            ? AgentSidebarRowSorter.sort(
                rows, config: snapshot.sortConfig,
                attentionRunStateByTabID: snapshot.attentionRunStateByTabID,
                liveRunStateByTabID: snapshot.sortConfig.mode == .attention ? sessions.mapValues(\.runState) : [:]
            )
            : rows
        return AgentSidebarProjectionSupport.applyThreadCollapseWithMetadata(
            sorted,
            sidebarTab: ui.sessionSidebar.snapshot.sidebarTab,
            collapsedThreadKeys: effectiveCollapsedSidebarThreadKeys(in: rows, searchText: searchText),
            attentionByTabID: ui.sessionSidebar.snapshot.attentionRunStateByTabID,
            currentTabID: currentTabID,
            searchText: searchText,
            diagnosticSource: diagnosticSource,
            perfRecorder: perfRecorder
        )
    }

    /// Materializes normalized search fields for `rows`, reusing previously
    /// materialized values whose source inputs are unchanged.
    ///
    /// Returns one entry per element of `rows`, positionally aligned, so callers
    /// index the result by position rather than by row id. That keeps the lookup
    /// total: there is no missing-key case, and therefore no uncounted fallback
    /// that could bypass the memo and under-report the materialization counter.
    ///
    /// The memo is owned by this view model (main actor) and is replaced by the
    /// current row set on every call, so it cannot outgrow the visible sidebar or
    /// retain fields for rows that no longer exist.
    func sidebarSearchFields(for rows: [SidebarSession]) -> [AgentSessionSearchFields] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        var refreshed: [UUID: (source: AgentSessionSearchFieldSource, fields: AgentSessionSearchFields)] = [:]
        refreshed.reserveCapacity(rows.count)
        var result: [AgentSessionSearchFields] = []
        result.reserveCapacity(rows.count)
        var materializedCount = 0
        for row in rows {
            if let cached = sidebarSearchFieldsMemo[row.id], cached.source == row.searchFieldSource {
                refreshed[row.id] = cached
                result.append(cached.fields)
                continue
            }
            let fields = row.makeSearchFields()
            materializedCount += 1
            #if DEBUG
                test_sidebarSearchFieldsMaterializationCount &+= 1
            #endif
            refreshed[row.id] = (row.searchFieldSource, fields)
            result.append(fields)
        }
        sidebarSearchFieldsMemo = refreshed
        #if DEBUG
            // Emitted only on the active-search path. Absence of this event while
            // the sidebar is in use is the live signal that an inactive search box
            // normalized nothing. Counts only — no titles, paths, or ids.
            perfRecorder.increment(
                "sidebar.searchFields.materialized",
                by: materializedCount
            )
            perfRecorder.durationEvent(
                "sidebar.searchFieldsMaterialize",
                startMS: startMS,
                fields: [
                    "rowCount": String(rows.count),
                    "materializedCount": String(materializedCount),
                    "reusedCount": String(rows.count - materializedCount)
                ]
            )
        #endif
        return result
    }

    func adjacentSidebarSessionTabID(
        from activeTabID: UUID?,
        forward: Bool,
        in tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        parentsOnly: Bool = false
    ) -> UUID? {
        if parentsOnly, ui.sessionSidebar.snapshot.sidebarTab == .overseers {
            // An overseer may also appear earlier as a child. Parent navigation needs both
            // occurrences, while ordinary selection and shortcuts keep the first one.
            let presentation = sidebarOverseerPresentation(
                sidebarSessions(for: tabs), liveRelations: sidebarLiveOverseerRelations(),
                searchText: searchText ?? sessionSidebarSearchText, currentTabID: currentTabID
            )
            return Self.adjacentParentSidebarSessionTabID(
                from: activeTabID, forward: forward, rows: presentation.renderedRows.filter { !$0.hidesRow }.map(\.session)
            )
        }
        let filtered = filteredSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText
        )
        let effectiveSearchText = searchText ?? sessionSidebarSearchText
        let displayed = sidebarDisplayOrder(filtered, searchText: effectiveSearchText)
        if parentsOnly {
            return Self.adjacentParentSidebarSessionTabID(from: activeTabID, forward: forward, rows: displayed)
        }
        let orderedTabIDs = displayed.map(\.tabID)
        guard !orderedTabIDs.isEmpty else { return nil }
        guard orderedTabIDs.count > 1 else { return orderedTabIDs.first }
        guard let activeTabID,
              let currentIndex = orderedTabIDs.firstIndex(of: activeTabID)
        else {
            return forward ? orderedTabIDs.first : orderedTabIDs.last
        }
        let offset = forward ? 1 : -1
        let nextIndex = (currentIndex + offset + orderedTabIDs.count) % orderedTabIDs.count
        return orderedTabIDs[nextIndex]
    }

    func sessionSidebarShortcutTabID(
        at index: Int,
        in tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil
    ) -> UUID? {
        guard index >= 0 else { return nil }
        let filtered = filteredSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText
        )
        let effectiveSearchText = searchText ?? sessionSidebarSearchText
        let displayed = sidebarDisplayOrder(filtered, searchText: effectiveSearchText)
        guard index < displayed.count else { return nil }
        return displayed[index].tabID
    }

    /// Displayed order for the selected tab. The Overseers tab's rows are already in first-occurrence
    /// display order; every other tab renders through the group/date sections.
    func sidebarDisplayOrder(_ rows: [SidebarSession], searchText: String) -> [SidebarSession] {
        guard ui.sessionSidebar.snapshot.sidebarTab != .overseers else { return rows }
        return Self.sidebarDisplayOrder(
            rows,
            sortConfig: ui.sessionSidebar.snapshot.sortConfig,
            collapsedSections: ui.sessionSidebar.snapshot.collapsedSections,
            searchText: searchText,
            now: ui.sessionSidebar.snapshot.calendarDay,
            isRestoringBaseline: sidebarRestorePresentationKey.baselineRevision != nil
        )
    }

    /// Active rows in displayed order, omitting rows hidden by collapsed sections.
    static func sidebarDisplayOrder(
        _ rows: [SidebarSession],
        sortConfig: AgentSidebarSortConfiguration = .default,
        collapsedSections: Set<AgentSidebarSectionID>,
        searchText: String = "",
        now: Date = Date(),
        isRestoringBaseline: Bool = false
    ) -> [SidebarSession] {
        AgentSidebarDateSectionBuilder.renderedActiveRowsWithSections(
            for: rows,
            sortConfig: sortConfig,
            collapsedSections: collapsedSections,
            searchText: searchText,
            isRestoringBaseline: isRestoringBaseline,
            now: now
        )
        .filter { !$0.hidesRow }
        .map(\.session)
    }

    /// Compatibility overload for callers passing raw custom group names.
    static func sidebarDisplayOrder(
        _ rows: [SidebarSession],
        collapsedGroups: Set<String>,
        searchText: String = ""
    ) -> [SidebarSession] {
        sidebarDisplayOrder(
            rows,
            sortConfig: .default,
            collapsedSections: Set(collapsedGroups.map(AgentSidebarSectionID.group)),
            searchText: searchText
        )
    }

    func toggleSidebarGroupCollapsed(_ group: String) {
        toggleSidebarSectionCollapsed(.group(group))
    }

    func toggleSidebarSectionCollapsed(_ section: AgentSidebarSectionID) {
        // Sections are temporarily expanded during search; do not invert a hidden saved preference.
        guard ui.sessionSidebar.snapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        ui.sessionSidebar.toggleSectionCollapsed(section)
    }

    func collapseSidebarSections(_ sections: [AgentSidebarSectionID]) {
        guard ui.sessionSidebar.snapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        ui.sessionSidebar.collapseSections(sections)
    }

    func expandSidebarSections(_ sections: [AgentSidebarSectionID]) {
        guard ui.sessionSidebar.snapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        ui.sessionSidebar.expandSections(sections)
    }

    static func adjacentParentSidebarSessionTabID(
        from activeTabID: UUID?,
        forward: Bool,
        rows: [SidebarSession]
    ) -> UUID? {
        AgentSidebarProjectionSupport.adjacentParentTabID(from: activeTabID, forward: forward, rows: rows)
    }

    /// Next session (in sidebar order, wrapping) with an unseen completed, failed, or waiting badge.
    /// Follows the rendered section order without paging or collapse, then any rows that
    /// rendering hides, so badges in collapsed groups or threads stay reachable.
    func nextAttentionSidebarSessionTabID(from activeTabID: UUID?, in tabs: [ComposeTabState]) -> UUID? {
        let rows = sidebarSessions(for: tabs)
        let snapshot = ui.sessionSidebar.snapshot
        let restoring = sidebarRestorePresentationKey.baselineRevision != nil
        let sorted = restoring ? rows : AgentSidebarRowSorter.sort(
            rows, config: snapshot.sortConfig, attentionRunStateByTabID: snapshot.attentionRunStateByTabID,
            liveRunStateByTabID: snapshot.sortConfig.mode == .attention ? sessions.mapValues(\.runState) : [:]
        )
        let displayed = Self.sidebarDisplayOrder(
            sorted, sortConfig: snapshot.sortConfig, collapsedSections: [],
            now: snapshot.calendarDay, isRestoringBaseline: restoring
        ).map(\.tabID)
        let displayedSet = Set(displayed)
        return Self.nextAttentionSidebarSessionTabID(
            from: activeTabID,
            orderedTabIDs: displayed + rows.map(\.tabID).filter { !displayedSet.contains($0) },
            needingAttention: Set(ui.sessionSidebar.snapshot.attentionRunStateByTabID.keys)
        )
    }

    static func nextAttentionSidebarSessionTabID(
        from activeTabID: UUID?,
        orderedTabIDs: [UUID],
        needingAttention: Set<UUID>
    ) -> UUID? {
        guard !needingAttention.isEmpty, !orderedTabIDs.isEmpty else { return nil }
        let start = activeTabID.flatMap { orderedTabIDs.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        for offset in 0 ..< orderedTabIDs.count {
            let tabID = orderedTabIDs[(start + offset) % orderedTabIDs.count]
            if tabID != activeTabID, needingAttention.contains(tabID) { return tabID }
        }
        return nil
    }
}

// MARK: - Worktree visual indicators

@MainActor
extension AgentModeViewModel {
    /// Worktree indicators for `tabID` keyed by logical workspace-root path.
    /// Both the raw and standardized path forms are inserted so callers can
    /// match a workspace root row regardless of how its path was recorded.
    func worktreeIndicatorsByLogicalRootPath(forTabID tabID: UUID) -> [String: AgentWorktreeIndicator] {
        var map: [String: AgentWorktreeIndicator] = [:]
        for indicator in AgentWorktreeIndicatorResolver.indicators(for: worktreeBindingSummaries(forTabID: tabID)) {
            let raw = indicator.logicalRootPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            map[raw] = indicator
            map[URL(fileURLWithPath: raw).standardizedFileURL.path] = indicator
        }
        return map
    }

    /// Reads the exact live binding or its owner-validated persisted fallback, in binding order.
    func worktreeBindingSummaries(forTabID tabID: UUID) -> [AgentSessionWorktreeBindingSummary] {
        guard let sessionID = boundSessionID(for: tabID) else { return [] }
        if let liveSession = sessions[tabID],
           liveSession.activeAgentSessionID == sessionID,
           !liveSession.worktreeBindings.isEmpty
        {
            return liveSession.worktreeBindings.worktreeBindingSummaries
        }
        guard let entry = AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tabID, tabName: nil, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tabID)), entry.id == sessionID else { return [] }
        return entry.worktreeBindingSummaries
    }

    /// Worktree merge attentions for `tabID` keyed by logical workspace-root
    /// paths. The active merge attention is attached to every root that is
    /// either bound as the merge source or whose path matches the merge target
    /// worktree path so the workspace roots section can render a `MERGE → X`
    /// capsule without layout jitter.
    func worktreeMergeAttentionsByLogicalRootPath(forTabID tabID: UUID) -> [String: AgentWorktreeMergeAttention] {
        let operations = worktreeMergeOperations(forTabID: tabID)
        guard let attention = AgentWorktreeMergeBlockerSelector.sidebarAttention(in: operations) else {
            return [:]
        }
        let bindings = worktreeBindingSummaries(forTabID: tabID)
        var map: [String: AgentWorktreeMergeAttention] = [:]
        let registerPath: (String) -> Void = { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            map[trimmed] = attention
            map[URL(fileURLWithPath: trimmed).standardizedFileURL.path] = attention
        }
        for binding in bindings {
            registerPath(binding.logicalRootPath)
        }
        registerPath(attention.targetPath)
        return map
    }

    private func worktreeMergeOperations(forTabID tabID: UUID) -> [AgentSessionWorktreeMergeOperation] {
        guard let sessionID = boundSessionID(for: tabID),
              let liveSession = sessions[tabID],
              liveSession.activeAgentSessionID == sessionID
        else { return [] }
        return liveSession.worktreeMergeOperations
    }
}
