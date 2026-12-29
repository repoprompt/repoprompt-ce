import AppKit
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import SwiftUI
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

@MainActor
final class WindowRestoreCoordinatorTests: XCTestCase {
    private func makeEntry(
        id: UUID = UUID(),
        name: String,
        isSystem: Bool = false,
        isEphemeral: Bool = false,
        lastFocused: Bool = false,
        lastFocusedAt: Date? = nil,
        instanceNumber: Int? = 1,
        mcpToolsEnabled: Bool? = nil,
        frame: String? = nil,
        tabGroup: Int? = nil,
        restoreFailureCount: Int? = nil
    ) -> WindowSessionEntry {
        WindowSessionEntry(
            windowKind: .standard,
            workspaceID: id,
            workspaceName: name,
            isSystemWorkspace: isSystem,
            isEphemeral: isEphemeral,
            primaryRepoPath: nil,
            lastFocused: lastFocused,
            workspaceInstanceNumber: instanceNumber,
            mcpToolsEnabled: mcpToolsEnabled,
            frame: frame,
            tabGroup: tabGroup,
            lastFocusedAt: lastFocusedAt,
            restoreFailureCount: restoreFailureCount
        )
    }

    private func fastConfig(
        slotOpenTimeout: Duration = .milliseconds(300),
        launchWindowGrace: Duration = .milliseconds(150),
        settleDeadline: Duration = .seconds(3),
        maxConcurrentApplies: Int = 2
    ) -> WindowRestoreCoordinator.Configuration {
        WindowRestoreCoordinator.Configuration(
            slotOpenTimeout: slotOpenTimeout,
            launchWindowGrace: launchWindowGrace,
            settleDeadline: settleDeadline,
            maxConcurrentApplies: maxConcurrentApplies,
            pollInterval: .milliseconds(5)
        )
    }

    private func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(3),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock().now.advanced(by: timeout)
        while !condition() {
            if ContinuousClock().now >= deadline {
                XCTFail("Timed out waiting for: \(description)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Preferred entry & durable focus

    func testDurableLastFocusedAtWinsOverStaleBooleanAndRegistrationOrder() {
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let entries = [
            makeEntry(name: "A", lastFocused: true, lastFocusedAt: t1),
            makeEntry(name: "B", lastFocused: false, lastFocusedAt: t2),
            makeEntry(name: "C", lastFocused: false, lastFocusedAt: nil)
        ]
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: entries), 1)

        let legacyBoolEntries = [
            makeEntry(name: "A", lastFocused: false),
            makeEntry(name: "B", lastFocused: true),
            makeEntry(name: "C", lastFocused: false)
        ]
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: legacyBoolEntries), 1)

        let fallbackEntries = [
            makeEntry(name: "A", lastFocused: false),
            makeEntry(name: "B", lastFocused: false)
        ]
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: fallbackEntries), 0)
        XCTAssertNil(WindowRestoreCoordinator.preferredEntryIndex(in: []))
    }

    func testLegacySystemEntriesAreDecodedAndFilteredFromRestore() async throws {
        let legacySystemID = UUID()
        let persistentID = UUID()
        let legacyJSON = """
        {
          "version": 4,
          "windows": [
            {
              "windowKind": "standard",
              "workspaceID": "\(legacySystemID.uuidString)",
              "workspaceName": "Default",
              "isSystemWorkspace": true,
              "isEphemeral": false,
              "lastFocused": true
            },
            {
              "windowKind": "standard",
              "workspaceID": "\(persistentID.uuidString)",
              "workspaceName": "Real Workspace",
              "isSystemWorkspace": false,
              "isEphemeral": false,
              "lastFocused": false
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.windows.count, 2)
        XCTAssertTrue(decoded.windows[0].isSystemWorkspace)

        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        var appliedWorkspaceIDs: [UUID] = []
        coordinator.applyEntry = { _, entry, _, completion in
            if let id = entry.workspaceID {
                appliedWorkspaceIDs.append(id)
            }
            completion()
        }
        coordinator.beginLoading()
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: decoded.windows, policy: .allSavedWindows)

        try await waitUntil("coordinator settles complete") {
            coordinator.phase == .settled(.complete)
        }
        XCTAssertEqual(appliedWorkspaceIDs, [persistentID], "Legacy system entries must be skipped while persistent entries restore")
    }

    // MARK: - Multi-window opening & foreground-first

    func testLaunchWindowClaimsLastActiveBeforeOpeningRemainingWindows() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        var openedSlotIDs: [UUID] = []
        var appliedByWindow: [Int: UUID] = [:]
        var nextWindowID = 100

        coordinator.isOpenerAvailable = { true }
        coordinator.openWindow = { [weak coordinator] slotID in
            openedSlotIDs.append(slotID)
            let newID = nextWindowID
            nextWindowID += 1
            coordinator?.windowRegistered(windowID: newID, intent: .restore(slotID: slotID))
        }
        coordinator.applyEntry = { windowID, entry, _, completion in
            if let wsID = entry.workspaceID {
                appliedByWindow[windowID] = wsID
            }
            completion()
        }

        let wsA = UUID()
        let wsB = UUID()
        let wsC = UUID()
        let entries = [
            makeEntry(id: wsA, name: "A", lastFocused: false, lastFocusedAt: Date(timeIntervalSince1970: 100)),
            makeEntry(id: wsB, name: "B", lastFocused: false, lastFocusedAt: Date(timeIntervalSince1970: 200)),
            makeEntry(id: wsC, name: "C", lastFocused: true, lastFocusedAt: Date(timeIntervalSince1970: 300))
        ]

        coordinator.beginLoading()
        // Initial SwiftUI launch window registers while load is pending.
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: entries, policy: .allSavedWindows)

        try await waitUntil("coordinator settles complete") {
            coordinator.phase == .settled(.complete)
        }

        // Launch window 1 must claim C (last active) first; coordinator opens 2 windows for A and B.
        XCTAssertEqual(appliedByWindow[1], wsC)
        XCTAssertEqual(openedSlotIDs.count, 2)
        XCTAssertEqual(Set(appliedByWindow.values), [wsA, wsB, wsC])
        XCTAssertEqual(
            coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: 0),
            .completeAllEntriesConsumed
        )
    }

    func testLateNativeLaunchWindowClaimsPreferredSlotBeforeProgrammaticOpening() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .milliseconds(5)))
        var openerChecked = false
        var openerAvailable = false
        var openedSlots: [UUID] = []
        var restoredWorkspaces: [Int: UUID] = [:]
        coordinator.isOpenerAvailable = {
            openerChecked = true
            return openerAvailable
        }
        coordinator.openWindow = { [weak coordinator] slotID in
            openedSlots.append(slotID)
            coordinator?.windowRegistered(windowID: 2, intent: .restore(slotID: slotID))
        }
        coordinator.applyEntry = { windowID, entry, _, completion in
            restoredWorkspaces[windowID] = entry.workspaceID
            completion()
        }

        let other = UUID()
        let preferred = UUID()
        coordinator.beginLoading()
        coordinator.finishLoading(entries: [
            makeEntry(id: other, name: "Other"),
            makeEntry(id: preferred, name: "Preferred", lastFocused: true)
        ])
        try await waitUntil("restore waits for the SwiftUI opener") { openerChecked }
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        openerAvailable = true

        try await waitUntil("both saved windows are restored") { coordinator.phase == .settled(.complete) }
        XCTAssertEqual(restoredWorkspaces, [1: preferred, 2: other])
        XCTAssertEqual(openedSlots.count, 1)
    }

    func testLastActiveWindowPolicyRestoresOnlyLastActiveAndOpensNoExtraWindows() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        var openedCount = 0
        var appliedWorkspaces: [UUID] = []

        coordinator.isOpenerAvailable = { true }
        coordinator.openWindow = { _ in openedCount += 1 }
        coordinator.applyEntry = { _, entry, _, completion in
            if let id = entry.workspaceID { appliedWorkspaces.append(id) }
            completion()
        }

        let wsA = UUID()
        let wsB = UUID()
        let wsC = UUID()
        let entries = [
            makeEntry(id: wsA, name: "A", lastFocusedAt: Date(timeIntervalSince1970: 10)),
            makeEntry(id: wsB, name: "B", lastFocusedAt: Date(timeIntervalSince1970: 50)),
            makeEntry(id: wsC, name: "C", lastFocusedAt: Date(timeIntervalSince1970: 20))
        ]

        coordinator.beginLoading()
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: entries, policy: .lastActiveWindow)

        try await waitUntil("last-active restore settles") {
            coordinator.phase == .settled(.complete)
        }

        XCTAssertEqual(openedCount, 0)
        XCTAssertEqual(appliedWorkspaces, [wsB])
        XCTAssertTrue(coordinator.preservedEntries.isEmpty)
        XCTAssertEqual(
            coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: 0),
            .incompleteLeftoversAbandoned(count: 2)
        )
    }

    func testWorkspaceChooserPolicyDisablesRestoreWithoutOpeningWindows() {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        coordinator.disable()
        XCTAssertEqual(coordinator.phase, .settled(.disabled))
        XCTAssertFalse(coordinator.windowRegistered(windowID: 1, intent: nil))
        XCTAssertEqual(
            coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: 0),
            .dormantAutoRestoreDisabled
        )
    }

    // MARK: - Intent isolation & deep links

    func testEmptyAndMCPIntentsNeverStealRestoreSlotsBeforeOrAfterSettle() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(slotOpenTimeout: .milliseconds(80)))
        var appliedByWindow: [Int: UUID] = [:]

        coordinator.isOpenerAvailable = { true }
        // Opener never registers the second slot so it stays openable then fails.
        coordinator.openWindow = { _ in }
        coordinator.applyEntry = { windowID, entry, _, completion in
            if let id = entry.workspaceID { appliedByWindow[windowID] = id }
            completion()
        }

        let wsA = UUID()
        let wsB = UUID()
        coordinator.beginLoading()
        // Empty (Cmd+N) and MCP windows must not claim the launch slot while loading.
        XCTAssertFalse(coordinator.windowRegistered(windowID: 10, intent: .empty))
        XCTAssertFalse(coordinator.windowRegistered(windowID: 11, intent: .mcp(requestID: UUID())))
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: [makeEntry(id: wsA, name: "A"), makeEntry(id: wsB, name: "B")])

        // Still opening: Cmd+N and MCP cannot steal slot B.
        XCTAssertFalse(coordinator.windowRegistered(windowID: 12, intent: .empty))
        XCTAssertFalse(coordinator.windowRegistered(windowID: 13, intent: .mcp(requestID: UUID())))

        try await waitUntil("coordinator settles incomplete") {
            coordinator.phase == .settled(.incomplete(unopened: 1))
        }

        // After settle: Cmd+N still cannot steal preserved slot B.
        XCTAssertFalse(coordinator.windowRegistered(windowID: 14, intent: .empty))
        XCTAssertEqual(appliedByWindow, [1: wsA])
        XCTAssertEqual(coordinator.preservedEntries.map(\.workspaceID), [wsB])
        XCTAssertEqual(coordinator.preservedEntries.first?.restoreFailureCount, 1)
        XCTAssertEqual(coordinator.preservedEntries.first?.lastFocused, false)
        XCTAssertNil(coordinator.preservedEntries.first?.tabGroup)
        XCTAssertEqual(
            coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: 0),
            .incompleteLeftoversAbandoned(count: 1)
        )
    }

    func testConcurrentNavigationRechecksTheFirstDestinationAndIgnoresCancelledRequests() async {
        let navigation = WorkspaceWindowNavigation()
        let first = UUID()
        let other = UUID()
        var openCount = 0
        var existing = false
        func focusOrOpen() async {
            guard await navigation.begin(first) else { return }
            defer { navigation.end(first) }
            if !existing {
                openCount += 1
                await Task.yield()
                existing = true
            }
        }
        let acquired = await navigation.begin(first)
        XCTAssertTrue(acquired)
        let second = Task { @MainActor in await focusOrOpen() }
        let third = Task { @MainActor in await focusOrOpen() }
        let cancelled = Task { @MainActor in await navigation.begin(first) }
        let independent = await navigation.begin(other)
        XCTAssertTrue(independent)
        navigation.end(other)
        cancelled.cancel()
        let granted = await cancelled.value
        XCTAssertFalse(granted)
        XCTAssertEqual(openCount, 0)
        navigation.end(first)
        await second.value
        await third.value
        XCTAssertEqual(openCount, 1)
    }

    func testSupersededNavigationWaitsForAttachmentAndNeverDiscardsRestoredOrExplicitWindows() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: file)
        let request = UUID()
        let provisional = WindowState(openIntentOverride: .some(.mcp(requestID: request)), windowStatesManager: manager)
        let manual = WindowState(openIntentOverride: .some(.empty), windowStatesManager: manager)
        for window in [provisional, manual] {
            manager.registerWindowState(window)
            await window.workspaceManager.awaitInitialized()
            window.discardUnusedNavigationWindow()
        }
        XCTAssertNil(manual.unusedNavigationRequest)
        XCTAssertEqual(provisional.unusedNavigationRequest, request)
        XCTAssertFalse(manual.takeNavigationCloseIfReady(attached: true))
        XCTAssertTrue(provisional.takeNavigationCloseIfReady(attached: true))
        XCTAssertFalse(provisional.takeNavigationCloseIfReady(attached: true))
        provisional.discardUnusedNavigationWindow()
        _ = provisional.restoreLifetime.accept(makeEntry(name: "Intentional restore"), completion: nil)
        XCTAssertFalse(provisional.takeNavigationCloseIfReady(attached: true))
        XCTAssertNil(provisional.unusedNavigationRequest)
        XCTAssertTrue(provisional.restoreLifetime.hasPendingEntry)
        for window in [provisional, manual] {
            window.beginClose()
            await window.tearDown()
            manager.unregisterWindowState(window)
        }
    }

    func testScopedWorkspaceDeepLinkCanClaimOnlyExactMatchingSlot() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(slotOpenTimeout: .milliseconds(80)))
        var appliedByWindow: [Int: UUID] = [:]

        coordinator.isOpenerAvailable = { true }
        coordinator.openWindow = { _ in }
        coordinator.applyEntry = { windowID, entry, _, completion in
            if let id = entry.workspaceID { appliedByWindow[windowID] = id }
            completion()
        }

        let wsA = UUID()
        let wsB = UUID()
        let wsUnrelated = UUID()
        coordinator.beginLoading()
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: [makeEntry(id: wsA, name: "A"), makeEntry(id: wsB, name: "B")])

        try await waitUntil("settles incomplete with B failed") {
            coordinator.phase == .settled(.incomplete(unopened: 1))
        }

        // Deep link for unrelated workspace does not claim B.
        XCTAssertFalse(coordinator.windowRegistered(
            windowID: 20,
            intent: .mcp(requestID: UUID()),
            matchingRestoreWorkspaceID: wsUnrelated
        ))
        // Deep link for B claims B's failed slot.
        XCTAssertTrue(coordinator.windowRegistered(
            windowID: 21,
            intent: .mcp(requestID: UUID()),
            matchingRestoreWorkspaceID: wsB
        ))
        XCTAssertEqual(appliedByWindow[21], wsB)
        XCTAssertTrue(coordinator.preservedEntries.isEmpty)
    }

    @MainActor
    private final class Deadlines {
        var pending: [CheckedContinuation<Void, Never>] = []
        var delivered = 0

        func sleep(for duration: Duration) async {
            guard !Task.isCancelled else { return }
            XCTAssertEqual(duration, .seconds(90))
            // Deliver even cancelled sleeps to exercise the wake-up race.
            await withCheckedContinuation { pending.append($0) }
            delivered += 1
        }

        func drain() {
            for wake in pending {
                wake.resume()
            }
            pending.removeAll()
        }
    }

    func testProgressPastOriginalDeadlineRestoresAll51Windows() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        let entries = (1 ... 51).map { makeEntry(name: "Project \($0)") }
        var applied: [UUID?] = []
        var pending: [@MainActor () -> Void] = []
        coordinator.openWindow = { [weak coordinator] slot in
            coordinator?.windowRegistered(windowID: applied.count + 1, intent: .restore(slotID: slot))
        }
        coordinator.applyEntry = { _, entry, _, finish in
            applied.append(entry.workspaceID)
            pending.append(finish)
            XCTAssertLessThanOrEqual(pending.count, 2)
        }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: entries)
        XCTAssertFalse(coordinator.shouldPersistNow(reason: "startup"))
        try await waitUntil("initial deadline") { !deadlines.pending.isEmpty }
        for count in 2 ... 51 {
            try await waitUntil("window \(count)") { applied.count >= count }
            if count == 29 {
                let original = try XCTUnwrap(deadlines.pending.first)
                deadlines.pending.removeFirst()
                original.resume()
                try await waitUntil("original deadline delivered") { deadlines.delivered == 1 }
                guard coordinator.phase == .opening else {
                    return XCTFail("Stopped after \(applied.count) windows with \(coordinator.preservedEntries.count) unopened")
                }
                XCTAssertNil(coordinator.takeFlushableDeferredReason())
            }
            try XCTUnwrap(pending.first)()
            pending.removeFirst()
        }
        try XCTUnwrap(pending.first)()
        XCTAssertEqual(coordinator.phase, .settled(.complete))
        XCTAssertEqual(applied, entries.map(\.workspaceID))
        XCTAssertTrue(coordinator.unclaimedEntries.isEmpty)
        XCTAssertEqual(coordinator.takeFlushableDeferredReason(), "startup")
        XCTAssertNil(coordinator.takeFlushableDeferredReason())
    }

    func testStalledRestorePreservesUnopenedEntriesDespiteDuplicateAndLateCompletions() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        let entries = (1 ... 51).map { makeEntry(name: "Project \($0)") }
        var completions: [@MainActor () -> Void] = []
        coordinator.openWindow = { [weak coordinator] slot in
            coordinator?.windowRegistered(windowID: completions.count + 1, intent: .restore(slotID: slot))
        }
        coordinator.applyEntry = { _, _, _, finish in completions.append(finish) }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: entries)
        try await waitUntil("initial pair") { completions.count == 2 && deadlines.pending.count == 1 }
        let first = try XCTUnwrap(completions.first)
        first()
        try await waitUntil("replacement and refreshed deadline") {
            completions.count == 3 && deadlines.pending.count == 2
        }
        XCTAssertFalse(coordinator.shouldPersistNow(reason: "stall"))
        first()
        coordinator.windowUnregistered(windowID: 999)
        deadlines.drain()
        try await waitUntil("both timers delivered") { deadlines.delivered == 2 }
        XCTAssertEqual(coordinator.phase, .settled(.incomplete(unopened: 48)))
        XCTAssertEqual(coordinator.takeFlushableDeferredReason(), "stall")
        for finish in completions {
            finish()
        }
        XCTAssertEqual(coordinator.unclaimedEntries.map(\.workspaceID), entries.dropFirst(3).map(\.workspaceID))
        XCTAssertEqual(coordinator.preservedEntries.map(\.restoreFailureCount), Array(repeating: 1, count: 48))
        XCTAssertNil(coordinator.takeFlushableDeferredReason())
        XCTAssertTrue(coordinator.shouldPersistNow(reason: "after"))
    }

    func testClosingAnApplyingWindowGivesItsReplacementAFreshDeadline() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        var finishes: [@MainActor () -> Void] = []
        coordinator.openWindow = { [weak coordinator] slot in
            coordinator?.windowRegistered(windowID: finishes.count + 1, intent: .restore(slotID: slot))
        }
        coordinator.applyEntry = { _, _, _, finish in finishes.append(finish) }
        let entries = (1 ... 4).map { makeEntry(name: "Window \($0)") }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: entries)
        try await waitUntil("first pair") { finishes.count == 2 && deadlines.pending.count == 1 }
        coordinator.windowUnregistered(windowID: 1)
        try await waitUntil("replacement timer") { finishes.count == 3 && deadlines.pending.count == 2 }
        guard deadlines.pending.count == 2 else { return }
        deadlines.pending.removeFirst().resume()
        try await waitUntil("cancelled timer") { deadlines.delivered == 1 }
        XCTAssertEqual(coordinator.phase, .opening)
        try XCTUnwrap(finishes.first)()
        coordinator.windowUnregistered(windowID: 1)
        deadlines.drain()
        try await waitUntil("replacement timer") { deadlines.delivered == 2 }
        XCTAssertEqual(coordinator.phase, .settled(.incomplete(unopened: 1)))
        XCTAssertEqual(coordinator.unclaimedEntries.map(\.workspaceID), [entries[3].workspaceID])
    }

    func testTerminationFencesProgressOfLastWindow() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        var finish: (@MainActor () -> Void)?
        var updates = 0
        coordinator.onRestoreProgress = { updates += 1 }
        coordinator.applyEntry = { _, _, _, completion in finish = completion }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [makeEntry(name: "A")])
        try await waitUntil("sole window deadline") { deadlines.pending.count == 1 }
        coordinator.cancelForTermination()
        let before = updates
        try XCTUnwrap(finish)()
        coordinator.windowUnregistered(windowID: 1)
        deadlines.drain()
        try await waitUntil("cancelled timer") { deadlines.delivered == 1 }
        XCTAssertEqual(updates, before)
        XCTAssertEqual(coordinator.phase, .opening)
        XCTAssertFalse(coordinator.windowRegistered(windowID: 2, intent: nil))
    }

    func testTerminationKeepsDeadlineCancelledAfterLateCompletion() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        var finish: (@MainActor () -> Void)?
        coordinator.applyEntry = { _, _, _, completion in finish = completion }
        coordinator.isOpenerAvailable = { false }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        let unopened = makeEntry(name: "B")
        coordinator.finishLoading(entries: [makeEntry(name: "A"), unopened])
        try await waitUntil("deadline armed") { deadlines.pending.count == 1 }
        coordinator.cancelForTermination()
        try XCTUnwrap(finish)()
        deadlines.drain()
        try await waitUntil("cancelled deadline delivered") { deadlines.delivered == 1 }
        XCTAssertTrue(deadlines.pending.isEmpty)
        XCTAssertEqual(coordinator.phase, .opening)
        XCTAssertEqual(coordinator.unclaimedEntries, [unopened])
    }

    func testConcurrentApplyLimitHoldsUntilCapacityFrees() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(
            slotOpenTimeout: .seconds(2),
            launchWindowGrace: .milliseconds(20),
            settleDeadline: .seconds(4),
            maxConcurrentApplies: 2
        ))
        var pendingCompletions: [Int: @MainActor () -> Void] = [:]
        var openedSlots: [UUID] = []
        var nextWindowID = 10

        coordinator.isOpenerAvailable = { true }
        coordinator.openWindow = { [weak coordinator] slotID in
            openedSlots.append(slotID)
            let id = nextWindowID
            nextWindowID += 1
            coordinator?.windowRegistered(windowID: id, intent: .restore(slotID: slotID))
        }
        coordinator.applyEntry = { windowID, _, _, completion in
            pendingCompletions[windowID] = completion
        }

        let entries = [
            makeEntry(name: "A"),
            makeEntry(name: "B"),
            makeEntry(name: "C")
        ]
        coordinator.beginLoading()
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: entries, policy: .allSavedWindows)

        try await waitUntil("two applies in flight") {
            pendingCompletions.count == 2
        }
        // Sleep briefly to prove slot 3 does NOT open while 2 applies are still active.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(openedSlots.count, 1, "Only slot B should have opened while A and B are applying")

        // Finish window 1 -> capacity frees -> slot C opens.
        pendingCompletions.removeValue(forKey: 1)?()
        try await waitUntil("slot C opens and applies") {
            openedSlots.count == 2 && pendingCompletions.count == 2
        }
        for completion in pendingCompletions.values {
            completion()
        }
        pendingCompletions.removeAll()
        try await waitUntil("all three settle") {
            coordinator.phase == .settled(.complete)
        }
    }

    // MARK: - Placement & Tab Group Ordering

    func testBackgroundPresentationIsExclusiveToRestoreRequests() {
        var placement = WindowRestorePlacementPlanner.Placement()
        XCTAssertEqual(placement.presentation(for: nil), .unchanged)
        XCTAssertEqual(placement.presentation(for: .restore(slotID: UUID())), .background)
        placement.isMiniaturized = true
        XCTAssertEqual(placement.presentation(for: .restore(slotID: UUID())), .miniaturized)
        XCTAssertEqual(placement.presentation(for: nil), .miniaturized)
        XCTAssertEqual(placement.presentation(for: .mcp(requestID: UUID())), .unchanged)
        XCTAssertEqual(placement.presentation(for: .empty), .unchanged)
    }

    func testMiniaturizationRoundTripsAndVisibleLaunchWindowWins() throws {
        var minimized = makeEntry(name: "Dock", lastFocused: true, lastFocusedAt: Date())
        minimized.isMiniaturized = true
        let legacy = makeEntry(name: "Legacy")
        let data = try JSONEncoder().encode([minimized, legacy])
        let entries = try JSONDecoder().decode([WindowSessionEntry].self, from: data)
        XCTAssertEqual(entries[0].isMiniaturized, true)
        XCTAssertNil(entries[1].isMiniaturized)
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: entries), 1)
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: [minimized]), 0)
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: entries, preferVisible: false), 0)
        var planner = WindowRestorePlacementPlanner()
        XCTAssertTrue(planner.placement(for: entries[0], windowID: 1, isWindowOpen: { _ in false }).isMiniaturized)
    }

    func testInterruptedQuitPreservesUnopenedAndApplyingSlotsButHonorsCloseAndNewWindows() {
        let coordinator = WindowRestoreCoordinator()
        coordinator.applyEntry = { _, _, _, _ in }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        let applying = makeEntry(name: "Applying", tabGroup: 0)
        let pending = makeEntry(name: "Pending", tabGroup: 0)
        let added = makeEntry(name: "New", tabGroup: 0)
        coordinator.finishLoading(entries: [applying, pending])
        coordinator.cancelForTermination()
        let candidates = [
            WindowSessionCaptureCandidate(windowID: 1, entry: nil),
            WindowSessionCaptureCandidate(windowID: 2, entry: added)
        ]
        let before = coordinator.interruptedSnapshot(candidates: candidates, excluding: [], tabHosts: [0: 1])
        XCTAssertEqual(before.windows.prefix(2).map(\.workspaceID), [applying.workspaceID, pending.workspaceID])
        XCTAssertEqual(before.windows.first?.tabGroup, before.windows.dropFirst().first?.tabGroup)
        var host = applying
        host.isMiniaturized = true
        host.frame = NSStringFromRect(NSRect(x: 11, y: 22, width: 1050, height: 660))
        let moved = coordinator.interruptedSnapshot(candidates: [.init(windowID: 1, entry: host)], excluding: [], tabHosts: [0: 1])
        XCTAssertEqual(moved.windows.last?.frame, host.frame)
        XCTAssertEqual(moved.windows.last?.isMiniaturized, true)
        let after = coordinator.interruptedSnapshot(candidates: candidates, excluding: [1], tabHosts: [:])
        XCTAssertEqual(after.windows.map(\.workspaceID), [pending.workspaceID, added.workspaceID])
        XCTAssertNotEqual(after.windows.first?.tabGroup, after.windows.last?.tabGroup)
    }

    func testRestoreUsesLastActiveTabOfEachBackgroundGroupWithoutChangingSavedIndices() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        let foreground = makeEntry(name: "Foreground", lastFocused: true, lastFocusedAt: Date(timeIntervalSince1970: 80))
        let left = makeEntry(name: "Left", lastFocusedAt: Date(timeIntervalSince1970: 10), tabGroup: 4)
        let right = makeEntry(name: "Right", lastFocusedAt: Date(timeIntervalSince1970: 20), tabGroup: 4)
        var minimizedLeft = makeEntry(name: "Other left", tabGroup: 9)
        var minimizedRight = makeEntry(name: "Other right", lastFocusedAt: Date(timeIntervalSince1970: 30), tabGroup: 9)
        minimizedLeft.isMiniaturized = true
        minimizedRight.isMiniaturized = true
        var indices: [Int] = []
        coordinator.openWindow = { [weak coordinator] slot in
            coordinator?.windowRegistered(windowID: indices.count + 1, intent: .restore(slotID: slot))
        }
        coordinator.applyEntry = { _, _, index, complete in
            indices.append(index)
            complete()
        }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [foreground, left, right, minimizedLeft, minimizedRight])
        try await waitUntil("both background tab groups settle") { coordinator.phase == .settled(.complete) }
        XCTAssertEqual(indices, [0, 2, 1, 4, 3])
        XCTAssertEqual(coordinator.slots.map(\.snapshotIndex), [0, 1, 2, 3, 4])
    }

    func testInterruptedQuitDoesNotRegroupOrMoveADetachedTab() throws {
        let coordinator = WindowRestoreCoordinator()
        let first = makeEntry(name: "Host", tabGroup: 7)
        let second = makeEntry(name: "Detached", tabGroup: 7)
        let third = makeEntry(name: "Pending", tabGroup: 7)
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [first, second, third])
        coordinator.windowRegistered(windowID: 2, intent: .restore(slotID: coordinator.slots[1].id))
        coordinator.cancelForTermination()

        var host = first
        host.tabGroup = nil
        host.frame = NSStringFromRect(NSRect(x: 8, y: 16, width: 1200, height: 720))
        host.isMiniaturized = false
        var detached = second
        detached.tabGroup = nil
        detached.frame = NSStringFromRect(NSRect(x: 400, y: 220, width: 1100, height: 800))
        detached.isMiniaturized = true
        let snapshot = coordinator.interruptedSnapshot(candidates: [
            .init(windowID: 1, entry: host), .init(windowID: 2, entry: detached)
        ], excluding: [], tabHosts: [7: 1])
        let restoredHost = try XCTUnwrap(snapshot.windows.first { $0.workspaceID == host.workspaceID })
        let pending = try XCTUnwrap(snapshot.windows.first { $0.workspaceID == third.workspaceID })
        XCTAssertEqual(snapshot.windows.count, 3)
        XCTAssertNotNil(restoredHost.tabGroup)
        XCTAssertEqual(pending.tabGroup, restoredHost.tabGroup)
        XCTAssertEqual(restoredHost.frame, host.frame)
        XCTAssertEqual(pending.frame, host.frame)
        XCTAssertEqual(pending.isMiniaturized, false)
        XCTAssertEqual(snapshot.windows.first { $0.workspaceID == detached.workspaceID }, detached)
    }

    func testExplicitlySelectedTabLeadsItsGroupEvenWhenAnotherMemberHasANewerTimestamp() throws {
        var left = makeEntry(name: "Left", lastFocused: true, lastFocusedAt: Date(), tabGroup: 4)
        left.isSelectedTab = false
        var right = makeEntry(name: "Right", tabGroup: 4)
        right.isSelectedTab = true
        let data = try JSONEncoder().encode([left, right])
        let entries = try JSONDecoder().decode([WindowSessionEntry].self, from: data)
        XCTAssertEqual(entries, [left, right])
        let coordinator = WindowRestoreCoordinator()
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: entries)
        defer { coordinator.cancelForTermination() }
        XCTAssertEqual(coordinator.preferredSlotID, coordinator.slots[1].id)
        XCTAssertEqual(coordinator.slots[1].state, .applied(windowID: 1))
    }

    func testInterruptedQuitKeepsTheSelectedHostBeforeTheSecondTabArrives() {
        let left = makeEntry(name: "Left", lastFocusedAt: Date(timeIntervalSince1970: 30), tabGroup: 4)
        var right = makeEntry(name: "Right", tabGroup: 4)
        right.isSelectedTab = true
        let coordinator = WindowRestoreCoordinator()
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [left, right])
        coordinator.cancelForTermination()
        right.tabGroup = nil
        right.isSelectedTab = nil
        let saved = coordinator.interruptedSnapshot(
            candidates: [.init(windowID: 1, entry: right)], excluding: [], tabHosts: [4: 1]
        )
        XCTAssertEqual(saved.windows.map(\.workspaceName), ["Left", "Right"])
        let next = WindowRestoreCoordinator()
        next.beginLoading()
        next.windowRegistered(windowID: 2, intent: nil)
        next.finishLoading(entries: saved.windows)
        defer { next.cancelForTermination() }
        XCTAssertEqual(next.slots.first { $0.state == .applied(windowID: 2) }?.entry.workspaceID, right.workspaceID)
    }

    func testClosingATabHostKeepsPendingWindowsWithASurvivingSibling() throws {
        let first = makeEntry(name: "Host", tabGroup: 4)
        let detached = makeEntry(name: "Detached", tabGroup: 4)
        let sibling = makeEntry(name: "Sibling", tabGroup: 4)
        let pending = makeEntry(name: "Pending", tabGroup: 4)
        let coordinator = WindowRestoreCoordinator()
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [first, detached, sibling, pending])
        var planner = WindowRestorePlacementPlanner()
        for index in 0 ... 2 {
            let slot = coordinator.slots[index]
            if index > 0 { coordinator.windowRegistered(windowID: index + 1, intent: .restore(slotID: slot.id)) }
            _ = planner.placement(for: slot.entry, windowID: index + 1, tabOrderIndex: index, isWindowOpen: { _ in true })
        }
        XCTAssertEqual(planner.close(windowID: 1, survivingTabs: [99, 3]), 3)
        let next = planner.placement(for: pending, windowID: 4, tabOrderIndex: 3, isWindowOpen: { $0 != 1 })
        XCTAssertEqual(next.tabHostWindowID, 3)
        coordinator.cancelForTermination()
        var liveSibling = sibling
        liveSibling.tabGroup = nil
        liveSibling.frame = NSStringFromRect(NSRect(x: 120, y: 60, width: 1200, height: 720))
        var liveDetached = detached
        liveDetached.tabGroup = nil
        let saved = coordinator.interruptedSnapshot(
            candidates: [.init(windowID: 2, entry: liveDetached), .init(windowID: 3, entry: liveSibling)],
            excluding: [1],
            tabHosts: planner.tabHostByGroup
        )
        XCTAssertEqual(saved.windows.map(\.workspaceName), ["Sibling", "Pending", "Detached"])
        let group = try XCTUnwrap(saved.windows.first?.tabGroup)
        let restored = try XCTUnwrap(saved.windows.first { $0.workspaceID == pending.workspaceID })
        XCTAssertEqual(restored.tabGroup, group)
        XCTAssertEqual(restored.frame, liveSibling.frame)
        XCTAssertEqual(saved.windows.last, liveDetached)
        XCTAssertNil(planner.close(windowID: 3, survivingTabs: []))
        XCTAssertNil(planner.tabHostByGroup[4])
    }

    func testUnattachedNativeTabsKeepMembershipDuringAndAfterWorkspaceRestore() throws {
        let coordinator = WindowRestoreCoordinator()
        var first = makeEntry(name: "First", tabGroup: 0)
        var second = makeEntry(name: "Second", tabGroup: 0)
        second.isSelectedTab = true
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [first, second])
        coordinator.windowRegistered(windowID: 2, intent: .restore(slotID: coordinator.slots[0].id))
        coordinator.cancelForTermination()
        first.tabGroup = nil
        second.tabGroup = nil
        second.isSelectedTab = nil
        let unrelated = makeEntry(name: "Unrelated", tabGroup: 0)
        let leftovers = makeEntry(name: "Retry")
        for settled in [false, true] {
            let snapshot = coordinator.interruptedSnapshot(
                candidates: [
                    .init(windowID: 1, entry: second, awaitingTabPlacement: true),
                    .init(windowID: 2, entry: first, awaitingTabPlacement: true),
                    .init(windowID: 3, entry: unrelated)
                ],
                excluding: [],
                tabHosts: [0: 1],
                settledLeftovers: settled ? [leftovers] : nil
            )
            let windows = snapshot.windows
            XCTAssertEqual(windows.map(\.workspaceName), settled ? ["First", "Second", "Unrelated", "Retry"] : ["First", "Second", "Unrelated"])
            let group = try XCTUnwrap(windows.first?.tabGroup)
            XCTAssertEqual(windows[1].tabGroup, group)
            XCTAssertEqual(windows[1].isSelectedTab, true)
            XCTAssertNotEqual(windows[2].tabGroup, group)
        }
    }

    func testOnlyThePreferredFallbackCanTakeFocusAndOnlyWhileUnclaimed() {
        let request = MainWindowOpenIntent.restore(slotID: UUID())
        var placement = WindowRestorePlacementPlanner.Placement()
        XCTAssertEqual(placement.presentation(for: request, canPresentInitialWindow: true), .background)
        placement.isLaunchFallback = true
        XCTAssertEqual(placement.presentation(for: request, canPresentInitialWindow: false), .background)
        XCTAssertEqual(placement.presentation(for: request, canPresentInitialWindow: true), .initial)
        XCTAssertEqual(placement.presentation(for: .empty, canPresentInitialWindow: true), .unchanged)
        placement.isMiniaturized = true
        XCTAssertEqual(placement.presentation(for: request, canPresentInitialWindow: true), .miniaturized)
    }

    func testBackgroundPlacementTemporarilyBlocksFocusAndImplicitTabbing() {
        let window = RestoredWorkspaceWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.tabbingMode = .automatic
        // A hidden NSWindow may be eligible to become key without being eligible to become main.
        let canBecomeMainBeforePlacement = window.canBecomeMain
        XCTAssertTrue(window.canBecomeKey)
        for joining in [false, true] {
            RestoredWorkspaceWindow.placeInBackground(window, asTab: joining) {
                XCTAssertFalse(window.canBecomeKey)
                XCTAssertFalse(window.canBecomeMain)
                XCTAssertEqual(window.tabbingMode, joining ? .automatic : .disallowed)
            }
            XCTAssertTrue(window.canBecomeKey)
            XCTAssertEqual(window.canBecomeMain, canBecomeMainBeforePlacement)
            XCTAssertEqual(window.tabbingMode, .automatic)
            XCTAssertFalse(window.isVisible)
        }
    }

    /// The launch window is a SwiftUI scene whose sidebar runs up behind the toolbar. Workspaces
    /// restored into AppKit-built windows must look the same.
    func testRestoredWindowRunsItsSidebarUnderTheToolbarLikeTheLaunchWindow() throws {
        let controller = NSHostingController(rootView: NavigationSplitView {
            Text("Sidebar")
                .toolbar { ToolbarItem(placement: .primaryAction) { Button("New") {} } }
        } detail: {
            Text("Detail")
        })
        controller.sceneBridgingOptions = .all
        let window = RestoredWorkspaceWindow.hosting(controller)
        defer { window.contentViewController = nil }
        for _ in 0 ..< 100 where window.toolbar == nil {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        window.layoutIfNeeded()

        XCTAssertNotNil(window.toolbar, "Sanity: the split view must bridge its toolbar into the window")
        let content = try XCTUnwrap(window.contentView)
        XCTAssertGreaterThan(
            content.convert(content.bounds, to: nil).maxY, window.contentLayoutRect.maxY,
            "Content must extend behind the toolbar, as it does in the launch window"
        )
        XCTAssertFalse(window.isVisible)
    }

    func testInterruptedQuitKeepsLiveOrderOfCompletedGroup() {
        let coordinator = WindowRestoreCoordinator()
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        let first = makeEntry(name: "First", tabGroup: 0)
        let second = makeEntry(name: "Second", tabGroup: 0)
        let pending = makeEntry(name: "Pending")
        coordinator.finishLoading(entries: [first, second, pending])
        coordinator.windowRegistered(windowID: 2, intent: .restore(slotID: coordinator.slots[1].id))
        coordinator.cancelForTermination()
        let snapshot = coordinator.interruptedSnapshot(candidates: [
            .init(windowID: 2, entry: second), .init(windowID: 1, entry: first)
        ], excluding: [], tabHosts: [0: 1])
        XCTAssertEqual(snapshot.windows.filter { $0.tabGroup != nil }, [second, first])
    }

    func testPlacementPlannerKeepsExactFramesAndExplicitTabMembership() {
        var planner = WindowRestorePlacementPlanner()
        let frame = NSStringFromRect(NSRect(x: 100, y: 200, width: 1000, height: 700))

        let tab1 = makeEntry(name: "Tab1", frame: frame, tabGroup: 0)
        let tab2 = makeEntry(name: "Tab2", frame: frame, tabGroup: 0)
        let sep1 = makeEntry(name: "Sep1", frame: frame, tabGroup: nil)
        let sep2 = makeEntry(name: "Sep2", frame: frame, tabGroup: nil)

        let pTab1 = planner.placement(for: tab1, windowID: 1, tabOrderIndex: 0, isWindowOpen: { _ in true })
        XCTAssertEqual(pTab1.frame, NSRect(x: 100, y: 200, width: 1000, height: 700))
        XCTAssertNil(pTab1.tabHostWindowID)
        XCTAssertEqual(pTab1.tabOrderIndex, 0)

        let pTab2 = planner.placement(for: tab2, windowID: 2, tabOrderIndex: 1, isWindowOpen: { $0 == 1 })
        XCTAssertEqual(pTab2.tabHostWindowID, 1)
        XCTAssertEqual(pTab2.tabOrderIndex, 1)
        XCTAssertEqual(pTab2.frame, pTab1.frame)

        let pSep1 = planner.placement(for: sep1, windowID: 3, isWindowOpen: { _ in true })
        XCTAssertNil(pSep1.tabHostWindowID)
        XCTAssertEqual(pSep1.frame, pTab1.frame)

        let pSep2 = planner.placement(for: sep2, windowID: 4, isWindowOpen: { _ in true })
        XCTAssertEqual(pSep2.frame, pTab1.frame)
    }

    func testOrderedByTabGroupGroupsTabsInOnScreenTabOrder() {
        struct Item: Equatable {
            let name: String
            let group: Int?
            let tabIndex: Int?
        }
        let items = [
            Item(name: "TabB", group: 1, tabIndex: 1),
            Item(name: "Standalone", group: nil, tabIndex: nil),
            Item(name: "TabA", group: 1, tabIndex: 0),
            Item(name: "TabC", group: 1, tabIndex: 2)
        ]
        let ordered = WindowSessionSnapshotBuilder.orderedByTabGroup(
            items,
            group: \.group,
            tabIndex: \.tabIndex
        )
        XCTAssertEqual(ordered.map(\.name), ["TabA", "TabB", "TabC", "Standalone"])
    }

    // MARK: - End-to-End Manager + Disk Safety + Policy

    func testManagerOpensMissingWindowsFromPersistedSnapshotThroughRealRegistration() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowRestoreIntegration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionURL = tempDir.appendingPathComponent("windowSessions.json")
        let wsA = UUID()
        let wsB = UUID()
        let wsC = UUID()
        let saved = WindowSessionSnapshot(version: 5, windows: [
            makeEntry(id: wsA, name: "Alpha", lastFocused: false, lastFocusedAt: Date(timeIntervalSince1970: 100)),
            makeEntry(id: wsB, name: "Beta", lastFocused: false, lastFocusedAt: Date(timeIntervalSince1970: 200)),
            makeEntry(id: wsC, name: "Gamma", lastFocused: true, lastFocusedAt: Date(timeIntervalSince1970: 300))
        ])
        try JSONEncoder().encode(saved).write(to: sessionURL, options: .atomic)

        var openedIntents: [MainWindowOpenIntent] = []
        var createdWindows: [WindowState] = []
        weak var weakManager: WindowStatesManager?

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            startupRestorePolicy: .allSavedWindows,
            restoreConfiguration: fastConfig(slotOpenTimeout: .seconds(2), launchWindowGrace: .milliseconds(50), settleDeadline: .seconds(5)),
            openMainWindow: { intent in
                openedIntents.append(intent)
                Task { @MainActor in
                    guard let manager = weakManager else { return }
                    let child = WindowState(openIntentOverride: .some(intent), windowStatesManager: manager)
                    createdWindows.append(child)
                    manager.registerWindowState(child)
                }
            },
            isOpenerAvailable: { true }
        )
        weakManager = manager

        // Register ONLY the single SwiftUI launch window (intent == nil).
        let launchWindow = WindowState(openIntentOverride: .some(nil), windowStatesManager: manager)
        createdWindows.append(launchWindow)
        manager.registerWindowState(launchWindow)

        manager.loadWindowRestoreSessionIfNeeded()

        try await waitUntil("manager restores all three windows and settles") {
            manager.restoreCoordinatorPhaseForTesting == .settled(.complete)
        }

        XCTAssertEqual(openedIntents.count, 2, "Coordinator must request the 2 missing windows")
        XCTAssertTrue(openedIntents.allSatisfy {
            if case .restore = $0 { true } else { false }
        })
        XCTAssertEqual(manager.allWindows.count, 3)
        XCTAssertEqual(launchWindow.protectedRestoreEntryForTesting?.workspaceID, wsC, "Launch window claims last-active workspace C first")

        // A user Cmd+N (.empty) window after restore must not receive any restore entry.
        let manualWindow = WindowState(openIntentOverride: .some(.empty), windowStatesManager: manager)
        createdWindows.append(manualWindow)
        manager.registerWindowState(manualWindow)
        XCTAssertNil(manualWindow.protectedRestoreEntryForTesting)

        for window in createdWindows {
            window.beginClose()
            await window.tearDown()
            manager.unregisterWindowState(window)
        }
    }

    func testUnreadableSessionFileIsMovedAsideAndPreserved() async throws {
        for policy in WindowStartupRestorePolicy.allCases {
            try await assertUnreadableSnapshotBackedUp(policy: policy)
        }
    }

    private func assertUnreadableSnapshotBackedUp(policy: WindowStartupRestorePolicy) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowRestoreCorrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionURL = tempDir.appendingPathComponent("windowSessions.json")
        let corruptPayload = Data("{ not valid json !!!".utf8)
        try corruptPayload.write(to: sessionURL, options: .atomic)

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            startupRestorePolicy: policy,
            restoreConfiguration: fastConfig()
        )
        manager.loadWindowRestoreSessionIfNeeded()

        let expectedPhase: WindowRestoreCoordinator.Phase = policy.restoresSavedWindows
            ? .settled(.nothingToRestore)
            : .settled(.disabled)
        try await waitUntil("window session safety check settles for \(policy)") {
            manager.restoreCoordinatorPhaseForTesting == expectedPhase
        }

        let files = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
        let backups = files.filter { $0.lastPathComponent.hasPrefix("windowSessions.corrupt-") }
        XCTAssertEqual(backups.count, 1, "Unreadable session file must be moved aside into a backup")
        if let backup = backups.first {
            XCTAssertEqual(try Data(contentsOf: backup), corruptPayload)
        }
        XCTAssertFalse(manager.isSessionWritesSuppressedForTesting)
    }

    func testNewerVersionSessionFileIsNeverOverwritten() async throws {
        for policy in WindowStartupRestorePolicy.allCases {
            try await assertNewerSnapshotPreserved(policy: policy)
        }
    }

    private func assertNewerSnapshotPreserved(policy: WindowStartupRestorePolicy) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowRestoreNewer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionURL = tempDir.appendingPathComponent("windowSessions.json")
        let futurePayload = Data(#"{"version": 99, "windows": [{"futureField": true}]}"#.utf8)
        try futurePayload.write(to: sessionURL, options: .atomic)

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            startupRestorePolicy: policy,
            restoreConfiguration: fastConfig()
        )
        manager.loadWindowRestoreSessionIfNeeded()
        await manager.persistWindowSessionImmediately(reason: "testAttemptOverwriteDuringLoad")

        let expectedPhase: WindowRestoreCoordinator.Phase = policy.restoresSavedWindows
            ? .settled(.nothingToRestore)
            : .settled(.disabled)
        try await waitUntil("window session safety check settles for \(policy)") {
            manager.restoreCoordinatorPhaseForTesting == expectedPhase
        }

        XCTAssertTrue(manager.isSessionWritesSuppressedForTesting)
        await manager.persistWindowSessionImmediately(reason: "testAttemptOverwrite")
        XCTAssertEqual(try Data(contentsOf: sessionURL), futurePayload, "Newer-version snapshot must remain byte-identical")
    }

    func testStartupRestorePolicySyncsWithLegacyAutoRestoreBool() {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("windowSessions-policy-\(UUID().uuidString).json")
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: tempURL,
            startupRestorePolicy: .workspaceChooser
        )
        XCTAssertEqual(manager.startupRestorePolicy, .workspaceChooser)
        XCTAssertFalse(manager.autoRestoreWorkspacesEnabled)

        manager.startupRestorePolicy = .lastActiveWindow
        XCTAssertTrue(manager.autoRestoreWorkspacesEnabled)

        manager.autoRestoreWorkspacesEnabled = false
        XCTAssertEqual(manager.startupRestorePolicy, .workspaceChooser)

        manager.autoRestoreWorkspacesEnabled = true
        XCTAssertEqual(manager.startupRestorePolicy, .allSavedWindows)
    }

    func testAuthorityBackedWorkspaceManagerSkipsSynchronousLegacyCorpusScanOnInit() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuthorityNoLegacyCorpus-\(UUID().uuidString)", isDirectory: true)
        let storageDir = tempDir.appendingPathComponent("workspaces", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let previousStorage = UserDefaults.standard.object(forKey: "GlobalCustomStorageURL")
        UserDefaults.standard.set(storageDir.path, forKey: "GlobalCustomStorageURL")
        defer {
            if let previousStorage {
                UserDefaults.standard.set(previousStorage, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
        }

        let ws = WorkspaceModel(name: "LegacyGhost", repoPaths: [])
        let wsDir = storageDir.appendingPathComponent(
            DomainWorkspaceStoragePath.directoryName(name: ws.name, id: ws.id),
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(ws).write(to: wsDir.appendingPathComponent("workspace.json"))
        let indexEntry = WorkspaceIndexEntry(
            id: ws.id,
            name: ws.name,
            customStoragePath: nil,
            isSystemWorkspace: false,
            isHiddenInMenus: false
        )
        try JSONEncoder().encode([indexEntry]).write(to: storageDir.appendingPathComponent("workspacesIndex.json"))

        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: "no-legacy-corpus-\(UUID().uuidString)",
            storageDirectory: tempDir.appendingPathComponent("runtime"),
            workspaceStorageDirectory: storageDir,
            eventDirectory: tempDir.appendingPathComponent("events"),
            temporaryDirectory: tempDir.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        // Hold authority bootstrap so the bridge cannot project asynchronously before we assert.
        let gate = AsyncStream<Void>.makeStream()
        await runtime.workspaceStore.testSetBeforeBootstrapPersistence {
            for await _ in gate.stream {
                break
            }
        }
        defer {
            gate.continuation.finish()
        }

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: tempDir.appendingPathComponent("windowSessions.json"),
            startupRestorePolicy: .workspaceChooser
        )
        let window = WindowState(
            openIntentOverride: .some(nil),
            windowStatesManager: manager,
            domainRuntime: runtime
        )

        XCTAssertTrue(
            window.workspaceManager.workspaces.isEmpty,
            "Authority-backed WorkspaceManagerViewModel.init must not synchronously load legacy workspaceIndex.json rows on MainActor"
        )

        gate.continuation.finish()
        window.beginClose()
        await window.tearDown()
        _ = await runtime.shutdown()
    }

    func testAcceptedIncompleteCatalogDoesNotReleaseRestoreCompletionWhileAwaitingInit() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("IncompleteAcceptedCatalogRestore-\(UUID().uuidString)", isDirectory: true)
        let storageDir = tempDir.appendingPathComponent("workspaces", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let previousStorage = UserDefaults.standard.object(forKey: "GlobalCustomStorageURL")
        UserDefaults.standard.set(storageDir.path, forKey: "GlobalCustomStorageURL")
        defer {
            if let previousStorage {
                UserDefaults.standard.set(previousStorage, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
        }

        var system = WorkspaceModel(name: "Default", repoPaths: [])
        system.isSystemWorkspace = true
        let available = WorkspaceModel(name: "Available", repoPaths: [])
        let missingID = UUID()
        let missing = WorkspaceModel(id: missingID, name: "Missing", repoPaths: [])

        for ws in [system, available] {
            let dir = storageDir.appendingPathComponent(
                DomainWorkspaceStoragePath.directoryName(name: ws.name, id: ws.id),
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONEncoder().encode(ws).write(to: dir.appendingPathComponent("workspace.json"))
        }
        let indexEntries = [system, available, missing].map {
            WorkspaceIndexEntry(
                id: $0.id,
                name: $0.name,
                customStoragePath: nil,
                isSystemWorkspace: $0.isSystemWorkspace,
                isHiddenInMenus: $0.isHiddenInMenus
            )
        }
        try JSONEncoder().encode(indexEntries).write(to: storageDir.appendingPathComponent("workspacesIndex.json"))

        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: "incomplete-accepted-\(UUID().uuidString)",
            storageDirectory: tempDir.appendingPathComponent("runtime"),
            workspaceStorageDirectory: storageDir,
            eventDirectory: tempDir.appendingPathComponent("events"),
            temporaryDirectory: tempDir.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: tempDir.appendingPathComponent("windowSessions.json"),
            startupRestorePolicy: .workspaceChooser
        )
        let window = WindowState(
            openIntentOverride: .some(nil),
            windowStatesManager: manager,
            domainRuntime: runtime
        )
        XCTAssertTrue(window.workspaceManager.isInitialized)
        XCTAssertNil(window.workspaceManager.activeWorkspaceID)

        var completedCount = 0
        window.applyWindowRestoreEntry(makeEntry(id: available.id, name: available.name)) {
            completedCount += 1
        }

        // Wait until the accepted incomplete catalog arrives and restore dispatches directly to `available`.
        try await waitUntil("restore completes with accepted incomplete catalog") {
            completedCount == 1
        }
        XCTAssertTrue(window.workspaceManager.hasAcceptedDomainCatalogForRestoration)
        XCTAssertNotNil(window.workspaceManager.workspaceChooserPresentation.failure)
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, available.id)

        window.beginClose()
        await window.tearDown()
        _ = await runtime.shutdown()
    }
}

#if DEBUG
    @MainActor
    final class WindowRestoreInstanceAssignmentTests: XCTestCase {
        func testLastActiveRestoreKeepsItsOwnNumberWhenAnEarlierSlotWasOmitted() async throws {
            try await assertRestoredInstanceNumbers(policy: .lastActiveWindow, saved: [1, 2], expected: [2])
        }

        func testForegroundFirstRestoreReservesBothNumbersBeforeEitherActivation() async throws {
            try await assertRestoredInstanceNumbers(
                policy: .allSavedWindows,
                saved: [1, 2],
                expected: [2, 1],
                expectedUnrelated: 3
            )
        }

        func testDuplicateSavedNumbersAreAssignedOnlyOnce() async throws {
            try await assertRestoredInstanceNumbers(policy: .allSavedWindows, saved: [1, 1], expected: [1, 2])
        }

        private func assertRestoredInstanceNumbers(
            policy: WindowStartupRestorePolicy,
            saved: [Int],
            expected: [Int],
            expectedUnrelated: Int? = nil
        ) async throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("WindowRestoreInstances-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let sessionURL = directory.appendingPathComponent("windowSessions.json")
            let workspace = WorkspaceModel(name: "Saved Workspace", repoPaths: [])
            let entries = saved.enumerated().map { index, number in
                WindowSessionEntry(
                    windowKind: .standard,
                    workspaceID: workspace.id,
                    workspaceName: workspace.name,
                    isSystemWorkspace: false,
                    isEphemeral: false,
                    primaryRepoPath: nil,
                    lastFocused: index == saved.count - 1,
                    workspaceInstanceNumber: number
                )
            }
            let snapshot = WindowSessionSnapshot(version: WindowSessionSnapshotBuilder.currentVersion, windows: entries)
            try JSONEncoder().encode(snapshot).write(to: sessionURL, options: .atomic)

            weak var owner: WindowStatesManager?
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: sessionURL,
                startupRestorePolicy: policy,
                openMainWindow: { intent in
                    guard let owner else { return }
                    let window = WindowState(openIntentOverride: .some(intent), windowStatesManager: owner)
                    owner.registerWindowState(window)
                }
            )
            owner = manager
            addTeardownBlock { @MainActor in
                manager.setTerminatingForTesting(true)
                for window in manager.allWindows {
                    window.beginClose()
                    await window.tearDown()
                    manager.unregisterWindowState(window)
                }
                try FileManager.default.removeItem(at: directory)
            }

            let launch = WindowState(openIntentOverride: .some(nil), windowStatesManager: manager)
            manager.registerWindowState(launch)
            manager.loadWindowRestoreSessionIfNeeded()
            try await AsyncTestWait.waitUntil("assign saved window slots") {
                manager.allWindows.count == expected.count
                    && manager.allWindows.allSatisfy { $0.protectedRestoreEntryForTesting?.workspaceID == workspace.id }
            }

            XCTAssertEqual(manager.allWindows.first?.windowID, launch.windowID)
            // This synthetic workspace is absent from the catalog. Drive allocation explicitly
            // after real window registration so activation ordering is independent of hydration.
            if let expectedUnrelated {
                let unrelated = WindowState.reserveWindowIDForTesting()
                XCTAssertEqual(manager.recordWorkspaceSwitch(forWindowID: unrelated, to: workspace), expectedUnrelated)
            }
            let actual = manager.allWindows.compactMap { manager.recordWorkspaceSwitch(forWindowID: $0.windowID, to: workspace) }
            XCTAssertEqual(actual, expected)
        }
    }
#endif
