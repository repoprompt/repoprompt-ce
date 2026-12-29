import Combine
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import XCTest

@MainActor
final class AgentWorkspaceSessionIndexStoreNotificationCoalescingTests: XCTestCase {
    func testCensusPublishesIndexAndReadinessChangesWithoutReplayingOrForwardingSortDates() {
        let fixture = makeInstalledStore()
        defer { withExtendedLifetime(fixture.delegate) {} }
        let store = fixture.store
        let workspace = AgentSessionWorkspaceDescriptor(fixture.workspace)
        let child = entry(id(111), tabID: id(11))
        var snapshots: [(present: Bool, ready: Bool)] = []
        let subscription = store.censusIndexChanges.sink {
            let snapshot = store.censusIndex(for: workspace)
            snapshots.append((snapshot.entries[child.id] == child, snapshot.ready))
        }
        XCTAssertTrue(snapshots.isEmpty)
        store.setSessionIndexAndRebuildSortDates([child.id: child])
        store.setSortDate(day.addingTimeInterval(1), forTabID: child.tabID)
        store.setSessionListCacheReady(true, for: fixture.owner)
        store.setSessionListCacheReady(true, for: fixture.owner)
        XCTAssertEqual(snapshots.map(\.present), [true, true])
        XCTAssertEqual(snapshots.map(\.ready), [false, true])
        subscription.cancel()
        store.setSessionListCacheReady(false, for: fixture.owner)
        XCTAssertFalse(store.censusIndex(for: workspace).ready)
        XCTAssertEqual(snapshots.count, 2)
    }

    func testStorageMoveDoesNotReuseIndexOrReadyFlagForSameWorkspaceID() {
        let fixture = makeInstalledStore()
        defer { withExtendedLifetime(fixture.delegate) {} }
        let store = fixture.store
        let child = entry(id(111), tabID: id(11))
        store.setSessionIndex([child.id: child])
        store.setSessionListCacheReady(true, for: fixture.owner)
        let initial = store.censusIndex(for: AgentSessionWorkspaceDescriptor(fixture.workspace))
        XCTAssertEqual(initial.entries[child.id], child)
        XCTAssertTrue(initial.ready)

        var moved = fixture.workspace
        moved.customStoragePath = URL(fileURLWithPath: "/fixture/other", isDirectory: true)
        let replacement = AgentSessionWorkspaceDescriptor(moved)
        let stale = store.censusIndex(for: replacement)
        XCTAssertTrue(stale.entries.isEmpty)
        XCTAssertFalse(stale.ready)
        XCTAssertEqual(store.ownerValidatedSessionIndex[child.id], child)

        let next = store.receiveWorkspaceSwitchNotification(moved)
        store.installOwner(next, workspace: moved, now: day, calendar: calendar)
        store.setSessionListCacheReady(true, for: next)
        let current = store.censusIndex(for: replacement)
        XCTAssertTrue(current.entries.isEmpty)
        XCTAssertTrue(current.ready)
        XCTAssertFalse(store.censusIndex(for: AgentSessionWorkspaceDescriptor(fixture.workspace)).ready)
    }

    func testCombinedIndexAndSortDateReplacementNotifiesOnceAfterBothValuesSettle() {
        let workspaceID = id(1)
        let tabID = id(2)
        let sessionID = id(3)
        let delegate = Delegate(workspaceID: workspaceID)
        let store = AgentWorkspaceSessionIndexStore()
        store.delegate = delegate
        let owner = AgentWorkspaceSessionIndexStore.SessionIndexOwner(
            workspaceID: workspaceID,
            activationEpoch: 1
        )
        store.test_installOwnerState(owner: owner, latestOwner: owner)

        let entry = AgentSessionIndexEntry(
            id: sessionID,
            tabID: tabID,
            name: "Large workspace row",
            lastUserMessageAt: Date(timeIntervalSince1970: 200),
            savedAt: Date(timeIntervalSince1970: 100),
            lastRunStateRaw: nil,
            itemCount: 1,
            agentKindRaw: nil,
            agentModelRaw: nil,
            agentReasoningEffortRaw: nil,
            autoEditEnabled: false,
            parentSessionID: nil,
            hasUnknownConversationContent: false,
            isMCPOriginated: false,
            worktreeBindingSummaries: [],
            activeWorktreeMergeSummaries: []
        )

        store.setSessionIndexAndRebuildSortDates([sessionID: entry])

        XCTAssertEqual(delegate.notifications.count, 1)
        XCTAssertEqual(delegate.notifications.first?.indexCount, 1)
        XCTAssertEqual(delegate.notifications.first?.sortDateCount, 1)
        guard case .sessionIndex? = delegate.notifications.first?.reason else {
            return XCTFail("the combined replacement should publish one session-index change")
        }
    }

    func testBulkLocalRemovalPublishesOneSettledIndexAndSortDateChange() {
        let fixture = makeInstalledStore()
        let first = entry(id(101), tabID: id(11))
        let second = entry(id(102), tabID: id(12))
        let retained = entry(id(103), tabID: id(13))
        fixture.store.setSessionIndexAndRebuildSortDates([first.id: first, second.id: second, retained.id: retained])
        fixture.delegate.notifications.removeAll()

        fixture.store.applyLocalRemovals(sessionIDs: [first.id, second.id])

        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.sessionIndex])
        XCTAssertEqual(fixture.delegate.notifications.first?.indexCount, 1)
        XCTAssertEqual(fixture.delegate.notifications.first?.sortDateCount, 1)
        XCTAssertEqual(Set(fixture.store.ownerValidatedSessionIndex.keys), [retained.id])
    }

    func testSingleRemovalPublishesTheFallbackDateOnceAndPreservesOtherLiveDates() {
        let fixture = makeInstalledStore()
        let store = fixture.store
        let fallback = entry(id(201), tabID: id(11))
        var newer = entry(id(202), tabID: fallback.tabID)
        newer.lastUserMessageAt = day.addingTimeInterval(60)
        let unrelated = entry(id(203), tabID: id(12))
        let liveDate = day.addingTimeInterval(120)
        store.setSessionIndexAndRebuildSortDates([newer.id: newer, fallback.id: fallback, unrelated.id: unrelated])
        store.setSortDate(liveDate, forTabID: unrelated.tabID)
        XCTAssertEqual(store.ownerValidatedSessionListSortDates[fallback.tabID], newer.lastUserMessageAt)
        fixture.delegate.notifications.removeAll()
        var datesAtDelivery: [Date?] = []
        let observation = store.censusIndexChanges.sink {
            datesAtDelivery.append(store.ownerValidatedSessionListSortDates[fallback.tabID])
        }
        defer { observation.cancel() }

        store.applyLocalRemoval(sessionID: newer.id)

        XCTAssertEqual(datesAtDelivery, [fallback.lastUserMessageAt])
        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.sessionIndex])
        XCTAssertEqual(store.ownerValidatedEntries(forTabID: fallback.tabID), [fallback])
        XCTAssertEqual(store.ownerValidatedSessionListSortDates[unrelated.tabID], liveDate)
    }

    func testNestedRenameDuringRemovalPreservesStructuralNotification() {
        let fixture = makeInstalledStore()
        let store = fixture.store
        let removed = entry(id(207), tabID: id(11))
        let retained = entry(id(208), tabID: id(12))
        store.setSessionIndexAndRebuildSortDates([removed.id: removed, retained.id: retained])
        fixture.delegate.notifications.removeAll()
        var renamed = retained
        renamed.name = "Renamed"
        let observation = store.censusIndexChanges.prefix(1).sink {
            store.applyLocalUpsert(renamed)
        }
        defer { observation.cancel() }

        store.applyLocalRemoval(sessionID: removed.id)

        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.sessionIndex])
        XCTAssertEqual(store.ownerValidatedSessionIndex, [renamed.id: renamed])
        store.applyLocalUpsert(retained)
        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.sessionIndex, .sessionMetadata])
    }

    func testCensusReplacementDuringRemovalRebuildsTheTabLookup() {
        let fixture = makeInstalledStore()
        defer { withExtendedLifetime(fixture.delegate) {} }
        let store = fixture.store
        let original = entry(id(205), tabID: id(11))
        let successor = entry(id(206), tabID: id(12))
        store.setSessionIndexAndRebuildSortDates([original.id: original])
        var replaced = false
        let observation = store.censusIndexChanges.sink {
            guard !replaced else { return }
            replaced = true
            store.setSessionIndexAndRebuildSortDates([successor.id: successor])
        }
        defer { observation.cancel() }

        store.applyLocalRemoval(sessionID: original.id)

        XCTAssertTrue(replaced)
        XCTAssertEqual(store.ownerValidatedEntries(forTabID: successor.tabID), [successor])
        XCTAssertTrue(store.ownerValidatedEntries(forTabID: original.tabID).isEmpty)
        XCTAssertEqual(store.ownerValidatedSessionListSortDates[successor.tabID], successor.lastUserMessageAt)
    }

    func testOwnerValidatedSessionIndexAndSortDateRevisionsTrackMutationsSkipNoOpsAndResetAcrossOwners() {
        let fixture = makeInstalledStore()
        defer { withExtendedLifetime(fixture.delegate) {} }
        let store = fixture.store

        XCTAssertEqual(store.ownerValidatedSessionIndexRevision, 0)
        XCTAssertEqual(store.ownerValidatedSessionListSortDatesRevision, 0)

        let first = entry(id(201), tabID: id(11))
        store.setSessionIndexAndRebuildSortDates([first.id: first])
        let rev1 = store.ownerValidatedSessionIndexRevision
        let sortRev1 = store.ownerValidatedSessionListSortDatesRevision
        XCTAssertGreaterThan(rev1, 0)
        XCTAssertGreaterThan(sortRev1, 0)

        // No-op writes must not bump either revision.
        store.setSessionIndex([first.id: first])
        store.setSessionIndexAndRebuildSortDates([first.id: first])
        store.applyLocalUpsert(first)
        store.applyLocalRemoval(sessionID: id(999))
        store.removeSortDate(forTabID: id(999))
        XCTAssertEqual(store.ownerValidatedSessionListSortDates[first.tabID], day)
        store.setSortDate(day, forTabID: first.tabID)
        XCTAssertEqual(store.ownerValidatedSessionIndexRevision, rev1)
        XCTAssertEqual(store.ownerValidatedSessionListSortDatesRevision, sortRev1)

        // Genuine local upsert bumps index revision; sort-date update bumps sort-date revision.
        var renamed = first
        renamed.name = "Renamed row"
        store.applyLocalUpsert(renamed)
        let rev2 = store.ownerValidatedSessionIndexRevision
        XCTAssertGreaterThan(rev2, rev1)
        XCTAssertEqual(store.ownerValidatedSessionListSortDatesRevision, sortRev1)

        store.setSortDate(day.addingTimeInterval(60), forTabID: first.tabID)
        let sortRev2 = store.ownerValidatedSessionListSortDatesRevision
        XCTAssertGreaterThan(sortRev2, sortRev1)

        // Removing the sole entry resets owner-validated revisions to the empty sentinel (0).
        store.applyLocalRemoval(sessionID: first.id)
        XCTAssertEqual(store.ownerValidatedSessionIndexRevision, 0)
        XCTAssertEqual(store.ownerValidatedSessionListSortDatesRevision, 0)

        // Re-populating produces a fresh non-zero revision distinct from prior revisions;
        // switching workspace invalidates the owner and drops validated revisions back to 0.
        store.applyLocalUpsert(first)
        let rev3 = store.ownerValidatedSessionIndexRevision
        XCTAssertGreaterThan(rev3, rev2)
        _ = store.receiveWorkspaceSwitchNotification(nil)
        XCTAssertEqual(store.ownerValidatedSessionIndexRevision, 0)
        XCTAssertEqual(store.ownerValidatedSessionListSortDatesRevision, 0)
    }

    // MARK: - Restoration baseline join (§5.2/§5.5/§5.6)

    func testInstallCapturesMetadataOnlyBaselineAndPendingJoinWithOneNotification() {
        let fixture = makeInstalledStore()
        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.sessionIndex])
        let baseline = fixture.store.ownerValidatedSidebarRestoreBaseline
        XCTAssertNotNil(baseline)
        // Persisted recency (T2 newest, then T3, then T1), not raw array order.
        XCTAssertEqual(baseline?.entries[id(12)]?.ordinal, 0)
        XCTAssertEqual(baseline?.entries[id(13)]?.ordinal, 1)
        XCTAssertEqual(baseline?.entries[id(11)]?.ordinal, 2)
        XCTAssertEqual(baseline?.entries[id(11)]?.bucket, .previous)
        XCTAssertEqual(fixture.store.ownerValidatedSidebarRestoreJoin?.index, .pending(generation: nil))
        XCTAssertEqual(fixture.store.ownerValidatedSidebarRestoreJoin?.selected, .discovering)
        XCTAssertEqual(fixture.store.ownerValidatedSidebarRestoreJoin?.initialTabID, id(12))
        XCTAssertEqual(fixture.store.ownerValidatedSidebarRestoreJoin?.initialBindingID, id(112))
    }

    func testFirstSideNeverReleasesAndBothCompletionOrdersReleaseOnce() {
        for indexFirst in [true, false] {
            let fixture = makeInstalledStore()
            let store = fixture.store
            let owner = fixture.owner
            fixture.delegate.notifications.removeAll()
            store.beginSidebarRestoreIndex(generation: 7, owner: owner)
            let final = [id(112): entry(id(112), tabID: id(12))]
            if indexFirst {
                XCTAssertTrue(store.recordSidebarRestoreIndexTerminal(generation: 7, owner: owner, outcome: .success, entries: final, ready: true))
            } else {
                store.recordSidebarRestoreSelected(.settled(.restoration(.payloadApplied)), owner: owner)
            }
            XCTAssertTrue(fixture.delegate.notifications.isEmpty, "first side must not release (indexFirst=\(indexFirst))")
            XCTAssertNotNil(store.ownerValidatedSidebarRestoreBaseline)
            XCTAssertFalse(store.ownerValidatedSessionListCacheReady, "readiness waits for the join")
            XCTAssertTrue(store.ownerValidatedSessionIndex.isEmpty, "terminal metadata is staged, not published")
            if indexFirst {
                store.recordSidebarRestoreSelected(.settled(.restoration(.payloadApplied)), owner: owner)
            } else {
                XCTAssertTrue(store.recordSidebarRestoreIndexTerminal(generation: 7, owner: owner, outcome: .success, entries: final, ready: true))
            }
            XCTAssertEqual(fixture.delegate.notifications.count, 1)
            let release = fixture.delegate.notifications.first
            XCTAssertEqual(release?.reason, .restoreProjection)
            XCTAssertEqual(release?.indexCount, 1, "final index installed before the notification")
            XCTAssertEqual(release?.sortDateCount, 1, "derived sort dates installed before the notification")
            XCTAssertEqual(release?.ready, true)
            XCTAssertEqual(release?.baselineReleased, true)
            XCTAssertNil(store.sidebarRestoreJoin)
        }
    }

    func testStaleTokenReplacementAndDuplicateSettlementsNeitherNotifyNorRelease() {
        let fixture = makeInstalledStore()
        let store = fixture.store
        let owner = fixture.owner
        fixture.delegate.notifications.removeAll()
        store.beginSidebarRestoreIndex(generation: 1, owner: owner)
        // Same-owner replacement refresh transfers the pending side without release.
        store.beginSidebarRestoreIndex(generation: 2, owner: owner)
        store.recordSidebarRestoreIndexTerminal(generation: 1, owner: owner, outcome: .success, entries: [:], ready: true)
        store.recordSidebarRestoreSelected(.settled(.restoration(.fresh)), owner: owner)
        store.recordSidebarRestoreSelected(.settled(.selectionChanged), owner: owner)
        XCTAssertTrue(fixture.delegate.notifications.isEmpty)
        XCTAssertEqual(store.ownerValidatedSidebarRestoreJoin?.index, .pending(generation: 2))
        XCTAssertEqual(store.ownerValidatedSidebarRestoreJoin?.selected, .settled(.restoration(.fresh)), "settled side never re-arms")
        store.recordSidebarRestoreIndexTerminal(generation: 2, owner: owner, outcome: .success, entries: [:], ready: true)
        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.restoreProjection])
        store.recordSidebarRestoreSelected(.settled(.restoration(.missing)), owner: owner)
        XCTAssertFalse(store.recordSidebarRestoreIndexTerminal(generation: 2, owner: owner, outcome: .success, entries: [:], ready: true))
        XCTAssertEqual(fixture.delegate.notifications.count, 1, "duplicate/stale callbacks after release do not notify")
    }

    func testFailureReleasesRefreshBaselineEntriesWithLatestLocalOverlayAndReadyFalse() {
        let fixture = makeInstalledStore()
        let store = fixture.store
        let owner = fixture.owner
        store.beginSidebarRestoreIndex(generation: 3, owner: owner)
        let local = entry(id(113), tabID: id(13))
        store.applyLocalUpsert(local)
        store.applyLocalRemoval(sessionID: id(111))
        fixture.delegate.notifications.removeAll()
        let rollback = [id(111): entry(id(111), tabID: id(11)), id(112): entry(id(112), tabID: id(12))]
        store.recordSidebarRestoreIndexTerminal(generation: 3, owner: owner, outcome: .failed, entries: rollback, ready: false)
        store.recordSidebarRestoreSelected(.settled(.restoration(.loadFailed)), owner: owner)
        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.restoreProjection])
        XCTAssertEqual(Set(store.ownerValidatedSessionIndex.keys), [id(112), id(113)], "local overlay wins over staged entries")
        XCTAssertFalse(store.ownerValidatedSessionListCacheReady, "failure is terminal with ready false")
        XCTAssertNil(store.ownerValidatedSidebarRestoreBaseline)
        XCTAssertNil(store.sidebarAutoArchiveOwner(workspaceID: fixture.workspace.id), "auto-archive never observes unready metadata")
    }

    func testDeferredInactiveIndexKeepsBaselineUntilSameOwnerReactivatesAndCompletes() {
        let fixture = makeInstalledStore()
        let store = fixture.store
        let owner = fixture.owner
        fixture.delegate.notifications.removeAll()
        store.beginSidebarRestoreIndex(generation: 1, owner: owner)
        store.deferSidebarRestoreIndex(.agentModeInactive, owner: owner)
        store.recordSidebarRestoreSelected(.settled(.notPresented), owner: owner)
        XCTAssertEqual(store.ownerValidatedSidebarRestoreJoin?.index, .deferred(.agentModeInactive))
        XCTAssertNotNil(store.ownerValidatedSidebarRestoreBaseline)
        XCTAssertTrue(fixture.delegate.notifications.isEmpty)
        store.beginSidebarRestoreIndex(generation: 2, owner: owner)
        XCTAssertEqual(store.ownerValidatedSidebarRestoreJoin?.index, .pending(generation: 2))
        store.recordSidebarRestoreIndexTerminal(generation: 2, owner: owner, outcome: .success, entries: [:], ready: true)
        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.restoreProjection])
        XCTAssertTrue(store.ownerValidatedSessionListCacheReady)
        XCTAssertTrue(store.sidebarAutoArchiveOwner(workspaceID: fixture.workspace.id) == owner)
    }

    func testDeactivationAfterStagedTerminalDefersInsteadOfReleasing() {
        let fixture = makeInstalledStore()
        let store = fixture.store
        let owner = fixture.owner
        fixture.delegate.notifications.removeAll()
        store.beginSidebarRestoreIndex(generation: 1, owner: owner)
        store.recordSidebarRestoreIndexTerminal(generation: 1, owner: owner, outcome: .success, entries: [:], ready: true)
        store.deferSidebarRestoreIndex(.agentModeInactive, owner: owner)
        store.recordSidebarRestoreSelected(.settled(.notPresented), owner: owner)
        XCTAssertTrue(fixture.delegate.notifications.isEmpty, "deactivation is never a release")
        XCTAssertNotNil(store.ownerValidatedSidebarRestoreBaseline)
        XCTAssertFalse(store.ownerValidatedSessionListCacheReady)
        store.beginSidebarRestoreIndex(generation: 2, owner: owner)
        store.recordSidebarRestoreIndexTerminal(generation: 2, owner: owner, outcome: .success, entries: [:], ready: true)
        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.restoreProjection])
    }

    func testOwnerSupersessionDiscardsOldJoinAndOldOwnerCannotPublishIntoSuccessor() {
        let fixture = makeInstalledStore()
        let store = fixture.store
        let oldOwner = fixture.owner
        let oldRevision = store.sidebarRestoreBaseline?.revision
        store.beginSidebarRestoreIndex(generation: 1, owner: oldOwner)
        let newOwner = store.receiveWorkspaceSwitchNotification(fixture.workspace)
        store.installOwner(newOwner, workspace: fixture.workspace, now: day, calendar: calendar)
        XCTAssertEqual(store.sidebarRestoreBaseline?.owner, newOwner)
        XCTAssertGreaterThan(store.sidebarRestoreBaseline?.revision ?? 0, oldRevision ?? .max)
        fixture.delegate.notifications.removeAll()
        XCTAssertFalse(store.recordSidebarRestoreIndexTerminal(generation: 1, owner: oldOwner, outcome: .success, entries: [:], ready: true))
        store.recordSidebarRestoreSelected(.settled(.restoration(.fresh)), owner: oldOwner)
        XCTAssertEqual(store.sidebarRestoreJoin?.index, .pending(generation: nil))
        XCTAssertEqual(store.sidebarRestoreJoin?.selected, .discovering)
        XCTAssertTrue(fixture.delegate.notifications.isEmpty)
    }

    func testCoverageAdmissionAdvancesRevisionSilentlyAndAbandonNotifiesOnce() {
        let fixture = makeInstalledStore()
        let store = fixture.store
        fixture.delegate.notifications.removeAll()
        let before = store.sidebarRestoreBaseline?.revision ?? 0
        let newChat = ComposeTabState(id: id(14), name: "New", lastModified: day, activeAgentSessionID: id(114))
        XCTAssertTrue(store.admitSidebarRestoreCoverage(fixture.workspace.composeTabs + [newChat]))
        XCTAssertFalse(store.admitSidebarRestoreCoverage([newChat]), "membership checks never rebuild the baseline")
        XCTAssertEqual(store.sidebarRestoreBaseline?.entries[id(14)]?.ordinal, 3)
        XCTAssertGreaterThan(store.sidebarRestoreBaseline?.revision ?? 0, before)
        XCTAssertTrue(fixture.delegate.notifications.isEmpty)
        store.abandonSidebarRestore(owner: fixture.owner)
        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.restoreProjection], "baseline-only removal notifies")
        store.abandonSidebarRestore(owner: nil)
        XCTAssertEqual(fixture.delegate.notifications.count, 1)
    }

    func testNoSelectionSettlesSelectedSideAtInstall() {
        let fixture = makeInstalledStore(hasSelection: false)
        XCTAssertEqual(fixture.store.ownerValidatedSidebarRestoreJoin?.selected, .settled(.restoration(.noSelection)))
        fixture.delegate.notifications.removeAll()
        fixture.store.beginSidebarRestoreIndex(generation: 1, owner: fixture.owner)
        fixture.store.recordSidebarRestoreIndexTerminal(generation: 1, owner: fixture.owner, outcome: .success, entries: [:], ready: true)
        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.restoreProjection])
    }

    /// Expiry is positional only: an incomplete index keeps its provisional metadata and latest
    /// local overlay, never claims readiness, and publishes exactly one coherent transaction.
    func testDeadlineReleasesWithPendingIndexForSettledAndPendingSelection() async {
        for selectedSettled in [true, false] {
            let deadline = DeadlineGate()
            let armed = expectation(description: "owner deadline armed")
            let fixture = makeInstalledStore(deadlineWait: {
                armed.fulfill()
                try await deadline.wait()
            })
            await fulfillment(of: [armed], timeout: 1)
            let store = fixture.store
            let owner = fixture.owner
            store.beginSidebarRestoreIndex(generation: 1, owner: owner)
            let provisional = entry(id(111), tabID: id(11))
            store.setSessionIndexAndRebuildSortDates([provisional.id: provisional])
            store.applyLocalRemoval(sessionID: provisional.id)
            let local = entry(id(113), tabID: id(13))
            store.applyLocalUpsert(local)
            if selectedSettled {
                store.recordSidebarRestoreSelected(.settled(.restoration(.payloadApplied)), owner: owner)
            }
            // Replacement, coverage and deferral must not rearm/extend the original deadline.
            store.beginSidebarRestoreIndex(generation: 2, owner: owner)
            store.deferSidebarRestoreIndex(.agentModeInactive, owner: owner)
            store.admitSidebarRestoreCoverage(fixture.workspace.composeTabs + [ComposeTabState(id: id(14), name: "New")])
            fixture.delegate.notifications.removeAll()
            let released = expectation(description: "incomplete expiry released")
            fixture.delegate.onRestoreProjection = { released.fulfill() }
            await deadline.open()
            await fulfillment(of: [released], timeout: 1)
            fixture.delegate.onRestoreProjection = nil
            XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.restoreProjection])
            XCTAssertEqual(fixture.delegate.notifications.first?.indexCount, 1)
            XCTAssertEqual(fixture.delegate.notifications.first?.sortDateCount, 1)
            XCTAssertEqual(fixture.delegate.notifications.first?.ready, false)
            XCTAssertEqual(fixture.delegate.notifications.first?.baselineReleased, true)
            XCTAssertEqual(store.ownerValidatedSessionIndex, [local.id: local])
            XCTAssertNil(store.sidebarRestoreJoin)
            // A valid late producer is now ordinary metadata publication, never a refreeze.
            XCTAssertFalse(store.recordSidebarRestoreIndexTerminal(generation: 2, owner: owner, outcome: .success, entries: [:], ready: true))
            store.setSessionIndexAndRebuildSortDates([local.id: local])
            store.setSessionListCacheReady(true, for: owner)
            XCTAssertTrue(store.ownerValidatedSessionListCacheReady)
            XCTAssertNil(store.sidebarRestoreBaseline)
        }
    }

    func testNormalSettlementCancelsDeadlineAndExpiredOldOwnerCannotReleaseSuccessor() async {
        let oldDeadline = DeadlineGate()
        let nextDeadline = DeadlineGate()
        let oldArmed = expectation(description: "old owner armed")
        let nextArmed = expectation(description: "successor armed independently")
        let cancelled = expectation(description: "old deadline observes cancellation")
        let waits = DeadlineWaitSequence([
            {
                oldArmed.fulfill()
                do { try await oldDeadline.wait() } catch {
                    cancelled.fulfill()
                    throw error
                }
            },
            {
                nextArmed.fulfill()
                try await nextDeadline.wait()
            }
        ])
        let fixture = makeInstalledStore(deadlineWait: { try await waits.wait() })
        await fulfillment(of: [oldArmed], timeout: 1)
        let store = fixture.store
        store.recordSidebarRestoreIndexTerminal(generation: nil, owner: fixture.owner, outcome: .success, entries: [:], ready: true)
        store.recordSidebarRestoreSelected(.settled(.restoration(.fresh)), owner: fixture.owner)
        XCTAssertNil(store.sidebarRestoreBaseline)
        let nextOwner = store.receiveWorkspaceSwitchNotification(fixture.workspace)
        store.installOwner(nextOwner, workspace: fixture.workspace, now: day, calendar: calendar)
        await fulfillment(of: [nextArmed], timeout: 1)
        fixture.delegate.notifications.removeAll()
        // Drain only the old timer. The successor is still held at its own independent deadline.
        await oldDeadline.open()
        await fulfillment(of: [cancelled], timeout: 1)
        XCTAssertTrue(fixture.delegate.notifications.isEmpty)
        XCTAssertEqual(store.sidebarRestoreBaseline?.owner, nextOwner)
        XCTAssertEqual(store.sidebarRestoreJoin?.index, .pending(generation: nil))
        let released = expectation(description: "successor owns its release")
        fixture.delegate.onRestoreProjection = { released.fulfill() }
        await nextDeadline.open()
        await fulfillment(of: [released], timeout: 1)
        fixture.delegate.onRestoreProjection = nil
        XCTAssertEqual(fixture.delegate.notifications.map(\.reason), [.restoreProjection])
        XCTAssertEqual(fixture.delegate.notifications.first?.ready, false)
        XCTAssertEqual(store.sessionIndexOwner, nextOwner)
        XCTAssertNil(store.sidebarRestoreBaseline)
        let waitCount = await waits.waitCount
        XCTAssertEqual(waitCount, 2, "one independent deadline per installation")
    }

    func testDeadlineDoesNotRetainStoreWhileWaitingAndTeardownCancelsIt() async {
        let deadline = DeadlineGate()
        let armed = expectation(description: "deadline armed")
        let cancelled = expectation(description: "teardown cancellation")
        var fixture: InstalledStore? = makeInstalledStore(deadlineWait: {
            armed.fulfill()
            do { try await deadline.wait() } catch {
                cancelled.fulfill()
                throw error
            }
        })
        await fulfillment(of: [armed], timeout: 1)
        weak var store = fixture?.store
        fixture = nil
        XCTAssertNil(store, "suspended deadline must hold the store weakly")
        await deadline.open()
        await fulfillment(of: [cancelled], timeout: 1)
    }

    private actor DeadlineWaitSequence {
        typealias Wait = @Sendable () async throws -> Void
        private let waits: [Wait]
        private(set) var waitCount = 0

        init(_ waits: [Wait]) {
            self.waits = waits
        }

        func wait() async throws {
            let index = waitCount
            waitCount += 1
            guard index < waits.count else { throw CancellationError() }
            try await waits[index]()
        }
    }

    private actor DeadlineGate {
        private var isOpen = false
        private var held: [CheckedContinuation<Void, Never>] = []

        func wait() async throws {
            if !isOpen { await withCheckedContinuation { held.append($0) } }
            try Task.checkCancellation()
        }

        func open() {
            isOpen = true
            let waiting = held
            held.removeAll()
            waiting.forEach { $0.resume() }
        }
    }

    private struct InstalledStore {
        let store: AgentWorkspaceSessionIndexStore
        let delegate: Delegate
        let owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner
        let workspace: WorkspaceModel
    }

    // D = 2026-09-29 12:00:00 UTC.
    private let day = Date(timeIntervalSince1970: 1_790_683_200)
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    private func makeInstalledStore(
        hasSelection: Bool = true,
        deadlineWait: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(10)) }
    ) -> InstalledStore {
        var workspace = WorkspaceModel(
            id: id(1),
            dateModified: day,
            name: "Restore",
            repoPaths: [],
            lastUsed: day,
            composeTabs: [
                ComposeTabState(id: id(11), name: "T1", lastModified: day.addingTimeInterval(-3 * 86400), activeAgentSessionID: id(111)),
                ComposeTabState(id: id(12), name: "T2", lastModified: day, activeAgentSessionID: id(112)),
                ComposeTabState(id: id(13), name: "T3", lastModified: day.addingTimeInterval(-86400), activeAgentSessionID: id(113))
            ]
        )
        workspace.activeComposeTabID = hasSelection ? id(12) : nil
        let delegate = Delegate(workspaceID: workspace.id)
        let store = AgentWorkspaceSessionIndexStore(restorationDeadlineWait: deadlineWait)
        store.delegate = delegate
        let owner = store.receiveWorkspaceSwitchNotification(workspace)
        store.installOwner(owner, workspace: workspace, now: day, calendar: calendar)
        return InstalledStore(store: store, delegate: delegate, owner: owner, workspace: workspace)
    }

    private func entry(_ sessionID: UUID, tabID: UUID) -> AgentSessionIndexEntry {
        AgentSessionIndexEntry(
            id: sessionID,
            tabID: tabID,
            name: "Entry",
            lastUserMessageAt: day,
            savedAt: day,
            lastRunStateRaw: nil,
            itemCount: 1,
            agentKindRaw: nil,
            agentModelRaw: nil,
            agentReasoningEffortRaw: nil,
            autoEditEnabled: false,
            parentSessionID: nil,
            hasUnknownConversationContent: false,
            isMCPOriginated: false,
            worktreeBindingSummaries: [],
            activeWorktreeMergeSummaries: []
        )
    }

    private func id(_ value: Int) -> UUID {
        let suffix = String(format: "%012d", value)
        return UUID(uuidString: "00000000-0000-0000-0000-\(suffix)")!
    }

    private final class Delegate: AgentWorkspaceSessionIndexStoreDelegate {
        struct Notification {
            let reason: SessionIndexStateChangeReason
            let indexCount: Int
            let sortDateCount: Int
            let ready: Bool
            let baselineReleased: Bool
        }

        let workspaceID: UUID
        var notifications: [Notification] = []
        var onRestoreProjection: (() -> Void)?

        init(workspaceID: UUID) {
            self.workspaceID = workspaceID
        }

        var activeWorkspaceIDForSessionIndexOwnership: UUID? {
            workspaceID
        }

        var activeWorkspaceIDForWorkspaceUnloadValidation: UUID? {
            workspaceID
        }

        var enforcesActiveWorkspaceIDForSessionIndexOwnership: Bool {
            true
        }

        func makeSidebarRestoreBaseline(
            for workspace: WorkspaceModel,
            owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner,
            now: Date,
            calendar: Calendar
        ) -> AgentSidebarRestoreBaseline {
            AgentModeSidebarSessionBuilder.makeRestoreBaseline(
                for: workspace.composeTabs,
                owner: owner,
                now: now,
                calendar: calendar
            )
        }

        func sessionIndexStore(
            _ store: AgentWorkspaceSessionIndexStore,
            didChangeStateWithReason reason: SessionIndexStateChangeReason
        ) {
            notifications.append(Notification(
                reason: reason,
                indexCount: store.ownerValidatedSessionIndex.count,
                sortDateCount: store.ownerValidatedSessionListSortDates.count,
                ready: store.ownerValidatedSessionListCacheReady,
                baselineReleased: store.sidebarRestoreBaseline == nil
            ))
            if case .restoreProjection = reason { onRestoreProjection?() }
        }
    }
}
