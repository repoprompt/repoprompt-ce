@testable import RepoPromptApp
import XCTest

/// Regression coverage for the crash-relaunch session clobber:
/// `windowSessions.json` writes requested while the startup restore session is
/// still loading or applying must be deferred, not written, so a crash-surviving
/// snapshot (and the workspace whose agent/oracle settings it points at) is not
/// overwritten by the transient default/system-workspace startup state.
final class WindowSessionRestorePersistenceGateTests: XCTestCase {
    func testAbandonedEntriesNeverProveAbsenceAfterPendingWindowExecutionFinishes() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.finishRestoreSessionLoad(pendingEntryCount: 1)
        gate.abandonPendingRestoreEntries()
        XCTAssertEqual(gate.oversightTopologyState(hasPendingWindowExecution: true, abandonedEntryCount: 1), .pending)
        let settled = gate.oversightTopologyState(hasPendingWindowExecution: false, abandonedEntryCount: 1)
        XCTAssertEqual(settled, .incompleteLeftoversAbandoned(count: 1))
        XCTAssertFalse(settled.provesAbsence)
    }

    @MainActor
    func testDuplicateRestoreEntriesPreferMCPThenFocusThenPrimaryAndReleaseGate() {
        let ids = (0 ..< 10).map { _ in UUID() }
        let savedSessions = Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, (0 ..< 30).map { _ in UUID() })
        })
        let entries = (0 ..< 50).map { index in
            WindowSessionEntry(
                windowKind: .standard,
                workspaceID: ids[index % 10],
                workspaceName: "Workspace \(index % 10)",
                isSystemWorkspace: false,
                isEphemeral: false,
                primaryRepoPath: nil,
                lastFocused: index / 10 == 3,
                workspaceInstanceNumber: index / 10 + 1,
                mcpToolsEnabled: index / 10 == 2 || index / 10 == 3
            )
        }
        var system = entries[0]
        system.isSystemWorkspace = true
        system.workspaceID = UUID()
        var ephemeral = entries[0]
        ephemeral.isEphemeral = true
        ephemeral.workspaceID = UUID()
        let survivors = WindowStatesManager.uniqueRestoreEntries(entries + [system, system, ephemeral])
        XCTAssertEqual(survivors.map(\.workspaceID), ids.map(Optional.some) + [system.workspaceID, system.workspaceID])
        XCTAssertEqual(survivors.prefix(10).map(\.workspaceInstanceNumber), Array(repeating: 4, count: 10))
        var primary = entries[0]
        primary.mcpToolsEnabled = true
        var secondary = primary
        secondary.workspaceInstanceNumber = 2
        XCTAssertEqual(WindowStatesManager.uniqueRestoreEntries([secondary, primary]).first?.workspaceInstanceNumber, 1)
        var tie = primary
        tie.workspaceName = "Later duplicate"
        XCTAssertEqual(WindowStatesManager.uniqueRestoreEntries([primary, tie]).first?.workspaceName, primary.workspaceName)
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoreSessionLoad()
        gate.finishRestoreSessionLoad(pendingEntryCount: survivors.count)
        var restoredSessions: [UUID] = []
        for (index, entry) in survivors.enumerated() {
            gate.consumePendingRestoreEntry()
            gate.beginRestoringWindow(index)
            // Fake one hydration per accepted workspace entry; duplicate entries would
            // multiply 300 saved sessions into 1,500 restoration requests.
            if let id = entry.workspaceID { restoredSessions.append(contentsOf: savedSessions[id] ?? []) }
            gate.finishRestoringWindow(index)
        }
        XCTAssertEqual(restoredSessions.count, 300)
        XCTAssertEqual(Set(restoredSessions).count, 300)
        XCTAssertEqual(gate.pendingRestoreEntryCount, 0)
        XCTAssertFalse(gate.isRestoreInProgress)
    }

    func testIdleGateAllowsImmediatePersistAndHasNothingToFlush() {
        var gate = WindowSessionRestorePersistenceGate()

        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertTrue(gate.shouldPersistNow(reason: "registerWindow"))
        XCTAssertNil(gate.deferredPersistReason)
        XCTAssertNil(gate.takeFlushableDeferredReason())
    }

    func testPersistRequestsDuringSessionLoadAreDeferredUntilLoadFinishes() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoreSessionLoad()

        XCTAssertTrue(gate.isRestoreInProgress)
        XCTAssertFalse(gate.shouldPersistNow(reason: "registerWindow"))
        XCTAssertFalse(gate.shouldPersistNow(reason: "focusChanged:true"))
        // Latest deferred reason wins; the flush recaptures current state anyway.
        XCTAssertEqual(gate.deferredPersistReason, "focusChanged:true")
        // Still loading: nothing may flush yet.
        XCTAssertNil(gate.takeFlushableDeferredReason())

        gate.finishRestoreSessionLoad(pendingEntryCount: 0)

        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "focusChanged:true")
        // The deferred request is consumed exactly once.
        XCTAssertNil(gate.takeFlushableDeferredReason())
    }

    func testPersistRequestsDeferredWhileAnyWindowRestoreIsInFlight() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoreSessionLoad()
        gate.finishRestoreSessionLoad(pendingEntryCount: 2)

        // Both entries are handed to their registered windows.
        gate.consumePendingRestoreEntry()
        gate.beginRestoringWindow(1)
        gate.consumePendingRestoreEntry()
        gate.beginRestoringWindow(2)
        XCTAssertEqual(gate.pendingRestoreEntryCount, 0)

        // Load finished but two windows are still applying their restore entries.
        XCTAssertTrue(gate.isRestoreInProgress)
        XCTAssertFalse(gate.shouldPersistNow(reason: "workspaceSwitch"))
        XCTAssertNil(gate.takeFlushableDeferredReason())

        gate.finishRestoringWindow(1)
        XCTAssertTrue(gate.isRestoreInProgress)
        XCTAssertNil(gate.takeFlushableDeferredReason())

        gate.finishRestoringWindow(2)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "workspaceSwitch")
    }

    func testLeftoverRestoreEntriesForUnregisteredWindowsKeepPersistsDeferred() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoreSessionLoad()

        // Two-window crash snapshot, but only window 1 has registered so far.
        gate.finishRestoreSessionLoad(pendingEntryCount: 2)
        gate.consumePendingRestoreEntry()
        gate.beginRestoringWindow(1)

        // Window 1 finishes restoring; its focus/workspace-switch persists must NOT
        // write a partial one-window snapshot while window 2's entry is unclaimed.
        gate.finishRestoringWindow(1)
        XCTAssertTrue(gate.isRestoreInProgress)
        XCTAssertEqual(gate.pendingRestoreEntryCount, 1)
        XCTAssertFalse(gate.shouldPersistNow(reason: "workspaceSwitch"))
        XCTAssertNil(gate.takeFlushableDeferredReason())

        // Window 2 registers late and consumes the leftover entry.
        gate.consumePendingRestoreEntry()
        gate.beginRestoringWindow(2)
        XCTAssertTrue(gate.isRestoreInProgress)
        XCTAssertNil(gate.takeFlushableDeferredReason())

        gate.finishRestoringWindow(2)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "workspaceSwitch")
    }

    func testAbandoningLeftoverRestoreEntriesReleasesGateAndConsumeClampsAtZero() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoreSessionLoad()
        gate.finishRestoreSessionLoad(pendingEntryCount: 1)

        // The entry's window never re-registers; persists stay deferred meanwhile.
        XCTAssertFalse(gate.shouldPersistNow(reason: "focusChanged:true"))
        XCTAssertNil(gate.takeFlushableDeferredReason())

        // The grace valve abandons the leftover entry and reopens persistence.
        gate.abandonPendingRestoreEntries()
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.pendingRestoreEntryCount, 0)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "focusChanged:true")

        // A late hand-off after abandonment must not underflow the pending count.
        gate.consumePendingRestoreEntry()
        XCTAssertEqual(gate.pendingRestoreEntryCount, 0)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertTrue(gate.shouldPersistNow(reason: "workspaceSwitch"))
    }

    func testSnapshotKeepsUnclaimedEntriesWhenALiveWindowCloses() {
        func entry(name: String, instance: Int) -> WindowSessionEntry {
            WindowSessionEntry(
                windowKind: .standard,
                workspaceID: UUID(),
                workspaceName: name,
                isSystemWorkspace: false,
                isEphemeral: false,
                primaryRepoPath: nil,
                lastFocused: false,
                workspaceInstanceNumber: instance,
                mcpToolsEnabled: true
            )
        }

        let live = entry(name: "Live", instance: 1)
        let closing = entry(name: "Closing", instance: 2)
        let unclaimed = entry(name: "Unclaimed", instance: 3)
        let snapshot = WindowSessionSnapshotBuilder.build(
            version: 4,
            candidates: [
                WindowSessionCaptureCandidate(windowID: 1, entry: live),
                WindowSessionCaptureCandidate(windowID: 2, entry: closing)
            ],
            excludedWindowIDs: [2],
            unclaimedRestoreEntries: [unclaimed]
        )

        XCTAssertEqual(snapshot.windows.map(\.workspaceID), [live.workspaceID, unclaimed.workspaceID])
        XCTAssertEqual(snapshot.windows.last?.workspaceInstanceNumber, 3)
        XCTAssertEqual(snapshot.windows.last?.mcpToolsEnabled, true)
    }

    #if DEBUG
        @MainActor
        func testLiveSwitchCannotTakeAnUnclaimedRestoreNumber() {
            let sessionURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("windowSessions-\(UUID().uuidString).json")
            let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: sessionURL)
            let target = WorkspaceModel(name: "Saved", repoPaths: [])
            let outgoing = WorkspaceModel(name: "Outgoing", repoPaths: [])
            let returningID = WindowState.reserveWindowIDForTesting()
            let freshID = WindowState.reserveWindowIDForTesting()
            let restoredID = WindowState.reserveWindowIDForTesting()

            XCTAssertEqual(manager.recordWorkspaceSwitch(forWindowID: returningID, to: target), 1)
            manager.recordWorkspaceSwitch(forWindowID: returningID, to: outgoing)
            let unclaimed = WindowSessionEntry(
                windowKind: .standard,
                workspaceID: target.id,
                workspaceName: target.name,
                isSystemWorkspace: false,
                isEphemeral: false,
                primaryRepoPath: nil,
                lastFocused: false,
                workspaceInstanceNumber: 1
            )
            manager.preseedInstanceNumberStateForTesting(from: WindowSessionSnapshot(version: 4, windows: [unclaimed]))
            manager.setUnclaimedRestoreEntriesForTesting([unclaimed])

            XCTAssertEqual(manager.recordWorkspaceSwitch(forWindowID: returningID, to: target), 2)
            XCTAssertEqual(manager.recordWorkspaceSwitch(forWindowID: freshID, to: target), 3)
            manager.setUnclaimedRestoreEntriesForTesting([])
            XCTAssertEqual(manager.recordWorkspaceSwitch(forWindowID: restoredID, to: target), 1)
        }
    #endif

    func testWindowClosedMidRestoreReleasesGateAndUnknownWindowFinishIsHarmless() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoringWindow(7)
        XCTAssertFalse(gate.shouldPersistNow(reason: "unregisterWindow:7"))

        // Unregistering a window mid-restore must not leave the gate held forever.
        gate.finishRestoringWindow(7)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "unregisterWindow:7")

        // Finishing a window that never began restoring stays inert.
        gate.finishRestoringWindow(42)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertNil(gate.takeFlushableDeferredReason())
        XCTAssertTrue(gate.shouldPersistNow(reason: "focusChanged:false"))
    }

    func testCrashRelaunchSequenceNeverAllowsPersistBeforeRestoreCompletes() {
        var gate = WindowSessionRestorePersistenceGate()

        // 1. App init kicks off the async session load before any window registers.
        gate.beginRestoreSessionLoad()

        // 2. First window registers while the load is still pending; its snapshot
        //    would capture the default/system workspace and clobber the crash snapshot.
        XCTAssertFalse(gate.shouldPersistNow(reason: "registerWindow"))

        // 3. Load completes: the entry is counted, then handed to the window.
        gate.finishRestoreSessionLoad(pendingEntryCount: 1)
        gate.consumePendingRestoreEntry()
        gate.beginRestoringWindow(1)
        XCTAssertTrue(gate.isRestoreInProgress)

        // 4. Startup noise (focus, initial workspace activation) keeps deferring.
        XCTAssertFalse(gate.shouldPersistNow(reason: "focusChanged:true"))

        // 5. Restore finishes; only now may a snapshot be written.
        gate.finishRestoringWindow(1)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "focusChanged:true")
        XCTAssertTrue(gate.shouldPersistNow(reason: "workspaceSwitch"))
    }
}
