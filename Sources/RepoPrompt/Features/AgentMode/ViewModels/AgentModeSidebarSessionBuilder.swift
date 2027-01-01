import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

@MainActor
struct AgentModeSidebarSessionBuilder {
    typealias SidebarSession = AgentModeViewModel.SidebarSession
    typealias TabSession = AgentModeViewModel.TabSession

    let allTabs: [ComposeTabState]
    let rowTabs: [ComposeTabState]
    let sessions: [UUID: TabSession]
    var foreignWriters: [UUID: AgentSessionRuntimeStore.WriterRunState] = [:]
    let authoritativeSessionIDByTabID: [UUID: UUID]
    let sessionIndex: [UUID: AgentSessionIndexEntry]
    let sessionListSortDates: [UUID: Date]
    /// Owner-validated restoration baseline for unpinned positions and date headings (§5.4).
    let restoreBaseline: AgentSidebarRestoreBaseline?
    let mcpControlledTabIDs: Set<UUID>
    var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()

    private struct BuildContext {
        let tabByID: [UUID: ComposeTabState]
        let tabNameByID: [UUID: String]
        let tabOrder: [UUID: Int]
        let pinnedOrderByTabID: [UUID: Int]
        let sortDateByTabID: [UUID: Date]
        let resolvedSessionIDByTabID: [UUID: UUID]
        let bestEntryByTabID: [UUID: AgentSessionIndexEntry]
    }

    func build() -> [SidebarSession] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let context = makeBuildContext()
        let rows = rowTabs.map { tab in
            sidebarRow(for: tab, context: context)
        }
        let baseSortedSessions = sortedSidebarRows(rows, context: context)
        let result = finalizedSidebarRows(from: baseSortedSessions, context: context)
        #if DEBUG
            let hasParentMetadata = sessions.values.contains { $0.parentSessionID != nil }
                || sessionIndex.values.contains { $0.parentSessionID != nil }
            perfRecorder.durationEvent(
                "sidebar.builder.build",
                startMS: startMS,
                fields: [
                    "allTabCount": String(allTabs.count),
                    "hasParentMetadata": String(hasParentMetadata),
                    "mcpControlledCount": String(mcpControlledTabIDs.count),
                    "resultCount": String(result.count),
                    "rowTabCount": String(rowTabs.count),
                    "sessionlessRowCount": String(result.count(where: { $0.sessionID == nil })),
                    "sessionCount": String(sessions.count),
                    "sessionIndexCount": String(sessionIndex.count),
                    "sortDateCount": String(sessionListSortDates.count)
                ]
            )
        #endif
        return result
    }

    static func preferredSidebarEntry(
        for tabID: UUID,
        tabName: String? = nil,
        sessionIndex: [UUID: AgentSessionIndexEntry]
    ) -> AgentSessionIndexEntry? {
        preferredSidebarEntry(
            for: tabID,
            tabName: tabName,
            entries: sessionIndex.values.filter { $0.tabID == tabID }
        )
    }

    static func sessionIndexEntryHasConversationContent(_ entry: AgentSessionIndexEntry) -> Bool {
        entry.itemCount > 0 || entry.lastUserMessageAt != nil || entry.hasUnknownConversationContent
    }

    /// Derives the session-backed sidebar subset from a warm superset row cache in O(N) without
    /// rebuilding or re-sorting rows.
    static func filterSessionBackedRows(
        _ rows: [SidebarSession],
        unsentForegroundDraftTabIDs: Set<UUID>
    ) -> [SidebarSession] {
        rows.filter { $0.sessionID != nil || unsentForegroundDraftTabIDs.contains($0.tabID) }
    }

    /// Captures a restoration baseline from persisted metadata only (§5.3): the existing pin and
    /// recency comparator over `persistedTabs` (first occurrence wins) with no sessions or index, so
    /// installation never reproduces raw array order. Includes persisted tabs that are not visible.
    static func makeRestoreBaseline(
        for persistedTabs: [ComposeTabState],
        owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner,
        now: Date,
        calendar: Calendar
    ) -> AgentSidebarRestoreBaseline {
        var seen = Set<UUID>()
        let tabs = persistedTabs.filter { seen.insert($0.id).inserted }
        let tabByID = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0) })
        let ordered = AgentModeSidebarSessionBuilder(
            allTabs: tabs,
            rowTabs: tabs,
            sessions: [:],
            authoritativeSessionIDByTabID: [:],
            sessionIndex: [:],
            sessionListSortDates: [:],
            restoreBaseline: nil,
            mcpControlledTabIDs: []
        ).build()
        return AgentSidebarRestoreBaseline(
            owner: owner,
            capturedAt: now,
            calendar: calendar,
            orderedTabs: ordered.compactMap { tabByID[$0.tabID] }
        )
    }

    private func makeBuildContext() -> BuildContext {
        var tabByID: [UUID: ComposeTabState] = [:]
        for tab in allTabs where tabByID[tab.id] == nil {
            tabByID[tab.id] = tab
        }
        let tabNameByID = sidebarTabNameLookup(for: rowTabs)
        let tabOrder = sidebarTabOrder(for: rowTabs)
        // `authoritativeSessionIDByTabID` and `rowTabs` can both contain roughly
        // one entry per persisted chat. Scanning `rowTabs` for every binding made
        // this O(tabs × bindings) during workspace restore (nearly one million
        // comparisons in a 969-tab workspace). Build the membership set once.
        let rowTabIDs = Set(rowTabs.map(\.id))
        let explicitSessionIDByTabID = authoritativeSessionIDByTabID.filter { tabID, _ in
            rowTabIDs.contains(tabID)
        }
        let explicitTabIDBySessionID = Dictionary(
            explicitSessionIDByTabID.map { ($0.value, $0.key) },
            uniquingKeysWith: { _, latest in latest }
        )
        let indexEntriesByTabID = Dictionary(grouping: sessionIndex.values, by: \.tabID)
        let bestEntryByTabID = sidebarEntryMap(
            for: rowTabs,
            tabNameByID: tabNameByID,
            explicitSessionIDByTabID: explicitSessionIDByTabID,
            explicitTabIDBySessionID: explicitTabIDBySessionID,
            indexEntriesBySessionID: sessionIndex,
            indexEntriesByTabID: indexEntriesByTabID
        )
        let resolvedSessionIDByTabID = Dictionary(
            uniqueKeysWithValues: rowTabs.compactMap { tab in
                (explicitSessionIDByTabID[tab.id] ?? bestEntryByTabID[tab.id]?.id).map { (tab.id, $0) }
            }
        )
        let sortDateByTabID = sidebarSortDateLookup(
            for: rowTabs,
            resolvedSessionIDByTabID: resolvedSessionIDByTabID,
            bestEntryByTabID: bestEntryByTabID
        )
        return BuildContext(
            tabByID: tabByID,
            tabNameByID: tabNameByID,
            tabOrder: tabOrder,
            pinnedOrderByTabID: Dictionary(uniqueKeysWithValues: rowTabs.compactMap { tab in
                tab.pinnedOrder.map { (tab.id, $0) }
            }),
            sortDateByTabID: sortDateByTabID,
            resolvedSessionIDByTabID: resolvedSessionIDByTabID,
            bestEntryByTabID: bestEntryByTabID
        )
    }

    private func sidebarTabNameLookup(for tabs: [ComposeTabState]) -> [UUID: String] {
        var tabNameByID: [UUID: String] = [:]
        for tab in tabs where tabNameByID[tab.id] == nil {
            tabNameByID[tab.id] = Self.normalizedSessionTitle(tab.name)
        }
        return tabNameByID
    }

    private func sidebarTabOrder(for tabs: [ComposeTabState]) -> [UUID: Int] {
        var tabOrder: [UUID: Int] = [:]
        for (index, tab) in tabs.enumerated() where tabOrder[tab.id] == nil {
            tabOrder[tab.id] = index
        }
        return tabOrder
    }

    private func sidebarSortDateLookup(
        for tabs: [ComposeTabState],
        resolvedSessionIDByTabID: [UUID: UUID],
        bestEntryByTabID: [UUID: AgentSessionIndexEntry]
    ) -> [UUID: Date] {
        var sortDateByTabID: [UUID: Date] = [:]
        for tab in tabs where sortDateByTabID[tab.id] == nil {
            guard let resolvedSessionID = resolvedSessionIDByTabID[tab.id] else { continue }
            let liveSession: TabSession? = if let session = sessions[tab.id],
                                              session.activeAgentSessionID == resolvedSessionID,
                                              session.hasLoadedPersistedState
            {
                session
            } else {
                nil
            }
            guard let sortDate = Self.sessionListSortDate(
                liveSession: liveSession,
                indexEntry: bestEntryByTabID[tab.id]
            ) else {
                continue
            }
            sortDateByTabID[tab.id] = sortDate
        }
        return sortDateByTabID
    }

    private func sidebarEntryMap(
        for tabs: [ComposeTabState],
        tabNameByID: [UUID: String],
        explicitSessionIDByTabID: [UUID: UUID],
        explicitTabIDBySessionID: [UUID: UUID],
        indexEntriesBySessionID: [UUID: AgentSessionIndexEntry],
        indexEntriesByTabID: [UUID: [AgentSessionIndexEntry]]
    ) -> [UUID: AgentSessionIndexEntry] {
        var entryByTabID: [UUID: AgentSessionIndexEntry] = [:]
        for tab in tabs where entryByTabID[tab.id] == nil {
            if let explicitSessionID = explicitSessionIDByTabID[tab.id],
               let explicitEntry = indexEntriesBySessionID[explicitSessionID]
            {
                entryByTabID[tab.id] = Self.sidebarEntry(
                    from: explicitEntry,
                    tabID: tab.id,
                    tabName: tabNameByID[tab.id]
                )
                continue
            }
            let candidateEntries = (indexEntriesByTabID[tab.id] ?? []).filter { entry in
                guard let explicitTabID = explicitTabIDBySessionID[entry.id] else { return true }
                return explicitTabID == tab.id
            }
            guard let entry = Self.preferredSidebarEntry(
                for: tab.id,
                tabName: tabNameByID[tab.id],
                entries: candidateEntries
            ) else {
                continue
            }
            entryByTabID[tab.id] = entry
        }
        return entryByTabID
    }

    private static func sidebarEntry(
        from entry: AgentSessionIndexEntry,
        tabID: UUID,
        tabName: String?
    ) -> AgentSessionIndexEntry {
        AgentSessionIndexEntry(
            id: entry.id,
            tabID: tabID,
            name: tabName.map(normalizedSessionTitle) ?? normalizedSessionTitle(entry.name),
            lastUserMessageAt: entry.lastUserMessageAt,
            savedAt: entry.savedAt,
            lastRunStateRaw: entry.lastRunStateRaw,
            itemCount: entry.itemCount,
            agentKindRaw: entry.agentKindRaw,
            agentModelRaw: entry.agentModelRaw,
            agentReasoningEffortRaw: entry.agentReasoningEffortRaw,
            acpModelParameterSelections: entry.acpModelParameterSelections,
            autoEditEnabled: entry.autoEditEnabled,
            autoWakeOnOversightUpdates: entry.autoWakeOnOversightUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: entry.agentSessionLinkAutoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: entry.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: entry.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: entry.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: entry.periodicIdleWakeIntervalSeconds,
            parentSessionID: entry.parentSessionID,
            createdByOverseerSessionID: entry.createdByOverseerSessionID,
            hasUnknownConversationContent: entry.hasUnknownConversationContent,
            isMCPOriginated: entry.isMCPOriginated,
            worktreeBindingSummaries: entry.worktreeBindingSummaries,
            activeWorktreeMergeSummaries: entry.activeWorktreeMergeSummaries,
            originWorkflowID: entry.originWorkflowID,
            originWorkflowDisplayName: entry.originWorkflowDisplayName,
            lastRunStartedAt: entry.lastRunStartedAt
        )
    }

    static func preferredSidebarEntry(
        for tabID: UUID,
        tabName: String?,
        entries: [AgentSessionIndexEntry]
    ) -> AgentSessionIndexEntry? {
        let preferredName = tabName.map(normalizedSessionTitle)
        let resolvedEntries = entries.lazy.compactMap { entry -> AgentSessionIndexEntry? in
            guard entry.tabID == tabID else { return nil }
            var resolved = entry
            resolved.name = preferredName ?? normalizedSessionTitle(entry.name)
            return resolved
        }

        return AgentSessionRestoreSupport.preferredEntriesByTabID(from: resolvedEntries)[tabID]
    }

    private func sidebarRow(
        for tab: ComposeTabState,
        context: BuildContext
    ) -> SidebarSession {
        let resolvedSessionID = context.resolvedSessionIDByTabID[tab.id]
        let boundLiveSession: TabSession? = if let resolvedSessionID,
                                               let session = sessions[tab.id],
                                               session.activeAgentSessionID == resolvedSessionID
        {
            session
        } else {
            nil
        }
        let metadataLiveSession = boundLiveSession?.hasLoadedPersistedState == true
            ? boundLiveSession
            : nil
        let entry = context.bestEntryByTabID[tab.id]
        let title = sidebarRowTitle(
            for: tab,
            liveSession: boundLiveSession,
            entry: entry,
            context: context
        )
        let lastUserMessageAt = Self.freshestDate(
            entry?.lastUserMessageAt,
            context.sortDateByTabID[tab.id]
        )
        let savedAt = sidebarSavedAt(for: tab, liveSession: metadataLiveSession, indexEntry: entry)
        let activityDate = Self.sidebarActivityDate(lastUserMessageAt: lastUserMessageAt, savedAt: savedAt)
        let foreign = foreignWriters[tab.id].flatMap { $0.identity.sessionID == resolvedSessionID ? $0 : nil }
        let resolvedParentSessionID = metadataLiveSession?.parentSessionID ?? foreign?.parentSessionID
            ?? (entry?.id == resolvedSessionID ? entry?.parentSessionID : nil)
        let isMCPControlled = mcpControlledTabIDs.contains(tab.id)
        let worktree = sidebarRowWorktree(liveSession: metadataLiveSession, entry: entry)
        let mergeAttention = sidebarRowWorktreeMergeAttention(liveSession: metadataLiveSession, entry: entry)
        let canStash = boundLiveSession?.items.isEmpty == false
            || boundLiveSession?.transcript.turns.isEmpty == false
            || entry.map(Self.sessionIndexEntryHasConversationContent) == true
        let liveState = metadataLiveSession?.runState ?? foreign?.state
        let savedState = entry.flatMap { AgentSessionRunState(rawValue: $0.lastRunStateRaw ?? "") }
        var searchFieldSource = Self.searchFieldSource(
            title: title,
            entry: entry,
            runState: liveState ?? (savedState?.isActive == true ? nil : savedState),
            isMCPControlled: isMCPControlled,
            worktree: worktree,
            mergeAttention: mergeAttention,
            sessionID: resolvedSessionID,
            tabID: tab.id
        )
        searchFieldSource.isPinned = tab.isPinned
        searchFieldSource.pinnedOrder = tab.pinnedOrder
        searchFieldSource.sidebarGroup = tab.sidebarGroup
        searchFieldSource.sidebarGroupOrder = tab.sidebarGroupOrder
        searchFieldSource.sidebarGroupItemOrder = tab.sidebarGroupItemOrder

        return SidebarSession(
            id: tab.id,
            tabID: tab.id,
            title: title,
            lastUserMessageAt: lastUserMessageAt,
            activityDate: activityDate,
            isPinned: tab.isPinned,
            color: tab.sessionColor,
            sessionID: resolvedSessionID,
            canStash: canStash,
            parentSessionID: resolvedParentSessionID,
            createdByOverseerSessionID: metadataLiveSession?.createdByOverseerSessionID ?? entry?.createdByOverseerSessionID,
            depth: 0,
            isMCPControlled: isMCPControlled,
            worktree: worktree,
            worktreeMergeAttention: mergeAttention,
            searchFieldSource: searchFieldSource
        )
    }

    /// Resolves the active worktree merge attention summary for a session row.
    /// Prefers live-session operations, falling back to the persisted session
    /// index entry so restored sessions still surface merge state.
    private func sidebarRowWorktreeMergeAttention(
        liveSession: TabSession?,
        entry: AgentSessionIndexEntry?
    ) -> AgentWorktreeMergeAttention? {
        if let liveSession,
           !liveSession.worktreeMergeOperations.isEmpty
        {
            return AgentWorktreeMergeBlockerSelector.sidebarAttention(
                in: liveSession.worktreeMergeOperations
            )
        }
        guard let summaries = entry?.activeWorktreeMergeSummaries,
              let primary = summaries.sorted(by: { $0.updatedAt > $1.updatedAt }).first,
              primary.status == .conflicted
              || primary.status == .awaitingCommit
              || primary.status == .awaitingApproval
        else {
            return nil
        }
        return AgentWorktreeMergeAttention(summary: primary)
    }

    /// Resolves the representative worktree indicator for a session row.
    /// Prefers live-session bindings, falling back to the persisted session
    /// index entry so restored rows still show worktree identity. Sessions
    /// bound to multiple roots surface their first binding.
    private func sidebarRowWorktree(
        liveSession: TabSession?,
        entry: AgentSessionIndexEntry?
    ) -> AgentWorktreeIndicator? {
        let summaries: [AgentSessionWorktreeBindingSummary] =
            if let liveSession, !liveSession.worktreeBindings.isEmpty {
                liveSession.worktreeBindings.worktreeBindingSummaries
            } else {
                entry?.worktreeBindingSummaries ?? []
            }
        guard let representative = summaries.first else { return nil }
        return AgentWorktreeIndicatorResolver.indicator(for: representative)
    }

    private func sidebarRowTitle(
        for tab: ComposeTabState,
        liveSession: TabSession?,
        entry: AgentSessionIndexEntry?,
        context: BuildContext
    ) -> String {
        if let entry {
            return sidebarTitle(for: entry, liveSession: liveSession)
        }
        if let liveSession,
           liveSession.activeAgentSessionID != nil,
           !liveSession.hasLoadedPersistedState
        {
            return context.tabNameByID[tab.id] ?? Self.normalizedSessionTitle(nil)
        }
        let hasTranscript = liveSession?.items.isEmpty == false
        let hasSentUserMessage = context.sortDateByTabID[tab.id] != nil
        return (!hasTranscript && !hasSentUserMessage)
            ? emptySidebarTitle(named: context.tabNameByID[tab.id])
            : (context.tabNameByID[tab.id] ?? Self.normalizedSessionTitle(nil))
    }

    private func sidebarTitle(for entry: AgentSessionIndexEntry, liveSession: TabSession?) -> String {
        if let liveSession,
           liveSession.activeAgentSessionID != nil,
           !liveSession.hasLoadedPersistedState
        {
            // Hydrating sessions should keep a stable title to avoid "New Chat" flicker.
            return Self.normalizedSessionTitle(entry.name)
        }
        let hasTranscript = (liveSession?.items.isEmpty == false) || entry.itemCount > 0
        let hasSentUserMessage = entry.lastUserMessageAt != nil
        if !hasTranscript, !hasSentUserMessage, !entry.hasUnknownConversationContent {
            return emptySidebarTitle(named: entry.name)
        }
        return Self.normalizedSessionTitle(entry.name)
    }

    private func emptySidebarTitle(named rawName: String?) -> String {
        let normalized = Self.normalizedSessionTitle(rawName)
        return Self.isDefaultBlankSessionTitle(normalized) ? "New Chat" : normalized
    }

    private static func isDefaultBlankSessionTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "New Chat" || trimmed == "New Session" || trimmed == "Agent Session" {
            return true
        }
        guard trimmed.count >= 2 else { return false }
        let prefix = trimmed.prefix(1)
        guard prefix == "T" || prefix == "t" else { return false }
        return Int(trimmed.dropFirst()) != nil
    }

    private struct RowSortKey {
        let index: Int
        let isPinned: Bool
        let pinnedOrder: Int?
        let restoreOrdinal: Int?
        let activityDate: Date
        let tabOrder: Int
        let tabID: UUID
    }

    private static func uuidLexicographicallyPrecedes(_ lhs: UUID, _ rhs: UUID) -> Bool {
        let a = lhs.uuid
        let b = rhs.uuid
        let lhsHi = (UInt64(a.0) << 56) | (UInt64(a.1) << 48) | (UInt64(a.2) << 40) | (UInt64(a.3) << 32)
            | (UInt64(a.4) << 24) | (UInt64(a.5) << 16) | (UInt64(a.6) << 8) | UInt64(a.7)
        let rhsHi = (UInt64(b.0) << 56) | (UInt64(b.1) << 48) | (UInt64(b.2) << 40) | (UInt64(b.3) << 32)
            | (UInt64(b.4) << 24) | (UInt64(b.5) << 16) | (UInt64(b.6) << 8) | UInt64(b.7)
        if lhsHi != rhsHi {
            return lhsHi < rhsHi
        }
        let lhsLo = (UInt64(a.8) << 56) | (UInt64(a.9) << 48) | (UInt64(a.10) << 40) | (UInt64(a.11) << 32)
            | (UInt64(a.12) << 24) | (UInt64(a.13) << 16) | (UInt64(a.14) << 8) | UInt64(a.15)
        let rhsLo = (UInt64(b.8) << 56) | (UInt64(b.9) << 48) | (UInt64(b.10) << 40) | (UInt64(b.11) << 32)
            | (UInt64(b.12) << 24) | (UInt64(b.13) << 16) | (UInt64(b.14) << 8) | UInt64(b.15)
        return lhsLo < rhsLo
    }

    private func sortedSidebarRows(
        _ rows: [SidebarSession],
        context: BuildContext
    ) -> [SidebarSession] {
        guard rows.count > 1 else { return rows }
        var keys: [RowSortKey] = []
        keys.reserveCapacity(rows.count)
        let baselineEntries = restoreBaseline?.entries
        for index in rows.indices {
            let tabID = rows[index].tabID
            let isPinned = rows[index].isPinned
            keys.append(RowSortKey(
                index: index,
                isPinned: isPinned,
                pinnedOrder: isPinned ? context.pinnedOrderByTabID[tabID] : nil,
                restoreOrdinal: isPinned ? nil : baselineEntries?[tabID]?.ordinal,
                activityDate: rows[index].activityDate,
                tabOrder: context.tabOrder[tabID] ?? .max,
                tabID: tabID
            ))
        }
        keys.sort { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            if lhs.isPinned {
                switch (lhs.pinnedOrder, rhs.pinnedOrder) {
                case let (.some(lhsOrder), .some(rhsOrder)) where lhsOrder != rhsOrder:
                    return lhsOrder < rhsOrder
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    if lhs.activityDate != rhs.activityDate {
                        return lhs.activityDate > rhs.activityDate
                    }
                    if lhs.tabOrder != rhs.tabOrder {
                        return lhs.tabOrder < rhs.tabOrder
                    }
                    return Self.uuidLexicographicallyPrecedes(lhs.tabID, rhs.tabID)
                }
            }
            if baselineEntries != nil {
                // Uncovered rows follow covered rows so one missing entry never disables stability.
                switch (lhs.restoreOrdinal, rhs.restoreOrdinal) {
                case let (.some(lhsOrdinal), .some(rhsOrdinal)) where lhsOrdinal != rhsOrdinal:
                    return lhsOrdinal < rhsOrdinal
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    break
                }
            }
            if lhs.activityDate != rhs.activityDate {
                return lhs.activityDate > rhs.activityDate
            }
            return lhs.tabOrder < rhs.tabOrder
        }
        var sorted: [SidebarSession] = []
        sorted.reserveCapacity(rows.count)
        for key in keys {
            sorted.append(rows[key.index])
        }
        return sorted
    }

    /// Captures the raw inputs a row needs to materialize search fields later.
    ///
    /// This is deliberately allocation-free: it only retains values the caller has
    /// already computed. The expensive normalization lives in
    /// `searchFields(source:)`, which runs only when a search query is active.
    nonisolated static func searchFieldSource(
        title: String,
        entry: AgentSessionIndexEntry?,
        runState: AgentSessionRunState?,
        isMCPControlled: Bool,
        worktree: AgentWorktreeIndicator?,
        mergeAttention: AgentWorktreeMergeAttention?,
        sessionID: UUID?,
        tabID: UUID?
    ) -> AgentSessionSearchFieldSource {
        AgentSessionSearchFieldSource(
            title: title,
            runState: runState,
            isMCPControlled: isMCPControlled,
            worktree: worktree,
            mergeAttention: mergeAttention,
            sessionID: sessionID,
            tabID: tabID,
            entryID: entry?.id,
            entryParentSessionID: entry?.parentSessionID,
            lastRunStateRaw: entry?.lastRunStateRaw,
            agentKindRaw: entry?.agentKindRaw,
            agentModelRaw: entry?.agentModelRaw,
            agentReasoningEffortRaw: entry?.agentReasoningEffortRaw,
            autoEditEnabled: entry?.autoEditEnabled == true,
            hasUnknownConversationContent: entry?.hasUnknownConversationContent == true,
            worktreeBindingSummaries: entry?.worktreeBindingSummaries ?? [],
            activeWorktreeMergeSummaries: entry?.activeWorktreeMergeSummaries ?? []
        )
    }

    /// Materializes normalized search fields from a captured source.
    ///
    /// Field composition, ordering, and kinds are identical to the previous eager
    /// implementation; only the point at which it runs has moved.
    nonisolated static func searchFields(source: AgentSessionSearchFieldSource) -> AgentSessionSearchFields {
        let summaries = source.worktreeBindingSummaries
        let mergeSummaries = source.activeWorktreeMergeSummaries
        let worktree = source.worktree
        let mergeAttention = source.mergeAttention
        let fields = AgentSessionSearchFields(
            title: source.title,
            status: [
                source.runState?.searchLabel,
                source.lastRunStateRaw,
                source.isMCPControlled ? "MCP" : nil,
                mergeAttention == nil ? nil : "merge"
            ],
            model: [
                source.agentKindRaw,
                source.agentModelRaw,
                source.agentReasoningEffortRaw
            ],
            worktree: [
                worktree?.label,
                worktree?.worktreeName,
                worktree?.branch,
                worktree?.logicalRootName,
                mergeAttention?.sourceLabel,
                mergeAttention?.targetLabel
            ] + summaries.flatMap { summary in
                [
                    summary.visualLabel,
                    summary.worktreeName,
                    summary.branch,
                    summary.logicalRootName,
                    summary.repositoryID,
                    summary.worktreeID
                ]
            } + mergeSummaries.flatMap { summary in
                [
                    summary.sourceLabel,
                    summary.sourceBranch,
                    summary.targetLabel,
                    summary.targetBranch,
                    summary.repositoryID
                ]
            },
            secondary: [
                source.isMCPControlled ? "MCP controlled" : nil,
                source.autoEditEnabled ? "auto edit" : nil,
                source.hasUnknownConversationContent ? "unknown content" : nil,
                source.entryParentSessionID == nil ? nil : "sub-agent"
            ],
            path: [
                worktree?.logicalRootPath,
                worktree?.worktreeRootPath,
                mergeAttention?.targetPath
            ] + summaries.flatMap { summary in
                [summary.logicalRootPath, summary.worktreeRootPath]
            } + mergeSummaries.flatMap { summary in
                [summary.sourcePath, summary.targetPath]
            },
            identifier: [
                source.sessionID?.uuidString,
                source.tabID?.uuidString,
                source.entryID?.uuidString
            ]
        )
        return fields.withFacets(isPinned: source.isPinned, group: source.sidebarGroup)
    }

    nonisolated static func searchFields(
        title: String,
        entry: AgentSessionIndexEntry?,
        runState: AgentSessionRunState?,
        isMCPControlled: Bool,
        worktree: AgentWorktreeIndicator?,
        mergeAttention: AgentWorktreeMergeAttention?,
        sessionID: UUID?,
        tabID: UUID
    ) -> AgentSessionSearchFields {
        searchFields(
            source: searchFieldSource(
                title: title,
                entry: entry,
                runState: runState,
                isMCPControlled: isMCPControlled,
                worktree: worktree,
                mergeAttention: mergeAttention,
                sessionID: sessionID,
                tabID: tabID
            )
        )
    }

    private func sidebarSavedAt(
        for tab: ComposeTabState,
        liveSession: TabSession?,
        indexEntry: AgentSessionIndexEntry? = nil
    ) -> Date {
        if let liveSession {
            return [tab.lastModified, liveSession.lastActivityAt, indexEntry?.savedAt]
                .compactMap(\.self)
                .max() ?? tab.lastModified
        }
        return indexEntry?.savedAt ?? tab.lastModified
    }

    private func finalizedSidebarRows(
        from baseSortedSessions: [SidebarSession],
        context: BuildContext
    ) -> [SidebarSession] {
        if let restoreBaseline {
            // Flat restore layout: parent metadata is retained but children are neither attached nor
            // collapsed until release; captured buckets decide headings (§5.4).
            return baseSortedSessions.map { session in
                let bucket = restoreBaseline.entries[session.tabID]?.bucket
                    ?? restoreBaseline.bucket(for: context.tabByID[session.tabID]?.lastModified ?? session.activityDate)
                return row(session, depth: 0, restorationDateBucket: bucket)
            }
        }
        if baseSortedSessions.contains(where: { $0.parentSessionID != nil }) {
            return threadedSidebarSessions(from: baseSortedSessions)
        }
        return baseSortedSessions
    }

    /// Builds a thread-aware flattened list from flat sidebar sessions.
    /// Child sessions are nested under their parent with incrementing depth.
    /// Cycles and missing parents degrade children to root level.
    private func threadedSidebarSessions(from flat: [SidebarSession]) -> [SidebarSession] {
        // Build lookup: sessionID -> index in flat list
        var sessionIDToIndex: [UUID: Int] = [:]
        for (i, session) in flat.enumerated() {
            if let sid = session.sessionID {
                sessionIDToIndex[sid] = i
            }
        }

        // Determine parent-child relationships
        // A session is a child if: parentSessionID != nil, parent is in the visible set,
        // parent != self, and attaching wouldn't create a cycle.
        var childrenByParent: [UUID: [Int]] = [:] // parentSessionID -> [child flat indices]
        var isChild = Set<Int>()

        for (i, session) in flat.enumerated() {
            guard let parentSID = session.parentSessionID,
                  let selfSID = session.sessionID,
                  parentSID != selfSID,
                  sessionIDToIndex[parentSID] != nil
            else {
                continue
            }
            // Cycle detection: walk parent chain
            var visited: Set<UUID> = [selfSID]
            var cursor: UUID? = parentSID
            var hasCycle = false
            while let c = cursor {
                if visited.contains(c) { hasCycle = true
                    break
                }
                visited.insert(c)
                let parentSession = sessionIDToIndex[c].flatMap { flat[$0] }
                cursor = parentSession?.parentSessionID
            }
            guard !hasCycle else { continue }

            childrenByParent[parentSID, default: []].append(i)
            isChild.insert(i)
        }

        // If no threading needed, return flat list as-is
        guard !childrenByParent.isEmpty else { return flat }

        // DFS flattening: roots first, then children in original order.
        // Unpinned roots follow the newest activity in their subtree. A pinned child's
        // manual position cannot be used as a proxy for that date.
        var result: [SidebarSession] = []
        result.reserveCapacity(flat.count)

        func moreRecent(_ lhs: Int, _ rhs: Int) -> Bool {
            let left = flat[lhs].activityDate
            let right = flat[rhs].activityDate
            return left == right ? lhs < rhs : left > right
        }

        var subtreePriorityByIndex: [Int: Int] = [:]
        func subtreePriority(for index: Int) -> Int {
            if let cached = subtreePriorityByIndex[index] {
                return cached
            }
            var priority = index
            if let sid = flat[index].sessionID,
               let children = childrenByParent[sid]
            {
                for childIndex in children {
                    let child = subtreePriority(for: childIndex)
                    if moreRecent(child, priority) { priority = child }
                }
            }
            subtreePriorityByIndex[index] = priority
            return priority
        }

        var subtreeContainsPinnedByIndex: [Int: Bool] = [:]
        func subtreeContainsPinned(_ index: Int) -> Bool {
            if let cached = subtreeContainsPinnedByIndex[index] {
                return cached
            }
            let containsPinned = flat[index].isPinned
                || flat[index].sessionID
                .flatMap { childrenByParent[$0] }?
                .contains(where: subtreeContainsPinned) == true
            subtreeContainsPinnedByIndex[index] = containsPinned
            return containsPinned
        }

        func emit(_ index: Int, depth: Int) {
            let session = flat[index]
            result.append(row(session, depth: depth))
            if let sid = session.sessionID, let children = childrenByParent[sid] {
                let orderedChildren = children.sorted { lhs, rhs in
                    let lhsContainsPinned = subtreeContainsPinned(lhs)
                    let rhsContainsPinned = subtreeContainsPinned(rhs)
                    if lhsContainsPinned != rhsContainsPinned {
                        return lhsContainsPinned && !rhsContainsPinned
                    }
                    return lhs < rhs
                }
                for childIndex in orderedChildren {
                    emit(childIndex, depth: depth + 1)
                }
            }
        }

        let rootIndices = flat.indices.filter { !isChild.contains($0) }
        for rootIndex in rootIndices.sorted(by: { lhs, rhs in
            if flat[lhs].isPinned != flat[rhs].isPinned { return flat[lhs].isPinned }
            if flat[lhs].isPinned {
                let lhsRanked = flat[lhs].searchFieldSource.pinnedOrder != nil
                let rhsRanked = flat[rhs].searchFieldSource.pinnedOrder != nil
                if lhsRanked || rhsRanked {
                    return lhs < rhs
                }
            }
            return moreRecent(subtreePriority(for: lhs), subtreePriority(for: rhs))
        }) {
            emit(rootIndex, depth: 0)
        }
        return result
    }

    private func row(
        _ session: SidebarSession,
        depth: Int,
        restorationDateBucket: AgentSidebarDateSectionBucket? = nil
    ) -> SidebarSession {
        SidebarSession(
            id: session.id,
            tabID: session.tabID,
            title: session.title,
            lastUserMessageAt: session.lastUserMessageAt,
            activityDate: session.activityDate,
            isPinned: session.isPinned,
            color: session.color,
            sessionID: session.sessionID,
            canStash: session.canStash,
            parentSessionID: session.parentSessionID,
            createdByOverseerSessionID: session.createdByOverseerSessionID,
            depth: depth,
            isMCPControlled: session.isMCPControlled,
            worktree: session.worktree,
            worktreeMergeAttention: session.worktreeMergeAttention,
            restorationDateBucket: restorationDateBucket ?? session.restorationDateBucket,
            searchFieldSource: session.searchFieldSource
        )
    }

    private static func normalizedSessionTitle(_ raw: String?) -> String {
        AgentSessionRestoreSupport.normalizedSessionTitle(raw)
    }

    private static func sessionListSortDate(
        liveSession: TabSession?,
        indexEntry: AgentSessionIndexEntry?
    ) -> Date? {
        var latest = liveSession?.lastUserMessageAt
        if let interactionDate = liveSession?.lastUserInteractionDate {
            latest = latest.map { max($0, interactionDate) } ?? interactionDate
        }
        if let entryDate = indexEntry?.lastUserMessageAt {
            latest = latest.map { max($0, entryDate) } ?? entryDate
        }
        return latest
    }

    private static func freshestDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        [lhs, rhs].compactMap(\.self).max()
    }

    private static func sidebarActivityDate(lastUserMessageAt: Date?, savedAt: Date) -> Date {
        AgentSessionRestoreSupport.sidebarActivityDate(
            lastUserMessageAt: lastUserMessageAt,
            savedAt: savedAt
        )
    }
}
