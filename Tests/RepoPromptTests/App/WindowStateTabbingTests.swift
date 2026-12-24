import AppKit
import Combine
import Observation
import os
@testable import RepoPromptApp
import RepoPromptSettingsCore
import SwiftUI
import XCTest

@MainActor
final class WindowStateTabbingTests: XCTestCase {
    func testShortcutReconciliationIgnoresWindowAndDetachedMenuChurnAndUsesLatestFileMenu() async {
        let center = NotificationCenter()
        let main = NSMenu(), windows = NSMenu(), file = NSMenu()
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = windows
        let fileItem = main.addItem(withTitle: "File", action: nil, keyEquivalent: "")
        fileItem.submenu = file
        func closeItem(in menu: NSMenu) -> NSMenuItem {
            let item = menu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
            item.keyEquivalentModifierMask = .command
            return item
        }
        let native = closeItem(in: windows)
        let original = closeItem(in: file)
        var reads = 0
        let adapter = ManagedCloseMenuShortcut(notifications: center) {
            reads += 1
            return (main, windows)
        }
        defer { withExtendedLifetime(adapter) {} }
        center.post(name: NSMenu.didBeginTrackingNotification, object: windows)
        center.post(name: NSMenu.didChangeItemNotification, object: NSMenu())
        await nextMenuTurn()
        XCTAssertEqual(original.keyEquivalent, "w")

        reads = 0
        let replacement = NSMenu()
        let current = closeItem(in: replacement)
        for _ in 0 ..< 10 {
            center.post(name: NSMenu.didChangeItemNotification, object: replacement)
        }
        fileItem.submenu = replacement
        await nextMenuTurn()
        XCTAssertEqual(reads, 1, "One deferred lookup for the burst")
        XCTAssertEqual(current.keyEquivalent, "")
        XCTAssertEqual(original.keyEquivalent, "w")
        XCTAssertEqual(native.keyEquivalent, "w")
    }

    func testWindowCommandVisibilityPublishesOnlyEffectiveChanges() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Menu-\(UUID()).json")
        let settings = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        settings.setExperimentalCommandCenter(false, commit: false)
        let display = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay
        let item = CommandCenterMenuItem(settings: settings, display: display)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        func trackTitle() {
            withObservationTracking {
                _ = item.title
            } onChange: {
                changes.withLock { $0 += 1 }
            }
        }
        XCTAssertNil(item.title)
        trackTitle()
        settings.setMCPAutoStart(!settings.mcpAutoStart(), commit: false)
        await nextMenuTurn()
        XCTAssertEqual(changes.withLock { $0 }, 0)
        settings.setExperimentalCommandCenter(true, commit: false)
        await nextMenuTurn()
        XCTAssertEqual(changes.withLock { $0 }, 1)
        XCTAssertEqual(item.title, display.title("Command Center", for: .showCommandCenter))
        trackTitle()
        settings.setExperimentalCommandCenter(false, commit: false)
        await nextMenuTurn()
        XCTAssertEqual(changes.withLock { $0 }, 2)
        XCTAssertNil(item.title)
    }

    func testVersionManagerAndShortcutDisplayTrackPropertiesIndependently() async {
        let versionManager = VersionManager()
        let popupInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = versionManager.shouldShowVersionPopup
        } onChange: {
            popupInvalidations.withLock { $0 += 1 }
        }
        versionManager.shouldShowVersionButton.toggle()
        versionManager.shouldShowWelcomeView.toggle()
        XCTAssertEqual(popupInvalidations.withLock { $0 }, 0)
        versionManager.shouldShowVersionPopup.toggle()
        XCTAssertEqual(popupInvalidations.withLock { $0 }, 1)

        let display = KeyboardShortcutBindingDisplay()
        let labelInvalidations = OSAllocatedUnfairLock(initialState: 0)
        let observerCalls = OSAllocatedUnfairLock(initialState: 0)
        let subscription = display.observeChanges {
            observerCalls.withLock { $0 += 1 }
        }
        defer { subscription.cancel() }
        withObservationTracking {
            _ = display.labels
        } onChange: {
            labelInvalidations.withLock { $0 += 1 }
        }
        let unrelatedKey = "KeyboardShortcutBindingDisplay.UnrelatedProbe.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: unrelatedKey) }
        UserDefaults.standard.set("probe", forKey: unrelatedKey)
        await nextMenuTurn()
        XCTAssertEqual(labelInvalidations.withLock { $0 }, 0)
        XCTAssertEqual(observerCalls.withLock { $0 }, 0)
    }

    func testNavigationHUDTracksQueryFlagsWithoutInvalidatingPresentation() {
        let hud = AgentNavigationHUDViewModel()
        let presentedInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = hud.isPresented
        } onChange: {
            presentedInvalidations.withLock { $0 += 1 }
        }
        // Typing a query or filtering inside the HUD must not invalidate a shell
        // observer that only reads `isPresented`.
        let emptyChanges = OSAllocatedUnfairLock(initialState: 0)
        let termChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = hud.queryIsEmpty
        } onChange: {
            emptyChanges.withLock { $0 += 1 }
        }
        hud.query = "\"\""
        XCTAssertFalse(hud.queryIsEmpty)
        XCTAssertFalse(hud.hasSearchTerms)
        XCTAssertEqual(emptyChanges.withLock { $0 }, 1)
        withObservationTracking {
            _ = hud.hasSearchTerms
        } onChange: {
            termChanges.withLock { $0 += 1 }
        }
        hud.query = "overseer"
        XCTAssertTrue(hud.hasSearchTerms)
        XCTAssertTrue(hud.filteredItems.isEmpty)
        XCTAssertEqual(termChanges.withLock { $0 }, 1)
        hud.setRoleFilter(.overseers)
        XCTAssertEqual(presentedInvalidations.withLock { $0 }, 0)
        hud.present(mode: .currentWindow) { mode, _ in
            AgentNavigationHUDSnapshot(mode: mode, title: mode.title, items: [])
        }
        XCTAssertEqual(presentedInvalidations.withLock { $0 }, 1)
        hud.dismiss()
    }

    func testMCPApprovalTracksReplacementInSameWindowIndependentlyOfRoutes() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Approval-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: url)
        let window = WindowState(
            windowStatesManager: manager,
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        let server = window.mcpServer
        server.stopServiceObservation()
        manager.setMCPApprovalHostForTesting(window.windowID)
        var snapshot = MCPService.Snapshot(
            isRunning: true,
            pendingClientID: "client",
            pendingApprovalGeneration: 1,
            pendingApprovalExecutablePath: "/first",
            diagnostics: server.diagnostics
        )
        await server.apply(snapshot)
        let contentVM = ContentViewModel(state: window)
        let approvalInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = contentVM.isMCPApprovalPresentedHere
        } onChange: {
            approvalInvalidations.withLock { $0 += 1 }
        }
        contentVM.workspaceEntryTab = .setupGuide
        contentVM.rootRoute = .workspaceEntry
        XCTAssertEqual(approvalInvalidations.withLock { $0 }, 0)
        XCTAssertTrue(contentVM.isMCPApprovalPresentedHere)
        XCTAssertEqual(contentVM.mcpApproval?.generation, 1)

        // A queued client can reuse the same name without a rendered idle frame.
        snapshot.pendingApprovalGeneration = 2
        snapshot.pendingApprovalExecutablePath = "/second"
        await server.apply(snapshot)
        XCTAssertEqual(approvalInvalidations.withLock { $0 }, 1)
        XCTAssertEqual(contentVM.mcpApproval?.generation, 2)
        XCTAssertEqual(contentVM.mcpApproval?.executablePath, "/second")

        snapshot.pendingClientID = nil
        await server.apply(snapshot)
        XCTAssertFalse(contentVM.isMCPApprovalPresentedHere)
        snapshot.pendingClientID = "next"
        snapshot.pendingApprovalGeneration = 3
        await server.apply(snapshot)
        XCTAssertEqual(contentVM.mcpApproval?.id, "next")
        XCTAssertEqual(contentVM.mcpApproval?.generation, 3)
        manager.setMCPApprovalHostForTesting(nil)
        XCTAssertFalse(contentVM.isMCPApprovalPresentedHere)
        let hostInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = contentVM.isMCPApprovalPresentedHere
        } onChange: {
            hostInvalidations.withLock { $0 += 1 }
        }
        manager.setMCPApprovalHostForTesting(window.windowID)
        XCTAssertEqual(hostInvalidations.withLock { $0 }, 1)
        XCTAssertTrue(contentVM.isMCPApprovalPresentedHere)
        window.beginClose()
        XCTAssertFalse(contentVM.isMCPApprovalPresentedHere)
        await window.tearDown()
    }

    private func nextMenuTurn() async {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.default]) { continuation.resume() }
        }
    }

    func testAttachedMainWindowsShareAutomaticTabbingIdentity() async {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }

        let firstState = WindowState()
        let secondState = WindowState()
        let firstWindow = makeTestWindow()
        let secondWindow = makeTestWindow()
        firstWindow.tabbingMode = .disallowed
        secondWindow.tabbingMode = .disallowed
        firstWindow.tabbingIdentifier = "test.first"
        secondWindow.tabbingIdentifier = "test.second"

        firstState.attachWindow(firstWindow)
        secondState.attachWindow(secondWindow)

        XCTAssertEqual(firstWindow.tabbingMode, .automatic)
        XCTAssertEqual(secondWindow.tabbingMode, .automatic)
        XCTAssertFalse(firstWindow.tabbingIdentifier.isEmpty)
        XCTAssertEqual(firstWindow.tabbingIdentifier, secondWindow.tabbingIdentifier)

        firstState.attachWindow(nil)
        secondState.attachWindow(nil)
        firstState.beginClose()
        secondState.beginClose()
        await firstState.tearDown()
        await secondState.tearDown()
    }

    private func makeTestWindow() -> NSWindow {
        NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
    }
}

/// Guards the observation scope of the process-wide `WindowStatesManager`.
///
/// `WindowStatesManager` is `@Observable` rather than `ObservableObject`, so views only re-render
/// for the specific tracked properties they read and `registryWillChange` publishes once per
/// registry mutation.
@MainActor
final class WindowStatesManagerObservationScopeTests: XCTestCase {
    #if DEBUG
        func testObservationTracksPropertiesIndependently() {
            let tempSessionURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("observation-isolation-\(UUID().uuidString).json")
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: tempSessionURL,
                startupRestorePolicy: .workspaceChooser
            )
            defer { try? FileManager.default.removeItem(at: tempSessionURL) }

            let allWindowsHits = OSAllocatedUnfairLock(initialState: 0)
            let pendingURLsHits = OSAllocatedUnfairLock(initialState: 0)
            let approvalSessionHits = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking {
                _ = manager.allWindows.count
            } onChange: {
                allWindowsHits.withLock { $0 += 1 }
            }
            withObservationTracking {
                _ = manager.pendingURLs.count
            } onChange: {
                pendingURLsHits.withLock { $0 += 1 }
            }
            withObservationTracking {
                _ = manager.mcpApprovalSessionOnlyGeneration
            } onChange: {
                approvalSessionHits.withLock { $0 += 1 }
            }

            let registryEmissions = EmissionCounter()
            let subscription = manager.registryWillChange.sink { _ in registryEmissions.count += 1 }
            defer { subscription.cancel() }

            manager.setMCPApprovalHostForTesting(42)
            manager.setMCPApprovalAlwaysAllow(false, generation: 7)
            XCTAssertEqual(allWindowsHits.withLock { $0 }, 0)
            XCTAssertEqual(pendingURLsHits.withLock { $0 }, 0)
            XCTAssertEqual(approvalSessionHits.withLock { $0 }, 1)
            XCTAssertEqual(registryEmissions.count, 0)

            manager.startupRestorePolicy = .allSavedWindows
            XCTAssertEqual(allWindowsHits.withLock { $0 }, 0)
            XCTAssertEqual(pendingURLsHits.withLock { $0 }, 0)
            XCTAssertEqual(registryEmissions.count, 1)

            // Setting the same policy again does not republish registry changes.
            manager.startupRestorePolicy = .allSavedWindows
            XCTAssertEqual(registryEmissions.count, 1)

            manager.autoRestoreWorkspacesEnabled = false
            XCTAssertEqual(manager.startupRestorePolicy, .workspaceChooser)
            XCTAssertEqual(registryEmissions.count, 2)
        }

        func testPendingURLInvalidatesItsReadersWithoutBroadcastingARegistryChange() {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Pending-\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: url)
            let hits = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking {
                _ = manager.pendingURLs.count
            } onChange: {
                hits.withLock { $0 += 1 }
            }
            let registry = EmissionCounter()
            let subscription = manager.registryWillChange.sink { _ in registry.count += 1 }
            defer { subscription.cancel() }

            manager.pendingURLs.append(url)
            XCTAssertEqual(hits.withLock { $0 }, 1)
            XCTAssertEqual(manager.pendingURLs, [url])
            XCTAssertEqual(registry.count, 0)
        }

        func testCarrierSubscriptionUsesCurrentWindowsAndDetachesRemovedWindows() async {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Carriers-\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: url)
            let window = WindowState(
                windowStatesManager: manager,
                loadStoredAPISettingsDataOnInit: false,
                automaticProviderModelDiscoveryEnabled: false
            )
            await window.workspaceManager.awaitInitialized()
            manager.allWindows = [window]

            /// Wait for the preceding carrier events on the main queue.
            func drainCarriers() async {
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }

            let events = EmissionCounter()
            let subscription = manager.sessionCarrierChanges.sink { _ in events.count += 1 }
            await drainCarriers()
            XCTAssertEqual(events.count, 1)
            window.workspaceManager.workspaces = [WorkspaceModel(name: "Carrier", repoPaths: [])]
            await drainCarriers()
            XCTAssertEqual(events.count, 2)

            manager.allWindows = []
            await drainCarriers()
            XCTAssertEqual(events.count, 3)
            window.workspaceManager.workspaces = []
            await drainCarriers()
            XCTAssertEqual(events.count, 3)
            subscription.cancel()
            window.beginClose()
            await window.tearDown()
        }

        func testRegistryObserverCanChangeTheRestorePreferenceDuringDelivery() {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Policy-\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: url,
                startupRestorePolicy: .workspaceChooser
            )
            let picker = WorkspaceWindowRegistryState(registry: manager)
            var policies: [WindowStartupRestorePolicy] = []
            let subscription = manager.registryWillChange.sink { _ in
                policies.append(picker.startupRestorePolicy)
                if policies.count == 1 {
                    XCTAssertTrue(picker.autoRestoreWorkspacesEnabled)
                    picker.autoRestoreWorkspacesEnabled = false
                }
            }
            defer { subscription.cancel() }
            picker.startupRestorePolicy = .lastActiveWindow
            XCTAssertEqual(policies, [.lastActiveWindow, .workspaceChooser])
            XCTAssertEqual(picker.startupRestorePolicy, .workspaceChooser)
            XCTAssertFalse(picker.autoRestoreWorkspacesEnabled)

            let hits = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking {
                _ = picker.startupRestorePolicy
            } onChange: {
                hits.withLock { $0 += 1 }
            }
            picker.autoRestoreWorkspacesEnabled = false
            XCTAssertEqual(hits.withLock { $0 }, 0)
            XCTAssertEqual(policies.count, 2)
            picker.autoRestoreWorkspacesEnabled = true
            XCTAssertEqual(hits.withLock { $0 }, 1)
            XCTAssertEqual(policies, [.lastActiveWindow, .workspaceChooser, .allSavedWindows])
        }
    #endif

    func testWindowNotificationRouterDeliversTargetedNotificationsAndCleansUpOnUninstall() async {
        let tempSessionURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("startup-router-\(UUID().uuidString).json")
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: tempSessionURL)
        let router = WindowNotificationRouter()
        let windowState = WindowState(
            windowStatesManager: manager,
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        defer { try? FileManager.default.removeItem(at: tempSessionURL) }

        var createPresetHits = 0
        var restartHits = 0
        router.install(
            windowState: windowState,
            onShowWizard: {},
            onShowMCPPopover: {},
            onShowCreatePresetSheet: { createPresetHits += 1 },
            onShowMCPStatusSheet: {},
            onShowRecommendationWizard: {},
            onAppWillRestartForUpdate: { restartHits += 1 }
        )

        NotificationCenter.default.post(
            name: .showCreatePresetSheet,
            object: nil,
            userInfo: ["windowID": windowState.windowID + 999]
        )
        XCTAssertEqual(createPresetHits, 0)

        NotificationCenter.default.post(
            name: .showCreatePresetSheet,
            object: nil,
            userInfo: ["windowID": windowState.windowID]
        )
        XCTAssertEqual(createPresetHits, 1)

        NotificationCenter.default.post(name: .appWillRestartForUpdate, object: nil)
        XCTAssertEqual(restartHits, 1)

        router.uninstall()
        NotificationCenter.default.post(
            name: .showCreatePresetSheet,
            object: nil,
            userInfo: ["windowID": windowState.windowID]
        )
        NotificationCenter.default.post(name: .appWillRestartForUpdate, object: nil)
        XCTAssertEqual(createPresetHits, 1)
        XCTAssertEqual(restartHits, 1)
        windowState.beginClose()
        await windowState.tearDown()
    }

    func testRegisteringWindowPublishesManagerChangeOnce() async throws {
        // Registration and unregistration persist the window session to Application Support. Only run
        // where the coordinated test runner has redirected HOME to a disposable sandbox, so a direct
        // `swift test` or Xcode run can never overwrite the user's real windowSessions.json.
        guard let sandboxRoot = ProcessInfo.processInfo.environment["REPOPROMPT_TEST_SANDBOX_ROOT"] else {
            throw XCTSkip("Requires the isolated test sandbox (run via ./conductor test)")
        }
        try XCTSkipUnless(
            WindowSessionStore.sessionFileURL().resolvingSymlinksInPath().path
                .hasPrefix(URL(fileURLWithPath: sandboxRoot).resolvingSymlinksInPath().path + "/"),
            "Window session storage is not redirected into the test sandbox"
        )

        let manager = WindowStatesManager.shared
        guard manager.pendingURLs.isEmpty else {
            return XCTFail("Precondition: no queued deep links to drain before registering")
        }

        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        let emissions = EmissionCounter()
        let subscription = manager.registryWillChange.sink { _ in emissions.count += 1 }
        let allWindowsHits = OSAllocatedUnfairLock(initialState: 0)
        let pendingURLsHits = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = manager.allWindows.count
        } onChange: {
            allWindowsHits.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = manager.pendingURLs.count
        } onChange: {
            pendingURLsHits.withLock { $0 += 1 }
        }

        manager.registerWindowState(window)

        subscription.cancel()
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        XCTAssertEqual(
            emissions.count,
            1,
            "Registering one window should publish exactly one registry change (the allWindows append)"
        )
        XCTAssertEqual(allWindowsHits.withLock { $0 }, 1)
        XCTAssertEqual(
            pendingURLsHits.withLock { $0 },
            0,
            "Empty pendingURLs should not notify pendingURLs observers during registration"
        )

        window.beginClose()
        await window.tearDown()
        manager.unregisterWindowState(window)
    }

    private final class EmissionCounter {
        var count = 0
    }
}

/// #143 (chunk 3): the per-window "Enable MCP tools for this window" switch is part of the saved
/// window session. New windows still seed from the global default; restored windows use their own
/// saved value; neither path writes the global default.
@MainActor
final class WindowSessionMCPToolsPreferenceTests: XCTestCase {
    func testLegacySnapshotDecodesWithoutPreferenceAndExplicitValuesStayPerWindow() throws {
        let workspaceID = UUID()
        let legacy = """
        {"version":1,"windows":[
          {"windowKind":"standard","workspaceID":"\(workspaceID.uuidString)","isSystemWorkspace":false,"isEphemeral":false,"lastFocused":true}
        ]}
        """
        let decodedLegacy = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(legacy.utf8))
        XCTAssertNil(decodedLegacy.windows[0].mcpToolsEnabled)

        // Two windows on the same workspace may restore different values.
        let snapshot = WindowSessionSnapshot(version: 1, windows: [
            makeEntry(workspaceID: workspaceID, mcpToolsEnabled: true),
            makeEntry(workspaceID: workspaceID, mcpToolsEnabled: false),
            makeEntry(workspaceID: workspaceID, mcpToolsEnabled: nil)
        ])
        let roundTripped = try JSONDecoder().decode(WindowSessionSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(roundTripped.windows.map(\.mcpToolsEnabled), [true, false, nil])
    }

    func testRestoredEnabledPreferenceOverridesDisabledGlobalDefaultWithoutMutatingIt() async throws {
        let window = try await makeWindow(globalDefault: false)
        XCTAssertFalse(window.mcpServer.windowToolsAreRequested)

        window.applyWindowRestoreEntry(makeEntry(workspaceID: UUID(), mcpToolsEnabled: true))
        try await waitUntil("restored preference enables tools") { window.mcpServer.windowToolsAreRequested }
        XCTAssertFalse(GlobalSettingsStore.shared.mcpAutoStart(), "Restoring a window never writes the global default")
    }

    func testRestoredDisabledPreferenceOverridesEnabledGlobalDefault() async throws {
        let window = try await makeWindow(globalDefault: true)
        try await waitUntil("global default seeds the new window") { window.mcpServer.windowToolsAreRequested }

        window.applyWindowRestoreEntry(makeEntry(workspaceID: UUID(), mcpToolsEnabled: false))
        try await waitUntil("restored preference disables tools") { !window.mcpServer.windowToolsAreRequested }
        XCTAssertTrue(GlobalSettingsStore.shared.mcpAutoStart())
    }

    func testLegacyEntryWithoutPreferenceKeepsGlobalDefaultSeeding() async throws {
        let window = try await makeWindow(globalDefault: false)
        window.applyWindowRestoreEntry(makeEntry(workspaceID: UUID(), mcpToolsEnabled: nil))
        // Give any (incorrect) transition a chance to run before asserting nothing changed.
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        XCTAssertFalse(window.mcpServer.windowToolsAreRequested)
    }

    func testLiveSessionCaptureRecordsThisWindowsSwitch() async throws {
        let window = try await makeWindow(globalDefault: false)
        let workspace = WorkspaceModel(name: "Captured", repoPaths: [NSTemporaryDirectory()])
        await window.workspaceManager.awaitInitialized()
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        window.setWorkspaceInstanceAssignment(.init(workspaceID: workspace.id, number: 1))

        XCTAssertEqual(window.sessionCaptureCandidate().entry?.mcpToolsEnabled, false)

        _ = await window.mcpServer.setWindowToolsEnabled(true)
        XCTAssertEqual(window.sessionCaptureCandidate().entry?.mcpToolsEnabled, true)
        XCTAssertFalse(GlobalSettingsStore.shared.mcpAutoStart())
    }

    func testTerminationTeardownDoesNotOverwriteCapturedPreference() async throws {
        let window = try await makeWindow(globalDefault: false)
        let workspace = WorkspaceModel(name: "Captured", repoPaths: [NSTemporaryDirectory()])
        await window.workspaceManager.awaitInitialized()
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        window.setWorkspaceInstanceAssignment(.init(workspaceID: workspace.id, number: 1))
        _ = await window.mcpServer.setWindowToolsEnabled(true)

        // Same order as quit: the synchronous termination fence pins the preference, then
        // `stopAllServers()` disables every window's tools during async teardown.
        window.freezeMCPToolsPreferenceForTermination()
        await window.mcpServer.stopServer()
        XCTAssertFalse(window.mcpServer.windowToolsAreRequested)
        XCTAssertEqual(
            window.sessionCaptureCandidate().entry?.mcpToolsEnabled,
            true,
            "Quit teardown must not be persisted as the window's MCP tools choice"
        )

        // The `applicationWillTerminate` fallback re-signals termination; it must not re-pin.
        window.freezeMCPToolsPreferenceForTermination()
        XCTAssertEqual(window.sessionCaptureCandidate().entry?.mcpToolsEnabled, true)
    }

    // MARK: - Persistence follows the requested intent, not registration state

    func testEnablingPersistsIntentWhileRegistrationIsStillPending() async throws {
        let captured = try await makeCapturedWindow()
        let window = captured.window
        let gate = RegistrationGate()
        defer { gate.release() }
        window.mcpServer.setAfterWindowToolRegistrationBeforeRetentionForTesting { [gate] in await gate.hold() }

        let enable = Task { await window.mcpServer.setWindowToolsEnabled(true) }
        try await waitUntil("registration is held") { gate.isHolding }
        XCTAssertFalse(window.mcpServer.windowToolsEnabled)
        XCTAssertEqual(captured.recorder.preferences, [true], "The intent change persists before registration completes")
        try await captured.waitForPersistedPreference(true)

        gate.release()
        _ = await enable.value
        XCTAssertEqual(captured.recorder.preferences, [true], "Registration completing is not a second user change")
    }

    func testFailedRegistrationStillPersistsTheRequestedSwitch() async throws {
        let captured = try await makeCapturedWindow()
        let window = captured.window
        window.mcpServer.setWindowToolRegistrationFailureForTesting(TestRegistrationFailure())

        let registered = await window.mcpServer.setWindowToolsEnabled(true)
        XCTAssertFalse(registered)
        XCTAssertFalse(window.mcpServer.windowToolsEnabled)
        XCTAssertTrue(window.mcpServer.windowToolsAreRequested)
        try await captured.waitForPersistedPreference(true)

        // Retrying the unchanged intent re-runs registration but is not a new change to persist.
        window.mcpServer.setWindowToolRegistrationFailureForTesting(nil)
        let retried = await window.mcpServer.setWindowToolsEnabled(true)
        XCTAssertTrue(retried)
        XCTAssertEqual(captured.recorder.preferences, [true])
    }

    func testRapidOnThenOffWhileRegistrationIsGatedPersistsFinalIntent() async throws {
        let captured = try await makeCapturedWindow()
        let window = captured.window
        let gate = RegistrationGate()
        defer { gate.release() }
        window.mcpServer.setAfterWindowToolRegistrationBeforeRetentionForTesting { [gate] in await gate.hold() }

        let enable = Task { await window.mcpServer.setWindowToolsEnabled(true) }
        try await waitUntil("registration is held") { gate.isHolding }
        // `windowToolsEnabled` stays false across both changes; the old sink saw nothing here.
        let disable = Task { await window.mcpServer.setWindowToolsEnabled(false) }
        try await waitUntil("disable intent recorded") { captured.recorder.preferences.count == 2 }
        XCTAssertEqual(captured.recorder.preferences, [true, false])
        // The debounced writer may coalesce both requests into one write of the final intent.
        try await captured.waitForPersistedPreference(false)

        gate.release()
        _ = await enable.value
        _ = await disable.value
        XCTAssertFalse(window.mcpServer.windowToolsEnabled)
        XCTAssertEqual(captured.recorder.preferences, [true, false])
    }

    func testRestoreAppliedBeforeAutoStartSeedingPersistsOnlyTheRestoredIntent() async throws {
        // No await between creating the window and applying the restore entry: the restore is
        // accepted before the auto-start seeding task runs.
        let window = try await makeWindow(globalDefault: true)
        let captured = try makeCapture(for: window)
        window.applyWindowRestoreEntry(makeEntry(workspaceID: UUID(), mcpToolsEnabled: false))

        try await waitUntil("the restored preference requested persistence") { !captured.recorder.preferences.isEmpty }
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        XCTAssertFalse(window.mcpServer.windowToolsAreRequested)
        XCTAssertEqual(captured.recorder.preferences, [false], "Global-default seeding is not a persisted per-window choice")
        try await captured.waitForPersistedPreference(false)
        XCTAssertTrue(GlobalSettingsStore.shared.mcpAutoStart(), "Restore never writes the global default")
    }

    func testTerminationTeardownDoesNotRequestPersistence() async throws {
        let captured = try await makeCapturedWindow()
        let window = captured.window
        _ = await window.mcpServer.setWindowToolsEnabled(true)
        XCTAssertEqual(captured.recorder.preferences, [true])

        captured.manager.setTerminatingForTesting(true)
        defer { captured.manager.setTerminatingForTesting(false) }
        window.freezeMCPToolsPreferenceForTermination()
        await window.mcpServer.stopServer()
        XCTAssertEqual(captured.recorder.preferences, [true], "Quit teardown is not a user change")
        XCTAssertEqual(window.sessionCaptureCandidate().entry?.mcpToolsEnabled, true)
    }

    func testClosingWindowDoesNotRequestPersistence() async throws {
        let captured = try await makeCapturedWindow()
        captured.window.beginClose()
        _ = await captured.window.mcpServer.setWindowToolsEnabled(true)
        XCTAssertEqual(captured.recorder.preferences, [], "A closing window's changes are not persisted")
    }

    // MARK: - Helpers

    @MainActor
    private final class PersistRequestRecorder {
        var entries: [WindowSessionEntry?] = []
        var preferences: [Bool?] {
            entries.map { $0?.mcpToolsEnabled }
        }
    }

    @MainActor
    private final class RegistrationGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var isHolding = false

        func hold() async {
            guard !released else { return }
            isHolding = true
            await withCheckedContinuation { continuation = $0 }
            isHolding = false
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private struct TestRegistrationFailure: Error {}

    /// A window registered with a test-owned manager whose real `persistWindowSession` path writes
    /// to a temporary session file, plus a recorder of every persistence request.
    @MainActor
    private struct CapturedWindow {
        let window: WindowState
        let manager: WindowStatesManager
        let recorder: PersistRequestRecorder
        let sessionFileURL: URL

        func waitForPersistedPreference(_ expected: Bool, timeout: TimeInterval = 10) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            var last: Bool??
            while Date() < deadline {
                if let data = try? Data(contentsOf: sessionFileURL),
                   let snapshot = try? JSONDecoder().decode(WindowSessionSnapshot.self, from: data)
                {
                    last = snapshot.windows.first?.mcpToolsEnabled
                    if last == expected { return }
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTFail("Session file never recorded mcpToolsEnabled=\(expected); last=\(String(describing: last))")
        }
    }

    private var testOwnedManagers: [WindowStatesManager] = []

    private func makeCapture(for window: WindowState) throws -> CapturedWindow {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sessionFileURL = directory.appendingPathComponent("windowSessions.json")
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: sessionFileURL)
        testOwnedManagers.append(manager)
        window.windowStatesManager = manager
        manager.registerWindowState(window)
        let recorder = PersistRequestRecorder()
        window.mcpToolsPersistRequestObserverForTesting = { [recorder] in recorder.entries.append($0) }
        addTeardownBlock { @MainActor in
            window.mcpServer.setAfterWindowToolRegistrationBeforeRetentionForTesting(nil)
            window.mcpServer.setWindowToolRegistrationFailureForTesting(nil)
            manager.unregisterWindowState(window)
            try? FileManager.default.removeItem(at: directory)
        }
        return CapturedWindow(window: window, manager: manager, recorder: recorder, sessionFileURL: sessionFileURL)
    }

    /// A window on a real (non-system) workspace, so session capture produces a live entry.
    private func makeCapturedWindow(globalDefault: Bool = false) async throws -> CapturedWindow {
        let window = try await makeWindow(globalDefault: globalDefault)
        let workspace = WorkspaceModel(name: "Captured", repoPaths: [NSTemporaryDirectory()])
        await window.workspaceManager.awaitInitialized()
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        window.setWorkspaceInstanceAssignment(.init(workspaceID: workspace.id, number: 1))
        return try makeCapture(for: window)
    }

    private func makeWindow(globalDefault: Bool) async throws -> WindowState {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(globalDefault, commit: false)
        let window = WindowState()
        addTeardownBlock { @MainActor in
            _ = await window.mcpServer.setWindowToolsEnabled(false)
            window.beginClose()
            await window.tearDown()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        return window
    }

    private func makeEntry(workspaceID: UUID, mcpToolsEnabled: Bool?) -> WindowSessionEntry {
        WindowSessionEntry(
            windowKind: .standard,
            workspaceID: workspaceID,
            workspaceName: "Saved",
            isSystemWorkspace: false,
            isEphemeral: false,
            primaryRepoPath: nil,
            lastFocused: true,
            workspaceInstanceNumber: 1,
            mcpToolsEnabled: mcpToolsEnabled
        )
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 10,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                return XCTFail("Timed out waiting for: \(description)")
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
