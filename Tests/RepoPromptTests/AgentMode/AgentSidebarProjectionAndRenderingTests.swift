import AppKit
import Combine
import Observation
import os
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import SwiftUI
import XCTest

/// Covers the sidebar projection's two invalidation/laziness contracts:
///
/// 1. Normalized search fields are materialized only when a search query is
///    active, and are memoized by their source inputs.
/// 2. Presentation-only sidebar state (thread collapse, attention badges)
///    re-projects rows without rebuilding them.
///
/// Both protect against a main-thread rebuild storm during workspace restore,
/// where every sidebar invalidation previously re-normalized every row.
@MainActor
final class AgentSidebarSearchFieldDeferralTests: XCTestCase {
    // MARK: - Materialization is deferred and folding behavior is pinned

    func testSourceCaptureKeepsRawTextAndMaterializationFoldsCaseAndDiacritics() throws {
        let source = AgentModeSidebarSessionBuilder.searchFieldSource(
            title: "Café RÉSUMÉ",
            entry: entry(agentModelRaw: "GPT-5.2", parentSessionID: id(7)),
            runState: nil,
            isMCPControlled: false,
            worktree: nil,
            mergeAttention: nil,
            sessionID: id(1),
            tabID: id(2)
        )

        // Capturing a source must not normalize: normalization is the expensive
        // step this change defers out of ordinary rebuilds.
        XCTAssertEqual(source.title, "Café RÉSUMÉ")

        let fields = AgentModeSidebarSessionBuilder.searchFields(source: source)
        let title = try XCTUnwrap(fields.fields.first { $0.kind == .title })
        XCTAssertEqual(title.text, "Café RÉSUMÉ")
        XCTAssertEqual(title.normalizedText, "cafe resume")

        let model = try XCTUnwrap(fields.fields.first { $0.kind == .model })
        XCTAssertEqual(model.normalizedText, "gpt-5.2")

        // Entry-derived secondary and identifier fields survive the indirection.
        XCTAssertTrue(fields.fields.contains { $0.kind == .secondary && $0.normalizedText == "sub-agent" })
        XCTAssertTrue(fields.fields.contains { $0.kind == .identifier && $0.normalizedText == id(2).uuidString.lowercased() })
    }

    func testMaterializedFieldsMatchTheEagerBuilderForTheSameInputs() {
        let indexEntry = entry(agentModelRaw: "sonnet", parentSessionID: nil)
        let eager = AgentModeSidebarSessionBuilder.searchFields(
            title: "Rebuild Storm",
            entry: indexEntry,
            runState: .running,
            isMCPControlled: true,
            worktree: nil,
            mergeAttention: nil,
            sessionID: id(1),
            tabID: id(2)
        )
        let deferred = AgentModeSidebarSessionBuilder.searchFields(
            source: AgentModeSidebarSessionBuilder.searchFieldSource(
                title: "Rebuild Storm",
                entry: indexEntry,
                runState: .running,
                isMCPControlled: true,
                worktree: nil,
                mergeAttention: nil,
                sessionID: id(1),
                tabID: id(2)
            )
        )

        XCTAssertEqual(eager, deferred)
        XCTAssertFalse(deferred.fields.isEmpty)
    }

    func testSearchMatchingStillFindsFoldedQueryAgainstDeferredFields() {
        let row = row(tabID: id(2), title: "Café RÉSUMÉ")
        let query = AgentSessionSearchQuery.parse("cafe")

        XCTAssertTrue(AgentSessionSearchMatcher.matches(query: query, fields: row.makeSearchFields()))
        XCTAssertFalse(
            AgentSessionSearchMatcher.matches(
                query: AgentSessionSearchQuery.parse("zzzznomatch"),
                fields: row.makeSearchFields()
            )
        )
    }

    // MARK: - Memoization

    func testSearchFieldMemoReusesUnchangedRowsAndPrunesToCurrentRowSet() {
        let viewModel = makeViewModel()
        let rows = (1 ... 3).map { row(tabID: id($0), title: "Session \($0)") }

        let first = viewModel.sidebarSearchFields(for: rows)
        XCTAssertEqual(viewModel.test_sidebarSearchFieldsMaterializationCount, 3)

        // The result is positionally aligned with the input rows, which is what
        // makes the caller's lookup total and keeps every materialization counted.
        XCTAssertEqual(first.count, rows.count)
        XCTAssertEqual(
            first.map { $0.fields.first?.normalizedText },
            rows.map { $0.makeSearchFields().fields.first?.normalizedText }
        )

        // Identical sources must not re-normalize.
        _ = viewModel.sidebarSearchFields(for: rows)
        XCTAssertEqual(viewModel.test_sidebarSearchFieldsMaterializationCount, 3)

        // A changed source re-materializes only that row.
        var changed = rows
        changed[1] = row(tabID: id(2), title: "Session 2 renamed")
        _ = viewModel.sidebarSearchFields(for: changed)
        XCTAssertEqual(viewModel.test_sidebarSearchFieldsMaterializationCount, 4)

        // The memo is replaced by the current row set, so dropped rows are not
        // retained; re-requesting them materializes again.
        _ = viewModel.sidebarSearchFields(for: [changed[0]])
        XCTAssertEqual(viewModel.test_sidebarSearchFieldsMaterializationCount, 4)
        _ = viewModel.sidebarSearchFields(for: changed)
        XCTAssertEqual(viewModel.test_sidebarSearchFieldsMaterializationCount, 6)
    }

    func testDeactivatingSearchReleasesMemoizedFields() {
        let viewModel = makeViewModel()
        let tabs = (1 ... 3).map { ComposeTabState(id: id($0), name: "Session \($0)") }

        viewModel.setSessionSidebarSearchText("session")
        _ = projection(viewModel, tabs: tabs, snapshot: viewModel.ui.sessionSidebar.snapshot)
        XCTAssertEqual(viewModel.test_sidebarSearchFieldsMaterializationCount, 3)
        XCTAssertEqual(viewModel.sidebarSearchFieldsMemo.count, 3)

        viewModel.clearSessionSidebarSearchText()
        _ = projection(viewModel, tabs: tabs, snapshot: viewModel.ui.sessionSidebar.snapshot)
        XCTAssertTrue(viewModel.sidebarSearchFieldsMemo.isEmpty)

        viewModel.setSessionSidebarSearchText("session")
        _ = projection(viewModel, tabs: tabs, snapshot: viewModel.ui.sessionSidebar.snapshot)
        XCTAssertEqual(
            viewModel.test_sidebarSearchFieldsMaterializationCount,
            6,
            "reactivating search should rematerialize fields released while inactive"
        )
    }

    // MARK: - Restore publication batching

    func testRestoreBatchSizePublishesPreferredRowsOnceAfterPrioritizedActiveTab() {
        XCTAssertEqual(
            AgentModeViewModel.sessionSidebarRestoreBatchSize(forPersistedTabCount: 0),
            1
        )
        XCTAssertEqual(
            AgentModeViewModel.sessionSidebarRestoreBatchSize(forPersistedTabCount: 969),
            969,
            "all already-projected preferred rows should arrive in one main-actor publication"
        )
    }

    // MARK: - Projection-level invalidation contract

    func testInactiveSearchProjectionMaterializesNoSearchFields() {
        let viewModel = makeViewModel()
        let tabs = (1 ... 4).map { ComposeTabState(id: id($0), name: "Session \($0)") }

        _ = projection(viewModel, tabs: tabs, snapshot: viewModel.ui.sessionSidebar.snapshot)

        XCTAssertEqual(viewModel.test_sidebarSessionRowsBuildCount, 1)
        XCTAssertEqual(
            viewModel.test_sidebarSearchFieldsMaterializationCount,
            0,
            "an empty search box must not normalize any row"
        )
    }

    func testActiveSearchProjectionMaterializesFieldsAndStillFilters() {
        let viewModel = makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Café RÉSUMÉ"),
            ComposeTabState(id: id(2), name: "Unrelated")
        ]
        let store = viewModel.ui.sessionSidebar
        store.update(searchText: "cafe")

        let result = projection(viewModel, tabs: tabs, snapshot: store.snapshot)

        XCTAssertEqual(viewModel.test_sidebarSearchFieldsMaterializationCount, 2)
        XCTAssertEqual(result.filteredSessions.map(\.tabID), [id(1)])
    }

    /// Drives the real `AgentSessionSidebarUIStore` publish paths rather than a
    /// synthetic snapshot, because `buildSidebarSessions` keys its row cache on
    /// the live store's `rowContentRevision`.
    func testPresentationOnlyStoreChangesReprojectWithoutRebuildingRows() {
        let viewModel = makeViewModel()
        let tabs = (1 ... 3).map { ComposeTabState(id: id($0), name: "Session \($0)") }
        let store = viewModel.ui.sessionSidebar

        _ = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(viewModel.test_sidebarSessionRowsBuildCount, 1)
        XCTAssertEqual(viewModel.test_sidebarListProjectionBuildCount, 1)

        store.setThreadCollapsed(true, for: .tab(id(1)))
        XCTAssertTrue(store.markRunStateAttention(tabID: id(2), state: .completed))
        _ = projection(viewModel, tabs: tabs, snapshot: store.snapshot)

        XCTAssertEqual(viewModel.test_sidebarListProjectionBuildCount, 2, "projection must re-run")
        XCTAssertEqual(viewModel.test_sidebarSessionRowsBuildCount, 1, "rows must not rebuild")
    }

    /// `observeSidebarRunStateTransition` relies on `clearRunStateAttention`
    /// having published something: when the clear publishes, it deliberately does
    /// *not* call `syncSidebarUIState(refresh:reason:)`. Before this change the
    /// clear also bumped `rowContentRevision`, so the sidebar happened to update
    /// via a full row rebuild. Now the clear is presentation-only, so this proves
    /// the transition still reaches the sidebar through re-projection alone.
    func testRunningTransitionClearingAttentionUpdatesSidebarWithoutRebuildingRows() {
        let viewModel = makeViewModel()
        let tabs = (1 ... 3).map { ComposeTabState(id: id($0), name: "Session \($0)") }
        let store = viewModel.ui.sessionSidebar
        let backgroundTabID = id(2)
        let session = AgentModeViewModel.TabSession(tabID: backgroundTabID)

        // Seed the observed run state so the first real transition is not swallowed.
        session.runState = .idle
        viewModel.observeSidebarRunStateTransition(for: session)

        // A background completion raises an unseen-attention badge.
        session.runState = .completed
        viewModel.observeSidebarRunStateTransition(for: session)
        XCTAssertEqual(store.attentionRunState(for: backgroundTabID), .completed)

        _ = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        let rowBuildsAfterBaseline = viewModel.test_sidebarSessionRowsBuildCount
        let projectionBuildsAfterBaseline = viewModel.test_sidebarListProjectionBuildCount
        let revisionBeforeClear = store.snapshot.revision
        let rowContentRevisionBeforeClear = store.snapshot.rowContentRevision

        // Resuming the run supersedes the stale badge.
        session.runState = .running
        viewModel.observeSidebarRunStateTransition(for: session)

        XCTAssertNil(
            store.attentionRunState(for: backgroundTabID),
            "resuming a run must clear the stale completion badge"
        )
        XCTAssertGreaterThan(
            store.snapshot.revision,
            revisionBeforeClear,
            "the clear must publish so the sidebar re-projects"
        )
        XCTAssertEqual(
            store.snapshot.rowContentRevision,
            rowContentRevisionBeforeClear,
            "the duplicate content fingerprint must not force another row rebuild"
        )

        _ = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(
            viewModel.test_sidebarListProjectionBuildCount,
            projectionBuildsAfterBaseline + 1,
            "the cleared badge must reach the sidebar through re-projection"
        )
        XCTAssertEqual(
            viewModel.test_sidebarSessionRowsBuildCount,
            rowBuildsAfterBaseline,
            "a duplicate content fingerprint must not rebuild rows for an attention-only transition"
        )
    }

    func testBackgroundWaitingTransitionRefreshesCachedSearchFields() {
        let viewModel = makeViewModel()
        var tabs = (1 ... 3).map { ComposeTabState(id: id($0), name: "Session \($0)") }
        let backgroundTabID = id(2)
        tabs[1].activeAgentSessionID = id(500)
        let session = AgentModeViewModel.TabSession(tabID: backgroundTabID)
        session.runState = .running
        session.hasLoadedPersistedState = true
        XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(sessionID: id(500), on: session))
        viewModel.test_installLiveSession(session)

        // Seed both transition observation and the content fingerprint while
        // the background session is running.
        viewModel.observeSidebarRunStateTransition(for: session)
        viewModel.syncSidebarUIState(refresh: true, reason: .runState, sidebarTabs: tabs)
        viewModel.setSessionSidebarSearchText("approval")

        let before = projection(viewModel, tabs: tabs, snapshot: viewModel.ui.sessionSidebar.snapshot)
        XCTAssertFalse(before.filteredSessions.contains { $0.tabID == backgroundTabID })
        let rowBuildsBeforeTransition = viewModel.test_sidebarSessionRowsBuildCount
        let rowContentRevisionBeforeTransition = viewModel.ui.sessionSidebar.snapshot.rowContentRevision

        // The tab remains active across this transition, so tabsWithActiveAgentRun
        // does not change. The transition observer must still refresh the row's
        // cached run-state search source.
        session.runState = .waitingForApproval
        viewModel.observeSidebarRunStateTransition(for: session)

        XCTAssertGreaterThan(
            viewModel.ui.sessionSidebar.snapshot.rowContentRevision,
            rowContentRevisionBeforeTransition
        )
        let after = projection(viewModel, tabs: tabs, snapshot: viewModel.ui.sessionSidebar.snapshot)
        XCTAssertTrue(after.filteredSessions.contains { $0.tabID == backgroundTabID })
        XCTAssertEqual(viewModel.test_sidebarSessionRowsBuildCount, rowBuildsBeforeTransition + 1)
    }

    /// The row builder prefers the live session's worktree bindings, and the index-summary updates
    /// return early when the session has no owner-validated index entry. The live change must
    /// still refresh rows through the content fingerprint instead of waiting for a debounced save.
    func testLiveWorktreeBindingChangeWithoutIndexEntryRefreshesRows() throws {
        let viewModel = makeViewModel()
        var tabs = (1 ... 3).map { ComposeTabState(id: id($0), name: "Session \($0)") }
        let tabID = id(2)
        tabs[1].activeAgentSessionID = id(600)
        let session = AgentModeViewModel.TabSession(tabID: tabID)
        session.hasLoadedPersistedState = true
        XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(sessionID: id(600), on: session))
        viewModel.test_installLiveSession(session)
        XCTAssertNil(viewModel.ownerValidatedSessionIndex[id(600)], "Precondition: no index entry carries the summary")

        viewModel.syncSidebarUIState(refresh: true, reason: .metadataUpdated, sidebarTabs: tabs)
        let before = projection(viewModel, tabs: tabs, snapshot: viewModel.ui.sessionSidebar.snapshot)
        XCTAssertNil(before.filteredSessions.first { $0.tabID == tabID }?.worktree)
        let rowContentRevisionBefore = viewModel.ui.sessionSidebar.snapshot.rowContentRevision

        session.worktreeBindings = [AgentSessionWorktreeBinding(
            id: "bind_sidebar", repositoryID: "repo_sidebar", repoKey: "repo",
            logicalRootPath: "/tmp/sidebar-repo", logicalRootName: "sidebar-repo",
            worktreeID: "wt_sidebar", worktreeRootPath: "/tmp/sidebar-repo-wt", worktreeName: "sidebar-wt",
            branch: "feature/sidebar", head: "abcdef", visualLabel: "sidebar", visualColorHex: "#3366FF",
            boundAt: Date(timeIntervalSinceReferenceDate: 123), source: "test"
        )]
        viewModel.syncSidebarUIState(refresh: true, reason: .metadataUpdated, sidebarTabs: tabs)

        XCTAssertGreaterThan(
            viewModel.ui.sessionSidebar.snapshot.rowContentRevision, rowContentRevisionBefore,
            "A live worktree binding change is row content even without an index entry"
        )
        let after = projection(viewModel, tabs: tabs, snapshot: viewModel.ui.sessionSidebar.snapshot)
        XCTAssertEqual(try XCTUnwrap(after.filteredSessions.first { $0.tabID == tabID }?.worktree).rawLabel, "sidebar")
    }

    func testForcedSidebarRefreshRebuildsRows() {
        let viewModel = makeViewModel()
        let tabs = (1 ... 3).map { ComposeTabState(id: id($0), name: "Session \($0)") }
        let store = viewModel.ui.sessionSidebar

        _ = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(viewModel.test_sidebarSessionRowsBuildCount, 1)

        store.refresh()
        _ = projection(viewModel, tabs: tabs, snapshot: store.snapshot)

        XCTAssertEqual(
            viewModel.test_sidebarSessionRowsBuildCount,
            2,
            "a forced content refresh remains the row-content invalidation path"
        )
    }

    // MARK: - Pins, groups, and facets

    func testPinnedAndGroupSearchFacetsFilterRows() {
        let viewModel = makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Alpha", isPinned: true, sidebarGroup: "My lanes"),
            ComposeTabState(id: id(2), name: "Beta", sidebarGroup: "Lanes"),
            ComposeTabState(id: id(3), name: "Gamma", isPinned: true)
        ]
        let store = viewModel.ui.sessionSidebar
        func filtered(_ text: String) -> Set<UUID> {
            store.update(searchText: text)
            return Set(projection(viewModel, tabs: tabs, snapshot: store.snapshot).filteredSessions.map(\.tabID))
        }
        XCTAssertEqual(filtered("is:pinned"), [id(1), id(3)])
        XCTAssertEqual(filtered("group:lanes"), [id(2)])
        XCTAssertEqual(filtered("group:\"My lanes\""), [id(1)])
        XCTAssertEqual(filtered("is:pinned gamma"), [id(3)], "facets combine with free text")
        XCTAssertEqual(filtered("is:pinned group:lanes"), [])

        let query = AgentSessionSearchQuery.parse("IS:PINNED group:Lanes beta")
        XCTAssertTrue(query.requiresPinned)
        XCTAssertEqual(query.groupFacets, ["lanes"])
        XCTAssertEqual(query.tokens, ["beta"])
    }

    func testProjectionExposesAllActiveAndArchivedSessionsWithoutPaginationCap() {
        let now = Date()
        let viewModel = makeViewModel()
        let pinned = (1 ... 20).map {
            ComposeTabState(id: id($0), name: "Pinned \($0)", lastModified: now.addingTimeInterval(TimeInterval(-$0)), isPinned: true, pinnedOrder: $0)
        }
        let unpinned = (21 ... 1050).map {
            ComposeTabState(id: id($0), name: "Session \($0)", lastModified: now.addingTimeInterval(TimeInterval(-$0)))
        }
        let stashed = (2001 ... 2900).map { index in
            StashedTab(
                id: id(index),
                tab: ComposeTabState(
                    id: id(index + 1000),
                    name: "Archived \(index)",
                    lastModified: now.addingTimeInterval(TimeInterval(-index)),
                    activeAgentSessionID: id(index + 5000)
                ),
                stashedAt: now.addingTimeInterval(TimeInterval(-index))
            )
        }

        let result = viewModel.sidebarListProjection(
            workspaceID: nil,
            composeTabs: pinned + unpinned,
            stashedTabs: stashed,
            currentTabID: pinned.first?.id,
            sidebarSnapshot: viewModel.ui.sessionSidebar.snapshot,
            archivedSessionsExpanded: true,
            showComposeTabsWithoutAgentSessions: true
        )

        XCTAssertEqual(result.filteredSessions.count, 1050)
        XCTAssertEqual(result.renderedActiveRows.count, 1050)
        XCTAssertEqual(result.archivedSessionTabsForRows.count, 900)
        XCTAssertEqual(result.renderedArchivedRows.count, 900)
        XCTAssertEqual(result.renderedSelectionOrder.count, 1950)
    }

    func testSessionSwitchReusesActiveAndArchivedProjectionCachesExceptWhenRevealingCollapsedBranch() {
        let now = Date()
        let viewModel = makeViewModel()
        let parentTabID = id(1)
        let parentSessionID = id(101)
        let childTabID = id(2)
        let childSessionID = id(102)
        let siblingTabID = id(3)
        let siblingSessionID = id(103)
        let olderTabID = id(4)
        let olderSessionID = id(104)

        let tabs = [
            ComposeTabState(id: parentTabID, name: "Parent", lastModified: now, activeAgentSessionID: parentSessionID),
            ComposeTabState(id: childTabID, name: "Child", lastModified: now.addingTimeInterval(-10), activeAgentSessionID: childSessionID),
            ComposeTabState(id: siblingTabID, name: "Sibling", lastModified: now.addingTimeInterval(-20), activeAgentSessionID: siblingSessionID),
            ComposeTabState(id: olderTabID, name: "Older", lastModified: now.addingTimeInterval(-3 * 86400), activeAgentSessionID: olderSessionID)
        ]
        for (index, tab) in tabs.enumerated() {
            let session = AgentModeViewModel.TabSession(tabID: tab.id)
            session.hasLoadedPersistedState = true
            session.lastActivityAt = tab.lastModified
            if index == 1 {
                session.parentSessionID = parentSessionID
            }
            XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(sessionID: tab.activeAgentSessionID, on: session))
            viewModel.test_installLiveSession(session)
        }
        let stashed = [
            StashedTab(
                id: id(500),
                tab: ComposeTabState(
                    id: id(501),
                    name: "Archived 1",
                    lastModified: now,
                    activeAgentSessionID: id(502)
                ),
                stashedAt: now
            )
        ]
        let store = viewModel.ui.sessionSidebar
        store.updateCalendarDay(now)

        func project(currentTabID: UUID?) -> AgentModeViewModel.SidebarListProjection {
            viewModel.sidebarListProjection(
                workspaceID: nil,
                composeTabs: tabs,
                stashedTabs: stashed,
                currentTabID: currentTabID,
                sidebarSnapshot: store.snapshot,
                archivedSessionsExpanded: true,
                showComposeTabsWithoutAgentSessions: true
            )
        }

        _ = project(currentTabID: parentTabID)
        XCTAssertEqual(viewModel.test_sidebarListProjectionBuildCount, 1)
        XCTAssertEqual(viewModel.test_archivedSidebarProjectionBuildCount, 1)

        // Switching between visible top-level sessions reuses both active and archived projections.
        _ = project(currentTabID: siblingTabID)
        XCTAssertEqual(viewModel.test_sidebarListProjectionBuildCount, 1)
        XCTAssertEqual(viewModel.test_archivedSidebarProjectionBuildCount, 1)

        // Collapsing a thread rebuilds the active projection while reusing the archived projection.
        store.setThreadCollapsed(true, for: .key(sessionID: parentSessionID, tabID: parentTabID))
        let collapsedWhileSiblingActive = project(currentTabID: siblingTabID)
        XCTAssertEqual(viewModel.test_sidebarListProjectionBuildCount, 2)
        XCTAssertEqual(viewModel.test_archivedSidebarProjectionBuildCount, 1)
        XCTAssertFalse(collapsedWhileSiblingActive.filteredSessions.contains(where: { $0.tabID == childTabID }))

        // Switching between tabs outside the collapsed thread still reuses both projections.
        _ = project(currentTabID: olderTabID)
        XCTAssertEqual(viewModel.test_sidebarListProjectionBuildCount, 2)
        XCTAssertEqual(viewModel.test_archivedSidebarProjectionBuildCount, 1)

        // Selecting a child inside the collapsed thread invalidates the active projection so it is revealed.
        let revealedChild = project(currentTabID: childTabID)
        XCTAssertEqual(viewModel.test_sidebarListProjectionBuildCount, 3)
        XCTAssertEqual(viewModel.test_archivedSidebarProjectionBuildCount, 1)
        XCTAssertTrue(revealedChild.filteredSessions.contains(where: { $0.tabID == childTabID }))

        // Collapsing Today makes sectionContainsActive depend on whether currentTabID is inside Today.
        store.setSectionCollapsed(true, for: .dateBucket(.today))
        let todayCollapsedOlderActive = project(currentTabID: olderTabID)
        XCTAssertEqual(viewModel.test_sidebarListProjectionBuildCount, 4)
        XCTAssertEqual(viewModel.test_archivedSidebarProjectionBuildCount, 1)
        XCTAssertEqual(todayCollapsedOlderActive.renderedActiveRows.first(where: { $0.sectionID == .dateBucket(.today) })?.sectionContainsActive, false)

        let todayCollapsedParentActive = project(currentTabID: parentTabID)
        XCTAssertEqual(viewModel.test_sidebarListProjectionBuildCount, 5)
        XCTAssertEqual(viewModel.test_archivedSidebarProjectionBuildCount, 1)
        XCTAssertEqual(todayCollapsedParentActive.renderedActiveRows.first(where: { $0.sectionID == .dateBucket(.today) })?.sectionContainsActive, true)
    }

    func testDayBoundariesMatchCalendarBucketAcrossTodayYesterdayPreviousAndFuture() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let utcNow = Date(timeIntervalSince1970: 1_790_683_200)

        var saoPaulo = Calendar(identifier: .gregorian)
        saoPaulo.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Sao_Paulo"))
        // 2018-11-04 in America/Sao_Paulo had a midnight DST spring-forward (00:00 -> 01:00).
        let dstDay = try XCTUnwrap(saoPaulo.date(from: DateComponents(year: 2018, month: 11, day: 4, hour: 12)))
        let dayAfterDST = try XCTUnwrap(saoPaulo.date(from: DateComponents(year: 2018, month: 11, day: 5, hour: 12)))

        for (calendar, now) in [(utc, utcNow), (saoPaulo, dstDay), (saoPaulo, dayAfterDST)] {
            let boundaries = AgentSidebarDateSectionBucket.DayBoundaries(now: now, calendar: calendar)
            let todayStart = calendar.startOfDay(for: now)
            let yesterdayStart = try XCTUnwrap(boundaries.yesterdayStart)
            let yesterdayMidday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now))
            let samples: [Date] = [
                now.addingTimeInterval(86400),
                now,
                todayStart,
                todayStart.addingTimeInterval(-1),
                todayStart.addingTimeInterval(-3600),
                yesterdayStart,
                yesterdayStart.addingTimeInterval(-1),
                todayStart.addingTimeInterval(-3 * 86400)
            ]
            for sample in samples {
                let clamped = min(sample, now)
                let expected: AgentSidebarDateSectionBucket = if calendar.isDate(clamped, inSameDayAs: now) {
                    .today
                } else if calendar.isDate(clamped, inSameDayAs: yesterdayMidday) {
                    .yesterday
                } else {
                    .previous
                }
                XCTAssertEqual(
                    boundaries.bucket(for: sample),
                    expected,
                    "DayBoundaries mismatch for \(sample) in \(calendar.timeZone.identifier) with now=\(now)"
                )
                XCTAssertEqual(
                    AgentSidebarDateSectionBucket.bucket(for: sample, relativeTo: now, calendar: calendar),
                    expected,
                    "Static bucket mismatch for \(sample) in \(calendar.timeZone.identifier) with now=\(now)"
                )
            }
        }
    }

    func testSearchExpandsStoredCollapsedGroupsForRenderingSelectionAndNavigation() throws {
        let viewModel = makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Matching one", sidebarGroup: "A", activeAgentSessionID: id(101)),
            ComposeTabState(id: id(2), name: "Matching two", sidebarGroup: "A", activeAgentSessionID: id(102)),
            ComposeTabState(id: id(3), name: "Other", sidebarGroup: "B", activeAgentSessionID: id(103))
        ]
        let store = viewModel.ui.sessionSidebar
        store.toggleGroupCollapsed("A")
        XCTAssertTrue(projection(viewModel, tabs: tabs, snapshot: store.snapshot).renderedSelectionOrder.allSatisfy {
            $0 != .active(tabID: id(1)) && $0 != .active(tabID: id(2))
        })
        viewModel.setSessionSidebarSearchText("matching")
        let result = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        let rendered = AgentSidebarDateSectionBuilder.renderedActiveRowsWithGroups(
            for: result.filteredSessions, collapsedGroups: store.snapshot.collapsedSidebarGroups,
            searchText: store.snapshot.searchText
        )
        XCTAssertEqual(Set(rendered.filter { !$0.hidesRow }.map(\.session.tabID)), [id(1), id(2)])
        XCTAssertTrue(rendered.allSatisfy { !$0.isGroupCollapsed })
        XCTAssertEqual(result.renderedSelectionOrder, rendered.map { .active(tabID: $0.session.tabID) })
        let first = try XCTUnwrap(rendered.first)
        let second = try XCTUnwrap(rendered.dropFirst().first)
        XCTAssertEqual(viewModel.sessionSidebarShortcutTabID(at: 0, in: tabs, currentTabID: nil), first.session.tabID)
        XCTAssertEqual(
            viewModel.adjacentSidebarSessionTabID(from: first.session.tabID, forward: true, in: tabs, currentTabID: nil),
            second.session.tabID
        )
        viewModel.toggleSidebarGroupCollapsed("A")
        XCTAssertEqual(store.snapshot.collapsedSidebarGroups, ["A"], "search and its disabled collapse action preserve the stored preference")
        viewModel.setSessionSidebarSearchText("  ")
        let cleared = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(cleared.renderedSelectionOrder, [.active(tabID: id(3))], "clearing search restores the stored collapse")
    }

    func testGroupSectionsRenderFirstInGroupOrderAndCollapse() {
        let viewModel = makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Ungrouped"),
            ComposeTabState(id: id(2), name: "In B", sidebarGroup: "B", sidebarGroupOrder: 1),
            ComposeTabState(id: id(3), name: "In A", sidebarGroup: "A", sidebarGroupOrder: 0),
            ComposeTabState(id: id(4), name: "Also A", sidebarGroup: "A", sidebarGroupOrder: 0)
        ]
        let rows = projection(viewModel, tabs: tabs, snapshot: viewModel.ui.sessionSidebar.snapshot).filteredSessions
        let rendered = AgentSidebarDateSectionBuilder.renderedActiveRowsWithGroups(for: rows, collapsedGroups: [])
        XCTAssertEqual(rendered.compactMap(\.groupName), ["A", "B"])
        XCTAssertEqual(Set(rendered.prefix(2).map(\.session.tabID)), [id(3), id(4)])
        XCTAssertEqual(rendered.last?.session.tabID, id(1), "ungrouped rows keep their date sections after groups")
        XCTAssertEqual(rendered.first?.groupRowCount, 2)

        let collapsed = AgentSidebarDateSectionBuilder.renderedActiveRowsWithGroups(for: rows, collapsedGroups: ["A"])
        let groupA = collapsed.filter { $0.headerTitle == "A" }
        XCTAssertEqual(groupA.count, 1, "a collapsed group keeps one header carrier")
        XCTAssertEqual(groupA.first?.hidesRow, true)
        XCTAssertEqual(collapsed.filter(\.isFirstHeader).map(\.headerTitle), ["A"])

        let ungroupedOnly = [rows.first { $0.tabID == id(1) }].compactMap(\.self)
        XCTAssertEqual(
            AgentSidebarDateSectionBuilder.renderedActiveRowsWithGroups(for: ungroupedOnly, collapsedGroups: []).map(\.id),
            AgentSidebarDateSectionBuilder.renderedActiveRows(
                for: AgentSidebarDateSectionBuilder.activeSections(for: ungroupedOnly)
            ).map(\.id),
            "without groups the list is unchanged"
        )
    }

    func testUngroupedPinsLeadWithoutDuplicatingGroupedPinsDuringSearch() {
        let viewModel = makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Ordinary"),
            ComposeTabState(id: id(2), name: "Alpha", isPinned: true, sidebarGroup: "Team"),
            ComposeTabState(id: id(3), name: "Beta", isPinned: true),
            ComposeTabState(id: id(4), name: "Other")
        ]
        let store = viewModel.ui.sessionSidebar
        store.toggleGroupCollapsed("Team")
        viewModel.setSessionSidebarSearchText("a")
        let result = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        let rendered = AgentSidebarDateSectionBuilder.renderedActiveRowsWithGroups(
            for: result.filteredSessions, collapsedGroups: store.snapshot.collapsedSidebarGroups,
            searchText: store.snapshot.searchText, now: tabs[0].lastModified
        )
        XCTAssertEqual(rendered.map(\.session.tabID), [id(3), id(2), id(1)])
        XCTAssertEqual(rendered.map(\.headerTitle), ["Pinned", "Team", "Today"])
        XCTAssertEqual(rendered.map(\.isFirstHeader), [true, false, false])
        XCTAssertEqual(result.renderedSelectionOrder, rendered.map { .active(tabID: $0.session.tabID) })
        XCTAssertEqual(AgentModeViewModel.sidebarDisplayOrder(result.filteredSessions, collapsedGroups: ["Team"]).map(\.tabID), [id(3), id(1)])
    }

    func testParentShortcutsFollowPinnedSectionsAndEffectiveGroupVisibility() {
        let viewModel = makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Gamma", activeAgentSessionID: id(101)),
            ComposeTabState(id: id(2), name: "Alpha", isPinned: true, sidebarGroup: "Team", activeAgentSessionID: id(102)),
            ComposeTabState(id: id(3), name: "Beta", isPinned: true, activeAgentSessionID: id(103))
        ]
        func nextParent(_ from: UUID, forward: Bool = true) -> UUID? {
            viewModel.adjacentSidebarSessionTabID(
                from: from, forward: forward, in: tabs, currentTabID: from, parentsOnly: true
            )
        }
        XCTAssertEqual(nextParent(id(3)), id(2))
        XCTAssertEqual(nextParent(id(2), forward: false), id(3))
        viewModel.toggleSidebarGroupCollapsed("Team")
        XCTAssertEqual(nextParent(id(3)), id(1))
        viewModel.setSessionSidebarSearchText("a")
        XCTAssertEqual(nextParent(id(3)), id(2))
        viewModel.setSessionSidebarSearchText("Beta")
        XCTAssertNil(nextParent(id(3)), "the only visible parent is already active")
    }

    func testPinnedSectionLeadsActiveAndPinnedTabs() {
        let viewModel = makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Ordinary"),
            ComposeTabState(id: id(2), name: "Important", isPinned: true)
        ]
        let store = viewModel.ui.sessionSidebar
        store.markRunStateAttention(tabID: id(1), state: .failed)
        store.markRunStateAttention(tabID: id(2), state: .failed)
        for tab in [AgentSidebarTab.active, .pinned] {
            store.setSidebarTab(tab)
            let rows = projection(viewModel, tabs: tabs, snapshot: store.snapshot).filteredSessions
            let rendered = AgentSidebarDateSectionBuilder.renderedActiveRowsWithGroups(
                for: rows, collapsedGroups: [], now: tabs[0].lastModified
            )
            XCTAssertEqual(rendered.filter(\.showsHeader).map(\.headerTitle), tab == .active ? ["Pinned", "Today"] : ["Pinned"])
            XCTAssertEqual(rendered.first?.session.tabID, id(2))
        }
    }

    func testSelectionOrderFollowsGroupedVisibleRowsAndSkipsCollapsedGroups() {
        let viewModel = makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Ungrouped"),
            ComposeTabState(id: id(2), name: "In A", sidebarGroup: "A", sidebarGroupOrder: 0),
            ComposeTabState(id: id(3), name: "Also A", sidebarGroup: "A", sidebarGroupOrder: 0)
        ]
        let store = viewModel.ui.sessionSidebar
        let expanded = projection(viewModel, tabs: tabs, snapshot: store.snapshot).renderedSelectionOrder
        XCTAssertEqual(Set(expanded.prefix(2)), [.active(tabID: id(2)), .active(tabID: id(3))], "group rows come first")
        XCTAssertEqual(expanded.last, .active(tabID: id(1)))

        store.toggleGroupCollapsed("A")
        let collapsed = projection(viewModel, tabs: tabs, snapshot: store.snapshot).renderedSelectionOrder
        XCTAssertEqual(collapsed, [.active(tabID: id(1))], "rows of a collapsed group are not selectable (Cmd-A)")
    }

    func testSortModesAreNonDestructiveAndPreserveSavedManualRanks() {
        let now = Date(timeIntervalSince1970: 1_790_683_200)
        let viewModel = makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Zulu Pin", lastModified: now, isPinned: true, pinnedOrder: 1),
            ComposeTabState(id: id(2), name: "Alpha Pin", lastModified: now.addingTimeInterval(-600), isPinned: true, pinnedOrder: 0),
            ComposeTabState(id: id(3), name: "Unranked Newer Pin", lastModified: now.addingTimeInterval(-60), isPinned: true),
            ComposeTabState(id: id(4), name: "Group Item B", lastModified: now, sidebarGroup: "Work", sidebarGroupOrder: 0, sidebarGroupItemOrder: 1),
            ComposeTabState(id: id(5), name: "Group Item A", lastModified: now.addingTimeInterval(-300), sidebarGroup: "Work", sidebarGroupOrder: 0, sidebarGroupItemOrder: 0),
            ComposeTabState(id: id(6), name: "Beta Ordinary", lastModified: now),
            ComposeTabState(id: id(7), name: "Alpha Ordinary", lastModified: now.addingTimeInterval(-172_800))
        ]
        let store = viewModel.ui.sessionSidebar

        // Default: Recent Activity sorts everything newest-first (ignoring stale pinnedOrder/groupItemOrder without erasing them).
        XCTAssertEqual(store.snapshot.sortConfig, .default)
        let recent = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(recent.filteredSessions.map(\.tabID), [id(1), id(3), id(2), id(4), id(5), id(6), id(7)])
        let recentRendered = AgentSidebarDateSectionBuilder.renderedActiveRowsWithSections(
            for: recent.filteredSessions, sortConfig: store.snapshot.sortConfig, now: now
        )
        XCTAssertEqual(recentRendered.filter(\.showsHeader).map(\.headerTitle), ["Pinned", "Work", "Today", "Previous"])

        // Name (A → Z): alphabetical within Pinned/Groups, and merges date buckets into a single Sessions section.
        store.setSortMode(.name)
        let byName = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(byName.filteredSessions.map(\.tabID), [id(2), id(3), id(1), id(5), id(4), id(7), id(6)])
        let nameRendered = AgentSidebarDateSectionBuilder.renderedActiveRowsWithSections(
            for: byName.filteredSessions, sortConfig: store.snapshot.sortConfig, now: now
        )
        XCTAssertEqual(nameRendered.filter(\.showsHeader).map(\.headerTitle), ["Pinned", "Work", "Sessions"])

        // Reversed Name (Z → A)
        store.setSortReversed(true)
        let byNameDesc = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(byNameDesc.filteredSessions.map(\.tabID), [id(1), id(3), id(2), id(4), id(5), id(6), id(7)])

        // Switching to Custom Order restores the exact saved manual ranks (with unranked pins by recency).
        store.setSortMode(.custom)
        XCTAssertFalse(store.snapshot.sortConfig.isReversed, "switching sort mode resets reversed direction")
        let custom = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(custom.filteredSessions.map(\.tabID), [id(2), id(1), id(3), id(5), id(4), id(6), id(7)])

        // Needs Attention floats failed/waiting sessions first within each section.
        store.markRunStateAttention(tabID: id(7), state: .failed)
        store.markRunStateAttention(tabID: id(2), state: .waitingForUser)
        store.setSortMode(.attention)
        let attention = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(attention.filteredSessions.prefix(3).map(\.tabID), [id(2), id(1), id(3)])
        XCTAssertEqual(attention.filteredSessions.suffix(2).map(\.tabID), [id(7), id(6)])
    }

    func testDayRolloverReprojectsCollapsedSectionsAndSelectionTogether() throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: today))
        let vm = makeViewModel()
        let store = vm.ui.sessionSidebar
        store.updateCalendarDay(today)
        let tabs = (1 ... 3).map { ComposeTabState(id: id($0), name: "Item \($0)", lastModified: today) }
        store.setSectionCollapsed(true, for: .dateBucket(.today))
        let before = projection(vm, tabs: tabs, snapshot: store.snapshot)
        XCTAssertTrue(before.renderedSelectionOrder.isEmpty)
        XCTAssertEqual(before.renderedActiveRows.count, 1)
        XCTAssertEqual(before.renderedActiveRows.first?.hidesRow, true)
        store.updateCalendarDay(tomorrow)
        let after = projection(vm, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(after.availableSectionIDs, [.dateBucket(.yesterday)])
        XCTAssertEqual(after.renderedActiveRows.count, 3)
        XCTAssertEqual(after.renderedSelectionOrder.count, 3)
        store.setSectionCollapsed(true, for: .dateBucket(.yesterday))
        XCTAssertTrue(projection(vm, tabs: tabs, snapshot: store.snapshot).renderedSelectionOrder.isEmpty)
    }

    func testOldestFirstAndAttentionNavigationFollowTheChosenDisplayOrder() {
        let vm = makeViewModel()
        let store = vm.ui.sessionSidebar
        let tabs = [
            ComposeTabState(id: id(1), name: "Bravo", lastModified: Date(timeIntervalSince1970: 100), activeAgentSessionID: id(101)),
            ComposeTabState(id: id(2), name: "Alpha", lastModified: Date(timeIntervalSince1970: 300), activeAgentSessionID: id(102)),
            ComposeTabState(id: id(3), name: "Zulu", lastModified: Date(timeIntervalSince1970: 200), activeAgentSessionID: id(103))
        ]
        store.setSortReversed(true)
        let oldest = projection(vm, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(oldest.filteredSessions.map(\.tabID), [id(1), id(3), id(2)])
        store.setSortMode(.name)
        for tab in tabs {
            store.markRunStateAttention(tabID: tab.id, state: .completed)
        }
        XCTAssertEqual(vm.nextAttentionSidebarSessionTabID(from: id(2), in: tabs), id(1))
        store.setSortReversed(true)
        XCTAssertEqual(vm.nextAttentionSidebarSessionTabID(from: id(2), in: tabs), id(3))
    }

    func testAllSectionsCollapsePersistAndSuppressRedundantPinIndicators() {
        let now = Date()
        let calendar = Calendar.current
        let viewModel = makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Pinned One", lastModified: now, isPinned: true),
            ComposeTabState(id: id(2), name: "Pinned In Custom Group", lastModified: now, isPinned: true, sidebarGroup: "Pinned", sidebarGroupOrder: 0),
            ComposeTabState(id: id(3), name: "Today One", lastModified: now),
            ComposeTabState(id: id(4), name: "Previous One", lastModified: now.addingTimeInterval(-172_800))
        ]
        let store = viewModel.ui.sessionSidebar
        store.markRunStateAttention(tabID: id(1), state: .failed)

        // Built-in `.pinned` does not collide with a custom group literally named `"Pinned"`.
        let encoded = AgentSidebarSectionID.encodeStorage([.pinned, .group("Pinned"), .dateBucket(.today), .overseers])
        XCTAssertEqual(
            AgentSidebarSectionID.decodeStorage(encoded),
            [.pinned, .group("Pinned"), .dateBucket(.today), .overseers]
        )

        // Expanded: rows inside `.pinned` suppress inline pin icon; pinned row in custom group keeps it.
        let expandedProj = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        let expandedRendered = AgentSidebarDateSectionBuilder.renderedActiveRowsWithSections(
            for: expandedProj.filteredSessions,
            sortConfig: store.snapshot.sortConfig,
            collapsedSections: store.snapshot.collapsedSections,
            sectionSummaries: expandedProj.sectionSummaries,
            currentTabID: id(1),
            attentionTabIDs: Set(store.snapshot.attentionRunStateByTabID.keys),
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(expandedRendered.first(where: { $0.session.tabID == id(1) })?.suppressesInlinePinIndicator, true)
        XCTAssertEqual(expandedRendered.first(where: { $0.session.tabID == id(2) })?.suppressesInlinePinIndicator, false)

        // Collapsing `.pinned` leaves `.group("Pinned")` expanded and reports hidden attention + active state on the header.
        store.toggleSectionCollapsed(.pinned)
        store.toggleSectionCollapsed(.dateBucket(.today))
        let collapsedProj = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(collapsedProj.renderedSelectionOrder, [.active(tabID: id(2)), .active(tabID: id(4))])

        let collapsedRendered = AgentSidebarDateSectionBuilder.renderedActiveRowsWithSections(
            for: collapsedProj.filteredSessions,
            sortConfig: store.snapshot.sortConfig,
            collapsedSections: store.snapshot.collapsedSections,
            sectionSummaries: collapsedProj.sectionSummaries,
            currentTabID: id(1),
            attentionTabIDs: Set(store.snapshot.attentionRunStateByTabID.keys),
            now: now,
            calendar: calendar
        )
        let pinnedHeader = collapsedRendered.first { $0.sectionID == .pinned }
        XCTAssertEqual(pinnedHeader?.isSectionCollapsed, true)
        XCTAssertEqual(pinnedHeader?.hidesRow, true)
        XCTAssertEqual(pinnedHeader?.sectionRowCount, 1)
        XCTAssertEqual(pinnedHeader?.sectionAttentionCount, 1)
        XCTAssertEqual(pinnedHeader?.sectionContainsActive, true)

        let customPinnedGroupHeader = collapsedRendered.first { $0.sectionID == .group("Pinned") }
        XCTAssertEqual(customPinnedGroupHeader?.isSectionCollapsed, false)
        XCTAssertEqual(customPinnedGroupHeader?.hidesRow, false)

        // Active search expands all sections temporarily without erasing saved collapsed sections.
        viewModel.setSessionSidebarSearchText("One")
        let searched = projection(viewModel, tabs: tabs, snapshot: store.snapshot)
        XCTAssertEqual(Set(searched.renderedSelectionOrder), [.active(tabID: id(1)), .active(tabID: id(3)), .active(tabID: id(4))])
        XCTAssertEqual(store.snapshot.collapsedSections, [.archived, .pinned, .dateBucket(.today)])
    }

    func testCollapsedSectionHidesRowsWhileLeavingOtherSectionsFullyVisible() {
        let now = Date()
        let viewModel = makeViewModel()
        let todayTabs = (1 ... 12).map { index in
            ComposeTabState(id: id(index), name: "Today \(index)", lastModified: now)
        }
        let previousTab = ComposeTabState(
            id: id(99),
            name: "Previous Item",
            lastModified: now.addingTimeInterval(-3 * 86400)
        )
        let tabs = todayTabs + [previousTab]
        let store = viewModel.ui.sessionSidebar
        store.updateCalendarDay(now)

        let expanded = viewModel.sidebarListProjection(
            workspaceID: nil,
            composeTabs: tabs,
            stashedTabs: [],
            currentTabID: nil,
            sidebarSnapshot: store.snapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: true
        )
        XCTAssertEqual(expanded.renderedActiveRows.count, 13)
        XCTAssertTrue(expanded.renderedActiveRows.contains(where: { $0.session.tabID == id(99) }))

        store.toggleSectionCollapsed(.dateBucket(.today))
        let collapsed = viewModel.sidebarListProjection(
            workspaceID: nil,
            composeTabs: tabs,
            stashedTabs: [],
            currentTabID: nil,
            sidebarSnapshot: store.snapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: true
        )
        XCTAssertEqual(collapsed.renderedActiveRows.count, 2)
        XCTAssertEqual(collapsed.renderedActiveRows.first(where: { $0.sectionID == .dateBucket(.today) })?.hidesRow, true)
        XCTAssertEqual(collapsed.sectionSummaries[.dateBucket(.today)]?.rowCount, 12)
        XCTAssertEqual(collapsed.renderedSelectionOrder, [.active(tabID: id(99))])
    }

    // MARK: - Helpers

    private func projection(
        _ viewModel: AgentModeViewModel,
        tabs: [ComposeTabState],
        snapshot: AgentSessionSidebarSnapshot
    ) -> AgentModeViewModel.SidebarListProjection {
        viewModel.sidebarListProjection(
            workspaceID: nil,
            composeTabs: tabs,
            stashedTabs: [],
            currentTabID: tabs.first?.id,
            sidebarSnapshot: snapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: true
        )
    }

    private func row(
        tabID: UUID, title: String, isPinned: Bool = false,
        sessionID: UUID? = nil, parentSessionID: UUID? = nil, depth: Int = 0
    ) -> AgentModeViewModel.SidebarSession {
        AgentModeViewModel.SidebarSession(
            id: tabID,
            tabID: tabID,
            title: title,
            lastUserMessageAt: nil,
            activityDate: Date(timeIntervalSince1970: 0),
            isPinned: isPinned,
            sessionID: sessionID,
            parentSessionID: parentSessionID,
            depth: depth,
            isMCPControlled: false,
            searchFieldSource: AgentModeSidebarSessionBuilder.searchFieldSource(
                title: title,
                entry: nil,
                runState: nil,
                isMCPControlled: false,
                worktree: nil,
                mergeAttention: nil,
                sessionID: nil,
                tabID: tabID
            )
        )
    }

    private func entry(agentModelRaw: String?, parentSessionID: UUID?) -> AgentSessionIndexEntry {
        AgentSessionIndexEntry(
            id: id(500),
            tabID: id(2),
            name: "Indexed",
            lastUserMessageAt: nil,
            savedAt: Date(timeIntervalSince1970: 0),
            lastRunStateRaw: nil,
            itemCount: 1,
            agentKindRaw: nil,
            agentModelRaw: agentModelRaw,
            agentReasoningEffortRaw: nil,
            autoEditEnabled: false,
            parentSessionID: parentSessionID,
            hasUnknownConversationContent: false,
            isMCPOriginated: false,
            worktreeBindingSummaries: [],
            activeWorktreeMergeSummaries: []
        )
    }

    func testSidebarSignaturesCompareContentAcrossIndependentWindows() {
        let first = makeViewModel()
        let second = makeViewModel()
        var tab = ComposeTabState(id: id(1), name: "First", activeAgentSessionID: id(101))
        let original = first.memoizedComposeTabMetadataSignatures(for: [tab]).box
        tab.name = "Second"
        let renamed = second.memoizedComposeTabMetadataSignatures(for: [tab]).box
        XCTAssertNotEqual(original, renamed)
        tab.name = "First"
        let restored = second.memoizedComposeTabMetadataSignatures(for: [tab]).box
        XCTAssertEqual(original, restored)
        XCTAssertFalse(original === restored)
    }

    func testSidebarFingerprintTracksOnlyCurrentStoreContentsAndRealDateChanges() {
        let model = makeViewModel()
        let other = makeViewModel()
        let workspace = WorkspaceModel(id: id(501), name: "Sidebar", repoPaths: [])
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        let tabs = [ComposeTabState(id: id(2), name: "T1", activeAgentSessionID: id(500))]
        let first = entry(agentModelRaw: nil, parentSessionID: nil)
        var renamed = first
        renamed.name = "Different name"
        model.test_installSessionIndexSnapshot([first.id: first], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        other.test_installSessionIndexSnapshot([renamed.id: renamed], owner: owner, latestOwner: owner, activeWorkspace: workspace)

        let initial = model.makeSessionSidebarContentFingerprint(for: tabs)
        let independent = other.makeSessionSidebarContentFingerprint(for: tabs)
        XCTAssertEqual(initial.sessionIndexRevision, independent.sessionIndexRevision)
        XCTAssertNotEqual(initial, independent)
        model.sessionIndexStore.applyLocalUpsert(first)
        let same = model.makeSessionSidebarContentFingerprint(for: tabs)
        XCTAssertTrue(initial.tabMetadataSignaturesBox === same.tabMetadataSignaturesBox)
        XCTAssertEqual(same, initial)

        model.sessionIndexStore.applyLocalUpsert(renamed)
        let afterRename = model.makeSessionSidebarContentFingerprint(for: tabs)
        XCTAssertNotEqual(afterRename, initial)
        XCTAssertEqual(afterRename.sessionListSortDatesRevision, initial.sessionListSortDatesRevision)
        model.sessionIndexStore.setSortDate(Date(timeIntervalSince1970: 123), forTabID: first.tabID)
        let afterDate = model.makeSessionSidebarContentFingerprint(for: tabs)
        XCTAssertNotEqual(afterDate, afterRename)
        XCTAssertEqual(afterDate.sessionIndexRevision, afterRename.sessionIndexRevision)
    }

    func testClearingAssistantOnlyChatRefreshesSidebarWithoutInventingASortDate() throws {
        let model = makeViewModel()
        model.test_setSuppressesAgentSessionPersistence(true)
        let tabID = id(2)
        let sessionID = id(600)
        let tabs = [ComposeTabState(id: tabID, name: "T1", activeAgentSessionID: sessionID)]
        let session = AgentModeViewModel.TabSession(tabID: tabID)
        session.hasLoadedPersistedState = true
        XCTAssertNotNil(model.test_installPersistentSessionBinding(sessionID: sessionID, on: session))
        session.setItemsSilently([.assistant("Reply", sequenceIndex: 0)], reason: .testOverride)
        model.test_installLiveSession(session)
        model.syncSidebarUIState(refresh: true, reason: .metadataUpdated, sidebarTabs: tabs)
        let initial = model.ui.sessionSidebar.snapshot
        let before = try XCTUnwrap(projection(model, tabs: tabs, snapshot: initial).filteredSessions.first)
        XCTAssertTrue(before.canStash)
        XCTAssertEqual(before.title, "T1")
        XCTAssertNil(model.sessionIndexStore.sessionListSortDates[tabID])

        model.clearChat(tabID: tabID)

        let snapshot = model.ui.sessionSidebar.snapshot
        XCTAssertGreaterThan(snapshot.rowContentRevision, initial.rowContentRevision)
        let after = try XCTUnwrap(projection(model, tabs: tabs, snapshot: snapshot).filteredSessions.first)
        XCTAssertFalse(after.canStash)
        XCTAssertEqual(after.title, "New Chat")
        XCTAssertNil(model.sessionIndexStore.sessionListSortDates[tabID])
        XCTAssertEqual(model.sessionIndexStore.ownerValidatedSessionListSortDatesRevision, 0)
    }

    func testSidebarTabSignatureMemoizationSkipsRecomputeOnUnchangedArraysAndUpdatesOnMutation() {
        let now = Date()
        let viewModel = makeViewModel()
        let workspaceID = id(500)
        viewModel.lastKnownWorkspaceSnapshot = WorkspaceModel(id: workspaceID, name: "MemoWS", repoPaths: [])
        let store = viewModel.ui.sessionSidebar

        var tabs = [
            ComposeTabState(id: id(1), name: "Alpha", lastModified: now, activeAgentSessionID: id(101)),
            ComposeTabState(id: id(2), name: "Beta", lastModified: now.addingTimeInterval(-60), activeAgentSessionID: id(102)),
            ComposeTabState(id: id(3), name: "Draft", lastModified: now.addingTimeInterval(-120))
        ]
        let stashed = [
            StashedTab(
                id: id(201),
                tab: ComposeTabState(id: id(11), name: "Archived One", lastModified: now.addingTimeInterval(-3600), activeAgentSessionID: id(111)),
                stashedAt: now.addingTimeInterval(-300)
            )
        ]

        // Initial projection computes signatures once for compose and stashed arrays.
        let initial = viewModel.sidebarListProjection(
            workspaceID: workspaceID,
            composeTabs: tabs,
            stashedTabs: stashed,
            currentTabID: id(1),
            sidebarSnapshot: store.snapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: false
        )
        XCTAssertEqual(initial.filteredSessions.map(\.title), ["Alpha", "Beta"])
        XCTAssertEqual(viewModel.test_sidebarComposeTabSignatureRecomputeCount, 1)
        XCTAssertEqual(viewModel.test_sidebarStashedTabSignatureRecomputeCount, 1)

        // Repeated calls with the same CoW buffers (including search/tab changes and direct sidebarSessions calls)
        // must reuse the memoized signatures without recomputing.
        _ = viewModel.sidebarSessions(for: tabs)
        _ = viewModel.agentChatsSidebarSessions(for: tabs)
        viewModel.setSessionSidebarSearchText("Al")
        _ = viewModel.sidebarListProjection(
            workspaceID: workspaceID,
            composeTabs: tabs,
            stashedTabs: stashed,
            currentTabID: id(1),
            sidebarSnapshot: store.snapshot,
            archivedSessionsExpanded: true,
            showComposeTabsWithoutAgentSessions: false
        )
        viewModel.setSessionSidebarSearchText("")
        XCTAssertEqual(viewModel.test_sidebarComposeTabSignatureRecomputeCount, 1)
        XCTAssertEqual(viewModel.test_sidebarStashedTabSignatureRecomputeCount, 1)

        // Mutating an unrelated field (promptText) produces a new CoW buffer but preserves the
        // sidebar signature box, so row projection cache still hits without rebuilding rows.
        let rowBuildsBeforePromptEdit = viewModel.test_sidebarSessionRowsBuildCount
        tabs[0].promptText = "updated prompt text only"
        _ = viewModel.sidebarListProjection(
            workspaceID: workspaceID,
            composeTabs: tabs,
            stashedTabs: stashed,
            currentTabID: id(1),
            sidebarSnapshot: store.snapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: false
        )
        XCTAssertEqual(viewModel.test_sidebarComposeTabSignatureRecomputeCount, 2)
        XCTAssertEqual(viewModel.test_sidebarStashedTabSignatureRecomputeCount, 1)
        XCTAssertEqual(viewModel.test_sidebarSessionRowsBuildCount, rowBuildsBeforePromptEdit)

        // Flipping `isForegroundAgentDraft` on an unbound tab must surface immediately even though
        // the metadata signature fields did not change.
        tabs[2].isForegroundAgentDraft = true
        let withDraft = viewModel.sidebarListProjection(
            workspaceID: workspaceID,
            composeTabs: tabs,
            stashedTabs: stashed,
            currentTabID: id(3),
            sidebarSnapshot: store.snapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: false
        )
        XCTAssertEqual(withDraft.filteredSessions.map(\.tabID), [id(1), id(2), id(3)])

        // Mutating a sidebar-visible field (name) replaces the signature box and updates rendered rows.
        tabs[0].name = "Alpha Renamed"
        let renamed = viewModel.sidebarListProjection(
            workspaceID: workspaceID,
            composeTabs: tabs,
            stashedTabs: stashed,
            currentTabID: id(1),
            sidebarSnapshot: store.snapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: false
        )
        XCTAssertEqual(renamed.filteredSessions.first?.title, "Alpha Renamed")

        // Replace the stash with an equally long array while the same search stays active.
        viewModel.setSessionSidebarSearchText("Revised")
        let search = store.snapshot
        func archivedTitles(_ input: [StashedTab]) -> [String] {
            viewModel.sidebarListProjection(
                workspaceID: workspaceID, composeTabs: tabs, stashedTabs: input, currentTabID: id(1),
                sidebarSnapshot: search, archivedSessionsExpanded: true, showComposeTabsWithoutAgentSessions: false
            ).archivedSessionTabsForRows.map(\.tab.name)
        }
        XCTAssertEqual(archivedTitles(stashed), [])
        var revised = stashed
        revised[0].tab.name = "Revised title"
        XCTAssertEqual(archivedTitles(revised), ["Revised title"])
        XCTAssertEqual(archivedTitles(stashed), [])

        // A temporary empty projection in this workspace preserves the cache. A different
        // workspace must release retained tab contents even when its arrays are empty.
        _ = viewModel.memoizedComposeTabMetadataSignatures(for: [])
        _ = archivedTitles([])
        XCTAssertNotNil(viewModel.sidebarComposeTabSignaturesMemo)
        XCTAssertNotNil(viewModel.sidebarStashedTabSignaturesMemo)
        viewModel.lastKnownWorkspaceSnapshot = WorkspaceModel(id: id(501), name: "Next", repoPaths: [])
        XCTAssertNil(viewModel.sidebarComposeTabSignaturesMemo)
        XCTAssertNil(viewModel.sidebarStashedTabSignaturesMemo)
    }

    func testSidebarSessionsDerivesFilteredSubsetFromWarmAgentChatsSupersetCache() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let workspaceID = id(520)
        var draftTab = ComposeTabState(id: id(3), name: "Foreground Draft", lastModified: now.addingTimeInterval(-120))
        draftTab.isForegroundAgentDraft = true
        var pinnedTab = ComposeTabState(id: id(1), name: "Pinned Chat", lastModified: now.addingTimeInterval(-240), activeAgentSessionID: id(101))
        pinnedTab.isPinned = true
        pinnedTab.pinnedOrder = 0
        var groupedTab = ComposeTabState(id: id(2), name: "Grouped Chat", lastModified: now.addingTimeInterval(-60), activeAgentSessionID: id(102))
        groupedTab.sidebarGroup = "Backend"
        let composeOnlyTab = ComposeTabState(id: id(4), name: "Plain Compose Tab", lastModified: now.addingTimeInterval(-30))
        let tabs = [pinnedTab, groupedTab, draftTab, composeOnlyTab]

        // 1. Direct `agentChatsSidebarSessions` → `sidebarSessions` path (matches toolbar button
        //    reusing the warm superset cache without rebuilding/re-sorting rows).
        let warmVM = makeViewModel()
        warmVM.lastKnownWorkspaceSnapshot = WorkspaceModel(id: workspaceID, name: "Warm", repoPaths: [])
        let superset = warmVM.agentChatsSidebarSessions(for: tabs)
        XCTAssertEqual(superset.map(\.tabID), [id(1), id(4), id(2), id(3)])
        XCTAssertEqual(warmVM.test_sidebarSessionRowsBuildCount, 1)

        let derived = warmVM.sidebarSessions(for: tabs)
        XCTAssertEqual(warmVM.test_sidebarSessionRowsBuildCount, 1)

        let coldVM = makeViewModel()
        coldVM.lastKnownWorkspaceSnapshot = WorkspaceModel(id: workspaceID, name: "Cold", repoPaths: [])
        let cold = coldVM.sidebarSessions(for: tabs)
        XCTAssertEqual(coldVM.test_sidebarSessionRowsBuildCount, 1)
        XCTAssertEqual(derived, cold)

        // 2. Explicit workspace projection path (preserves foreground drafts while filtering out
        //    ordinary compose tabs without a second builder run).
        let warmProjVM = makeViewModel()
        warmProjVM.lastKnownWorkspaceSnapshot = WorkspaceModel(id: workspaceID, name: "WarmProj", repoPaths: [])
        let storeSnapshot = warmProjVM.ui.sessionSidebar.snapshot
        let supersetProjection = warmProjVM.sidebarListProjection(
            workspaceID: workspaceID,
            composeTabs: tabs,
            stashedTabs: [],
            currentTabID: id(1),
            sidebarSnapshot: storeSnapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: true
        )
        XCTAssertEqual(supersetProjection.filteredSessions.map(\.tabID), [id(1), id(2), id(4), id(3)])
        XCTAssertEqual(warmProjVM.test_sidebarSessionRowsBuildCount, 1)

        let derivedProjection = warmProjVM.sidebarListProjection(
            workspaceID: workspaceID,
            composeTabs: tabs,
            stashedTabs: [],
            currentTabID: id(1),
            sidebarSnapshot: storeSnapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: false
        )
        XCTAssertEqual(warmProjVM.test_sidebarSessionRowsBuildCount, 1)
        XCTAssertEqual(derivedProjection.filteredSessions.map(\.tabID), [id(1), id(2), id(3)])

        let coldProjVM = makeViewModel()
        coldProjVM.lastKnownWorkspaceSnapshot = WorkspaceModel(id: workspaceID, name: "ColdProj", repoPaths: [])
        let coldProjection = coldProjVM.sidebarListProjection(
            workspaceID: workspaceID,
            composeTabs: tabs,
            stashedTabs: [],
            currentTabID: id(1),
            sidebarSnapshot: coldProjVM.ui.sessionSidebar.snapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: false
        )
        XCTAssertEqual(coldProjVM.test_sidebarSessionRowsBuildCount, 1)
        XCTAssertEqual(derivedProjection.filteredSessions, coldProjection.filteredSessions)
    }

    func testWarmAndColdRowsRespectIndexedChildrenAndExplicitSessionOwnership() {
        let indexed = entry(agentModelRaw: nil, parentSessionID: id(101))
        let workspace = WorkspaceModel(id: id(520), name: "Index", repoPaths: [])
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        func rows(warm: Bool, reassigned: Bool) -> [AgentModeViewModel.SidebarSession] {
            let model = makeViewModel()
            model.test_installSessionIndexSnapshot([indexed.id: indexed], owner: owner, latestOwner: owner, activeWorkspace: workspace)
            let tabs = [
                ComposeTabState(id: id(1), name: "Parent", lastModified: now, activeAgentSessionID: id(101)),
                ComposeTabState(id: id(2), name: "Original", lastModified: now),
                ComposeTabState(id: id(3), name: "Other", lastModified: now, activeAgentSessionID: reassigned ? indexed.id : nil)
            ]
            if warm { _ = model.agentChatsSidebarSessions(for: tabs) }
            let rows = model.sidebarSessions(for: tabs)
            XCTAssertEqual(model.test_sidebarSessionRowsBuildCount, 1)
            return rows
        }

        for reassigned in [false, true] {
            let cold = rows(warm: false, reassigned: reassigned)
            XCTAssertEqual(cold.map(\.tabID), [id(1), id(reassigned ? 3 : 2)])
            XCTAssertEqual(cold.map(\.depth), [0, 1])
            XCTAssertEqual(rows(warm: true, reassigned: reassigned), cold)
        }
    }

    func testSidebarSessionBuilderIndexSortPreservesPinRestoreActivityAndTabOrder() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        var pinnedSecond = ComposeTabState(id: id(10), name: "Pinned 1", lastModified: baseDate, activeAgentSessionID: id(110))
        pinnedSecond.isPinned = true
        pinnedSecond.pinnedOrder = 1

        var pinnedFirst = ComposeTabState(id: id(11), name: "Pinned 0", lastModified: baseDate.addingTimeInterval(-300), activeAgentSessionID: id(111))
        pinnedFirst.isPinned = true
        pinnedFirst.pinnedOrder = 0

        var pinnedUnordered = ComposeTabState(id: id(12), name: "Pinned Auto", lastModified: baseDate.addingTimeInterval(60), activeAgentSessionID: id(112))
        pinnedUnordered.isPinned = true

        let tieAID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-00000000000a"))
        let tieBID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-00000000000b"))
        let tieA = ComposeTabState(id: tieAID, name: "Tie A", lastModified: baseDate, activeAgentSessionID: id(120))
        let tieB = ComposeTabState(id: tieBID, name: "Tie B", lastModified: baseDate, activeAgentSessionID: id(121))
        let newer = ComposeTabState(id: id(13), name: "Newer", lastModified: baseDate.addingTimeInterval(30), activeAgentSessionID: id(122))
        let older = ComposeTabState(id: id(14), name: "Older", lastModified: baseDate.addingTimeInterval(-60), activeAgentSessionID: id(123))

        let tabs = [older, pinnedSecond, tieB, pinnedUnordered, pinnedFirst, tieA, newer]
        let built = AgentModeSidebarSessionBuilder(
            allTabs: tabs,
            rowTabs: tabs,
            sessions: [:],
            authoritativeSessionIDByTabID: Dictionary(uniqueKeysWithValues: tabs.compactMap { tab in
                tab.activeAgentSessionID.map { (tab.id, $0) }
            }),
            sessionIndex: [:],
            sessionListSortDates: [:],
            restoreBaseline: nil,
            mcpControlledTabIDs: []
        ).build()

        XCTAssertEqual(
            built.map(\.tabID),
            [pinnedFirst.id, pinnedSecond.id, pinnedUnordered.id, newer.id, tieB.id, tieA.id, older.id]
        )

        // A restore baseline precedes activity and sends uncovered rows to the end.
        let owner = AgentWorkspaceSessionIndexStore.SessionIndexOwner(workspaceID: id(600), activationEpoch: 1)
        let baseline = AgentSidebarRestoreBaseline(
            owner: owner,
            capturedAt: baseDate,
            calendar: Calendar(identifier: .gregorian),
            orderedTabs: [older, newer]
        )
        let restored = AgentModeSidebarSessionBuilder(
            allTabs: [newer, older, tieA],
            rowTabs: [newer, older, tieA],
            sessions: [:],
            authoritativeSessionIDByTabID: [
                newer.id: id(122),
                older.id: id(123),
                tieA.id: id(120)
            ],
            sessionIndex: [:],
            sessionListSortDates: [:],
            restoreBaseline: baseline,
            mcpControlledTabIDs: []
        ).build()
        XCTAssertEqual(restored.map(\.tabID), [older.id, newer.id, tieA.id])
    }

    private func makeViewModel() -> AgentModeViewModel {
        AgentModeViewModel(
            testWindowID: -991,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Sidebar projection tests must not start a Codex session")
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
    }

    private func id(_ value: Int) -> UUID {
        let suffix = String(format: "%012d", value)
        return UUID(uuidString: "00000000-0000-0000-0000-\(suffix)")!
    }
}

/// Protects the rendered row lifetime needed to retain an in-flight press.
/// This deliberately does not assert AppKit mouse delivery: the CI XCTest
/// process can render rows without delivering even a stationary control tap.
@MainActor
final class AgentSidebarRunningTapTests: XCTestCase {
    func testFilterStripPreservesTopInsetAtEveryFontSize() {
        for preset in FontScalePreset.allCases {
            let metrics = AgentSidebarMetrics(preset: preset)
            let host = NSHostingView(
                rootView: AgentSidebarTabStrip(selection: .all, metrics: metrics, onSelect: { _ in })
                    .padding(.top, metrics.topInset)
                    .frame(width: AgentSidebarSizing.minWidth(for: preset) - 2 * metrics.gutter)
            )
            XCTAssertGreaterThanOrEqual(host.fittingSize.height, metrics.trackHeight + metrics.trackInset, "\(preset)")
        }
    }

    func testRenderedRowIdentitySurvivesAStationaryUpdate() throws {
        let rows = Self.sessions(now: Self.now)
        var updated = rows
        updated[3] = Self.session(
            index: 1, activity: rows[3].activityDate, title: "Updated while pressed"
        )

        // The control updates content, not just the same value twice, and both
        // renderers must retain it when no ancestry or ordering changes.
        try Self.assertRowLifetime(before: rows, after: updated, pressedID: rows[3].tabID)
        try Self.assertRowLifetime(
            before: rows, after: updated, pressedID: rows[3].tabID,
            style: .firstRowSectionIdentity
        )
    }

    func testRenderedRowIdentitySurvivesOtherRunningSessionsResorting() throws {
        let rows = Self.sessions(now: Self.now)
        let pressedID = rows[3].tabID
        let promotedID = try XCTUnwrap(rows.last?.tabID)
        let updated = Self.sessions(now: Self.now, promotedTabID: promotedID)
        XCTAssertNotEqual(promotedID, pressedID)
        XCTAssertEqual(updated.first?.tabID, promotedID)
        XCTAssertNotEqual(rows.map(\.tabID), updated.map(\.tabID))

        try Self.assertRowLifetime(before: rows, after: updated, pressedID: pressedID)
        try Self.assertRowLifetime(
            before: rows, after: updated, pressedID: pressedID,
            style: .firstRowSectionIdentity, survives: false
        )
    }

    func testRenderedRowIdentitySurvivesThePressedRowMoving() throws {
        let rows = Self.sessions(now: Self.now)
        let pressedID = rows[3].tabID
        let updated = Self.sessions(now: Self.now, promotedTabID: pressedID)
        XCTAssertNotEqual(rows.first?.tabID, pressedID)
        XCTAssertEqual(updated.first?.tabID, pressedID)

        try Self.assertRowLifetime(before: rows, after: updated, pressedID: pressedID)
        try Self.assertRowLifetime(
            before: rows, after: updated, pressedID: pressedID,
            style: .firstRowSectionIdentity, survives: false
        )
    }

    func testRenderedRowIdentitySurvivesASectionOrdinalChange() throws {
        let yesterday = Self.now.addingTimeInterval(-86400)
        let earlier = Self.session(index: 0, activity: yesterday)
        let today = Self.session(index: 1, activity: Self.now)
        let pressed = Self.session(index: 2, activity: yesterday.addingTimeInterval(-60))
        let rows = [earlier, today, pressed]
        let updated = [
            Self.session(index: 0, activity: Self.now.addingTimeInterval(5)),
            today,
            pressed
        ]
        let before = Self.sections(rows)
        let after = Self.sections(updated)
        XCTAssertEqual(before.map(\.bucket), [.yesterday, .today, .yesterday])
        XCTAssertEqual(after.map(\.bucket), [.today, .yesterday])
        XCTAssertNotEqual(before.last?.id, after.last?.id)
        XCTAssertEqual(before.last?.groups.first?.id, after.last?.groups.first?.id)

        try Self.assertRowLifetime(before: rows, after: updated, pressedID: pressed.tabID)
        // Even bucket/ordinal section IDs are not safe ancestors of the row.
        try Self.assertRowLifetime(
            before: rows, after: updated, pressedID: pressed.tabID,
            style: .sectionAndGroupAncestry, survives: false
        )
    }

    func testRenderedRowIdentitySurvivesRootToThreadChildRegrouping() throws {
        let parent = Self.session(index: 0, activity: Self.now)
        let pressed = Self.session(index: 1, activity: Self.now.addingTimeInterval(-30))
        let rows = [parent, pressed]
        let updated = [
            Self.session(index: 0, activity: Self.now, hasThreadChildren: true),
            Self.session(
                index: 1, activity: pressed.activityDate,
                parentSessionID: parent.tabID, depth: 1
            )
        ]
        let before = Self.sections(rows)
        let after = Self.sections(updated)
        XCTAssertEqual(before.map(\.id), after.map(\.id))
        XCTAssertEqual(before.first?.groups.map(\.id), [parent.tabID, pressed.tabID])
        XCTAssertEqual(after.first?.groups.map(\.id), [parent.tabID])
        XCTAssertEqual(after.first?.groups.first?.rows.map(\.tabID), [parent.tabID, pressed.tabID])

        try Self.assertRowLifetime(before: rows, after: updated, pressedID: pressed.tabID)
        try Self.assertRowLifetime(before: rows, after: updated, pressedID: pressed.tabID, style: .legacyLazy)
        try Self.assertRowLifetime(
            before: rows, after: updated, pressedID: pressed.tabID,
            style: .sectionAndGroupAncestry, survives: false
        )
    }

    func testLazyVStackPreservesRenderedRowIdentityAcrossReordersAndRegrouping() throws {
        let rows = Self.sessions(now: Self.now)
        let pressedID = rows[3].tabID
        let promotedID = try XCTUnwrap(rows.last?.tabID)
        let reordered = Self.sessions(now: Self.now, promotedTabID: promotedID)
        try Self.assertRowLifetime(before: rows, after: reordered, pressedID: pressedID, style: .legacyLazy)

        let selfPromoted = Self.sessions(now: Self.now, promotedTabID: pressedID)
        try Self.assertRowLifetime(before: rows, after: selfPromoted, pressedID: pressedID, style: .legacyLazy)
    }

    func testDateSectionIdentitySurvivesARunningResort() throws {
        let now = Self.now
        let rows = Self.sessions(now: now)
        let before = AgentSidebarDateSectionBuilder.activeSections(for: rows, now: now, calendar: Self.calendar)
        let promotedID = try XCTUnwrap(rows.last?.tabID)
        let after = AgentSidebarDateSectionBuilder.activeSections(
            for: Self.sessions(now: now, promotedTabID: promotedID),
            now: now,
            calendar: Self.calendar
        )

        XCTAssertEqual(before.map(\.id), after.map(\.id))
        XCTAssertEqual(before.map(\.bucket), [.today])
        XCTAssertNotEqual(before.first?.groups.first?.id, after.first?.groups.first?.id)
    }

    func testSplitRunsOfTheSameDayKeepDistinctSectionIdentities() throws {
        let now = Self.now
        let yesterday = try XCTUnwrap(Self.calendar.date(byAdding: .day, value: -1, to: now))
        let rows = [
            Self.session(index: 0, activity: yesterday),
            Self.session(index: 1, activity: now),
            Self.session(index: 2, activity: yesterday.addingTimeInterval(-60))
        ]
        let sections = AgentSidebarDateSectionBuilder.activeSections(for: rows, now: now, calendar: Self.calendar)

        XCTAssertEqual(sections.map(\.bucket), [.yesterday, .today, .yesterday])
        XCTAssertEqual(Set(sections.map(\.id)).count, sections.count)
    }

    func testSplitDateRunsShareTheCompleteCollapsedSectionSummary() throws {
        let yesterday = try XCTUnwrap(Self.calendar.date(byAdding: .day, value: -1, to: Self.now))
        let rows = [
            Self.session(index: 0, activity: yesterday, isPinned: false),
            Self.session(index: 1, activity: Self.now, isPinned: false),
            Self.session(index: 2, activity: yesterday, isPinned: false)
        ]
        let key = AgentSidebarSectionID.dateBucket(.yesterday)
        let plan = AgentSidebarDateSectionBuilder.renderedSectionPlan(
            for: rows, collapsedSections: [key], currentTabID: rows[0].tabID,
            attentionTabIDs: [rows[0].tabID], isRestoringBaseline: true,
            now: Self.now, calendar: Self.calendar
        )
        let headers = plan.renderedRows.filter { $0.sectionID == key }
        XCTAssertEqual(headers.map(\.session.tabID), [rows[0].tabID, rows[2].tabID])
        XCTAssertEqual(plan.summaries[key], AgentSidebarSectionSummary(rowCount: 2, containsActive: true, attentionCount: 1))
        XCTAssertEqual(headers.map(\.sectionRowCount), [2, 2])
        let ids = headers.map { AppKitSidebarRowDescriptor.activeSectionHeader(item: $0, sectionID: key).id }
        XCTAssertEqual(Set(ids).count, 2, "Both headers need a cell even though they share one collapse setting")
        XCTAssertTrue(headers.allSatisfy { $0.hidesRow && $0.sectionContainsActive && $0.sectionAttentionCount == 1 })
    }

    func testDropPositionUsesLatestRootOrderAndRejectsMissingTargets() throws {
        let workspace = UUID()
        let actions = AgentSidebarActiveRowActions()
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        func render(_ ids: [UUID]) {
            actions.recordRender(workspaceID: workspace, renderedSelectionOrder: [], rootTabIDsBySection: [.pinned: ids])
        }
        render([a, b, c, d])
        let first = try XCTUnwrap(actions.dropPosition(in: .pinned, moving: d, relativeTo: b, edge: .before))
        XCTAssertEqual(first.index, 1)
        render([a, d, b, c])
        let second = try XCTUnwrap(actions.dropPosition(in: .pinned, moving: c, relativeTo: b, edge: .after))
        XCTAssertEqual(second.remaining, [a, d, b])
        XCTAssertEqual(second.index, 3)
        render([a, d, c])
        XCTAssertNil(actions.dropPosition(in: .pinned, moving: c, relativeTo: b, edge: .after))
        XCTAssertEqual(actions.dropPosition(in: .pinned, moving: d, relativeTo: nil, edge: .onto)?.index, 0)
        XCTAssertNil(actions.dropPosition(in: .group("Removed"), moving: d, relativeTo: nil, edge: .onto))
    }

    func testClearConfirmationIsBoundToWorkspaceAndExactArchivedTabs() throws {
        let workspace = UUID()
        let actions = AgentSidebarActiveRowActions()
        let a = StashedTab(tab: ComposeTabState())
        let b = StashedTab(tab: ComposeTabState())
        func render(_ tabs: [StashedTab], in id: UUID) {
            actions.recordRender(workspaceID: id, renderedSelectionOrder: [], archivedTabsForHeader: tabs)
        }
        render([a, b], in: workspace)
        let request = try XCTUnwrap(actions.archiveClearRequest())
        render([b, a], in: workspace)
        XCTAssertTrue(actions.isCurrent(request))
        render([a, StashedTab(id: b.id, tab: ComposeTabState())], in: workspace)
        XCTAssertFalse(actions.isCurrent(request))
        render([a, StashedTab(tab: b.tab)], in: workspace)
        XCTAssertFalse(actions.isCurrent(request))
        render([a, b], in: UUID())
        XCTAssertFalse(actions.isCurrent(request))
        render([], in: workspace)
        XCTAssertNil(actions.archiveClearRequest())
    }

    func testArchivedSectionIdentitySurvivesReorderingWithinADay() throws {
        let now = Self.now
        let first = try StashedTab(
            id: XCTUnwrap(UUID(uuidString: "10000000-0000-4000-8000-000000000001")),
            tab: ComposeTabState(),
            stashedAt: now
        )
        let second = try StashedTab(
            id: XCTUnwrap(UUID(uuidString: "10000000-0000-4000-8000-000000000002")),
            tab: ComposeTabState(),
            stashedAt: now.addingTimeInterval(-30)
        )
        let info = AgentModeViewModel.SidebarSessionDateInfo(lastEngagementAt: now, activityDate: now)
        let forward = AgentSidebarDateSectionBuilder.archivedSections(
            for: [first, second],
            now: now,
            calendar: Self.calendar,
            dateInfo: { _ in info }
        )
        let reversed = AgentSidebarDateSectionBuilder.archivedSections(
            for: [second, first],
            now: now,
            calendar: Self.calendar,
            dateInfo: { _ in info }
        )

        XCTAssertEqual(forward.map(\.id), reversed.map(\.id))
        XCTAssertEqual(forward.map(\.bucket), [.today])
    }

    func testRenderedRowsKeepSectionHeadersThreadOrderAndDepth() throws {
        let now = Self.now
        let yesterday = try XCTUnwrap(Self.calendar.date(byAdding: .day, value: -1, to: now))
        let previous = try XCTUnwrap(Self.calendar.date(byAdding: .day, value: -3, to: now))
        let pinned = Self.session(index: 0, activity: yesterday, isPinned: true)
        let parent = Self.session(index: 1, activity: now, hasThreadChildren: true)
        let child = Self.session(
            index: 2,
            activity: now.addingTimeInterval(-20),
            parentSessionID: parent.tabID,
            depth: 1
        )
        let older = Self.session(index: 3, activity: previous)
        let rendered = AgentSidebarDateSectionBuilder.renderedActiveRows(
            for: AgentSidebarDateSectionBuilder.activeSections(
                for: [pinned, parent, child, older],
                now: now,
                calendar: Self.calendar
            )
        )

        XCTAssertEqual(
            rendered.map(\.session.tabID),
            [pinned.tabID, parent.tabID, child.tabID, older.tabID]
        )
        XCTAssertEqual(rendered.map(\.showsHeader), [true, true, false, true])
        XCTAssertEqual(rendered.map(\.isFirstHeader), [true, false, false, false])
        XCTAssertEqual(rendered.map(\.headerTitle), ["Pinned", "Today", "Today", "Previous"])
        XCTAssertEqual(rendered.map(\.session.depth), [0, 0, 1, 0])
        XCTAssertEqual(rendered.map(\.session.isPinned), [true, false, false, false])
    }

    func testArchivedRenderedRowsKeepOneHeaderPerDay() throws {
        let now = Self.now
        let yesterday = try XCTUnwrap(Self.calendar.date(byAdding: .day, value: -1, to: now))
        let today = try StashedTab(
            id: XCTUnwrap(UUID(uuidString: "10000000-0000-4000-8000-000000000011")),
            tab: ComposeTabState(),
            stashedAt: now
        )
        let older = try StashedTab(
            id: XCTUnwrap(UUID(uuidString: "10000000-0000-4000-8000-000000000012")),
            tab: ComposeTabState(),
            stashedAt: yesterday
        )
        let rendered = AgentSidebarDateSectionBuilder.renderedArchivedRows(
            for: AgentSidebarDateSectionBuilder.archivedSections(
                for: [today, older],
                now: now,
                calendar: Self.calendar,
                dateInfo: { tab in
                    AgentModeViewModel.SidebarSessionDateInfo(
                        lastEngagementAt: tab.stashedAt,
                        activityDate: tab.stashedAt
                    )
                }
            )
        )

        XCTAssertEqual(rendered.map(\.row.id), [today.id, older.id])
        XCTAssertEqual(rendered.map(\.showsHeader), [true, true])
        XCTAssertEqual(rendered.map(\.isFirstHeader), [true, false])
        XCTAssertEqual(rendered.map(\.headerTitle), ["Today", "Yesterday"])
    }

    func testFlatRowListMatchesSectionListFrames() {
        let sectionFrames = Self.measureFrames(.sectionForEach)
        let flatFrames = Self.measureFrames(.flatRows)

        XCTAssertEqual(Set(sectionFrames.keys), Set(["H-Yesterday", "H-Today", "H-Previous", "R0", "R1", "R2", "R3"]))
        XCTAssertEqual(sectionFrames.keys.sorted(), flatFrames.keys.sorted())
        for name in sectionFrames.keys.sorted() {
            XCTAssertEqual(
                flatFrames[name]?.minY ?? -1,
                sectionFrames[name]?.minY ?? -2,
                accuracy: 0.5,
                "\(name) vertical position"
            )
            XCTAssertEqual(
                flatFrames[name]?.height ?? -1,
                sectionFrames[name]?.height ?? -2,
                accuracy: 0.5,
                "\(name) height"
            )
        }
    }

    private static let now = Date(timeIntervalSince1970: 1_780_660_800)
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private static func sections(
        _ rows: [AgentModeViewModel.SidebarSession]
    ) -> [AgentSidebarActiveDateSection] {
        AgentSidebarDateSectionBuilder.activeSections(for: rows, now: now, calendar: calendar)
    }

    private static func assertRowLifetime(
        before: [AgentModeViewModel.SidebarSession],
        after: [AgentModeViewModel.SidebarSession],
        pressedID: UUID,
        style: SidebarIdentityList.Style = .current,
        survives: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let host = NSHostingView(rootView: SidebarIdentityList(sections: sections(before), style: style))
        host.frame = CGRect(x: 0, y: 0, width: 280, height: 420)
        host.layoutSubtreeIfNeeded()
        let initialRows = identityRows(in: host)
        XCTAssertEqual(Set(initialRows.compactMap { $0.session?.tabID }), Set(before.map(\.tabID)), file: file, line: line)
        XCTAssertEqual(initialRows.count, before.count, file: file, line: line)
        let pressedRow = try XCTUnwrap(initialRows.first { $0.session?.tabID == pressedID }, file: file, line: line)
        // A row-local marker, not a synthetic gesture/activation implementation.
        // Keeping a strong reference also prevents address reuse from hiding replacement.
        pressedRow.pressedTabID = pressedID

        host.rootView = SidebarIdentityList(sections: sections(after), style: style)
        host.layoutSubtreeIfNeeded()
        let updatedRows = identityRows(in: host)
        XCTAssertNil(host.window, "Identity checks must not require a window", file: file, line: line)
        XCTAssertEqual(Set(updatedRows.compactMap { $0.session?.tabID }), Set(after.map(\.tabID)), file: file, line: line)
        XCTAssertEqual(updatedRows.count, after.count, file: file, line: line)
        let updatedRow = try XCTUnwrap(updatedRows.first { $0.session?.tabID == pressedID }, file: file, line: line)
        XCTAssertEqual(updatedRow.session, after.first { $0.tabID == pressedID }, "The retained row must receive updated content", file: file, line: line)
        XCTAssertEqual(pressedRow === updatedRow, survives, "\(style) effective row identity", file: file, line: line)
        XCTAssertEqual(updatedRow.pressedTabID, survives ? pressedID : nil, "\(style) row-local press state", file: file, line: line)
    }

    private static func identityRows(in view: NSView) -> [SidebarIdentityRowView] {
        (view as? SidebarIdentityRowView).map { [$0] } ?? view.subviews.flatMap { identityRows(in: $0) }
    }

    private static func measureFrames(
        _ style: SidebarLayoutProbe.Style
    ) -> [String: CGRect] {
        let sink = SidebarLayoutFrameSink()
        let host = NSHostingView(rootView: SidebarLayoutProbe(style: style, sink: sink))
        host.frame = CGRect(x: 0, y: 0, width: 280, height: 420)
        host.layoutSubtreeIfNeeded()
        return sink.frames
    }

    private static func sessions(
        now: Date,
        promotedTabID: UUID? = nil
    ) -> [AgentModeViewModel.SidebarSession] {
        let rows = (0 ..< 5).map { index in
            let tabID = UUID(uuidString: "00000000-0000-4000-8000-00000000000\(index)")!
            var activity = now.addingTimeInterval(-Double(40 - index * 10))
            if promotedTabID == tabID {
                activity = now.addingTimeInterval(5)
            }
            return Self.session(index: index, activity: activity)
        }
        return rows.sorted { $0.activityDate > $1.activityDate }
    }

    private static func session(
        index: Int,
        activity: Date,
        isPinned: Bool = false,
        parentSessionID: UUID? = nil,
        depth: Int = 0,
        hasThreadChildren: Bool = false,
        title: String? = nil
    ) -> AgentModeViewModel.SidebarSession {
        let tabID = UUID(uuidString: "00000000-0000-4000-8000-00000000000\(index)")!
        return AgentModeViewModel.SidebarSession(
            id: tabID,
            tabID: tabID,
            title: title ?? "Running \(index)",
            lastUserMessageAt: nil,
            activityDate: activity,
            isPinned: isPinned,
            sessionID: tabID,
            parentSessionID: parentSessionID,
            depth: depth,
            isMCPControlled: false,
            hasThreadChildren: hasThreadChildren
        )
    }
}

@MainActor
final class AgentSidebarViewportTests: XCTestCase {
    private final class Expansion: ObservableObject {
        @Published var extra: CGFloat = 0
    }

    private struct HeightProbe: View {
        @State var initialHeight: CGFloat
        @ObservedObject var expansion: Expansion

        var body: some View {
            Color.clear.frame(height: initialHeight + expansion.extra)
        }
    }

    private func makeScrollView(expansion: Expansion) -> AppKitSidebarScrollView {
        let scroll = AppKitSidebarScrollView()
        scroll.frame = CGRect(x: 0, y: 0, width: 280, height: 210)
        scroll.layoutSubtreeIfNeeded()
        scroll.sidebarDocumentView.buildCell = { descriptor, _ in
            guard case let .archivedDateHeader(_, title, first) = descriptor else {
                preconditionFailure("Expected a header")
            }
            return AppKitSidebarCellBuildResult(
                renderKey: .archivedDateHeader(title: title, isFirst: first, fontPreset: .normal),
                view: { AnyView(HeightProbe(initialHeight: first ? 24 : 36, expansion: expansion)) },
                activeAppearance: nil
            )
        }
        return scroll
    }

    private func render(_ rows: [AppKitSidebarRowDescriptor], in scroll: AppKitSidebarScrollView) {
        let bounds = scroll.contentView.bounds
        _ = scroll.sidebarDocumentView.update(
            workspaceID: nil, rows: rows, fontPreset: .normal, horizontalPadding: 10, rowSpacing: 2,
            visibleRect: bounds, viewportWidth: bounds.width
        )
        scroll.layoutSubtreeIfNeeded()
    }

    func testFilteringFromDeepScrollImmediatelyShowsRemainingRowAndResizesDocument() throws {
        let scroll = makeScrollView(expansion: Expansion())
        let document = scroll.sidebarDocumentView
        let rows = (0 ..< 100).map {
            AppKitSidebarRowDescriptor.archivedDateHeader(stashedID: UUID(), title: String($0), isFirst: $0 == 0)
        }
        render(rows, in: scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.frame.height / 2))
        scroll.reflectScrolledClipView(scroll.contentView)
        scroll.reconcileViewport()
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 800)
        render([rows[0]], in: scroll)
        XCTAssertEqual(document.mountedRowCount, 1)
        let cell = try XCTUnwrap(document.subviews.compactMap { $0 as? AppKitSidebarRowCellView }.first)
        XCTAssertEqual(cell.rowID, rows[0].id)
        XCTAssertTrue(cell.frame.intersects(scroll.contentView.bounds))
        scroll.setFrameSize(NSSize(width: 280, height: 340))
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(document.frame.height, scroll.contentView.bounds.height, accuracy: 0.5)

        AppKitAgentSidebarView.dismantleNSView(scroll, coordinator: ())
        scroll.reconcileViewport()
        XCTAssertEqual(document.mountedRowCount, 0, "A retained clip view must not remount rows after teardown")
    }

    func testRecycledCellStartsFreshAndLocalHeightChangesReflowFollowingRows() async throws {
        let expansion = Expansion()
        let scroll = makeScrollView(expansion: expansion)
        let document = scroll.sidebarDocumentView
        func cell(_ row: AppKitSidebarRowDescriptor) throws -> AppKitSidebarRowCellView {
            try XCTUnwrap(document.subviews.compactMap { $0 as? AppKitSidebarRowCellView }.first { $0.rowID == row.id })
        }
        let old = AppKitSidebarRowDescriptor.archivedDateHeader(stashedID: UUID(), title: "Old", isFirst: false)
        let a = AppKitSidebarRowDescriptor.archivedDateHeader(stashedID: UUID(), title: "Today", isFirst: true)
        let b = AppKitSidebarRowDescriptor.archivedDateHeader(stashedID: UUID(), title: "Yesterday", isFirst: false)
        render([old], in: scroll)
        let recycled = try cell(old)
        XCTAssertEqual(recycled.frame.height, 36)
        render([a, b], in: scroll)
        let first = try cell(a)
        let second = try cell(b)
        XCTAssertTrue(first === recycled)
        XCTAssertEqual(first.frame.height, 24)
        XCTAssertEqual(second.frame.minY, 26)

        for extra: CGFloat in [40, 0] {
            expansion.extra = extra
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while first.frame.height != 24 + extra, ContinuousClock.now < deadline {
                await Task.yield()
                scroll.layoutSubtreeIfNeeded()
            }
            XCTAssertEqual(first.frame.height, 24 + extra)
            XCTAssertEqual(second.frame.minY, first.frame.maxY + 2)
        }
    }
}

/// The production list supplies identity and header ancestry; only the row
/// content is replaced with an inspectable AppKit lifetime probe.
private struct SidebarIdentityList: View {
    enum Style {
        case current
        case legacyLazy
        case firstRowSectionIdentity
        case sectionAndGroupAncestry
    }

    let sections: [AgentSidebarActiveDateSection]
    let style: Style

    var body: some View {
        let items = AgentSidebarDateSectionBuilder.renderedActiveRows(for: sections)
        switch style {
        case .current:
            AppKitAgentSidebarView(
                workspaceID: nil,
                rows: items.flatMap { item -> [AppKitSidebarRowDescriptor] in
                    let row = AppKitSidebarRowDescriptor.activeRow(item: item, allowsDragReorder: false)
                    return item.showsHeader ? [.activeDateHeader(item: item), row] : [row]
                },
                fontPreset: .normal,
                horizontalPadding: 0,
                rowSpacing: 2,
                buildCell: { descriptor, _ in identityCell(descriptor) },
                onActiveRowAppeared: { _, _, _ in false },
                onActiveRowDisappeared: { _ in },
                onAppearanceDriftDetected: {}
            )
        case .legacyLazy:
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(items) { item in
                        VStack(spacing: 2) {
                            if item.showsHeader { Text(item.headerTitle) }
                            SidebarIdentityRow(session: item.session)
                        }
                    }
                }
            }
        case .firstRowSectionIdentity:
            // Before ebf21f155 a section was keyed by its first row.
            VStack(spacing: 2) {
                ForEach(sections) { section in
                    legacySection(section)
                        .id(section.groups.first?.id)
                }
            }
        case .sectionAndGroupAncestry:
            // Stable day/ordinal sections alone still replace a row when its ancestry changes.
            VStack(spacing: 2) {
                ForEach(sections) { section in
                    legacySection(section)
                }
            }
        }
    }

    private func identityCell(_ descriptor: AppKitSidebarRowDescriptor) -> AppKitSidebarCellBuildResult {
        switch descriptor {
        case let .activeDateHeader(item):
            return AppKitSidebarCellBuildResult(
                renderKey: .activeDateHeader(title: item.headerTitle, isFirst: item.isFirstHeader, fontPreset: .normal),
                view: { AnyView(Text(item.headerTitle)) },
                activeAppearance: nil
            )
        case let .activeRow(item, _):
            let model = AgentSidebarActiveRowModel(
                session: item.session, workspaceID: nil, isActive: false, runState: .idle,
                attentionRunState: nil, oversight: .none, isSelected: false, showsSelectionPresentation: false,
                isInteractionEnabled: true, commandProgressKind: nil
            )
            return AppKitSidebarCellBuildResult(
                renderKey: .activeRow(
                    model: model, allowsDragReorder: false, dropEdge: nil, fontPreset: .normal,
                    windowIsPresentationVisible: true
                ),
                view: { AnyView(SidebarIdentityRow(session: item.session)) },
                activeAppearance: nil
            )
        default:
            preconditionFailure("Unexpected descriptor in the active row lifetime probe")
        }
    }

    private func legacySection(_ section: AgentSidebarActiveDateSection) -> some View {
        ForEach(section.groups) { group in
            ForEach(group.rows) { session in
                SidebarIdentityRow(session: session)
            }
        }
    }
}

private struct SidebarIdentityRow: NSViewRepresentable {
    let session: AgentModeViewModel.SidebarSession

    func makeNSView(context _: Context) -> SidebarIdentityRowView {
        SidebarIdentityRowView()
    }

    func updateNSView(_ view: SidebarIdentityRowView, context _: Context) {
        view.session = session
    }
}

private final class SidebarIdentityRowView: NSView {
    var session: AgentModeViewModel.SidebarSession?
    var pressedTabID: UUID?

    override var intrinsicContentSize: NSSize {
        NSSize(width: 280, height: 36)
    }
}

private struct SidebarLayoutFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

@MainActor
private final class SidebarLayoutFrameSink {
    var frames: [String: CGRect] = [:]
}

private struct SidebarLayoutProbe: View {
    enum Style {
        case sectionForEach
        case flatRows
    }

    let style: Style
    let sink: SidebarLayoutFrameSink

    var body: some View {
        stack
            .coordinateSpace(name: "probe")
            .frame(width: 280, alignment: .top)
            .onPreferenceChange(SidebarLayoutFrameKey.self) { sink.frames = $0 }
    }

    @ViewBuilder
    private var stack: some View {
        switch style {
        case .sectionForEach:
            VStack(spacing: 2) {
                ForEach(Self.sections, id: \.title) { section in
                    marker(section.title, minHeight: nil, top: section.isFirst ? 2 : 14, bottom: 4)
                    ForEach(section.rows, id: \.self) { name in
                        marker(name, minHeight: 36, top: 0, bottom: 0)
                    }
                }
            }
        case .flatRows:
            VStack(spacing: 2) {
                ForEach(Array(Self.flatItems.enumerated()), id: \.offset) { _, item in
                    if let header = item.header {
                        marker(header, minHeight: nil, top: item.isFirst ? 2 : 14, bottom: 4)
                    }
                    marker(item.row, minHeight: 36, top: 0, bottom: 0)
                }
            }
        }
    }

    private func marker(
        _ name: String,
        minHeight: CGFloat?,
        top: CGFloat,
        bottom: CGFloat
    ) -> some View {
        Text(verbatim: name)
            .frame(
                maxWidth: .infinity,
                minHeight: minHeight,
                maxHeight: minHeight,
                alignment: .leading
            )
            .padding(.top, top)
            .padding(.bottom, bottom)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: SidebarLayoutFrameKey.self,
                        value: [name: proxy.frame(in: .named("probe"))]
                    )
                }
            }
    }

    private static let sections: [(title: String, isFirst: Bool, rows: [String])] = [
        ("H-Yesterday", true, ["R0"]),
        ("H-Today", false, ["R1", "R2"]),
        ("H-Previous", false, ["R3"])
    ]

    private static let flatItems: [(header: String?, isFirst: Bool, row: String)] = [
        ("H-Yesterday", true, "R0"),
        ("H-Today", false, "R1"),
        (nil, false, "R2"),
        ("H-Previous", false, "R3")
    ]
}

/// Count actual AgentSessionRow body evaluations in the hosted sidebar.
/// A session switch or notification should update only rows whose rendered values changed.
@MainActor
final class AgentSidebarRowInvalidationTests: XCTestCase {
    /// Pins bypass the page cap. Keep several screens of rows beyond the 700-point viewport.
    private static let rowCount = 120

    @MainActor
    private struct Fixture {
        let state: WindowState
        let tabs: [ComposeTabState]
        let host: NSHostingView<AgentModeSessionsSidebarView>
        let window: NSWindow

        var vm: AgentModeViewModel {
            state.agentModeViewModel
        }
    }

    private var renderedTitles: [String] = []
    private var changedModelFields: Set<String> = []

    override func setUp() async throws {
        try await super.setUp()
        renderedTitles = []
        changedModelFields = []
        AgentSidebarRowRenderProbe.onSessionRowBody = { [weak self] title in
            self?.renderedTitles.append(title)
        }
        AgentSidebarRowRenderProbe.onActiveRowModelChange = { [weak self] old, new in
            self?.changedModelFields.formUnion(Self.changedFields(old, new))
        }
    }

    override func tearDown() async throws {
        AgentSidebarRowRenderProbe.onSessionRowBody = nil
        AgentSidebarRowRenderProbe.onActiveRowModelChange = nil
        try await super.tearDown()
    }

    // MARK: - Real sidebar

    func testSessionSwitchReRendersOnlyTheTwoRowsWhoseSelectionChanged() async throws {
        let fixture = try await makeFixture()
        let initialRenderedCount = Set(renderedTitles).count
        XCTAssertGreaterThan(initialRenderedCount, 0, "Sanity: the viewport must render visible rows")
        XCTAssertLessThan(
            initialRenderedCount, Self.rowCount,
            "The sidebar must virtualize offscreen rows instead of rendering all \(Self.rowCount) rows on mount"
        )
        // Warm both tabs: a first visit may legitimately capture live editor state into the tab.
        // The issue's acceptance target is a warm switch between already-visited sessions.
        for tab in [fixture.tabs[1], fixture.tabs[0]] {
            await fixture.state.promptManager.switchComposeTab(tab.id)
            await render(fixture, currentTabID: tab.id)
        }
        try await settle(fixture)
        let rowBuildsBefore = fixture.vm.test_sidebarSessionRowsBuildCount
        let projectionBuildsBefore = fixture.vm.test_sidebarListProjectionBuildCount
        let archivedProjectionBuildsBefore = fixture.vm.test_archivedSidebarProjectionBuildCount
        let rowContentRevisionBefore = fixture.vm.ui.sessionSidebar.snapshot.rowContentRevision
        let fingerprintBefore = fixture.vm.makeSessionSidebarContentFingerprint()
        renderedTitles = []
        changedModelFields = []

        // The production chain (`.activeComposeTabChanged` → `onTabChanged` → `syncAllActiveUIState`)
        // runs the sidebar sync; the selected tab must not count as row content.
        await fixture.state.promptManager.switchComposeTab(fixture.tabs[1].id)
        XCTAssertEqual(fixture.vm.currentTabID, fixture.tabs[1].id)
        await render(fixture, currentTabID: fixture.tabs[1].id)

        XCTAssertEqual(
            Set(renderedTitles), [fixture.tabs[0].name, fixture.tabs[1].name],
            "Only the previously and newly active rows may re-render; got \(Set(renderedTitles).count) rows, changed: \(changedModelFields.sorted())"
        )
        let fingerprintDelta = fixture.vm.makeSessionSidebarContentFingerprint()
            .debugDeltaDiagnostics(from: fingerprintBefore).categories
        XCTAssertEqual(
            fixture.vm.ui.sessionSidebar.snapshot.rowContentRevision, rowContentRevisionBefore,
            "A selection change is not row content and must not force a full row rebuild; changed: \(fingerprintDelta)"
        )
        XCTAssertEqual(fixture.vm.test_sidebarSessionRowsBuildCount, rowBuildsBefore)
        XCTAssertEqual(
            fixture.vm.test_sidebarListProjectionBuildCount, projectionBuildsBefore,
            "Warm switch between uncollapsed top-level sessions must reuse the active projection cache"
        )
        XCTAssertEqual(
            fixture.vm.test_archivedSidebarProjectionBuildCount, archivedProjectionBuildsBefore,
            "Warm session switch must reuse the archived projection cache"
        )
    }

    func testUnchangedSessionLinkNotificationsReRenderNoRows() async throws {
        let fixture = try await makeFixture()
        renderedTitles = []
        changedModelFields = []

        NotificationCenter.default.post(name: .agentSessionLinkCandidatesDidChange, object: nil)
        NotificationCenter.default.post(name: .agentSessionLinkOverseerProjectionDidChange, object: fixture.vm)
        await render(fixture, currentTabID: fixture.tabs[0].id)

        XCTAssertEqual(
            Set(renderedTitles).count, 0,
            "Notifications that change no rendered row facts must not re-render rows; changed: \(changedModelFields.sorted())"
        )
    }

    func testBackgroundRunStateChangeReRendersOnlyThatRow() async throws {
        let fixture = try await makeFixture()
        let session = fixture.vm.session(for: fixture.tabs[5].id)
        session.runState = .idle
        fixture.vm.observeSidebarRunStateTransition(for: session)
        await render(fixture, currentTabID: fixture.tabs[0].id)
        renderedTitles = []

        session.runState = .completed
        fixture.vm.observeSidebarRunStateTransition(for: session)
        await render(fixture, currentTabID: fixture.tabs[0].id)

        XCTAssertEqual(Set(renderedTitles), [fixture.tabs[5].name], "Only the transitioned row may re-render")
    }

    func testOversightLinkChangeReRendersOnlyTheLinkedRows() async throws {
        let fixture = try await makeFixture()
        renderedTitles = []
        let observerID = try XCTUnwrap(fixture.tabs[0].activeAgentSessionID)
        let targetID = try XCTUnwrap(fixture.tabs[1].activeAgentSessionID)

        let outcome = await AgentSessionLinkRuntimeBridge.shared.addMonitorLink(
            observerSessionID: observerID, rawTargetSessionID: targetID.uuidString
        )
        guard case .added = outcome else { return XCTFail("Real bridge grant failed: \(outcome)") }
        await AgentSessionLinkRuntimeBridge.shared.test_settleProjections()
        await render(fixture, currentTabID: fixture.tabs[0].id)

        XCTAssertEqual(
            Set(renderedTitles), [fixture.tabs[0].name, fixture.tabs[1].name],
            "Exactly the observer and target rows must re-render; changed: \(changedModelFields.sorted())"
        )
    }

    func testOffscreenOversightLinkChangeReRendersZeroViewportRows() async throws {
        let fixture = try await makeFixture()
        renderedTitles = []
        changedModelFields = []
        let observerID = try XCTUnwrap(fixture.tabs[Self.rowCount - 2].activeAgentSessionID)
        let targetID = try XCTUnwrap(fixture.tabs[Self.rowCount - 1].activeAgentSessionID)
        let actions = AgentSidebarActiveRowActions()
        actions.bind(agentModeVM: fixture.vm, promptManager: fixture.state.promptManager)
        let target = try XCTUnwrap(fixture.vm.agentChatsSidebarSessions(for: fixture.tabs).first { $0.sessionID == targetID })
        let occurrence = AgentSidebarActiveOccurrenceID.canonical(target.id)
        let prefetched = actions.resolveAndRecordOversightFacts(for: target, occurrenceID: occurrence)

        let outcome = await AgentSessionLinkRuntimeBridge.shared.addMonitorLink(
            observerSessionID: observerID, rawTargetSessionID: targetID.uuidString
        )
        guard case .added = outcome else { return XCTFail("Real bridge grant failed: \(outcome)") }
        await AgentSessionLinkRuntimeBridge.shared.test_settleProjections()
        await render(fixture, currentTabID: fixture.tabs[0].id)

        XCTAssertEqual(
            Set(renderedTitles), [],
            "Oversight link changes affecting only offscreen virtualized rows must not re-render viewport rows"
        )
        XCTAssertFalse(actions.renderedOversightFactsChanged(), "Prefetching an offscreen row must not subscribe it to invalidation")
        XCTAssertTrue(actions.recordRowAppeared(occurrenceID: occurrence, session: target, renderedFacts: prefetched))
        let refreshed = actions.resolveAndRecordOversightFacts(for: target, occurrenceID: occurrence)
        XCTAssertTrue(refreshed.role.hasMark)
        XCTAssertFalse(actions.renderedOversightFactsChanged())
        actions.recordRowDisappeared(occurrenceID: occurrence)
    }

    /// The verbatim Copy Session ID fallback revalidates the row's identity at click time, and the
    /// preparation task re-keys on its live preconditions rather than only the session ID.
    func testCopyFallbackRevalidatesAndPreparationKeyTracksPreconditions() async throws {
        let fixture = try await makeFixture()
        let actions = AgentSidebarActiveRowActions()
        actions.bind(agentModeVM: fixture.vm, promptManager: fixture.state.promptManager)
        let workspaceID = fixture.vm.workspaceManager?.activeWorkspaceID
        let tab = fixture.tabs[7]
        let sessionID = try XCTUnwrap(tab.activeAgentSessionID)

        XCTAssertTrue(actions.isCurrentRowSessionID(sessionID, tabID: tab.id, workspaceID: workspaceID))
        XCTAssertFalse(actions.isCurrentRowSessionID(UUID(), tabID: tab.id, workspaceID: workspaceID), "Stale session ID")
        XCTAssertFalse(actions.isCurrentRowSessionID(sessionID, tabID: tab.id, workspaceID: UUID()), "Other workspace")

        // A bound row with an exact endpoint needs no preparation.
        let boundRow = AgentModeViewModel.SidebarSession(
            id: tab.id, tabID: tab.id, title: tab.name, lastUserMessageAt: nil, activityDate: Date(),
            isPinned: true, sessionID: sessionID, parentSessionID: nil, depth: 0, isMCPControlled: false,
            hasThreadChildren: false
        )
        XCTAssertNil(actions.oversightFacts(for: boundRow).preparationKey)

        // A row whose live session is not yet bound to its ID carries a key that follows hydration.
        let unpreparedRow = AgentModeViewModel.SidebarSession(
            id: tab.id, tabID: tab.id, title: tab.name, lastUserMessageAt: nil, activityDate: Date(),
            isPinned: true, sessionID: UUID(), parentSessionID: nil, depth: 0, isMCPControlled: false,
            hasThreadChildren: false
        )
        let session = fixture.vm.session(for: tab.id)
        session.hasLoadedPersistedState = false
        let loadingKey = try XCTUnwrap(actions.oversightFacts(for: unpreparedRow).preparationKey)
        session.hasLoadedPersistedState = true
        let loadedKey = try XCTUnwrap(actions.oversightFacts(for: unpreparedRow).preparationKey)
        XCTAssertFalse(loadingKey.hasLoadedPersistedState)
        XCTAssertTrue(loadedKey.hasLoadedPersistedState)
        XCTAssertNotEqual(loadingKey, loadedKey, "Hydration settling must re-key the preparation task")
    }

    /// Headers are bucketed against a day anchor held in list state. A quiet midnight changes no
    /// row model, so only the calendar day-change notification can relabel "Today" as "Yesterday".
    func testCalendarDayChangeRelabelsDateHeadersWithoutOtherUpdates() async throws {
        let fixture = try await makeFixture()
        fixture.state.promptManager.setComposeTabPinned(false, for: fixture.tabs[0].id)
        try await settle(fixture)
        var headers: [String] = []
        AgentSidebarRowRenderProbe.onActiveRowsRendered = { rows in
            headers = rows.filter(\.showsHeader).map(\.headerTitle)
        }
        defer {
            AgentSidebarRowRenderProbe.onActiveRowsRendered = nil
            AgentSidebarDayClock.now = { Date() }
        }
        fixture.vm.ui.sessionSidebar.refresh()
        await render(fixture, currentTabID: fixture.tabs[0].id)
        XCTAssertEqual(headers, ["Pinned", "Today"])

        let calendar = Calendar.current
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date())))
        AgentSidebarDayClock.now = { tomorrow.addingTimeInterval(60) }
        headers = []
        // A list re-render after midnight still buckets against the held anchor, not the wall clock.
        fixture.vm.ui.sessionSidebar.refresh()
        await render(fixture, currentTabID: fixture.tabs[0].id)
        XCTAssertEqual(headers, ["Pinned", "Today"], "Without the day-change signal the list keeps its day anchor")
        headers = []

        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        await render(fixture, currentTabID: fixture.tabs[0].id)
        XCTAssertEqual(headers, ["Pinned", "Yesterday"], "Only the date header changes at midnight")
    }

    /// Continuity diagnostics do not replace live eligibility or recorded relationship facts.
    /// A later readiness notification must not re-render every marked row for a save-only change.
    func testPersistencePresentationChangeDoesNotDriftRecordedRowFacts() async throws {
        let fixture = try await makeFixture()
        let observerID = try XCTUnwrap(fixture.tabs[0].activeAgentSessionID)
        let targetID = try XCTUnwrap(fixture.tabs[1].activeAgentSessionID)
        let outcome = await AgentSessionLinkRuntimeBridge.shared.addMonitorLink(
            observerSessionID: observerID, rawTargetSessionID: targetID.uuidString
        )
        guard case .added = outcome else { return XCTFail("Real bridge grant failed: \(outcome)") }
        try await settle(fixture)
        renderedTitles = []
        changedModelFields = []

        fixture.vm.agentSessionLinkApplyPersistencePresentation(.init(availability: .blocked("Saved links are read-only.")))
        let summary = try XCTUnwrap(fixture.vm.agentSidebarOversightSummary(tabID: fixture.tabs[1].id, expectedSessionID: targetID))
        XCTAssertNil(summary.observerIneligibleReason, "Continuity diagnostics must not veto the live relationship")
        NotificationCenter.default.post(name: .agentSessionLinkCandidatesDidChange, object: nil)
        await render(fixture, currentTabID: fixture.tabs[0].id)

        XCTAssertEqual(
            Set(renderedTitles).count, 0,
            "A persistence-only change must not re-render rows; changed: \(changedModelFields.sorted())"
        )
    }

    /// A freshly mounted list must resolve oversight facts on its very first render. Resolving them
    /// before the action owner is bound produced `.none`, which equality and the notification
    /// filter then kept: no role marks, creator labels, or Copy Session ID until an unrelated change.
    func testFreshlyMountedSidebarShowsOversightFactsOnFirstRender() async throws {
        let fixture = try await makeFixture()
        let observerID = try XCTUnwrap(fixture.tabs[0].activeAgentSessionID)
        let targetID = try XCTUnwrap(fixture.tabs[1].activeAgentSessionID)
        let outcome = await AgentSessionLinkRuntimeBridge.shared.addMonitorLink(
            observerSessionID: observerID, rawTargetSessionID: targetID.uuidString
        )
        guard case .added = outcome else { return XCTFail("Real bridge grant failed: \(outcome)") }
        try await settle(fixture)

        var firstModels: [UUID: AgentSidebarActiveRowModel] = [:]
        var lookupIDs: Set<UUID> = []
        AgentSidebarRowRenderProbe.onOversightLookup = { lookupIDs.insert($0) }
        AgentSidebarRowRenderProbe.onActiveRowBody = { model in
            if firstModels[model.session.tabID] == nil { firstModels[model.session.tabID] = model }
        }
        defer {
            AgentSidebarRowRenderProbe.onActiveRowBody = nil
            AgentSidebarRowRenderProbe.onOversightLookup = nil
        }
        let freshHost = NSHostingView(rootView: sidebar(for: fixture.state, tabID: fixture.tabs[0].id))
        freshHost.frame = fixture.host.frame
        freshHost.layoutSubtreeIfNeeded()
        XCTAssertTrue(lookupIDs.contains(fixture.tabs[1].id))
        XCTAssertLessThan(lookupIDs.count, Self.rowCount, "Model construction must defer offscreen oversight work too")

        let target = try XCTUnwrap(firstModels[fixture.tabs[1].id], "The target row must render on first mount")
        XCTAssertTrue(target.oversight.role.hasMark, "The overseen row must show its role mark on first render")
        XCTAssertNotNil(target.oversight.targetEndpoint)
        XCTAssertGreaterThan(firstModels.count, 0)
        XCTAssertLessThan(
            firstModels.count, Self.rowCount,
            "The sidebar must materialize only viewport rows on first mount"
        )
        XCTAssertTrue(
            firstModels.values.allSatisfy { $0.oversight.copySessionIDTarget != nil },
            "Every bound top-level row must offer Copy Session ID on first render"
        )
    }

    func testArchivedSearchMaterializesOnlyPartOfTheMatchingRows() async throws {
        let fixture = try await makeFixture(archivedCount: Self.rowCount)
        fixture.vm.ui.sessionSidebar.setSidebarTab(.all)
        fixture.vm.sessionSidebarSearchText = "ArchivedWorkload"
        let snapshot = try XCTUnwrap(fixture.state.promptManager.sidebarWorkspaceSnapshot)
        let matches = fixture.vm.filteredArchivedSessionTabs(snapshot.stashedTabs, searchText: fixture.vm.sessionSidebarSearchText)
        XCTAssertEqual(matches.count, Self.rowCount)
        var rendered: Set<UUID> = []
        AgentSidebarRowRenderProbe.onStashedRowBody = { rendered.insert($0) }
        defer { AgentSidebarRowRenderProbe.onStashedRowBody = nil }
        let host = NSHostingView(rootView: sidebar(for: fixture.state, tabID: fixture.tabs[0].id))
        host.frame = fixture.host.frame
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(rendered.isEmpty)
        XCTAssertLessThan(rendered.count, matches.count)
        XCTAssertTrue(rendered.isSubset(of: Set(matches.map(\.id))))
    }

    func testUnrelatedPromptPublishReRendersNoRows() async throws {
        let fixture = try await makeFixture()
        renderedTitles = []

        // Exercise the actual workspace publication even when the host lays out faster than the debounce.
        let manager = fixture.state.workspaceManager
        let text = "unrelated draft text"
        let published = expectation(description: "prompt observation committed")
        manager.deferredPromptObservationDidFinishForTesting = { value in
            if value == text { published.fulfill() }
        }
        defer { manager.deferredPromptObservationDidFinishForTesting = nil }

        fixture.state.promptManager.promptText = text
        fixture.state.promptManager.instructionsHeight += 10
        let result = await XCTWaiter.fulfillment(of: [published], timeout: 5)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(manager.composeTab(with: fixture.tabs[0].id)?.promptText, text)
        await render(fixture, currentTabID: fixture.tabs[0].id)

        XCTAssertEqual(renderedTitles, [], "Prompt publishes the sidebar never reads must not re-render rows")
    }

    /// Clicks are not deliverable in CI XCTest (see `AgentSidebarRunningTapTests`), so this pins the
    /// property a press depends on: the pressed row's native view survives a switch, a forced row
    /// rebuild, and a link notification landing mid-press.
    func testRowNativeViewsSurviveSidebarUpdatesDuringAPress() async throws {
        let fixture = try await makeFixture()
        let before = rowRegions(in: fixture.host)
        let sessionMenuCount = before.count(where: { $0.identifier?.rawValue == "AgentSidebar.SessionMenu" })
        XCTAssertGreaterThan(sessionMenuCount, 0)
        XCTAssertLessThan(
            sessionMenuCount, Self.rowCount,
            "The sidebar should only mount native menu views for materialized viewport rows"
        )
        XCTAssertEqual(before.count(where: { $0.identifier?.rawValue == "AgentSidebar.SectionMenu" }), 1)

        await fixture.state.promptManager.switchComposeTab(fixture.tabs[1].id)
        fixture.vm.ui.sessionSidebar.refresh()
        NotificationCenter.default.post(name: .agentSessionLinkCandidatesDidChange, object: nil)
        await render(fixture, currentTabID: fixture.tabs[1].id)

        let after = rowRegions(in: fixture.host)
        XCTAssertEqual(
            Set(before.map(ObjectIdentifier.init)), Set(after.map(ObjectIdentifier.init)),
            "Every row, including a pressed one, must keep its native view across sidebar updates"
        )
    }

    func testAppKitSidebarMountsBoundedSubsetAndRecyclesCellsOnScroll() async throws {
        let fixture = try await makeFixture()
        let scrollView = try XCTUnwrap(findAppKitSidebarScrollView(in: fixture.host))
        let document = scrollView.sidebarDocumentView

        XCTAssertGreaterThanOrEqual(document.totalRowCount, Self.rowCount)
        let initialMountedCount = document.mountedRowCount
        XCTAssertGreaterThan(initialMountedCount, 0)
        XCTAssertLessThan(
            initialMountedCount, Self.rowCount / 2,
            "AppKit sidebar must mount only the visible viewport slice plus overscan"
        )

        var lookups = Set<UUID>()
        AgentSidebarRowRenderProbe.onOversightLookup = { lookups.insert($0) }
        defer { AgentSidebarRowRenderProbe.onOversightLookup = nil }

        // Scroll to the middle of the list and verify mounted cell count remains bounded while
        // previously offscreen rows materialize.
        renderedTitles = []
        let targetY = max(0, (document.frame.height - scrollView.contentView.bounds.height) / 2)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollView.reconcileViewport()

        let scrolledMountedCount = document.mountedRowCount
        XCTAssertGreaterThan(scrolledMountedCount, 0)
        XCTAssertLessThan(
            scrolledMountedCount, Self.rowCount / 2,
            "Scrolling must recycle offscreen cells instead of accumulating mounted views"
        )
        XCTAssertFalse(renderedTitles.isEmpty, "Scrolling to a new viewport slice must materialize newly visible rows")
        XCTAssertFalse(lookups.isEmpty)
        lookups.removeAll()
        scrollView.reconcileViewport()
        XCTAssertTrue(lookups.isEmpty, "A viewport pass over retained rows must reuse their oversight facts")
    }

    func testArchivedRowsAndDateHeadersRenderAsPureAppKitNativeCellsWithoutNSHostingView() async throws {
        let fixture = try await makeFixture(archivedCount: Self.rowCount)
        fixture.vm.ui.sessionSidebar.setSidebarTab(.all)
        fixture.vm.ui.sessionSidebar.setSortMode(.recentActivity)
        fixture.vm.sessionSidebarSearchText = "ArchivedWorkload"

        var rendered: Set<UUID> = []
        AgentSidebarRowRenderProbe.onStashedRowBody = { rendered.insert($0) }
        defer { AgentSidebarRowRenderProbe.onStashedRowBody = nil }

        let host = NSHostingView(rootView: sidebar(for: fixture.state, tabID: fixture.tabs[0].id))
        host.frame = fixture.host.frame
        host.layoutSubtreeIfNeeded()

        let scrollView = try XCTUnwrap(findAppKitSidebarScrollView(in: host))
        let document = scrollView.sidebarDocumentView
        let nativeCells = document.subviews.compactMap { $0 as? any AppKitSidebarCellView }
            .filter { $0.cellKind != .hosted }
        let archivedCells = nativeCells.compactMap { $0 as? AppKitSidebarArchivedRowCellView }

        XCTAssertFalse(archivedCells.isEmpty, "Archived search must mount pure AppKit archived row cells")
        let header = try XCTUnwrap(nativeCells.compactMap { $0 as? AppKitSidebarDateHeaderCellView }.first)
        XCTAssertEqual(header.accessibilityRole(), NSAccessibility.Role(rawValue: "AXHeading"))
        XCTAssertFalse(try XCTUnwrap(header.accessibilityLabel()).isEmpty)
        let initialCells = try Dictionary(uniqueKeysWithValues: archivedCells.map { cell in
            try (ObjectIdentifier(cell), XCTUnwrap(cell.rowID))
        })
        XCTAssertFalse(rendered.isEmpty)
        XCTAssertLessThan(rendered.count, Self.rowCount)

        for cell in nativeCells {
            XCTAssertFalse(
                containsNSHostingView(in: cell),
                "Pure AppKit sidebar cells must not embed any NSHostingView"
            )
        }

        // Scroll deeper into archived results and confirm native cell recycling + bounded mount count.
        let initialRendered = rendered
        let targetY = max(0, (document.frame.height - scrollView.contentView.bounds.height) / 2)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollView.reconcileViewport()

        XCTAssertLessThan(document.mountedRowCount, Self.rowCount / 2)
        XCTAssertGreaterThan(rendered.count, initialRendered.count)
        let current = document.subviews.compactMap { $0 as? AppKitSidebarArchivedRowCellView }
        XCTAssertTrue(current.contains { cell in
            guard let priorID = initialCells[ObjectIdentifier(cell)] else { return false }
            return cell.rowID != nil && cell.rowID != priorID
        }, "Scrolling should rebind a previously mounted native cell")
    }

    func testArchivedPressUsesSelectionAndChecksTheLiveStashBeforeCopying() async throws {
        let fixture = try await makeFixture(archivedCount: 2)
        let sidebar = fixture.vm.ui.sessionSidebar
        sidebar.setSidebarTab(.all)
        let snapshot = try XCTUnwrap(fixture.state.promptManager.sidebarWorkspaceSnapshot)
        let actions = AgentSidebarActiveRowActions()
        actions.bind(agentModeVM: fixture.vm, promptManager: fixture.state.promptManager)
        let rows = snapshot.stashedTabs.map { stashed in
            AgentSidebarArchivedRowModel(
                stashedID: stashed.id, tabID: stashed.tab.id, title: stashed.tab.name, isPinned: false,
                workspaceID: snapshot.workspaceID, sessionID: stashed.tab.activeAgentSessionID,
                creatorSessionID: nil, creatorDisplayName: nil, isSelected: true,
                showsSelectionPresentation: true, isInteractionEnabled: true,
                commandProgressKind: nil, metrics: .init(fontPreset: .normal)
            )
        }
        let first = try XCTUnwrap(rows.first)
        let second = try XCTUnwrap(rows.dropFirst().first)
        let workspaceID = try XCTUnwrap(first.workspaceID)
        let order = rows.map(\.identity)
        actions.recordRender(workspaceID: workspaceID, renderedSelectionOrder: order)
        XCTAssertTrue(try actions.isCurrentArchivedSessionID(XCTUnwrap(first.sessionID), for: first))
        XCTAssertFalse(try actions.isCurrentArchivedSessionID(XCTUnwrap(second.sessionID), for: first))

        sidebar.selectAll(renderedOrder: order, workspaceID: workspaceID)
        XCTAssertEqual(sidebar.selectionState.selectedIdentities, Set(order))
        let cell = AppKitSidebarArchivedRowCellView()
        cell.configure(
            rowID: .archivedRow(second.stashedID), width: 280, renderKey: .archivedRow(model: second),
            content: .archivedRow(model: second, fontPreset: .normal, actions: actions)
        )
        XCTAssertTrue(cell.accessibilityPerformPress())
        XCTAssertEqual(sidebar.selectionState.selectedIdentities, [second.identity])
        cell.resetForReuse()
        XCTAssertFalse(cell.accessibilityPerformPress())
        XCTAssertEqual(sidebar.selectionState.selectedIdentities, [second.identity])
    }

    func testPendingMessageCellStopsProgressAndReplacesItsAccessibleTextOnReuse() throws {
        let cell = AppKitSidebarMessageCellView()
        cell.configure(
            rowID: .ownerPending, width: 256, renderKey: .ownerPending(.normal),
            content: .message(
                title: "Restoring", showsProgress: true, leadingInset: 12, trailingPadding: 12,
                verticalPadding: 4, fontPreset: .normal
            )
        )
        let spinner = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSProgressIndicator }.first)
        XCTAssertFalse(spinner.isHidden)
        XCTAssertEqual(cell.accessibilityLabel(), "Restoring")
        cell.resetForReuse()
        XCTAssertTrue(spinner.isHidden)
        cell.configure(
            rowID: .emptyTabState, width: 256, renderKey: .emptyTabState(title: "No matches", fontPreset: .normal),
            content: .message(
                title: "No matches", showsProgress: false, leadingInset: 12, trailingPadding: 12,
                verticalPadding: 4, fontPreset: .normal
            )
        )
        XCTAssertEqual(cell.accessibilityLabel(), "No matches")
        XCTAssertTrue(spinner.isHidden)
        XCTAssertFalse(containsNSHostingView(in: cell))
    }

    private func containsNSHostingView(in view: NSView) -> Bool {
        if String(describing: type(of: view)).contains("NSHosting") {
            return true
        }
        return view.subviews.contains { containsNSHostingView(in: $0) }
    }

    private func findAppKitSidebarScrollView(in view: NSView) -> AppKitSidebarScrollView? {
        if let match = view as? AppKitSidebarScrollView {
            return match
        }
        for subview in view.subviews {
            if let match = findAppKitSidebarScrollView(in: subview) {
                return match
            }
        }
        return nil
    }

    // MARK: - Fixture

    private static func changedFields(_ old: AgentSidebarActiveRowModel, _ new: AgentSidebarActiveRowModel) -> Set<String> {
        var fields: Set<String> = []
        if old.session != new.session { fields.insert("session") }
        if old.workspaceID != new.workspaceID { fields.insert("workspaceID") }
        if old.isActive != new.isActive { fields.insert("isActive") }
        if old.runState != new.runState { fields.insert("runState") }
        if old.attentionRunState != new.attentionRunState { fields.insert("attentionRunState") }
        if old.oversight.role != new.oversight.role { fields.insert("oversight.role") }
        if old.oversight.summary != new.oversight.summary { fields.insert("oversight.summary") }
        if old.oversight.targetEndpoint != new.oversight.targetEndpoint { fields.insert("oversight.targetEndpoint") }
        if old.oversight.creatorSessionID != new.oversight.creatorSessionID { fields.insert("oversight.creator") }
        if old.oversight.copySessionIDTarget != new.oversight.copySessionIDTarget { fields.insert("oversight.copyTarget") }
        if old.isSelected != new.isSelected { fields.insert("isSelected") }
        if old.showsSelectionPresentation != new.showsSelectionPresentation { fields.insert("showsSelectionPresentation") }
        if old.isInteractionEnabled != new.isInteractionEnabled { fields.insert("isInteractionEnabled") }
        if old.commandProgressKind != new.commandProgressKind { fields.insert("commandProgressKind") }
        return fields
    }

    private func render(_ fixture: Fixture, currentTabID: UUID) async {
        // Session-link and snapshot publishers deliver on the next main-queue turn.
        for _ in 0 ..< 3 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        fixture.host.rootView = sidebar(for: fixture.state, tabID: currentTabID)
        fixture.host.layoutSubtreeIfNeeded()
        await Task.yield()
        fixture.host.layoutSubtreeIfNeeded()
    }

    private func rowRegions(in view: NSView) -> [StableMenuContextView] {
        (view as? StableMenuContextView).map { [$0] } ?? view.subviews.flatMap { rowRegions(in: $0) }
    }

    func testRepromptCompletesAcrossComposeTabSelectionAndCanStillBeCancelled() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.state.agentModeViewModel
        let prompt = fixture.state.promptManager
        let source = fixture.tabs[0].id
        let destination = fixture.tabs[1].id
        let session = vm.session(for: source)
        let first = AgentRepromptStartGate()
        let second = AgentRepromptStartGate()
        defer {
            vm.cancelReprompt()
            Task {
                await first.release()
                await second.release()
            }
        }
        vm.repromptAvailability = { $0 == .gpt61SolLow }
        vm.repromptService = .init(transport: { message, _, publish in
            let gate = message.conversationMessages[0].content.contains("Second draft") ? second : first
            try await publish("Partial")
            _ = await gate.wait()
            try await publish(" rewrite")
        })

        func start(_ text: String) throws -> AgentRepromptOperation {
            vm.storeDraftText(for: source, text)
            let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: source, session: session))
            XCTAssertTrue(vm.requestComposerRepromptAgain(target: target, text: text))
            return try XCTUnwrap(vm.repromptOperation)
        }

        let editor = AgentComposerActions.make(vm: vm, subject: .currentTab, composerUI: vm.ui.composer, windowID: fixture.state.windowID)
        let rewrite = try start("First draft")
        let staleEditorSnapshot = editor.loadDraft(source)
        try await AsyncTestWait.waitUntil("partial rewrite", timeout: 5) { session.draftText == "Partial" }
        await prompt.switchComposeTab(destination)
        XCTAssertEqual(vm.currentTabID, destination)
        XCTAssertNil(vm.repromptOperation)
        // A delayed editor callback can still carry the snapshot from before the first chunk.
        editor.storeDraft(source, staleEditorSnapshot.text, staleEditorSnapshot.restorationSequence)
        XCTAssertEqual(rewrite.phase, .generating)
        XCTAssertEqual(session.draftText, "Partial")
        await first.release()
        try await AsyncTestWait.waitUntil("offscreen rewrite completion", timeout: 5) { rewrite.phase == .completed }
        await prompt.switchComposeTab(source)
        XCTAssertEqual(vm.currentTabID, source)
        XCTAssertTrue(vm.repromptOperation === rewrite)
        let remountedEditor = AgentComposerActions.make(vm: vm, subject: .currentTab, composerUI: vm.ui.composer, windowID: fixture.state.windowID)
        XCTAssertEqual(remountedEditor.loadDraft(source).text, "Partial rewrite")

        rewrite.cancel(restoreOriginal: false, recover: false)
        let cancelled = try start("Second draft")
        try await AsyncTestWait.waitUntil("second partial rewrite", timeout: 5) { session.draftText == "Partial" }
        await prompt.switchComposeTab(destination)
        await prompt.switchComposeTab(source)
        XCTAssertTrue(vm.repromptOperation === cancelled)
        vm.undoReprompt()
        XCTAssertTrue(cancelled.isClosed)
        XCTAssertNil(vm.repromptOperation)
        XCTAssertEqual(session.draftText, "Second draft")
        await second.release()
    }

    private func makeFixture(archivedCount: Int = 0) async throws -> Fixture {
        _ = NSApplication.shared
        let oldAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock {
            await MainActor.run {
                GlobalSettingsStore.shared.setMCPAutoStart(oldAutoStart, commit: false)
            }
        }
        let state = WindowState(
            agentModeViewModelFactory: { windowID, prompt, manager, server in
                let vm = AgentModeViewModel(
                    testWindowID: windowID,
                    codexControllerFactory: { _, _, _, _, _, _ in
                        LifecycleNoopCodexController(recorder: LifecycleRecorder())
                    },
                    claudeControllerFactory: { _, _, _, _ in MonitorFakeNativeController() },
                    headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: 1) },
                    acpProviderFactory: { _, _ in throw ProviderLaunchRefused.refused },
                    acpControllerFactory: { _, _ in throw ProviderLaunchRefused.refused },
                    connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                    mcpRunRoutingCleaner: { _, _, _ in },
                    mcpServerEnabler: { false },
                    testMCPServer: server,
                    testWorkspaceFileContextStore: prompt.workspaceFileContextStore
                )
                vm.promptManager = prompt
                vm.workspaceManager = manager
                return vm
            },
            contextBuilderProviderFactory: { _, _, _, _ in
                AgentSessionLinkCapturingHeadlessProvider(failuresRemaining: 1)
            }
        )
        addTeardownBlock {
            await state.tearDown()
        }
        await state.workspaceManager.awaitInitialized()
        let baseDate = Date()
        let tabs = (0 ..< Self.rowCount).map { index in
            ComposeTabState(
                name: "Pinned \(index)",
                lastModified: baseDate.addingTimeInterval(TimeInterval(-index)),
                isPinned: true,
                pinnedOrder: index,
                activeAgentSessionID: UUID()
            )
        }
        var workspace = WorkspaceModel(
            name: "Pinned sidebar workload", repoPaths: [], ephemeralFlag: true,
            composeTabs: tabs, activeComposeTabID: tabs[0].id
        )
        workspace.stashedTabs = (0 ..< archivedCount).map { index in
            StashedTab(
                id: UUID(), tab: ComposeTabState(name: "ArchivedWorkload \(index)", activeAgentSessionID: UUID()),
                stashedAt: baseDate.addingTimeInterval(TimeInterval(-index))
            )
        }
        state.workspaceManager.workspaces = [workspace]
        let switched = await state.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "sidebarRowInvalidationTest")
        XCTAssertEqual(switched, .switched)
        state.promptManager.loadComposeTabsFromWorkspace(workspace)
        let vm = state.agentModeViewModel
        await vm.handleWorkspaceSwitch(workspace)
        vm.test_setCurrentTabIDOverride(tabs[0].id)
        _ = await vm.ensureSessionReady(tabID: tabs[0].id)
        for (index, tab) in tabs.enumerated() {
            let tabDate = baseDate.addingTimeInterval(TimeInterval(-index))
            let session = vm.session(for: tab.id)
            _ = vm.test_installPersistentSessionBinding(sessionID: tab.activeAgentSessionID, on: session, updateWorkspaceMetadata: true)
            session.hasLoadedPersistedState = true
            session.lastActivityAt = tabDate
            session.lastUserMessageAt = tabDate
            // Each pinned row is an existing restored conversation, as in the hosted menu fixture.
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.items = [AgentChatItem(timestamp: tabDate, kind: .user, text: "Pinned fixture message")]
        }
        WindowStatesManager.shared.registerWindowState(state)
        addTeardownBlock {
            await MainActor.run {
                WindowStatesManager.shared.unregisterWindowState(state)
            }
        }
        // Real production wiring: switches travel `.activeComposeTabChanged` → `onTabChanged` →
        // `syncAllActiveUIState`, and the current tab comes from the prompt manager, not an override.
        vm.test_setupObservers()
        vm.test_setCurrentTabIDOverride(nil)
        XCTAssertEqual(vm.currentTabID, tabs[0].id)
        vm.setAgentModeActive(true)
        await AgentSessionLinkRuntimeBridge.shared.test_settleProjections()
        vm.syncSidebarUIState(refresh: true, reason: .runState, sidebarTabs: tabs)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        addTeardownBlock {
            await MainActor.run {
                window.close()
            }
        }
        let host = NSHostingView(rootView: sidebar(for: state, tabID: tabs[0].id))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let fixture = Fixture(state: state, tabs: tabs, host: host, window: window)
        // Settle startup publications before any measurement.
        try await settle(fixture)
        return fixture
    }

    private struct SettleSignature: Equatable {
        var rows: [String]
        var sessionIndex: [UUID: AgentSessionIndexEntry]
        var restorePresentation: AgentModeViewModel.SidebarRestorePresentationKey
        var sessionListCacheReady: Bool

        var isSettled: Bool {
            !rows.contains("pending") && sessionListCacheReady && !restorePresentation.isOwnerPending
                && restorePresentation.baselineRevision == nil
        }
    }

    /// Workspace activation hydrates every bound tab in the background, and the debounced save
    /// later upserts each session's index entry. With hundreds of tabs that outlives a few run-loop
    /// turns, so measurements start only once pending saves are flushed and the endpoints, copy
    /// targets, session index and restore-presentation release are all present and unchanged.
    private func settle(_ fixture: Fixture) async throws {
        func signature() -> SettleSignature {
            SettleSignature(
                rows: fixture.tabs.map { tab in
                    guard let sessionID = tab.activeAgentSessionID,
                          let endpoint = fixture.vm.agentSidebarOversightTargetEndpoint(tabID: tab.id, expectedSessionID: sessionID),
                          let copyTarget = fixture.vm.agentSessionCopyIDTarget(tabID: tab.id, sessionID: sessionID, tabName: tab.name)
                    else { return "pending" }
                    return "\(endpoint)|\(copyTarget)"
                },
                sessionIndex: fixture.vm.ownerValidatedSessionIndex,
                restorePresentation: fixture.vm.sidebarRestorePresentationKey,
                sessionListCacheReady: fixture.vm.ownerValidatedSessionListCacheReady
            )
        }
        func flushPendingSaves() async -> Bool {
            let pending = fixture.tabs.filter { fixture.vm.sessions[$0.id]?.saveDebounceTask != nil }
            for tab in pending {
                await fixture.vm.persistenceRuntime.flushSave(for: tab.id)
                fixture.vm.sessions[tab.id]?.saveDebounceTask = nil
            }
            return !pending.isEmpty
        }
        var previous: SettleSignature?
        for _ in 0 ..< 300 {
            let flushed = await flushPendingSaves()
            await AgentSessionLinkRuntimeBridge.shared.test_settleProjections()
            await render(fixture, currentTabID: fixture.vm.currentTabID ?? fixture.tabs[0].id)
            let current = signature()
            if !flushed, current == previous, current.isSettled { return }
            previous = current
        }
        let last = signature()
        XCTFail("""
        Settle state: cacheReady=\(last.sessionListCacheReady) \
        ownerPending=\(last.restorePresentation.isOwnerPending) \
        baselineRevision=\(String(describing: last.restorePresentation.baselineRevision)) \
        indexCount=\(last.sessionIndex.count)
        """)
        let probe = fixture.tabs[2]
        let probeSessionID = probe.activeAgentSessionID ?? UUID()
        let endpoint = fixture.vm.agentSidebarOversightTargetEndpoint(tabID: probe.id, expectedSessionID: probeSessionID)
        let candidate = fixture.vm.agentSessionLinkCandidate(
            tabID: probe.id, sessionID: probeSessionID, tabName: probe.name, isWindowClosing: false
        )
        let session = fixture.vm.session(for: probe.id)
        XCTFail("""
        Fixture never settled: \((previous?.rows ?? []).count { $0 == "pending" }) rows pending; \
        probe endpoint=\(endpoint != nil) candidate=\(candidate != nil) \
        failure=\(String(describing: candidate.flatMap { AgentSessionLinkEndpointEligibility.targetResolveFailure(for: $0) })) \
        loaded=\(session.hasLoadedPersistedState) loadTask=\(session.persistedLoadTask != nil) \
        transition=\(session.bindingTransitionInProgress) active=\(String(describing: session.activeAgentSessionID == probeSessionID))
        """)
    }

    private func sidebar(for state: WindowState, tabID: UUID) -> AgentModeSessionsSidebarView {
        AgentModeSessionsSidebarView(
            rootsStore: AgentWorkspaceRootsSidebarStore(
                rootProjections: { [] }, rootChanges: Empty<Void, Never>().eraseToAnyPublisher(),
                workspaceManager: state.workspaceManager, windowID: state.windowID
            ),
            agentModeVM: state.agentModeViewModel, sidebarUI: state.agentModeViewModel.ui.sessionSidebar,
            promptManager: state.promptManager, apiSettingsVM: state.apiSettingsViewModel,
            currentTabID: tabID, activeWorkspaceID: state.workspaceManager.activeWorkspace?.id,
            onManageWorkspaces: {}, onNewSession: {}
        )
    }

    private enum ProviderLaunchRefused: Error { case refused }
}

@MainActor
final class AgentModeRootAndTranscriptInvalidationTests: XCTestCase {
    private final class CountingPerfRecorder: AgentModePerfRecording, @unchecked Sendable {
        private let lock = NSLock()
        private var counters: [String: Int] = [:]

        var isEnabled: Bool {
            true
        }

        func timestampMSIfEnabled() -> Double? {
            timestampMS()
        }

        func timestampMS() -> Double {
            CFAbsoluteTimeGetCurrent() * 1000
        }

        func elapsedMS(since startMS: Double) -> Double {
            timestampMS() - startMS
        }

        func formatMS(_ value: Double) -> String {
            String(format: "%.1fms", value)
        }

        func formatElapsedMS(since startMS: Double) -> String {
            formatMS(elapsedMS(since: startMS))
        }

        func shortID(_ id: UUID?) -> String {
            id?.uuidString.prefix(8).description ?? "nil"
        }

        func counterKey(_ base: String, source: String?) -> String {
            "\(base).\(source ?? "unknown")"
        }

        func increment(_ key: String, tabID _: UUID?, by amount: Int) {
            lock.lock()
            counters[key, default: 0] += amount
            lock.unlock()
        }

        func count(_ key: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counters[key, default: 0]
        }

        func reset() {
            lock.lock()
            counters.removeAll()
            lock.unlock()
        }

        func event(_: String, tabID _: UUID?, fields _: [String: String]) {}
        func durationEvent(_: String, startMS _: Double?, tabID _: UUID?, fields _: [String: String]) {}
        func recordStoreUpdate(_: String, published _: Bool, details _: [String: String]) {}
        func recordConversationReplay(_: AgentPerfConversationReplayEvent, startMS _: Double?) {}

        func beginSidebarDelete(_: AgentPerfSidebarDeleteBeginContext) -> UUID {
            UUID()
        }

        func markSidebarDeleteVisibleRemoved(tabID _: UUID, source _: String, fields _: [String: String]) {}
        func markSidebarDeleteAgentCleanupComplete(tabID _: UUID, source _: String, fields _: [String: String]) {}
        func markSidebarDeleteFullCleanupComplete(tabID _: UUID, source _: String, fields _: [String: String]) {}
        func cancelSidebarDeleteTracking(tabID _: UUID, source _: String, fields _: [String: String]) {}
        func recordSessionSnapshot(tabID _: UUID, fields _: [String: AgentPerfSnapshotValue]) {}
        func recordCodexLifecyclePhase(
            _: AgentPerfCodexLifecyclePhase,
            outcome _: AgentPerfCodexLifecycleOutcome,
            startMS _: Double?,
            tabID _: UUID,
            transportGeneration _: UInt64?
        ) {}
    }

    func testStatusPillsAndComposerStoresNotifyObservationOncePerUpdate() {
        let statusStore = AgentStatusPillsUIStore()
        let statusEmits = OSAllocatedUnfairLock(initialState: 0)
        let drawerSessionEmits = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = statusStore.snapshot
        } onChange: {
            statusEmits.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = statusStore.drawerSession
        } onChange: {
            drawerSessionEmits.withLock { $0 += 1 }
        }

        var nextStatus = AgentStatusPillsSnapshot.empty
        nextStatus.reprompt.isOn = true
        statusStore.update(nextStatus)

        XCTAssertEqual(statusEmits.withLock { $0 }, 1, "Updating statusPills snapshot must notify observation exactly once")
        XCTAssertEqual(
            drawerSessionEmits.withLock { $0 },
            0,
            "Unrelated pill updates must not invalidate drawerSession observers"
        )
        XCTAssertEqual(statusStore.revision, 1)

        // Updating with an identical snapshot must notify zero times.
        withObservationTracking {
            _ = statusStore.snapshot
        } onChange: {
            statusEmits.withLock { $0 += 1 }
        }
        statusStore.update(nextStatus)
        XCTAssertEqual(statusEmits.withLock { $0 }, 1)
        XCTAssertEqual(statusStore.revision, 1)

        let composerStore = AgentComposerUIStore()
        let composerEmits = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = composerStore.props
        } onChange: {
            composerEmits.withLock { $0 += 1 }
        }

        var nextComposer = AgentComposerProps.empty
        nextComposer.submitDisabledReason = "waiting"
        composerStore.update(nextComposer)

        XCTAssertEqual(composerEmits.withLock { $0 }, 1, "Updating composer props must notify observation exactly once")
        XCTAssertEqual(composerStore.revision, 1)

        withObservationTracking {
            _ = composerStore.props
        } onChange: {
            composerEmits.withLock { $0 += 1 }
        }
        composerStore.update(nextComposer)
        XCTAssertEqual(composerEmits.withLock { $0 }, 1)
        XCTAssertEqual(composerStore.revision, 1)
    }

    func testRunInteractionUIStoreIsolatesFocusStateAndCardFocusRequestFromStreamingTicks() {
        let store = AgentRunInteractionUIStore()
        let tabA = UUID()
        let tabB = UUID()

        var initial = AgentRunInteractionUISnapshot.empty
        initial.currentTabID = tabA
        store.update(initial)

        let focusStateEmits = OSAllocatedUnfairLock(initialState: 0)
        let cardFocusRequestEmits = OSAllocatedUnfairLock(initialState: 0)
        let snapshotEmits = OSAllocatedUnfairLock(initialState: 0)

        withObservationTracking {
            _ = store.pendingInteractionFocusState
        } onChange: {
            focusStateEmits.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = store.pendingCardFocusRequest
        } onChange: {
            cardFocusRequestEmits.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = store.snapshot
        } onChange: {
            snapshotEmits.withLock { $0 += 1 }
        }

        // Streaming status ticks mutate snapshot without invalidating composer focus or card-focus observers.
        var streamingTick = initial
        streamingTick.runState = .running
        streamingTick.runningStatusText = "Reading files…"
        streamingTick.activeAgentRunStartedAt = Date(timeIntervalSince1970: 123)
        store.update(streamingTick)

        XCTAssertEqual(snapshotEmits.withLock { $0 }, 1)
        XCTAssertEqual(
            focusStateEmits.withLock { $0 },
            0,
            "Streaming status updates must not invalidate pendingInteractionFocusState observers"
        )
        XCTAssertEqual(
            cardFocusRequestEmits.withLock { $0 },
            0,
            "Streaming status updates must not invalidate pendingCardFocusRequest observers"
        )

        // Switching tabs updates pendingInteractionFocusState without touching pendingCardFocusRequest.
        var switchedTab = streamingTick
        switchedTab.currentTabID = tabB
        store.update(switchedTab)
        XCTAssertEqual(focusStateEmits.withLock { $0 }, 1)
        XCTAssertEqual(cardFocusRequestEmits.withLock { $0 }, 0)

        // Requesting card focus notifies only pendingCardFocusRequest observers.
        withObservationTracking {
            _ = store.pendingInteractionFocusState
        } onChange: {
            focusStateEmits.withLock { $0 += 1 }
        }
        store.requestPendingCardFocus(tabID: tabB)
        XCTAssertEqual(cardFocusRequestEmits.withLock { $0 }, 1)
        XCTAssertEqual(focusStateEmits.withLock { $0 }, 1)
    }

    func testRowHandoffDefaultsIgnoreStreamingStatusAndPendingInteractionChanges() {
        var before = AgentRunInteractionUISnapshot.empty
        before.canForkCurrentSession = true
        before.selectedAgent = .claudeCode
        before.selectedModelRaw = "claude-sonnet-4-6"
        before.selectedReasoningEffortRaw = "high"
        before.runState = .running
        before.runningStatusText = "Thinking…"
        before.activeAgentRunStartedAt = Date(timeIntervalSince1970: 100)

        var after = before
        after.runState = .completed
        after.runningStatusText = "Reading Sources/RepoPrompt/App/RepoPromptApp.swift…"
        after.activeAgentRunStartedAt = Date(timeIntervalSince1970: 200)
        after.waitingPrompt = "Confirm apply?"
        after.activeRunID = UUID()

        let defaultsBefore = AgentRowHandoffDefaults(from: before)
        let defaultsAfter = AgentRowHandoffDefaults(from: after)
        XCTAssertNotNil(defaultsBefore)
        XCTAssertEqual(
            defaultsBefore,
            defaultsAfter,
            "Streaming status/run-state/pending-card changes must not break transcript row Equatable inputs"
        )

        var disabled = before
        disabled.canForkCurrentSession = false
        XCTAssertNil(AgentRowHandoffDefaults(from: disabled))

        var changedModel = before
        changedModel.selectedModelRaw = "claude-opus-4-6"
        XCTAssertNotEqual(defaultsBefore, AgentRowHandoffDefaults(from: changedModel))
    }

    func testDrawerRejectsThePreviousTabsSessionDuringTabSwitch() {
        let oldTab = UUID(), newTab = UUID(), session = UUID()
        let old = AgentContextDrawerSession(tabID: oldTab, sessionID: session)
        let updated = AgentContextDrawerSession(tabID: newTab, sessionID: session)
        XCTAssertEqual(old.sessionID(for: oldTab), session)
        XCTAssertNil(old.sessionID(for: newTab))
        XCTAssertNil(old.sessionID(for: nil))
        XCTAssertNotEqual(old, updated, "A tab change must publish even when the session ID is unchanged")
        XCTAssertEqual(updated.sessionID(for: newTab), session)
        XCTAssertNil(AgentContextDrawerSession(tabID: nil, sessionID: session).sessionID(for: nil))
    }

    func testPendingSendOnlyClaimsTheLiveTranscriptOnceAfterReturningToTheTab() {
        let tab = UUID(), otherTab = UUID(), send = UUID()
        let target = AgentTranscriptPaneTarget(
            owner: .awaitingOwner(workspaceID: UUID()),
            tabID: tab,
            sessionActivationGeneration: 1,
            scope: nil
        )
        let scope = AgentModeChatDetailView.BottomRevealScope(
            mount: .init(tabID: tab, revision: 1, hasTranscript: true),
            target: target
        )
        let remount = AgentModeChatDetailView.BottomRevealScope(
            mount: .init(tabID: tab, revision: 2, hasTranscript: true),
            target: target
        )
        let reveal = AgentModeChatDetailView.PendingSendReveal(scope: scope, submissionID: send)
        var presented: [UUID: UUID] = [:]
        XCTAssertFalse(reveal.claim(currentScope: scope, activeTabID: otherTab, destinationTabID: tab, lastPresented: &presented))
        XCTAssertFalse(reveal.claim(currentScope: scope, activeTabID: tab, destinationTabID: otherTab, lastPresented: &presented))
        XCTAssertFalse(reveal.claim(currentScope: scope, activeTabID: tab, destinationTabID: nil, lastPresented: &presented))
        XCTAssertFalse(reveal.claim(currentScope: remount, activeTabID: tab, destinationTabID: tab, lastPresented: &presented))
        XCTAssertTrue(presented.isEmpty)

        let current = AgentModeChatDetailView.PendingSendReveal(scope: remount, submissionID: send)
        XCTAssertTrue(current.claim(currentScope: remount, activeTabID: tab, destinationTabID: tab, lastPresented: &presented))
        XCTAssertFalse(current.claim(currentScope: remount, activeTabID: tab, destinationTabID: tab, lastPresented: &presented))
        XCTAssertEqual(presented, [tab: send])
    }

    func testRootsSidebarSharesSubscriptionsOnlyWhileMounted() {
        let ui = AgentModeUIFacades()
        let manager = AgentSessionLinkEndpointTestSupport.makeWorkspace(tabID: UUID(), name: "First")
        let subscriptions = OSAllocatedUnfairLock(initialState: 0)
        let changes = PassthroughSubject<Void, Never>()
            .handleEvents(
                receiveSubscription: { _ in subscriptions.withLock { $0 += 1 } },
                receiveCancel: { subscriptions.withLock { $0 -= 1 } }
            )
            .eraseToAnyPublisher()

        @MainActor
        func mount() -> AgentWorkspaceRootsSidebarStore {
            ui.rootsSidebarStore {
                AgentWorkspaceRootsSidebarStore(
                    rootProjections: { [] },
                    rootChanges: changes,
                    workspaceManager: manager,
                    windowID: -1
                )
            }
        }

        weak var released: AgentWorkspaceRootsSidebarStore?
        do {
            let first = mount()
            let second = mount()
            released = first
            XCTAssertTrue(first === second)
            XCTAssertEqual(subscriptions.withLock { $0 }, 1)
        }
        XCTAssertNil(released)
        XCTAssertEqual(subscriptions.withLock { $0 }, 0)
        withExtendedLifetime(mount()) {
            XCTAssertEqual(subscriptions.withLock { $0 }, 1)
        }
    }

    func testWorkspaceSelectionTracksCatalogMembershipAndNonemptySwitches() async throws {
        let manager = AgentSessionLinkEndpointTestSupport.makeWorkspace(tabID: UUID(), name: "First")
        let first = try XCTUnwrap(manager.activeWorkspace)
        let second = WorkspaceModel(name: "Second", repoPaths: [], ephemeralFlag: true)
        var ids: [UUID?] = []
        let subscription = AgentModeView.activeWorkspaceIDs(in: manager).sink { ids.append($0) }
        defer { subscription.cancel() }

        /// Drain the publisher's main-queue delivery after each committed change.
        func drain() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        await drain()
        manager.workspaces = [first, second]
        await drain()
        XCTAssertEqual(ids, [first.id], "Editing the catalog alone must not invalidate the root")

        manager.activeWorkspace = second
        await drain()
        XCTAssertEqual(ids, [first.id, second.id])

        manager.workspaces = [first]
        await drain()
        XCTAssertEqual(ids, [first.id, second.id, nil])

        manager.workspaces = [first, second]
        await drain()
        XCTAssertEqual(ids, [first.id, second.id, nil, second.id])
    }

    func testAgentModeViewAndDetailIsolateFocusPromptAndStatusPillsUpdates() async {
        _ = NSApplication.shared
        let oldAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock {
            await MainActor.run {
                GlobalSettingsStore.shared.setMCPAutoStart(oldAutoStart, commit: false)
            }
        }

        let state = WindowState(automaticProviderModelDiscoveryEnabled: false)
        addTeardownBlock {
            await state.tearDown()
        }

        await state.workspaceManager.awaitInitialized()
        let spy = CountingPerfRecorder()
        let rootView = AgentModeView(
            windowState: state,
            agentModeVM: state.agentModeViewModel,
            promptManager: state.promptManager
        )
        .environment(\.agentModePerfRecorder, spy)
        .environment(\.repoPromptFontScalePreset, .normal)

        let host = NSHostingView(rootView: rootView)
        host.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        await flushMainLayout(host)

        XCTAssertGreaterThan(spy.count("ui.body.agentModeRoot"), 0, "Sanity: AgentModeView must render initially")
        XCTAssertGreaterThan(spy.count("ui.body.agentSessionsSidebar"), 0, "Sanity: sidebar must render initially")
        XCTAssertGreaterThan(spy.count("ui.body.agentModeDetailWithSidebar"), 0, "Sanity: detail must render initially")
        spy.reset()

        // Each focus change must reach the detail environment, even while the parent stays idle.
        for _ in 0 ..< 2 {
            let previous = spy.count("ui.body.agentWindowFocus")
            state.isCurrentlyFocused.toggle()
            await flushMainLayout(host)
            XCTAssertGreaterThan(spy.count("ui.body.agentWindowFocus"), previous)
        }
        // Unrelated prompt writes must not rebuild the root or sidebar.
        state.promptManager.promptText = "draft prompt text"
        state.promptManager.instructionsHeight += 12
        // Unrelated status updates must not rebuild the parent with the inspector closed.
        var nextPills = state.agentModeViewModel.ui.statusPills.snapshot
        nextPills.reprompt.isOn.toggle()
        state.agentModeViewModel.ui.statusPills.update(nextPills)

        await flushMainLayout(host)

        XCTAssertEqual(
            spy.count("ui.body.agentModeRoot"),
            0,
            "Focus flips, unrelated prompt writes, and status pill updates must not invalidate AgentModeView"
        )
        XCTAssertEqual(
            spy.count("ui.body.agentSessionsSidebar"),
            0,
            "Focus flips and unrelated prompt writes must not invalidate AgentModeSessionsSidebarView"
        )
        XCTAssertEqual(
            spy.count("ui.body.agentModeDetailWithSidebar"),
            0,
            "Status pill updates must not invalidate AgentModeDetailWithSidebarView"
        )

        let tabID = UUID()
        let store = state.agentModeViewModel.ui.statusPills
        let observedChange = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.drawerSession
        } onChange: {
            observedChange.withLock { $0 = true }
        }
        store.update(state.agentModeViewModel.makeStatusPillsSnapshot(subject: .tab(tabID)))
        XCTAssertTrue(observedChange.withLock { $0 })
        XCTAssertEqual(store.drawerSession.tabID, tabID)
    }

    private func flushMainLayout(_ host: NSView) async {
        for _ in 0 ..< 3 {
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
        }
    }
}
