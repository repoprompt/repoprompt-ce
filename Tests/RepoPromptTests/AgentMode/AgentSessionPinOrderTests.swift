import Foundation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
@testable import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class AgentSessionPinOrderTests: XCTestCase {
    func testFilteredReorderReusesVisibleSlotsWithoutOverwritingHiddenPinsOrGroupItems() {
        let a = ComposeTabState(name: "A", isPinned: true, pinnedOrder: 0)
        let hidden = ComposeTabState(name: "Hidden", isPinned: true, pinnedOrder: 1)
        let c = ComposeTabState(name: "C", isPinned: true, pinnedOrder: 2)
        let outsider = ComposeTabState(name: "Other", sidebarGroup: "Work")
        let tabs = [c, hidden, a, outsider]
        let ranks = AgentSidebarTabOrganizationService.manualRanks(tabs: tabs, moving: c.id, into: nil, desired: [c.id, a.id])
        XCTAssertEqual(ranks, [c.id: 0, a.id: 2])
        XCTAssertNil(AgentSidebarTabOrganizationService.manualRanks(tabs: tabs, moving: c.id, into: nil, desired: [c.id, outsider.id]))
        XCTAssertNil(AgentSidebarTabOrganizationService.manualRanks(tabs: tabs, moving: c.id, into: nil, desired: [c.id, c.id]))
        XCTAssertNil(AgentSidebarTabOrganizationService.manualRanks(tabs: [a], moving: c.id, into: nil, desired: [c.id, a.id]))

        let members = [a, hidden, c].map { tab in
            var item = tab
            item.sidebarGroup = "Review"
            item.sidebarGroupItemOrder = tab.pinnedOrder
            return item
        }
        let joined = AgentSidebarTabOrganizationService.manualRanks(
            tabs: members + [outsider], moving: outsider.id, into: "Review", desired: [c.id, outsider.id, a.id]
        )
        XCTAssertEqual(joined, [c.id: 0, outsider.id: 2, a.id: 3])
    }

    func testMovingNameSortedHeadersUsesDisplayedNeighborsAndRetainsFilteredGroups() {
        let tabs = ["C", "Hidden", "B", "A"].enumerated().map { rank, name in
            ComposeTabState(name: name, sidebarGroup: name, sidebarGroupOrder: rank)
        }
        // Name shows A, B, C. Moving C up must land between A and B in Custom Order.
        let order = AgentSidebarTabOrganizationService.reorderedGroups(tabs: tabs, visibleOrder: ["A", "C", "B"])
        XCTAssertEqual(order, ["A", "Hidden", "C", "B"])
        XCTAssertNil(AgentSidebarTabOrganizationService.reorderedGroups(tabs: tabs, visibleOrder: ["C", "Gone"]))
        XCTAssertNil(AgentSidebarTabOrganizationService.reorderedGroups(tabs: tabs, visibleOrder: ["B", "B"]))
    }

    func testSidebarDropRejectsPlainTextOtherWindowsAndCancelledDrags() {
        let coordinator = AgentSidebarDragCoordinator()
        let workspaceID = UUID()
        let cancelled = coordinator.beginGroupDrag(name: "Work", workspaceID: workspaceID)
        XCTAssertFalse(coordinator.owns([NSItemProvider(object: "Work" as NSString)]))
        let next = coordinator.beginSessionDrag(tabID: UUID(), sessionID: UUID(), workspaceID: workspaceID, sourceSection: .pinned)
        XCTAssertFalse(coordinator.owns([cancelled]))
        XCTAssertFalse(coordinator.owns([next, cancelled]))
        XCTAssertTrue(coordinator.owns([next]))
        let other = AgentSidebarDragCoordinator()
        _ = other.beginGroupDrag(name: "Work", workspaceID: workspaceID)
        XCTAssertFalse(other.owns([next]))
        coordinator.clear()
        XCTAssertFalse(coordinator.owns([next]))
    }

    func testExplicitPinRanksPrecedeRecencyOrderedUnrankedPins() {
        let now = Date(timeIntervalSince1970: 1000)
        let legacyNew = tab("Build 10", modified: now, pinned: true)
        let legacyOld = tab("build 2", modified: now.addingTimeInterval(-100), pinned: true)
        let manualSecond = tab("Alpha", modified: now.addingTimeInterval(-200), pinned: true, order: 1)
        let manualFirst = tab("Zulu", modified: now.addingTimeInterval(-300), pinned: true, order: 0)
        let unpinned = tab("Unpinned", modified: now.addingTimeInterval(100), pinned: false)
        let tabs = [legacyNew, legacyOld, manualSecond, manualFirst, unpinned]
        let rows = AgentModeSidebarSessionBuilder(
            allTabs: tabs,
            rowTabs: tabs,
            sessions: [:],
            authoritativeSessionIDByTabID: Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0.activeAgentSessionID!) }),
            sessionIndex: [:],
            sessionListSortDates: [:],
            restoreBaseline: nil,
            mcpControlledTabIDs: []
        ).build()

        XCTAssertEqual(rows.map(\.title), [
            "Zulu", "Alpha", "Build 10", "build 2", "Unpinned"
        ])
    }

    func testPinOrderAndGroupItemOrderRoundTripAndLegacyTabDecodesWithoutOrder() throws {
        let original = ComposeTabState(
            name: "Pinned",
            lastModified: Date(timeIntervalSince1970: 100),
            isPinned: true,
            pinnedOrder: 3,
            sidebarGroup: "Work",
            sidebarGroupOrder: 1,
            sidebarGroupItemOrder: 2,
            activeAgentSessionID: UUID()
        )
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ComposeTabState.self, from: encoded)
        XCTAssertEqual(decoded.pinnedOrder, 3)
        XCTAssertEqual(decoded.sidebarGroupItemOrder, 2)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "pinnedOrder")
        legacy.removeValue(forKey: "sidebarGroupItemOrder")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let legacyDecoded = try JSONDecoder().decode(ComposeTabState.self, from: legacyData)
        XCTAssertNil(legacyDecoded.pinnedOrder)
        XCTAssertNil(legacyDecoded.sidebarGroupItemOrder)

        legacy["pinnedOrder"] = "future-format"
        legacy["sidebarGroupItemOrder"] = "future-format"
        let malformedData = try JSONSerialization.data(withJSONObject: legacy)
        let malformedDecoded = try JSONDecoder().decode(ComposeTabState.self, from: malformedData)
        XCTAssertNil(malformedDecoded.pinnedOrder)
        XCTAssertNil(malformedDecoded.sidebarGroupItemOrder)
    }

    private func tab(
        _ name: String,
        modified: Date,
        pinned: Bool,
        order: Int? = nil
    ) -> ComposeTabState {
        ComposeTabState(
            name: name,
            lastModified: modified,
            isPinned: pinned,
            pinnedOrder: order,
            activeAgentSessionID: UUID()
        )
    }
}

/// W1 characterized the pre-change frozen-map policy through these fixtures and real consumers: the
/// owner install jumped to raw persisted-array order (stage rows 2,3,4,1 → 1,2,3,4), batches relabelled
/// headings under the frozen order (stages 3, 4a, 6), index completion released before selected
/// hydration (1,3,4,2) and the final projection moved again (1,2,3,4); one uncovered bound row disabled
/// freezing entirely. The expectations below are the deliberately updated baseline contract (§5.4).
@MainActor
final class AgentSidebarRestoreCharacterizationTests: XCTestCase {
    private typealias Row = AgentModeViewModel.SidebarSession

    // D = 2026-09-29 12:00:00 UTC. All dates below are minutes relative to D.
    private let day = Date(timeIntervalSince1970: 1_790_683_200)
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        value.locale = Locale(identifier: "en_US_POSIX")
        return value
    }

    private var owner: AgentModeViewModel.SessionIndexOwner {
        AgentModeViewModel.SessionIndexOwner(workspaceID: id(900), activationEpoch: 1)
    }

    func testSevenRestoreStagesKeepBaselinePositionsAndHeadingsUntilRelease() {
        let tabs = baseTabs()
        let baseline = makeBaseline(tabs)
        let selected = entry(2, interaction: -7200)
        let parent = entry(1, interaction: 0)
        // T3 remains index-less throughout this base scenario.
        let full = [parent, selected]
        let stableGroups = "2:today:2;3:yesterday:3;4:previous:4;1:previous:1"
        let stableSections = "2:today:2;3:yesterday:3;4:previous:4,1"
        // Before owner installation the owner-validated inputs are empty (unchanged settled policy).
        assertProjection(
            "1 pre-owner",
            build(tabs),
            rows: "2/102/-/0/0/-/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: stableGroups,
            sections: stableSections
        )
        // The metadata-only baseline reproduces the pre-owner order: no raw-array jump at install.
        assertProjection(
            "2 installed owner empty index",
            build(tabs, baseline: baseline),
            rows: "2/102/-/0/0/-/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: stableGroups,
            sections: stableSections
        )
        // Non-positional metadata keeps arriving; placement and headings do not move.
        assertProjection(
            "3 prioritized selected T2",
            build(tabs, entries: [selected], baseline: baseline),
            rows: "2/102/-/0/-7200/-7200/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: stableGroups,
            sections: stableSections
        )
        assertProjection(
            "4a first full batch parent",
            build(tabs, entries: [selected, parent], baseline: baseline),
            rows: "2/102/-/0/-7200/-7200/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/0/0/-",
            groups: stableGroups,
            sections: stableSections
        )
        assertProjection(
            "4b subsequent full batch duplicate metadata",
            build(tabs, entries: full, baseline: baseline),
            rows: "2/102/-/0/-7200/-7200/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/0/0/-",
            groups: stableGroups,
            sections: stableSections
        )
        let live = hydratedSelectedSession()
        assertProjection(
            "6 selected hydration before index complete",
            build(tabs, entries: [selected], sessions: [id(2): live], baseline: baseline),
            rows: "2/102/-/0/-1440/-1440/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: stableGroups,
            sections: stableSections
        )
        // One release: both completion orders consume the same final authoritative inputs.
        assertProjection(
            "7 final newer selected transcript",
            build(tabs, entries: full, sessions: [id(2): live]),
            rows: "1/101/-/0/0/0/-;2/102/-/0/-1440/-1440/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-",
            groups: "1:today:1;2:yesterday:2;3:yesterday:3;4:previous:4",
            sections: "1:today:1;2:yesterday:2,3;4:previous:4"
        )
    }

    func testCapturedBucketsSurviveMidnightAndCalendarChangeDuringOneRestore() {
        let tabs = baseTabs()
        let rows = build(tabs, entries: [entry(1, interaction: 0)], baseline: makeBaseline(tabs))
        var shifted = calendar
        shifted.timeZone = TimeZone(secondsFromGMT: -6 * 3600)!
        for (now, calendar) in [(day.addingTimeInterval(86400), calendar), (day, shifted)] {
            let sections = AgentSidebarDateSectionBuilder.activeSections(for: rows, now: now, calendar: calendar)
            XCTAssertEqual(
                sections.map { "\(label($0.groups.first?.id)):\($0.bucket)" }.joined(separator: ";"),
                "2:today;3:yesterday;4:previous"
            )
        }
    }

    func testUncoveredRowFollowsCoveredPeersWithoutDisablingStability() {
        let tabs = baseTabs()
        // T3 is missing from the baseline; previously one missing bound row disabled freezing globally.
        let baseline = makeBaseline(tabs.filter { $0.id != id(3) })
        assertProjection(
            "missing T3 coverage",
            build(tabs, entries: [entry(2, interaction: -7200), entry(3, interaction: 0)], baseline: baseline),
            rows: "2/102/-/0/-7200/-7200/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-;3/103/-/0/0/0/-",
            groups: "2:today:2;4:previous:4;1:previous:1;3:yesterday:3",
            sections: "2:today:2;4:previous:4,1;3:yesterday:3"
        )
        // Admission appends without renumbering; a reappearing row keeps its reservation.
        var admitted = baseline
        XCTAssertTrue(admitted.admit([tab(3, modified: -1440), tab(2, modified: 0)]))
        XCTAssertFalse(admitted.admit([tab(3, modified: 0)]))
        XCTAssertEqual(admitted.entries[id(3)]?.ordinal, 3)
        XCTAssertEqual(admitted.entries[id(2)]?.ordinal, baseline.entries[id(2)]?.ordinal)
    }

    func testStashedTabRetainsCoverageWhenItBecomesActive() {
        let tabs = baseTabs()
        let stashed = StashedTab(id: id(500), tab: tab(5, modified: 0), stashedAt: date(-60))
        let all = tabs + [stashed.tab]
        let baseline = makeBaseline(all)
        assertProjection(
            "stashed not active",
            build(all, visible: tabs, baseline: baseline),
            rows: "2/102/-/0/0/-/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: "2:today:2;3:yesterday:3;4:previous:4;1:previous:1",
            sections: "2:today:2;3:yesterday:3;4:previous:4,1"
        )
        assertProjection(
            "stashed becomes active",
            build(all, entries: [entry(5, interaction: -7200)], baseline: baseline),
            rows: "2/102/-/0/0/-/-;5/105/-/0/-7200/-7200/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: "2:today:2;5:today:5;3:yesterday:3;4:previous:4;1:previous:1",
            sections: "2:today:2,5;3:yesterday:3;4:previous:4,1"
        )
    }

    func testManualPinsPreserveOrderAndUnrankedPinsFollowRecency() {
        let tabs = [
            tab(5, modified: -4320, pinned: true, order: 1),
            tab(6, modified: -7200, pinned: true, order: 0),
            tab(7, modified: -60, pinned: true),
            tab(8, modified: -1440, pinned: true),
            tab(9, modified: 0)
        ]
        let baseline = makeBaseline(tabs)
        let entries = [entry(7, interaction: -60), entry(8, interaction: 0)]
        for state in [baseline, nil] {
            assertProjection(
                state == nil ? "settled pins" : "restoring pins",
                build(tabs, entries: entries, baseline: state),
                rows: "6/106/-/0/-7200/-/-;5/105/-/0/-4320/-/-;8/108/-/0/0/0/-;7/107/-/0/-60/-60/-;9/109/-/0/0/-/-",
                groups: "6:pinned:6;5:pinned:5;8:pinned:8;7:pinned:7;9:today:9",
                sections: "6:pinned:6,5,8,7;9:today:9"
            )
        }
        var newPin = tab(10, modified: -7200, pinned: true)
        newPin.name = "Notes"
        let expanded = tabs + [newPin]
        XCTAssertEqual(
            build(expanded, baseline: baseline).map { label($0.id) },
            ["6", "5", "7", "8", "10", "9"], "Unranked pins sort by recency (7 at -60, 8 at -1440, 10 at -7200)"
        )
        XCTAssertEqual(
            build(expanded, entries: entries, baseline: baseline).map { label($0.id) },
            ["6", "5", "8", "7", "10", "9"], "Fresher index interaction moves 8 ahead of 7, while older 10 follows"
        )
    }

    func testPinnedRootsShareOneRecencySectionAboveDatedThreads() {
        var tabs = [
            tab(1, modified: 0, pinned: true), tab(2, modified: -4320, pinned: true),
            tab(3, modified: -60, pinned: true), tab(4, modified: -1440, pinned: true),
            tab(5, modified: 0, pinned: true), tab(6, modified: -10),
            tab(7, modified: -30), tab(8, modified: -4320), tab(9, modified: -2880, pinned: true)
        ]
        let names = ["Willow", "Harbor", "Violet", "river", "Apple", "Child", "Today row", "Old row", "Berry"]
        for index in tabs.indices {
            tabs[index].name = names[index]
        }
        let children = [
            entry(5, interaction: 0, parent: 101), entry(6, interaction: -10, parent: 102),
            entry(9, interaction: -2880, parent: 108)
        ]
        let rows = build(tabs, entries: children)
        let rendered = AgentSidebarDateSectionBuilder.renderedActiveRowsWithSections(
            for: rows, sortConfig: .default, collapsedSections: [], now: day, calendar: calendar
        )
        XCTAssertEqual(rendered.filter(\.showsHeader).map(\.headerTitle), ["Pinned", "Today", "Previous"])
        // Unranked pinned roots sort by newest thread activity: Willow (0), Harbor (child -10), Violet (-60), river (-1440)
        XCTAssertEqual(rendered.map(\.session.title), [
            "Willow", "Apple", "Harbor", "Child", "Violet", "river", "Today row", "Old row", "Berry"
        ])
        XCTAssertEqual(rendered.map(\.session.depth), [0, 1, 0, 1, 0, 0, 0, 0, 1])
        XCTAssertTrue(rendered.prefix(6).allSatisfy(\.suppressesInlinePinIndicator))
        XCTAssertTrue(rendered.dropFirst(6).allSatisfy { !$0.suppressesInlinePinIndicator })
    }

    func testParentChildArrivalPermutationsStayFlatUntilReleaseThenThread() {
        let tabs = [tab(1, modified: -4320), tab(3, modified: -1440)]
        let parent = entry(1, interaction: -4320)
        let child = entry(3, interaction: -1440, parent: 101)
        let baseline = makeBaseline(tabs)
        for entries in [[parent], [child], [parent, child], [child, parent]] {
            let rows = build(tabs, entries: entries, baseline: baseline)
            XCTAssertEqual(rows.map { label($0.id) }, ["3", "1"])
            XCTAssertEqual(rows.map(\.depth), [0, 0], "flat restore layout retains parent metadata only")
        }
        XCTAssertEqual(build(tabs, entries: [child], baseline: baseline).first?.parentSessionID, id(101))
        for entries in [[parent, child], [child, parent]] {
            assertProjection(
                "both metadata settled",
                build(tabs, entries: entries),
                rows: "1/101/-/0/-4320/-4320/-;3/103/101/1/-1440/-1440/-",
                groups: "1:yesterday:1,3",
                sections: "1:yesterday:1,3"
            )
        }
        let malformed = [tab(5, modified: 0), tab(6, modified: -1440), tab(7, modified: -2880)]
        let entries = [entry(5, interaction: 0, parent: 999), entry(6, interaction: -1440, parent: 107), entry(7, interaction: -2880, parent: 106)]
        assertProjection(
            "missing parent and cycle settled",
            build(malformed, entries: entries),
            rows: "5/105/999/0/0/0/-;6/106/107/0/-1440/-1440/-;7/107/106/0/-2880/-2880/-",
            groups: "5:today:5;6:yesterday:6;7:previous:7",
            sections: "5:today:5;6:yesterday:6;7:previous:7"
        )
        assertProjection(
            "cycle under baseline stays flat",
            build(malformed, entries: entries, baseline: makeBaseline(malformed)),
            rows: "5/105/999/0/0/0/-;6/106/107/0/-1440/-1440/-;7/107/106/0/-2880/-2880/-",
            groups: "5:today:5;6:yesterday:6;7:previous:7",
            sections: "5:today:5;6:yesterday:6;7:previous:7"
        )
    }

    func testCollapsePreferenceUsesRealFilteredRowsAndPreservesThreadDate() {
        let viewModel = makeViewModel()
        let tabs = [tab(1, modified: -4320), tab(3, modified: -1440)]
        let entries = [entry(1, interaction: -4320), entry(3, interaction: -1440, parent: 101)]
        let workspace = WorkspaceModel(id: id(900), dateModified: day, name: "W1", repoPaths: [], lastUsed: day, composeTabs: tabs)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot(Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }), owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let key = AgentSidebarThreadKey.session(id(101))
        viewModel.ui.sessionSidebar.setThreadCollapsed(true, for: key)
        let collapsed = viewModel.filteredSidebarSessions(for: tabs, currentTabID: nil, searchText: "")
        assertProjection(
            "collapsed filtered consumer",
            collapsed,
            rows: "1/101/-/0/-4320/-4320/-1440",
            groups: "1:yesterday:1",
            sections: "1:yesterday:1"
        )
        XCTAssertEqual(collapsed.map(\.hiddenThreadDescendantCount), [1])
        XCTAssertEqual(collapsed.map(\.isThreadCollapsed), [true])
        assertProjection(
            "selected descendant prevents collapse",
            viewModel.filteredSidebarSessions(for: tabs, currentTabID: id(3), searchText: ""),
            rows: "1/101/-/0/-4320/-4320/-1440;3/103/101/1/-1440/-1440/-1440",
            groups: "1:yesterday:1,3",
            sections: "1:yesterday:1,3"
        )
        viewModel.ui.sessionSidebar.setThreadCollapsed(false, for: key)
        assertProjection(
            "explicit expansion",
            viewModel.filteredSidebarSessions(for: tabs, currentTabID: nil, searchText: ""),
            rows: "1/101/-/0/-4320/-4320/-1440;3/103/101/1/-1440/-1440/-1440",
            groups: "1:yesterday:1,3",
            sections: "1:yesterday:1,3"
        )
    }

    func testFirstProjectionAppliesEffectiveDefaultCollapseBeforeSeedingTask() {
        let viewModel = makeViewModel()
        // T1 → T3 → T5: T3 is a nested thread parent, eligible for default collapse.
        let tabs = [tab(1, modified: -4320), tab(3, modified: -1440), tab(5, modified: -60)]
        let entries = [entry(1, interaction: -4320), entry(3, interaction: -1440, parent: 101), entry(5, interaction: -60, parent: 103)]
        let workspace = WorkspaceModel(id: id(900), dateModified: day, name: "W1", repoPaths: [], lastUsed: day, composeTabs: tabs)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot(Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }), owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let defaultKeys = viewModel.defaultCollapsedSidebarThreadKeys(for: tabs, searchText: "")
        XCTAssertEqual(defaultKeys, [.session(id(103))])
        let firstFrame = viewModel.filteredSidebarSessions(for: tabs, currentTabID: nil, searchText: "")
        XCTAssertEqual(firstFrame.map { label($0.id) }, ["1", "3"], "no expanded frame before the seeding task")
        XCTAssertEqual(firstFrame.map(\.isThreadCollapsed), [false, true])
        // The view's later seeding task only records the handled set; rows cannot move.
        viewModel.ui.sessionSidebar.seedDefaultCollapsedThreads(eligibleKeys: defaultKeys)
        XCTAssertEqual(viewModel.filteredSidebarSessions(for: tabs, currentTabID: nil, searchText: ""), firstFrame)
        viewModel.ui.sessionSidebar.setThreadCollapsed(false, for: .session(id(103)))
        XCTAssertEqual(
            viewModel.filteredSidebarSessions(for: tabs, currentTabID: nil, searchText: "").map { label($0.id) },
            ["1", "3", "5"],
            "explicit expansion remains respected"
        )
    }

    /// Serializers only: no sorting, date-bucket, threading, or collapse policy.
    /// Section UUIDs encode bucket/ordinal; snapshots label the first rendered thread group instead.
    private func assertProjection(
        _ stage: String,
        _ rows: [Row],
        rows expectedRows: String,
        groups expectedGroups: String,
        sections expectedSections: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let rowText = rows.map { row in
            [label(row.id), label(row.sessionID), label(row.parentSessionID), String(row.depth), minutes(row.activityDate), minutes(row.lastUserMessageAt), minutes(row.threadActivityDate)].joined(separator: "/")
        }.joined(separator: ";")
        let groups = AgentSidebarDateSectionBuilder.activeGroups(for: rows, now: day, calendar: calendar)
        let groupText = groups.map { "\(label($0.id)):\($0.bucket):\($0.rows.map { label($0.id) }.joined(separator: ","))" }.joined(separator: ";")
        let sections = AgentSidebarDateSectionBuilder.activeSections(for: rows, now: day, calendar: calendar)
        let sectionText = sections.map { "\(label($0.groups.first?.id)):\($0.bucket):\($0.groups.flatMap(\.rows).map { label($0.id) }.joined(separator: ","))" }.joined(separator: ";")
        print("SIDEBAR_RESTORE_STAGE | \(stage) | \(rowText) | \(groupText) | \(sectionText)")
        XCTAssertEqual(rowText, expectedRows, stage, file: file, line: line)
        XCTAssertEqual(groupText, expectedGroups, stage, file: file, line: line)
        XCTAssertEqual(sectionText, expectedSections, stage, file: file, line: line)
    }

    private func build(
        _ allTabs: [ComposeTabState],
        visible: [ComposeTabState]? = nil,
        entries: [AgentSessionIndexEntry] = [],
        sessions: [UUID: AgentModeViewModel.TabSession] = [:],
        baseline: AgentSidebarRestoreBaseline? = nil
    ) -> [Row] {
        AgentModeSidebarSessionBuilder(
            allTabs: allTabs,
            rowTabs: visible ?? allTabs,
            sessions: sessions,
            authoritativeSessionIDByTabID: Dictionary(uniqueKeysWithValues: allTabs.compactMap { tab in tab.activeAgentSessionID.map { (tab.id, $0) } }),
            sessionIndex: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }),
            sessionListSortDates: [:],
            restoreBaseline: baseline,
            mcpControlledTabIDs: []
        ).build()
    }

    /// Production capture seam: metadata-only order and buckets at D.
    private func makeBaseline(_ persistedTabs: [ComposeTabState]) -> AgentSidebarRestoreBaseline {
        AgentModeSidebarSessionBuilder.makeRestoreBaseline(for: persistedTabs, owner: owner, now: day, calendar: calendar)
    }

    private func baseTabs() -> [ComposeTabState] {
        [tab(1, modified: -4320), tab(2, modified: 0), tab(3, modified: -1440), tab(4, modified: -2880, bound: false)]
    }

    private func tab(_ number: Int, modified: Int, bound: Bool = true, pinned: Bool = false, order: Int? = nil) -> ComposeTabState {
        ComposeTabState(id: id(number), name: "T\(number)", lastModified: date(modified), isPinned: pinned, pinnedOrder: order, activeAgentSessionID: bound ? id(100 + number) : nil)
    }

    private func entry(_ number: Int, interaction: Int, parent: Int? = nil) -> AgentSessionIndexEntry {
        AgentSessionIndexEntry(
            id: id(100 + number), tabID: id(number), name: "T\(number)",
            lastUserMessageAt: date(interaction), savedAt: date(interaction), lastRunStateRaw: nil,
            itemCount: 1, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
            autoEditEnabled: false, parentSessionID: parent.map(id), hasUnknownConversationContent: false,
            isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
    }

    private func hydratedSelectedSession() -> AgentModeViewModel.TabSession {
        let session = AgentModeViewModel.TabSession(tabID: id(2))
        session.installPersistentSessionBinding(AgentPersistentSessionBindingIdentity(tabID: id(2), sessionID: id(102)))
        session.hasLoadedPersistedState = true
        session.lastActivityAt = date(-1440)
        // Deliberately leave the cached last-user date stale: the actual source
        // item interaction, not a fixture-computed sort date, must win.
        session.lastUserMessageAt = date(-7200)
        session.items = [AgentChatItem(id: id(1000), timestamp: date(-1440), kind: .user, text: "Selected restored interaction")]
        return session
    }

    private func makeViewModel() -> AgentModeViewModel {
        AgentModeViewModel(
            testWindowID: -1112,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("W1 must not start a provider") },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
    }

    private func date(_ minutes: Int) -> Date {
        day.addingTimeInterval(Double(minutes) * 60)
    }

    private func minutes(_ date: Date?) -> String {
        date.map { String(Int($0.timeIntervalSince(day) / 60)) } ?? "-"
    }

    private func label(_ id: UUID?) -> String {
        id.map { String(Int($0.uuidString.suffix(12))!) } ?? "-"
    }

    private func id(_ number: Int) -> UUID {
        UUID(uuidString: "00000000-0000-0000-0000-\(String(format: "%012d", number))")!
    }
}

private actor PinRaceGate {
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var opened = false
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func pauseOnce() async {
        if opened { return }
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            if opened {
                continuation.resume()
            } else {
                openWaiters.append(continuation)
            }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            if entered {
                continuation.resume()
            } else {
                enteredWaiters.append(continuation)
            }
        }
    }

    func open() {
        opened = true
        let waiters = openWaiters
        openWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

@MainActor
final class AgentSessionPinDuringInitTests: XCTestCase {
    private struct Harness {
        let host: AgentSessionRuntimeHost
        let session: AgentTabSession
        let links: AgentSessionLinkExecutionRuntime
        let provider: AgentSessionLinkCapturingACPProvider
        let authority: DomainWorkspaceAuthorityClient
        let workspaceID: UUID
        let tabID: UUID
        let fileURL: URL
        let files: WorkspaceFileContextStore
        let domain: MCPDomainRuntime
        let settingsLease: APISettingsRuntimeLease
        let activations: AgentWorkspaceSessionIndexStore
    }

    func testPinDuringFreshCreationPreservesPinAndCompletesBinding() async throws {
        let gate = PinRaceGate()
        let harness = try await makeHarness(
            boundCanonicalCarrier: false,
            commandWillExecute: { envelope in
                if case .replaceWorkingDocument = envelope.command {
                    await gate.pauseOnce()
                }
            }
        )
        let submission = try claimFreshSubmission(in: harness)
        defer { _ = harness.host.scope.submissions.release(submission) }

        let pending = Task {
            try await harness.host.prepareFreshCreation(submission: submission)
        }
        await gate.waitUntilEntered()
        let createdSessionID = try XCTUnwrap(harness.session.activeAgentSessionID)

        // Simulate PromptViewModel.setComposeTabsPinned -> workspace save landing while
        // prepareFreshCreation is between canonical snapshot capture and carrier write.
        try await mutateCanonicalWorkspace(in: harness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == harness.tabID }))
            workspace.composeTabs[index].isPinned = true
            workspace.composeTabs[index].pinnedOrder = 0
            workspace.composeTabs[index].lastModified = Date().addingTimeInterval(5)
            workspace.dateModified = Date().addingTimeInterval(5)
        }

        await gate.open()

        let prepared = try await pending.value
        XCTAssertTrue(prepared.command.isCurrent)
        XCTAssertEqual(prepared.command.writer.identity.sessionID, createdSessionID)
        XCTAssertTrue(prepared.stopFence.permitsStart(of: harness.session))
        XCTAssertTrue(harness.session.permitsBoundOperationAndSave)

        let latestSnapshot = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let snapshot = try XCTUnwrap(latestSnapshot)
        let persistedWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        let persistedTab = try XCTUnwrap(persistedWorkspace.composeTabs.first(where: { $0.id == harness.tabID }))
        XCTAssertEqual(persistedTab.activeAgentSessionID, createdSessionID)
        XCTAssertTrue(persistedTab.isPinned, "Fresh creation rebase must preserve the concurrent pin state")
        XCTAssertEqual(persistedTab.pinnedOrder, 0)
    }

    func testFirstSendDistinguishesWorkspaceRefusalsFromRebasableConflicts() {
        let diagnostic = "/private/workspace"
        func check(_ code: DomainCommandErrorCode, _ disposition: DomainCommandDisposition = .failed) throws {
            try FirstSendWorkspaceFailure.checkPublication(.init(
                operationID: UUID(), disposition: disposition,
                before: nil, after: nil, catalogRevision: 0, resultingDigest: nil,
                errorCode: code, diagnostic: diagnostic
            ))
        }

        let conflicts: [(DomainAuthorityHealth, DomainCommandErrorCode, FirstSendWorkspaceFailure)] = [
            (.externalConflict(reason: diagnostic), .workspaceExternalConflict, .externalConflict),
            (.degradedReadOnly(reason: diagnostic), .workspaceReadOnlyDegraded, .readOnly)
        ]
        for (health, code, refusal) in conflicts {
            XCTAssertThrowsError(try FirstSendWorkspaceFailure.checkHealth(health)) {
                XCTAssertEqual($0 as? FirstSendWorkspaceFailure, refusal)
            }
            XCTAssertThrowsError(try check(code, code == .workspaceExternalConflict ? .conflict : .readOnly)) {
                XCTAssertEqual($0 as? FirstSendWorkspaceFailure, refusal)
                XCTAssertFalse($0.localizedDescription.contains(diagnostic))
            }
        }
        XCTAssertThrowsError(try check(.lockTimedOut)) { XCTAssertEqual($0 as? FirstSendWorkspaceFailure, .busy) }
        XCTAssertThrowsError(try check(.runtimeReadOnlyDegraded, .readOnly)) { XCTAssertEqual($0 as? FirstSendWorkspaceFailure, .readOnly) }
        XCTAssertThrowsError(try check(.persistenceFailure)) { XCTAssertEqual($0 as? FirstSendWorkspaceFailure, .saveFailed) }
        XCTAssertNoThrow(try check(.stateConflict, .conflict))
        XCTAssertNoThrow(try check(.cancelled))
    }

    func testFirstSendReportsRecoveryRefusalWithoutPublishingOrBindingTheDraft() async throws {
        struct FullDisk: Error, CustomStringConvertible {
            var description: String {
                "temp_open_failed_28 /private/workspace"
            }
        }

        let harness = try await makeHarness(
            boundCanonicalCarrier: false,
            durableReplacementGuard: .init { replacement in
                if replacement.location == .workingDocument { throw FullDisk() }
            }
        )
        let original = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let model = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(original).document.documentBytes)
        var draft = try XCTUnwrap(model.composeTabs.first { $0.id == harness.tabID })
        draft.isForegroundAgentDraft = true
        // First create a dirty working copy. Publishing the draft would replace those bytes.
        try await mutateCanonicalWorkspace(in: harness) { workspace in
            workspace.composeTabs.removeAll { $0.id == harness.tabID }
        }
        let captured = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let before = try XCTUnwrap(captured)
        XCTAssertNotNil(before.revisions.dirtyRevision)
        harness.session.initializeUnboundConversation(isForegroundDraft: true)
        harness.host.scope.drafts.write(tabID: harness.tabID, text: "first message")
        let submission = try claimFreshSubmission(in: harness)
        defer { _ = harness.host.scope.submissions.release(submission) }
        harness.host.scope.submissions.captureSubmittedDraft(submission)
        XCTAssertEqual(harness.session.draftText, "")
        harness.host.scope.drafts.write(tabID: harness.tabID, text: "newer typing")

        do {
            _ = try await harness.host.prepareFreshCreation(submission: submission, draftCarrier: draft)
            XCTFail("A failed recovery backup must block publication")
        } catch let error as WorkspaceRecoveryBackupBlockedError {
            let message = try XCTUnwrap(error.errorDescription)
            XCTAssertTrue(message.contains("disk is full"))
            XCTAssertFalse(message.contains("/private/workspace"))
            XCTAssertFalse(message.contains("temp_open_failed"))
            submission.cancellation.restoreOwedDraftIfNeeded(message: message)
            XCTAssertEqual(harness.session.draftText, "first message\nnewer typing")
        }

        let after = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        XCTAssertEqual(after?.revisions, before.revisions)
        XCTAssertEqual(after?.document.documentBytes, before.document.documentBytes)
        XCTAssertNil(harness.session.activeAgentSessionID)
        XCTAssertNil(harness.session.persistentSessionBindingIdentity)
        XCTAssertTrue(harness.session.isUnsentForegroundComposer)
        XCTAssertTrue(harness.provider.promptedMessages.isEmpty)
    }

    func testForegroundFirstSendRebasesOntoAutosavedDraftAndPreservesOpaqueTabData() async throws {
        try await checkForegroundDraftRebase(removeAfterAutosave: false)
    }

    func testFirstSendCannotReinsertADraftThatWasPublishedThenRemovedDuringTheWrite() async throws {
        try await checkForegroundDraftRebase(removeAfterAutosave: true)
    }

    private func checkForegroundDraftRebase(removeAfterAutosave: Bool) async throws {
        let gate = PinRaceGate()
        let harness = try await makeHarness(
            boundCanonicalCarrier: false,
            commandWillExecute: { envelope in
                if case .replaceWorkingDocument = envelope.command {
                    await gate.pauseOnce()
                }
            }
        )
        let original = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let model = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(original).document.documentBytes)
        var draft = try XCTUnwrap(model.composeTabs.first { $0.id == harness.tabID })
        draft.isForegroundAgentDraft = true
        try await mutateCanonicalWorkspace(in: harness) { workspace in
            workspace.composeTabs.removeAll { $0.id == harness.tabID }
        }
        harness.session.initializeUnboundConversation(isForegroundDraft: true)
        let submission = try claimFreshSubmission(in: harness)
        defer { _ = harness.host.scope.submissions.release(submission) }
        let pending = Task {
            try await harness.host.prepareFreshCreation(submission: submission, draftCarrier: draft)
        }
        await gate.waitUntilEntered()
        let allocated = try XCTUnwrap(harness.session.activeAgentSessionID)

        // Autosave publishes the same foreground tab before the initial working write.
        // The latest canonical fields must win over the original presentation draft.
        let peer = DomainWorkspaceAuthorityClient(store: harness.domain.workspaceStore, windowID: harness.host.routeID + 1)
        let captured = await peer.canonicalWorkspaceSnapshot(harness.workspaceID)
        let snapshot = try XCTUnwrap(captured)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.document.documentBytes) as? [String: Any])
        var tabs = try XCTUnwrap(json["composeTabs"] as? [[String: Any]])
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        saved["promptText"] = "newer prompt"
        saved["future"] = ["keep": true]
        tabs.append(saved)
        json["composeTabs"] = tabs
        let document = try DomainWorkspaceDocument.decode(
            documentBytes: JSONSerialization.data(withJSONObject: json), fileURL: snapshot.document.fileURL
        )
        let autosave = try await peer.replaceWorkingFailClosed(document, expectedWorkspaceRevision: snapshot.revisions.workingRevision)
        XCTAssertEqual(autosave.disposition, .applied)
        if removeAfterAutosave {
            // The original bytes are current again, but the intervening removal must win.
            let removal = try await peer.replaceWorkingFailClosed(
                snapshot.document, expectedWorkspaceRevision: XCTUnwrap(autosave.after).workingRevision
            )
            await gate.open()
            XCTAssertEqual(removal.disposition, .applied)
            do {
                _ = try await pending.value
                XCTFail("An older send must not resurrect a removed draft")
            } catch AgentHostWorkspaceResources.Failure.contextUnavailable {}
            let latest = await peer.canonicalWorkspaceSnapshot(harness.workspaceID)
            XCTAssertEqual(latest?.revisions, removal.after)
            XCTAssertEqual(latest?.document.contentDigest, snapshot.document.contentDigest)
            XCTAssertNil(harness.session.activeAgentSessionID)
            return
        }
        await gate.open()
        let prepared = try await pending.value
        XCTAssertTrue(prepared.command.isCurrent)
        XCTAssertEqual(prepared.command.writer.identity.sessionID, allocated)
        let latest = await peer.canonicalWorkspaceSnapshot(harness.workspaceID)
        let result = try XCTUnwrap(latest)
        let updated = try XCTUnwrap(JSONSerialization.jsonObject(with: result.document.documentBytes) as? [String: Any])
        let actual = try XCTUnwrap(updated["composeTabs"] as? [[String: Any]])
        XCTAssertEqual(actual.count, tabs.count)
        let bound = try XCTUnwrap(actual.first { ($0["id"] as? String) == harness.tabID.uuidString })
        XCTAssertEqual(bound["activeAgentSessionID"] as? String, allocated.uuidString)
        XCTAssertNil(bound["isForegroundAgentDraft"])
        XCTAssertEqual(bound["promptText"] as? String, "newer prompt")
        XCTAssertEqual(bound["future"] as? [String: Bool], ["keep": true])
    }

    func testLocalDraftFirstSendKeepsTheLegacyWorkspacePrompt() async throws {
        let harness = try await makeHarness(boundCanonicalCarrier: false)
        let captured = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let snapshot = try XCTUnwrap(captured)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.document.documentBytes) as? [String: Any])
        raw.removeValue(forKey: "composeTabs")
        raw.removeValue(forKey: "activeComposeTabID")
        let selectedPrompt = UUID()
        raw["currentPromptText"] = "unsaved legacy prompt"
        raw["selectedMetaPromptIDs"] = [selectedPrompt.uuidString]
        raw["future"] = "keep"
        let legacy = try DomainWorkspaceDocument.decode(
            documentBytes: JSONSerialization.data(withJSONObject: raw), fileURL: snapshot.document.fileURL
        )
        let written = try await harness.authority.replaceWorkingFailClosed(legacy, expectedWorkspaceRevision: snapshot.revisions.workingRevision)
        XCTAssertEqual(written.disposition, .applied)
        var draft = ComposeTabState(id: harness.tabID, name: "T2", promptText: "new chat")
        draft.isForegroundAgentDraft = true
        harness.session.initializeUnboundConversation(isForegroundDraft: true)
        let submission = try claimFreshSubmission(in: harness)
        defer { _ = harness.host.scope.submissions.release(submission) }
        let prepared = try await harness.host.prepareFreshCreation(submission: submission, draftCarrier: draft)
        let latest = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let bytes = try XCTUnwrap(latest?.document.documentBytes)
        let updated = try JSONDecoder().decode(WorkspaceModel.self, from: bytes)
        XCTAssertEqual(updated.composeTabs.map(\.promptText), ["unsaved legacy prompt", "new chat"])
        XCTAssertEqual(updated.composeTabs.first?.selectedMetaPromptIDs, [selectedPrompt])
        XCTAssertEqual(updated.activeComposeTabID, updated.composeTabs.first?.id)
        XCTAssertNil(updated.composeTabs.first?.activeAgentSessionID)
        XCTAssertEqual(updated.composeTabs.last?.activeAgentSessionID, prepared.command.writer.identity.sessionID)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(result["future"] as? String, "keep")
    }

    func testPinDuringRunStartDoesNotAbortFirstMessage() async throws {
        let harness = try await makeHarness(boundCanonicalCarrier: true)
        let command = try harness.host.scope.admit(session: harness.session)
        let resources = try await harness.host.captureStartupResources(for: command)
        let gate = PinRaceGate()
        var validationCalls = 0
        resources.test_beforeValidation = {
            validationCalls += 1
            if validationCalls == 1 {
                await gate.pauseOnce()
            }
        }
        let environment = try harness.host.makeStartupEnvironment(resources: resources)
        let outcome = AgentRunStartOutcomeRecorder()

        let runTask = Task {
            _ = await harness.host.scope.startup.start(
                session: harness.session,
                initialMessage: "First message while pinning",
                startOutcome: outcome,
                claudeCoordinator: harness.host.claudeCoordinator,
                links: harness.links,
                environment: environment
            )
        }
        await gate.waitUntilEntered()

        let captured = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let canonical = try XCTUnwrap(captured)
        var overlay = try JSONDecoder().decode(WorkspaceModel.self, from: canonical.document.documentBytes)
        let overlayTab = try XCTUnwrap(overlay.composeTabs.firstIndex(where: { $0.id == harness.tabID }))
        overlay.composeTabs[overlayTab].promptText = "Transient read overlay prompt"
        let overlayDocument = try DomainWorkspaceDocument.decode(
            documentBytes: JSONEncoder().encode(overlay), fileURL: canonical.document.fileURL
        )
        let registration = await harness.authority.store.registerReadDocument(overlayDocument)
        XCTAssertGreaterThan(registration.executionRevision, canonical.executionRevision)

        // Pin the initializing tab while RunStart awaits validation after a transient read registration.
        try await mutateCanonicalWorkspace(in: harness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == harness.tabID }))
            workspace.composeTabs[index].isPinned = true
            workspace.composeTabs[index].pinnedOrder = 0
            workspace.composeTabs[index].sidebarGroup = "Active"
            workspace.composeTabs[index].sidebarGroupOrder = 0
            workspace.composeTabs[index].sidebarGroupItemOrder = 3
            workspace.dateModified = Date().addingTimeInterval(5)
        }

        let pinned = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        XCTAssertEqual(pinned?.executionRevision, canonical.executionRevision)
        for rank: Int? in [0, nil] {
            try await mutateCanonicalWorkspace(in: harness) { workspace in
                let index = try XCTUnwrap(workspace.composeTabs.firstIndex { $0.id == harness.tabID })
                workspace.composeTabs[index].sidebarGroupItemOrder = rank
            }
            let reordered = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
            XCTAssertEqual(reordered?.executionRevision, canonical.executionRevision)
        }
        let routed = await harness.authority.store.workspaceSnapshot(harness.workspaceID)
        XCTAssertGreaterThanOrEqual(routed?.executionRevision ?? 0, registration.executionRevision)

        await gate.open()
        await runTask.value
        XCTAssertTrue(outcome.outcome.didStart, "Pinning during run start must not cancel or abort the first message")
        try await routeScriptedHostProvider(harness.session)
        await harness.session.agentTask?.value

        XCTAssertEqual(harness.provider.promptedMessages.count, 1)
        XCTAssertTrue(harness.provider.promptedMessages.first?.userMessage.contains("First message while pinning") == true)
    }

    func testProviderLaunchSharesOnlyTheExactStartupValidation() async throws {
        let harness = try await makeHarness(boundCanonicalCarrier: true)
        let command = try harness.host.scope.admit(session: harness.session)
        let resources = try await harness.host.captureStartupResources(for: command)
        let borrowedSource = try await resources.inputWorkspace(for: harness.session)
        let borrowed = try XCTUnwrap(borrowedSource)
        var startupChecks = 0
        resources.test_beforeValidation = { startupChecks += 1 }
        var independentChecks = 0
        var independentAllowsDispatch = true
        let independent = AgentSessionProviderInputRuntime.WorkspaceSource(
            store: harness.files, lookupSource: nil,
            validation: .captured(isCurrent: { true }, validate: {
                independentChecks += 1
                return independentAllowsDispatch
            })
        )

        let launch = try await resources.captureProviderLaunchInput(for: command, inputSources: [borrowed, borrowed, independent])
        XCTAssertEqual(startupChecks, 1)
        XCTAssertEqual(independentChecks, 1)

        let validated = await launch.validate(for: harness.session)
        XCTAssertTrue(validated)
        XCTAssertEqual(startupChecks, 2)
        XCTAssertEqual(independentChecks, 2)

        independentAllowsDispatch = false
        let rejected = await launch.validate(for: harness.session)
        XCTAssertFalse(rejected)
    }

    func testRealConflictDuringFreshCreationAndRunStartStillFailsClosed() async throws {
        // 1. Fresh creation fails closed when execution-relevant tab content changes concurrently.
        let creationGate = PinRaceGate()
        let creationHarness = try await makeHarness(
            boundCanonicalCarrier: false,
            commandWillExecute: { envelope in
                if case .replaceWorkingDocument = envelope.command {
                    await creationGate.pauseOnce()
                }
            }
        )
        let submission = try claimFreshSubmission(in: creationHarness)
        defer { _ = creationHarness.host.scope.submissions.release(submission) }

        let pendingCreation = Task {
            try await creationHarness.host.prepareFreshCreation(submission: submission)
        }
        await creationGate.waitUntilEntered()

        try await mutateCanonicalWorkspace(in: creationHarness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == creationHarness.tabID }))
            workspace.composeTabs[index].promptText = "Conflicting prompt edit"
        }

        await creationGate.open()
        do {
            _ = try await pendingCreation.value
            XCTFail("Real content conflict during fresh creation must still fail closed")
        } catch AgentHostWorkspaceResources.Failure.contextUnavailable {}

        // 2. Run start fails closed when execution-relevant tab content changes concurrently.
        let runHarness = try await makeHarness(boundCanonicalCarrier: true)
        let command = try runHarness.host.scope.admit(session: runHarness.session)
        let resources = try await runHarness.host.captureStartupResources(for: command)
        let runGate = PinRaceGate()
        var validations = 0
        resources.test_beforeValidation = {
            validations += 1
            if validations == 1 {
                await runGate.pauseOnce()
            }
        }
        let environment = try runHarness.host.makeStartupEnvironment(resources: resources)
        let outcome = AgentRunStartOutcomeRecorder()

        let pendingRun = Task {
            _ = await runHarness.host.scope.startup.start(
                session: runHarness.session,
                initialMessage: "Should abort on prompt conflict",
                startOutcome: outcome,
                claudeCoordinator: runHarness.host.claudeCoordinator,
                links: runHarness.links,
                environment: environment
            )
        }
        await runGate.waitUntilEntered()

        try await mutateCanonicalWorkspace(in: runHarness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == runHarness.tabID }))
            workspace.composeTabs[index].promptText = "Changed prompt during start"
        }

        await runGate.open()
        await pendingRun.value

        XCTAssertFalse(outcome.outcome.didStart)
        XCTAssertTrue(runHarness.provider.promptedMessages.isEmpty)
    }

    func testChangeThenRevertWithoutIntermediateValidationInvalidatesLeaseAndFreshCreation() async throws {
        // 1. Run start lease must stay permanently invalidated across an A -> B -> A' change-then-revert
        //    even when validate() is never called while B is active.
        let runHarness = try await makeHarness(boundCanonicalCarrier: true)
        let command = try runHarness.host.scope.admit(session: runHarness.session)
        let resources = try await runHarness.host.captureStartupResources(for: command)
        let rawOriginalSnapshot = await runHarness.authority.canonicalWorkspaceSnapshot(runHarness.workspaceID)
        let originalSnapshot = try XCTUnwrap(rawOriginalSnapshot)
        let originalWorkspace = try JSONDecoder().decode(
            WorkspaceModel.self,
            from: originalSnapshot.document.documentBytes
        )
        let runGate = PinRaceGate()
        var validations = 0
        resources.test_beforeValidation = {
            validations += 1
            if validations == 1 {
                await runGate.pauseOnce()
            }
        }
        let environment = try runHarness.host.makeStartupEnvironment(resources: resources)
        let outcome = AgentRunStartOutcomeRecorder()

        let pendingRun = Task {
            _ = await runHarness.host.scope.startup.start(
                session: runHarness.session,
                initialMessage: "Should abort after ABA change-then-revert",
                startOutcome: outcome,
                claudeCoordinator: runHarness.host.claudeCoordinator,
                links: runHarness.links,
                environment: environment
            )
        }
        await runGate.waitUntilEntered()

        // Mutate A -> B (execution-relevant prompt change) and immediately revert B -> A'
        // with matching bytes, with zero intermediate validate() calls.
        try await mutateCanonicalWorkspace(in: runHarness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == runHarness.tabID }))
            workspace.composeTabs[index].promptText = "Transient real edit"
        }
        try await mutateCanonicalWorkspace(in: runHarness) { workspace in
            workspace = originalWorkspace
        }

        // A send returning from provider proof cannot suspend again before
        // handoff. It must see the revoked lineage even before validate resumes.
        XCTAssertFalse(resources.isCurrent)
        await runGate.open()
        await pendingRun.value

        XCTAssertFalse(outcome.outcome.didStart, "An A -> B -> A' revert must permanently invalidate an in-flight run start")
        XCTAssertTrue(runHarness.provider.promptedMessages.isEmpty)
        let stillValid = await resources.validate()
        XCTAssertFalse(stillValid, "A stale lease cannot become current again through matching bytes")

        try await checkCreationRejectsRevertedEdit(foreground: false)
    }

    func testForegroundCarrierRejectsRevertedEditDuringFirstSend() async throws {
        try await checkCreationRejectsRevertedEdit(foreground: true)
    }

    private func checkCreationRejectsRevertedEdit(foreground: Bool) async throws {
        let creationGate = PinRaceGate()
        let creationHarness = try await makeHarness(
            boundCanonicalCarrier: false,
            commandWillExecute: { envelope in
                if case .replaceWorkingDocument = envelope.command {
                    await creationGate.pauseOnce()
                }
            }
        )
        let rawCreationOriginalSnapshot = await creationHarness.authority.canonicalWorkspaceSnapshot(creationHarness.workspaceID)
        let creationOriginalSnapshot = try XCTUnwrap(rawCreationOriginalSnapshot)
        let creationOriginalWorkspace = try JSONDecoder().decode(
            WorkspaceModel.self,
            from: creationOriginalSnapshot.document.documentBytes
        )
        var draft = try XCTUnwrap(creationOriginalWorkspace.composeTabs.first { $0.id == creationHarness.tabID })
        if foreground {
            draft.isForegroundAgentDraft = true
            creationHarness.session.initializeUnboundConversation(isForegroundDraft: true)
        }
        let submission = try claimFreshSubmission(in: creationHarness)
        defer { _ = creationHarness.host.scope.submissions.release(submission) }

        let pendingCreation = Task {
            try await creationHarness.host.prepareFreshCreation(submission: submission, draftCarrier: foreground ? draft : nil)
        }
        await creationGate.waitUntilEntered()

        try await mutateCanonicalWorkspace(in: creationHarness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == creationHarness.tabID }))
            workspace.composeTabs[index].promptText = "Transient real edit"
        }
        try await mutateCanonicalWorkspace(in: creationHarness) { workspace in
            workspace = creationOriginalWorkspace
        }

        await creationGate.open()
        do {
            _ = try await pendingCreation.value
            XCTFail("Fresh creation must fail closed across an A -> B -> A' change-then-revert")
        } catch AgentHostWorkspaceResources.Failure.contextUnavailable {}
    }

    func testUnrelatedTabCreationAndEditsDuringFreshCreationAndRunStartSucceed() async throws {
        // 1. Fresh creation for tab A succeeds when an unrelated tab B is created, bound to an
        //    agent session, and edited concurrently in the same workspace.
        let creationGate = PinRaceGate()
        let creationHarness = try await makeHarness(
            boundCanonicalCarrier: false,
            commandWillExecute: { envelope in
                if case .replaceWorkingDocument = envelope.command {
                    await creationGate.pauseOnce()
                }
            }
        )
        let submission = try claimFreshSubmission(in: creationHarness)
        defer { _ = creationHarness.host.scope.submissions.release(submission) }

        let pendingCreation = Task {
            try await creationHarness.host.prepareFreshCreation(submission: submission)
        }
        await creationGate.waitUntilEntered()

        try await mutateCanonicalWorkspace(in: creationHarness) { workspace in
            var sibling = ComposeTabState(name: "Concurrent Agent Tab")
            sibling.activeAgentSessionID = UUID()
            sibling.promptText = "Unrelated sibling prompt"
            workspace.composeTabs.append(sibling)
            workspace.dateModified = Date().addingTimeInterval(3)
        }

        await creationGate.open()
        let (createdCommand, _) = try await pendingCreation.value
        XCTAssertEqual(createdCommand.writer.session.tabID, creationHarness.tabID)
        XCTAssertNotNil(creationHarness.session.activeAgentSessionID)

        // 2. Run start for tab A (e.g. during slow Antigravity ACP bootstrap) succeeds when
        //    unrelated tabs are added, bound, edited, or removed in the same workspace.
        let runHarness = try await makeHarness(boundCanonicalCarrier: true)
        let command = try runHarness.host.scope.admit(session: runHarness.session)
        let resources = try await runHarness.host.captureStartupResources(for: command)
        let runGate = PinRaceGate()
        var validations = 0
        resources.test_beforeValidation = {
            validations += 1
            if validations == 1 {
                await runGate.pauseOnce()
            }
        }
        let environment = try runHarness.host.makeStartupEnvironment(resources: resources)
        let outcome = AgentRunStartOutcomeRecorder()

        let pendingRun = Task {
            _ = await runHarness.host.scope.startup.start(
                session: runHarness.session,
                initialMessage: "First message during concurrent sibling activity",
                startOutcome: outcome,
                claudeCoordinator: runHarness.host.claudeCoordinator,
                links: runHarness.links,
                environment: environment
            )
        }
        await runGate.waitUntilEntered()

        let siblingTabID = UUID()
        try await mutateCanonicalWorkspace(in: runHarness) { workspace in
            var sibling = ComposeTabState(id: siblingTabID, name: "Delegated Child")
            sibling.activeAgentSessionID = UUID()
            sibling.promptText = "Delegated prompt"
            workspace.composeTabs.append(sibling)
        }
        try await mutateCanonicalWorkspace(in: runHarness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == siblingTabID }))
            workspace.composeTabs[index].promptText = "Updated sibling prompt"
        }

        await runGate.open()
        await pendingRun.value
        XCTAssertTrue(
            outcome.outcome.didStart,
            "Unrelated tab creation/edits in the same workspace must not abort an in-flight run start"
        )
        try await routeScriptedHostProvider(runHarness.session)
        await runHarness.session.agentTask?.value

        XCTAssertEqual(runHarness.provider.promptedMessages.count, 1)
        XCTAssertTrue(
            runHarness.provider.promptedMessages.first?.userMessage.contains("First message during concurrent sibling activity") == true
        )
    }

    // MARK: - Helpers

    private func routeScriptedHostProvider(_ session: AgentTabSession) async throws {
        let runID = try XCTUnwrap(session.runID)
        let controller = try XCTUnwrap(session.acpController)
        let controllerHost = await controller.hostForRoutingHandoff(expectedRunID: runID)
        let appHost = try XCTUnwrap(controllerHost as? ACPAgentSessionAppHost)
        var captured: MCPRunRoutingCleanupReceipt?
        try await AsyncTestWait.waitUntil("original ACP controller routing receipt") {
            captured = appHost.test_originatingRoutingCleanupReceipt()
            return captured != nil
        }
        let receipt = try XCTUnwrap(captured)
        XCTAssertEqual(receipt.runID, runID)
        XCTAssertFalse(receipt.isConsumed)
        let generation = try XCTUnwrap(receipt.routingWaitGeneration)
        await MCPRoutingWaiter.notifyRouted(runID: runID, generation: generation)
    }

    private func claimFreshSubmission(in harness: Harness) throws -> AgentSessionComposerSubmitClaim {
        let session = harness.session
        session.installPersistentSessionBinding(nil)
        if let runID = session.runID {
            session.clearRunID(ifCurrent: runID)
        }
        let target = AgentComposerSubmitTarget(
            tabID: session.tabID,
            route: .createAgentSessionFromSourceTab,
            expectedSourceTabSessionIdentity: ObjectIdentifier(session),
            expectedSourceAgentSessionID: nil,
            expectedPersistentBindingIdentity: nil,
            expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
            expectedRunState: .idle,
            expectedRunID: nil,
            expectedRunAttemptID: nil,
            expectedSubmissionToken: session.composerSubmissionToken,
            expectedInitialStartLocation: .local
        )
        guard case let .claimed(submission) = harness.host.scope.submissions.claim(
            .init(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "first message"),
            publishesPresentation: false
        ) else {
            throw NSError(domain: "AgentSessionPinDuringInitTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Expected local fresh-creation claim"
            ])
        }
        return submission
    }

    private func mutateCanonicalWorkspace(
        in harness: Harness,
        mutate: (inout WorkspaceModel) throws -> Void
    ) async throws {
        // Use an independent authority client so we don't trigger the host client's test gate.
        let writer = DomainWorkspaceAuthorityClient(store: harness.domain.workspaceStore, windowID: harness.host.routeID + 1)
        let current = await writer.canonicalWorkspaceSnapshot(harness.workspaceID)
        let snapshot = try XCTUnwrap(current)
        var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        try mutate(&workspace)
        let result = try await writer.replaceWorkingFailClosed(
            workspace,
            fileURL: snapshot.document.fileURL,
            expectedWorkspaceRevision: snapshot.revisions.workingRevision
        )
        XCTAssertTrue(
            result.disposition == .applied || result.disposition == .unchanged || result.disposition == .deduplicated,
            "Expected concurrent workspace mutation to apply, got \(result.disposition) (\(String(describing: result.errorCode)))"
        )
    }

    private func makeHarness(
        boundCanonicalCarrier: Bool,
        durableReplacementGuard: DomainDurableReplacementGuard? = nil,
        commandWillExecute: (@Sendable (DomainWorkspaceCommandEnvelope) async -> Void)? = nil
    ) async throws -> Harness {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PinDuringInit-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let domain = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: "pin-init-\(UUID())",
            storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil,
            durableReplacementGuard: durableReplacementGuard
        ))
        try await domain.start()
        addTeardownBlock {
            _ = await domain.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }

        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .openCode,
            commandPath: script.path,
            environment: [:]
        )
        let routeIdentity = MCPRouteIdentityAllocator.allocateHost()
        let route = MCPHostRouteResources(identity: routeIdentity, coordinator: nil)
        let policy: AgentRunExecutionContracts.ConnectionPolicyInstaller = { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
            if let runID {
                await MCPRoutingWaiter.notifyRouted(runID: runID)
            }
        }
        let codex = CodexAgentModeCoordinator(
            windowID: route.identity.routeID,
            runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
            codexControllerFactory: { _, _, _, _, _, _, _, _, _ in preconditionFailure("ACP must not construct Codex") },
            connectionPolicyInstaller: policy,
            shouldManageCodexTooling: false,
            codexHookApprovalSettings: GlobalSettingsStore.shared
        )
        let host = AgentSessionRuntimeHost(
            route: route,
            codexCoordinator: codex,
            claudeCoordinator: .init(windowID: route.identity.routeID, workspacePathProvider: { _ in directory.path }),
            providerResources: .init(
                headless: { _, _ in preconditionFailure("ACP must not construct headless provider") },
                acp: { _, _ in provider },
                controller: {
                    try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true)
                }
            ),
            runRoutingCleaner: { _, _, _ in },
            runToolCanceller: { _, _ in 0 }
        )

        var workspace = WorkspaceModel(
            name: "Pin during init",
            repoPaths: [],
            customStoragePath: directory.appendingPathComponent("saved")
        )
        let sessionID = UUID()
        var tab = ComposeTabState()
        tab.activeAgentSessionID = boundCanonicalCarrier ? sessionID : nil
        tab.promptText = "Initial prompt"
        let unrelated = ComposeTabState()
        workspace.composeTabs = [unrelated, tab]
        let fileURL = try CanonicalSavedWorkspaceFixture.documentURL(for: workspace)

        var authority = DomainWorkspaceAuthorityClient(store: domain.workspaceStore, windowID: host.routeID)
        let created = try await authority.create(workspace, fileURL: fileURL)
        XCTAssertTrue(created.disposition == .applied || created.disposition == .unchanged || created.disposition == .deduplicated)

        let files = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let keys = KeyManager()
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys,
            loadStoredDataOnInit: false
        )
        settings.isOpenCodeConnected = true
        let settingsLease = try XCTUnwrap(APISettingsRuntimeLease.acquire(from: settings))
        addTeardownBlock {
            await MainActor.run { settingsLease.release() }
        }

        let activations = AgentWorkspaceSessionIndexStore()
        activations.receiveWorkspaceSwitchNotification(workspace)
        authority.commandWillExecuteForTesting = commandWillExecute
        let activation = try AgentSessionHostWorkspaceActivation(
            windowID: host.routeID,
            authority: authority,
            activations: activations,
            resources: .init(files: files, contexts: domain.contextStore),
            settings: settingsLease
        )
        try await host.installWorkspaceActivation(
            activation,
            attachmentWorkspaceDirectory: directory,
            suppressesAttachmentPersistence: false
        )
        _ = try await activation.prepareVisibleWorkspace(fileSystemSettings: GlobalSettingsStore.shared.fileSystemSettingsSnapshot())

        let links = try host.installCanonicalLinkExecution(
            skillCatalog: AgentSkillCatalog(),
            perfRecorder: NoopAgentModePerfRecorder(),
            diagnostics: NoopAgentSessionLinkCatalogEventSink()
        )

        let session = AgentTabSession(tabID: tab.id)
        if boundCanonicalCarrier {
            session.installPersistentSessionBinding(.init(tabID: tab.id, sessionID: sessionID, workspaceID: workspace.id))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.hasLoadedPersistedState = true
        }
        session.selectedAgent = .openCode
        session.oversight.autoWakeOnUpdates = false
        session.oversight.routineWakeIntervalEnabled = false
        host.scope.replaceSessions([session.tabID: session])

        host.scope.persistence.composition = AgentSessionStorageInputs(
            workspaceID: workspace.id,
            workspaceWithID: { $0 == workspace.id ? workspace : nil },
            displayName: { _ in "Pin during init" },
            isSuppressed: { false },
            attachmentWorkspaceDirectory: { directory }
        ).persistenceComposition(
            scope: host.scope,
            canonicalStorage: .init(workspaceID: workspace.id, contexts: domain.contextStore)
        )
        _ = host.scope.interactions(routeID: host.routeID, approvalStore: ApplyEditsApprovalStore())
        let execution = host.makeExecution(
            dependencies: .init(
                windowID: host.routeID,
                connectionPolicyInstaller: policy,
                expectedPIDPolicyArmer: { _ in true },
                mcpServerEnabler: { true },
                codexCoordinator: codex,
                claudeCoordinator: host.claudeCoordinator,
                shouldManageCodexTooling: false,
                providerRuntimePermissionResolver: { [binding = host.providerBindingService] in
                    binding.runtimePermission(for: $0, profile: $1)
                },
                bindPendingOracleReviewContext: { _, _ in },
                cancelMCPToolsForRun: { _, _ in },
                awaitNoActiveMCPTools: { _ in },
                activeAgentRunWaitQuery: { _ in false },
                childAgentRunWaitDrainTimeoutSeconds: 0.01
            ),
            inputEnvironmentForSession: { _ in host.canonicalInputEnvironment(for: session) },
            sessionTitle: { _ in "Pin during init" },
            prepareLaunch: { nil },
            perfRecorder: NoopAgentModePerfRecorder()
        )
        host.scope.installExecution(execution)

        addTeardownBlock { @MainActor in
            await session.agentTask?.value
            await session.acpController?.shutdown()
            await host.scope.persistence.flushSave(for: session.tabID)
            await host.workspaceActivation?.release()
            await route.close()
        }

        return Harness(
            host: host,
            session: session,
            links: links,
            provider: provider,
            authority: authority,
            workspaceID: workspace.id,
            tabID: tab.id,
            fileURL: fileURL,
            files: files,
            domain: domain,
            settingsLease: settingsLease,
            activations: activations
        )
    }
}

#if DEBUG
    final class AgentHostExecutionLineageTests: XCTestCase {
        override func setUp() {
            super.setUp()
            DomainContextCacheDiagnosticsForTesting.reset()
        }

        override func tearDown() {
            DomainContextCacheDiagnosticsForTesting.reset()
            super.tearDown()
        }

        func testExecutionLineageAvoidsContextPayloadExtractionAndFailsClosed() throws {
            let workspaceID = UUID()
            let tabIDs = [UUID(), UUID(), UUID()]
            let fileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("lineage-\(workspaceID).json")

            func makeDocument(color: String?, prompt0: String) throws -> DomainWorkspaceDocument {
                let tabs: [[String: Any]] = tabIDs.enumerated().map { index, id in
                    [
                        "id": id.uuidString,
                        "name": "Tab \(index)",
                        "promptText": index == 0 ? prompt0 : "unchanged-\(index)"
                    ]
                }
                var payload: [String: Any] = [
                    "id": workspaceID.uuidString,
                    "name": "Lineage Workspace",
                    "repoPaths": ["/Users/dev/repo"],
                    "composeTabs": tabs
                ]
                if let color { payload["color"] = color }
                let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                return try DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: fileURL)
            }

            func makeSnapshot(
                document: DomainWorkspaceDocument,
                workingRevision: UInt64,
                executionRevision: UInt64,
                workspaceHealth: DomainAuthorityHealth = .writable,
                removedContextIndex: Int? = nil
            ) -> DomainWorkspaceSnapshot {
                let revisions = DomainRevisionState(workingRevision: workingRevision, savedRevision: 1, dirtyRevision: nil)
                let contexts = document.metadata.contexts.enumerated().map { index, metadata in
                    DomainContextSnapshot(
                        metadata: metadata,
                        revisions: revisions,
                        executionRevision: executionRevision,
                        health: removedContextIndex == index ? .removed : workspaceHealth
                    )
                }
                return DomainWorkspaceSnapshot(
                    document: document,
                    revisions: revisions,
                    executionRevision: executionRevision,
                    health: workspaceHealth,
                    contexts: contexts
                )
            }

            let baseDoc1 = try makeDocument(color: "blue", prompt0: "prompt-v1")
            let baseDoc2 = try makeDocument(color: "blue", prompt0: "prompt-v1")
            let presentationDoc = try makeDocument(color: "green", prompt0: "prompt-v1")
            let editedDoc = try makeDocument(color: "blue", prompt0: "prompt-v2")

            let baseline = makeSnapshot(document: baseDoc1, workingRevision: 2, executionRevision: 2)
            let identicalCopy = makeSnapshot(document: baseDoc2, workingRevision: 2, executionRevision: 2)
            let presentationOnly = makeSnapshot(document: presentationDoc, workingRevision: 3, executionRevision: 2)
            let revertedAfterEdit = makeSnapshot(document: baseDoc2, workingRevision: 4, executionRevision: 3)
            let regressedRevision = makeSnapshot(document: baseDoc2, workingRevision: 1, executionRevision: 2)
            let changedContentSameExecRev = makeSnapshot(document: editedDoc, workingRevision: 3, executionRevision: 2)
            let removedWorkspace = makeSnapshot(
                document: baseDoc1, workingRevision: 2, executionRevision: 2, workspaceHealth: .removed
            )
            let removedContext = makeSnapshot(
                document: baseDoc1, workingRevision: 2, executionRevision: 2, removedContextIndex: 1
            )

            // 1. Identical independently decoded snapshots stay in lineage without extracting context payloads.
            XCTAssertTrue(identicalCopy.isInSameExecutionLineage(as: baseline))
            XCTAssertTrue(identicalCopy.isInSameContextExecutionLineage(as: baseline, contextID: tabIDs[0]))
            // 2. Presentation-only edits (color change) stay in lineage without extracting context payloads.
            XCTAssertTrue(presentationOnly.isInSameExecutionLineage(as: baseline))
            XCTAssertTrue(presentationOnly.isInSameContextExecutionLineage(as: baseline, contextID: tabIDs[0]))
            let stats = DomainContextCacheDiagnosticsForTesting.stats()
            XCTAssertEqual(stats.payloadExtractions, 0)
            XCTAssertEqual(stats.digestTableExtractions, 0)

            // 3. Removed workspace or removed context MUST fail closed even when compared to itself.
            XCTAssertFalse(removedWorkspace.isInSameExecutionLineage(as: removedWorkspace))
            XCTAssertFalse(removedContext.isInSameExecutionLineage(as: removedContext))
            XCTAssertFalse(removedContext.isInSameContextExecutionLineage(as: removedContext, contextID: tabIDs[1]))
            XCTAssertTrue(removedContext.isInSameContextExecutionLineage(as: baseline, contextID: tabIDs[0]))

            // 4. Edit-then-revert (same bytes, advanced executionRevision) MUST fail closed.
            XCTAssertFalse(revertedAfterEdit.isInSameExecutionLineage(as: baseline))
            XCTAssertFalse(revertedAfterEdit.isInSameContextExecutionLineage(as: baseline, contextID: tabIDs[0]))

            // 5. Regressed workingRevision or changed execution content MUST fail closed.
            XCTAssertFalse(regressedRevision.isInSameExecutionLineage(as: baseline))
            XCTAssertFalse(changedContentSameExecRev.isInSameExecutionLineage(as: baseline))
            XCTAssertFalse(changedContentSameExecRev.isInSameContextExecutionLineage(as: baseline, contextID: tabIDs[0]))
            // Unrelated tabIDs[1] stays in context execution lineage even when tabIDs[0]'s prompt changed.
            XCTAssertTrue(changedContentSameExecRev.isInSameContextExecutionLineage(as: baseline, contextID: tabIDs[1]))
        }
    }
#endif
