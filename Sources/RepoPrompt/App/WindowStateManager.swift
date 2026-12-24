import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import RepoPromptPersistence
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import RepoPromptShared

//
//  WindowStateManager.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-03-24.
//

import Combine
import Foundation
import KeyboardShortcuts
import Observation
import os
import RepoPromptDomainRuntime
import SwiftUI

/// Guards `windowSessions.json` writes while the startup restore session is still
/// loading from disk or being applied to windows.
///
/// After a crash, the last persisted snapshot is the only surviving record of the
/// user's session. Early-launch persistence requests (window registration, focus
/// changes, initial workspace activation) would otherwise capture the transient
/// default/system-workspace state and overwrite that snapshot before restore runs,
/// permanently losing the session — and with it the workspace whose agent/oracle
/// settings the user expects to come back. Requests that arrive during restore are
/// deferred and flushed once restore is idle.
struct WindowSessionRestorePersistenceGate {
    private(set) var isRestoreSessionLoadPending = false
    private(set) var pendingRestoreEntryCount = 0
    private(set) var restoringWindowIDs: Set<Int> = []
    private(set) var deferredPersistReason: String?

    var isRestoreInProgress: Bool {
        isRestoreSessionLoadPending || pendingRestoreEntryCount > 0 || !restoringWindowIDs.isEmpty
    }

    /// A failed catalog can release persistence before its accepted restore entry executes.
    /// Absence requires both the persistence gate and every accepted restore execution to finish.
    func oversightTopologyState(hasPendingWindowExecution: Bool, abandonedEntryCount: Int) -> AgentSessionOversightRestoreTopologyState {
        guard !isRestoreInProgress, !hasPendingWindowExecution else { return .pending }
        guard abandonedEntryCount == 0 else { return .incompleteLeftoversAbandoned(count: abandonedEntryCount) }
        return .completeAllEntriesConsumed
    }

    mutating func beginRestoreSessionLoad() {
        isRestoreSessionLoadPending = true
    }

    /// Marks the snapshot load complete while counting every loaded restore entry as
    /// in-progress — including entries whose windows have not registered yet. Those
    /// leftover entries keep the gate held so a persist from an already-restored
    /// window cannot write a partial (e.g. one-window) snapshot over the
    /// crash-surviving multi-window session.
    mutating func finishRestoreSessionLoad(pendingEntryCount: Int) {
        isRestoreSessionLoadPending = false
        pendingRestoreEntryCount = max(0, pendingEntryCount)
    }

    /// Marks one pending restore entry as handed to a window. Pair with
    /// `beginRestoringWindow(_:)` so the entry stays accounted for while it applies.
    mutating func consumePendingRestoreEntry() {
        pendingRestoreEntryCount = max(0, pendingRestoreEntryCount - 1)
    }

    /// Gives up waiting for windows that never registered to claim their leftover
    /// entries, reopening persistence so it is not disabled for the rest of the run.
    mutating func abandonPendingRestoreEntries() {
        pendingRestoreEntryCount = 0
    }

    mutating func beginRestoringWindow(_ windowID: Int) {
        restoringWindowIDs.insert(windowID)
    }

    mutating func finishRestoringWindow(_ windowID: Int) {
        restoringWindowIDs.remove(windowID)
    }

    /// Returns true when a persist may proceed immediately. Otherwise the request
    /// is recorded (latest reason wins) so it can be flushed after restore.
    mutating func shouldPersistNow(reason: String) -> Bool {
        guard isRestoreInProgress else { return true }
        deferredPersistReason = reason
        return false
    }

    /// Returns the deferred persist reason exactly once, and only when restore is idle.
    mutating func takeFlushableDeferredReason() -> String? {
        guard !isRestoreInProgress, let reason = deferredPersistReason else { return nil }
        deferredPersistReason = nil
        return reason
    }
}

/// Lock-backed window topology snapshot for off-main MCP routing and admission paths.
struct WindowRoutingSnapshot: Equatable {
    let windowCount: Int
    let openWindowIDs: Set<Int>

    static let empty = WindowRoutingSnapshot(windowCount: 0, openWindowIDs: [])

    var isMultiWindowModeEffectivelyActive: Bool {
        windowCount > 1
    }

    func hasWindow(id: Int) -> Bool {
        openWindowIDs.contains(id)
    }

    func permitsActiveWindowSelection(connectedWindowCount: Int?) -> Bool {
        windowCount == 1 || (isMultiWindowModeEffectivelyActive && connectedWindowCount == 1)
    }
}

/// Lock-backed holder for window topology snapshots readable off `@MainActor`.
final class WindowRoutingSnapshotStore: Sendable {
    fileprivate static let processWindows = WindowRoutingSnapshotStore()
    private let lock = OSAllocatedUnfairLock<WindowRoutingSnapshot>(initialState: .empty)

    static func sharedSnapshot() -> WindowRoutingSnapshot {
        processWindows.snapshot
    }

    var snapshot: WindowRoutingSnapshot {
        lock.withLock { $0 }
    }

    @MainActor
    fileprivate func update(windows: [WindowState]) {
        let next = WindowRoutingSnapshot(windowCount: windows.count, openWindowIDs: Set(windows.map(\.windowID)))
        lock.withLock { $0 = next }
    }
}

enum WindowSessionStore {
    static func sessionFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent(MCPFilesystemIdentity.current.applicationStateDirectoryName, isDirectory: true)
        return base.appendingPathComponent("windowSessions.json")
    }
}

actor WindowSessionDiskWriter {
    private let fileURL: URL
    private var pendingTask: Task<Void, Never>?
    private var writeGeneration: UInt64 = 0

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func scheduleWrite(_ snapshot: WindowSessionSnapshot) {
        pendingTask?.cancel()
        writeGeneration += 1
        let generation = writeGeneration
        pendingTask = Task { [self, snapshot, generation] in
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await performScheduledWrite(snapshot, generation: generation)
        }
    }

    func writeImmediately(_ snapshot: WindowSessionSnapshot) {
        pendingTask?.cancel()
        pendingTask = nil
        writeGeneration += 1
        writeToDisk(snapshot)
    }

    private func performScheduledWrite(_ snapshot: WindowSessionSnapshot, generation: UInt64) {
        guard generation == writeGeneration else { return }
        pendingTask = nil
        writeToDisk(snapshot)
    }

    private func writeToDisk(_ snapshot: WindowSessionSnapshot) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        do {
            try AppProfileLocations.current.validateMetadataFile(fileURL)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("Failed to write window session snapshot: \(error)")
        }
    }

    private struct VersionProbe: Decodable {
        let version: Int
    }

    func loadResult() -> WindowSessionLoadResult {
        #if DEBUG
            let startMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            #if DEBUG
                if let startMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.sessionDiskLoad status=missing duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path)"
                    )
                }
            #endif
            return .missing
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            if let probe = try? decoder.decode(VersionProbe.self, from: data),
               probe.version > WindowSessionSnapshotBuilder.currentVersion
            {
                #if DEBUG
                    if let startMS {
                        WorkspaceRestorePerfLog.log(
                            "restore.sessionDiskLoad status=unsupportedVersion version=\(probe.version) maxSupported=\(WindowSessionSnapshotBuilder.currentVersion) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path)"
                        )
                    }
                #endif
                return .unsupportedVersion(probe.version)
            }
            let snapshot = try decoder.decode(WindowSessionSnapshot.self, from: data)
            #if DEBUG
                if let startMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.sessionDiskLoad status=success version=\(snapshot.version) entries=\(snapshot.windows.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path)"
                    )
                }
            #endif
            return .loaded(snapshot)
        } catch {
            let backupURL = moveAsideUnreadableSessionFile()
            #if DEBUG
                if let startMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.sessionDiskLoad status=unreadable backedUp=\(backupURL != nil) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path) error=\(String(describing: error))"
                    )
                }
            #endif
            return .unreadable(backupURL: backupURL)
        }
    }

    func load() -> WindowSessionSnapshot? {
        loadResult().snapshot
    }

    private func moveAsideUnreadableSessionFile() -> URL? {
        let timestamp = Int(Date().timeIntervalSince1970)
        let directory = fileURL.deletingLastPathComponent()
        let baseName = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let backupURL = directory.appendingPathComponent("\(baseName).corrupt-\(timestamp)-\(UUID().uuidString.prefix(8))\(suffix)")
        do {
            try AppProfileLocations.current.validateMetadataFile(fileURL)
            try AppProfileLocations.current.validateMetadataFile(backupURL)
            try FileManager.default.moveItem(at: fileURL, to: backupURL)
            return backupURL
        } catch {
            print("Failed to move aside unreadable window session snapshot: \(error)")
            return nil
        }
    }
}

/// Manages all the open WindowState objects, letting you easily
/// find the "latest" one or broadcast to all windows if needed.
@MainActor
@Observable
final class WindowStatesManager {
    private final class WeakWindowState {
        weak var value: WindowState?

        init(_ value: WindowState) {
            self.value = value
        }
    }

    /// 🚀 Single, shared instance for the entire app
    static let shared: WindowStatesManager = {
        let manager = WindowStatesManager()
        WorkspaceWindowRegistryAccess.currentProvider = { manager }
        SettingsProviderRuntimeAccess.install(manager)
        return manager
    }()

    /// One gateway per application window catalog. Truly lazy backing keeps Remote
    /// Keychain and ServiceManagement work out of cold launch, ordinary tests, and
    /// shutdown paths whenever Remote is disabled.
    @ObservationIgnored private var _remoteGatewayController: RemoteGatewayController?
    var remoteGatewayController: RemoteGatewayController {
        if let existing = _remoteGatewayController {
            return existing
        }
        let controller = RemoteGatewayController()
        _remoteGatewayController = controller
        return controller
    }

    /// Returns the Remote gateway controller only if it was already instantiated.
    var initializedRemoteGatewayController: RemoteGatewayController? {
        _remoteGatewayController
    }

    /// App-global bundled router registry plus shared backend credential/readiness authorities.
    let modelRouterRuntime = AgentTaskRouterRuntime()

    /// Coordinates post-presentation foreground housekeeping so Dock clicks and app switches
    /// present windows immediately before update, quota, and notification probes run.
    let activationCoordinator = AppActivationCoordinator()

    /// Default-off, app-scoped usage observers; construction starts no provider process.
    let providerQuotaRuntime: ProviderQuotaRuntime

    /// Serializes workspace activation and deletion claims across every app window.
    let workspaceActivityCoordinator = WorkspaceActivityCoordinator()

    /// Flag indicating the app is terminating. When true, observation-triggering
    /// operations should be skipped to prevent EXC_BAD_ACCESS crashes during shutdown.
    /// This is checked by views and view models before triggering updates.
    @ObservationIgnored private(set) var isTerminating = false

    /// Prevent accidental secondary instances
    let agentRuntimeStore: AgentSessionRuntimeStore

    private init(
        windowSessionFileURL: URL = WindowSessionStore.sessionFileURL(),
        agentRuntimeStore: AgentSessionRuntimeStore? = nil,
        touchesProcessWideState: Bool = true,
        startupRestorePolicyOverride: WindowStartupRestorePolicy? = nil,
        restoreConfiguration: WindowRestoreCoordinator.Configuration = WindowRestoreCoordinator.Configuration(),
        openMainWindow: ((MainWindowOpenIntent) throws -> Void)? = nil,
        discardPendingIntent: ((MainWindowOpenIntent) -> Void)? = nil,
        isOpenerAvailable: (() -> Bool)? = nil,
        openMainWindowTimeout: Duration = AppWindowOpener.pendingIntentLifetime
    ) {
        self.agentRuntimeStore = agentRuntimeStore ?? .shared
        self.touchesProcessWideState = touchesProcessWideState
        providerQuotaRuntime = ProviderQuotaRuntime(
            activationCoordinator: touchesProcessWideState ? activationCoordinator : nil
        )
        routingSnapshotStore = touchesProcessWideState ? .processWindows : WindowRoutingSnapshotStore()
        customOpenMainWindow = openMainWindow
        customDiscardPendingIntent = discardPendingIntent
        customIsOpenerAvailable = isOpenerAvailable
        self.openMainWindowTimeout = openMainWindowTimeout
        windowSessionWriter = WindowSessionDiskWriter(fileURL: windowSessionFileURL)
        restoreCoordinator = WindowRestoreCoordinator(configuration: restoreConfiguration)
        modelRouterRuntime.usageBalancer = providerQuotaRuntime.usageAdvisor

        let initialPolicy = startupRestorePolicyOverride ?? Self.loadStoredStartupRestorePolicy()
        isSyncingRestorePreference = true
        startupRestorePolicy = initialPolicy
        autoRestoreWorkspacesEnabled = initialPolicy.restoresSavedWindows
        isSyncingRestorePreference = false

        configureRestoreCoordinator()

        if touchesProcessWideState {
            let settingsObservation = GlobalSettingsStore.shared.observeChanges { [weak self] _ in
                self?.scheduleKeyboardShortcutsStateUpdate()
            }
            AnyCancellable { settingsObservation.cancel() }.store(in: &focusCancellables)
            // Release Carbon reservations immediately when another application takes focus.
            NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
                .sink { _ in KeyboardShortcuts.isEnabled = false }
                .store(in: &focusCancellables)
            for name in [
                NSApplication.didBecomeActiveNotification,
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification
            ] {
                NotificationCenter.default.publisher(for: name)
                    .sink { [weak self] _ in self?.scheduleKeyboardShortcutsStateUpdate() }
                    .store(in: &focusCancellables)
            }
            for name in WindowPresentationVisibility.windowNotifications + WindowPresentationVisibility.applicationNotifications + [
                NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification
            ] {
                NotificationCenter.default.publisher(for: name)
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in self?.scheduleMCPApprovalHostUpdate() }
                    .store(in: &focusCancellables)
            }
            updateKeyboardShortcutsState()
        }
    }

    nonisolated let routingSnapshotStore: WindowRoutingSnapshotStore
    @ObservationIgnored private let allWindowsSubject = CurrentValueSubject<[WindowState], Never>([])
    @ObservationIgnored private let registryChangesSubject = PassthroughSubject<Void, Never>()
    /// Only selected peer transcripts subscribe. Each resolver uses the carrier index for its own session.
    @ObservationIgnored lazy var sessionCarrierChanges: AnyPublisher<Void, Never> = allWindowsSubject.map { windows in
        Publishers.MergeMany(windows.map { window in
            window.workspaceManager.events.workspacesChanges.dropFirst().map { _ in () }
        }).prepend(())
    }
    .switchToLatest()
    .receive(on: DispatchQueue.main)
    .share()
    .eraseToAnyPublisher()

    /// All active windows in the order they were created
    var allWindows: [WindowState] = [] {
        didSet {
            routingSnapshotStore.update(windows: allWindows)
            modelRoutingWindowIndexes = Dictionary(
                allWindows.enumerated().map { ($1.windowID, $0) },
                uniquingKeysWith: { _, _ in -1 }
            )
            allWindowsSubject.send(allWindows)
            registryChangesSubject.send()
            scheduleMCPApprovalHostUpdate()
        }
    }

    private(set) var mcpApprovalHostWindowID: Int?
    @ObservationIgnored private var mcpApprovalHostUpdateScheduled = false
    // The same request can outlive its overlay. Carry only the opt-out to its next host.
    private(set) var mcpApprovalSessionOnlyGeneration: UInt64?
    @ObservationIgnored private var lastAnnouncedMCPApprovalGeneration: UInt64 = 0

    func setMCPApprovalAlwaysAllow(_ alwaysAllow: Bool, generation: UInt64) {
        if alwaysAllow {
            if mcpApprovalSessionOnlyGeneration == generation {
                mcpApprovalSessionOnlyGeneration = nil
            }
        } else if mcpApprovalSessionOnlyGeneration.map({ $0 < generation }) ?? true {
            mcpApprovalSessionOnlyGeneration = generation
        }
    }

    func updateMCPApprovalAttention(
        service: MCPService,
        isAppActive: Bool,
        requestAttention: () -> Void
    ) {
        // AppKit ignores attention requests while active, even if every window is minimized.
        guard !isTerminating, !isAppActive else { return }
        service.withPendingApprovalForAttention { generation in
            guard generation > lastAnnouncedMCPApprovalGeneration else { return }
            requestAttention()
            lastAnnouncedMCPApprovalGeneration = generation
        }
    }

    func scheduleMCPApprovalHostUpdate() {
        guard touchesProcessWideState, !isTerminating, !mcpApprovalHostUpdateScheduled else { return }
        mcpApprovalHostUpdateScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            mcpApprovalHostUpdateScheduled = false
            guard !isTerminating else { return }
            let host = currentMCPApprovalHostWindowID()
            if mcpApprovalHostWindowID != host {
                mcpApprovalHostWindowID = host
            }
            guard let app = NSApp, !app.isActive else { return }
            updateMCPApprovalAttention(
                service: WindowState.sharedMCPService,
                isAppActive: app.isActive,
                requestAttention: { app.requestUserAttention(.criticalRequest) }
            )
        }
    }

    private func currentMCPApprovalHostWindowID() -> Int? {
        guard let app = NSApp, !app.isHidden else { return nil }
        let candidates = allWindows.compactMap { state -> (id: Int, window: NSWindow)? in
            guard !state.isClosing, let window = state.nsWindow,
                  window.isVisible, !window.isMiniaturized else { return nil }
            return (state.windowID, window)
        }
        return Self.selectMCPApprovalHost(
            eligibleWindowIDs: candidates.map(\.id),
            keyWindowID: candidates.first { $0.window === app.keyWindow }?.id,
            mainWindowID: candidates.first { $0.window === app.mainWindow }?.id
        )
    }

    static func selectMCPApprovalHost(eligibleWindowIDs: [Int], keyWindowID: Int?, mainWindowID: Int?) -> Int? {
        if let keyWindowID, eligibleWindowIDs.contains(keyWindowID) { return keyWindowID }
        if let mainWindowID, eligibleWindowIDs.contains(mainWindowID) { return mainWindowID }
        return eligibleWindowIDs.last
    }

    /// Owns cross-window session-link routing, observation, lane management, and prepared saved hosts.
    @ObservationIgnored private(set) lazy var sessionLinkHost = AppAgentSessionLinkHost(
        windowManager: self,
        agentRuntimeStore: agentRuntimeStore,
        workspaceActivityCoordinator: workspaceActivityCoordinator
    )

    @ObservationIgnored private var modelRoutingWindowIndexes: [Int: Int] = [:]

    /// Read-only exact lookup for configuration-only routing. Never falls back to discovery.
    func modelRoutingWindow(withID id: Int) -> WindowState? {
        guard !isTerminating else { return nil }
        return indexedRegisteredWindow(withID: id)
    }

    /// Catalog visibility only. The tool revalidates the caller and route at mutation time.
    static func canListSelfConfigureWake(for endpoint: DomainAgentSessionLinkEndpointIdentity, runID: UUID) -> Bool {
        guard !AgentSessionLinkRuntimeBridge.shared.isFrozenForShutdown,
              GlobalSettingsStore.shared.allowsSelfWakeConfiguration(),
              let session = shared.sessionLinkHost.agentSessionLinkCatalogSession(for: endpoint),
              session.runID == runID, session.activeAgentSessionID == endpoint.sessionID,
              !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
              session.bindingTransitionGeneration == endpoint.bindingTransitionGeneration else { return false }
        return session.parentSessionID == nil
    }

    private func indexedRegisteredWindow(withID id: Int) -> WindowState? {
        guard !isTerminating, let index = modelRoutingWindowIndexes[id],
              allWindows.indices.contains(index), allWindows[index].windowID == id,
              !allWindows[index].isClosing else { return nil }
        return allWindows[index]
    }

    func agentsMapVisualWindow(withID id: Int) -> WindowState? {
        guard let window = indexedRegisteredWindow(withID: id),
              window.nsWindow != nil else { return nil }
        return window
    }

    /// Any incoming URLs that arrived before a window was ready
    var pendingURLs: [URL] = []
    var startupRestorePolicy: WindowStartupRestorePolicy = .workspaceChooser {
        didSet {
            guard !isSyncingRestorePreference else { return }
            isSyncingRestorePreference = true
            let enabled = startupRestorePolicy.restoresSavedWindows
            if autoRestoreWorkspacesEnabled != enabled {
                autoRestoreWorkspacesEnabled = enabled
            }
            if touchesProcessWideState {
                UserDefaults.standard.set(startupRestorePolicy.rawValue, forKey: WindowStatesManager.startupRestorePolicyDefaultsKey)
                UserDefaults.standard.set(enabled, forKey: WindowStatesManager.autoRestoreDefaultsKey)
            }
            isSyncingRestorePreference = false
            if startupRestorePolicy != oldValue {
                registryChangesSubject.send()
            }
        }
    }

    var autoRestoreWorkspacesEnabled: Bool = false {
        didSet {
            guard !isSyncingRestorePreference else { return }
            isSyncingRestorePreference = true
            let nextPolicy: WindowStartupRestorePolicy = if autoRestoreWorkspacesEnabled {
                startupRestorePolicy == .lastActiveWindow ? .lastActiveWindow : .allSavedWindows
            } else {
                .workspaceChooser
            }
            if startupRestorePolicy != nextPolicy {
                startupRestorePolicy = nextPolicy
            }
            if touchesProcessWideState {
                UserDefaults.standard.set(nextPolicy.rawValue, forKey: WindowStatesManager.startupRestorePolicyDefaultsKey)
                UserDefaults.standard.set(autoRestoreWorkspacesEnabled, forKey: WindowStatesManager.autoRestoreDefaultsKey)
            }
            isSyncingRestorePreference = false
            if autoRestoreWorkspacesEnabled != oldValue {
                registryChangesSubject.send()
            }
        }
    }

    // Synchronize the two representations before publishing. A synchronous
    // registry subscriber may initiate its own independent preference change.
    @ObservationIgnored private var isSyncingRestorePreference = false
    @ObservationIgnored private var focusCancellables = Set<AnyCancellable>()

    private static let autoRestoreDefaultsKey = "autoRestoreWorkspacesEnabled_v2"
    private static let startupRestorePolicyDefaultsKey = "startupRestorePolicy_v1"

    private static func loadStoredStartupRestorePolicy() -> WindowStartupRestorePolicy {
        if let raw = UserDefaults.standard.string(forKey: startupRestorePolicyDefaultsKey),
           let parsed = WindowStartupRestorePolicy(rawValue: raw)
        {
            return parsed
        }
        let legacyEnabled = UserDefaults.standard.object(forKey: autoRestoreDefaultsKey) as? Bool ?? false
        return legacyEnabled ? .allSavedWindows : .workspaceChooser
    }

    /// Promotes the Pro default for auto-restore only when the user has never
    /// explicitly picked a value for this setting.
    static func applyProAutoRestoreDefaultIfUnset() {
        guard UserDefaults.standard.object(forKey: startupRestorePolicyDefaultsKey) == nil,
              UserDefaults.standard.object(forKey: autoRestoreDefaultsKey) == nil
        else { return }
        shared.startupRestorePolicy = .allSavedWindows
    }

    /// Monotonically-increasing "next instance number" per workspace ID.
    /// This value only ever increases within the app lifetime; we do not reuse numbers.
    @ObservationIgnored private var nextInstanceNumberByWorkspace: [UUID: Int] = [:]

    /// Current assigned instance number per window ID.
    /// Tuple stores the workspace ID and the assigned instance number for that window.
    @ObservationIgnored private var assignedInstanceByWindowID: [Int: (workspaceID: UUID, number: Int)] = [:]

    /// Remembers a window's previously assigned number per workspace
    /// to support reclaiming the same number when it returns.
    @ObservationIgnored private var windowWorkspaceNumberHistory: [Int: [UUID: Int]] = [:]

    /// Saved numbers not yet reserved by a specific restored window.
    @ObservationIgnored private var restoredInstanceNumbersByWorkspace: [UUID: [Int]] = [:]

    /// An exact saved workspace and number belongs to its receiving window, even while a
    /// different window finishes activation first.
    @ObservationIgnored private var restoredInstanceClaimsByWindowID: [Int: WorkspaceInstanceAssignment] = [:]

    let workspaceNavigation = WorkspaceWindowNavigation()

    /// Waiters for programmatic window creation.
    /// Each waiter is waiting for a new window to be registered that wasn't in the excluded set.
    private struct WindowOpenWaiter {
        let id: UUID
        let intentRequestID: UUID
        let excludeWindowIDs: Set<Int>
        let restoreWorkspaceID: UUID?
        let timeoutTask: Task<Void, Never>?
        let continuation: CheckedContinuation<WindowState, Error>
    }

    @ObservationIgnored private var windowOpenWaiters: [WindowOpenWaiter] = []

    private let windowSessionWriter: WindowSessionDiskWriter
    private let restoreCoordinator: WindowRestoreCoordinator
    private let touchesProcessWideState: Bool
    private let customOpenMainWindow: ((MainWindowOpenIntent) throws -> Void)?
    private let customDiscardPendingIntent: ((MainWindowOpenIntent) -> Void)?
    private let customIsOpenerAvailable: (() -> Bool)?
    private let openMainWindowTimeout: Duration
    @ObservationIgnored private var placementPlanner = WindowRestorePlacementPlanner()
    @ObservationIgnored private var suppressSessionWritesForRun = false
    @ObservationIgnored private(set) var lastUserFocusedWindowID: Int?
    @ObservationIgnored private var lastUserFocusedAtByWindowID: [Int: Date] = [:]
    @ObservationIgnored private var keyboardShortcutsUpdateScheduled = false
    #if DEBUG
        @ObservationIgnored private var legacyTestUnclaimedRestoreEntries: [WindowSessionEntry]?
    #endif
    @ObservationIgnored private var explicitlyClosingWindowIDs: Set<Int> = []
    /// A closing window may leave `allWindows` before app termination starts. Weak retention
    /// lets termination join any still-live teardown without extending the window's lifetime.
    @ObservationIgnored private var closingWindowReferences: [WeakWindowState] = []
    // AppKit can unregister and release windows before the asynchronous termination task starts.
    // Capture participants at the synchronous termination fence so their process owners survive
    // until Context Builder and Agent Mode teardown have both joined.
    @ObservationIgnored private var terminationWindowSnapshot: [WindowState] = []
    @ObservationIgnored private var hasLoadedRestoreSession = false
    private struct WorkspaceLinkRestoreWaiter {
        let workspaceID: UUID
        let openedWindowID: Int?
        let continuation: CheckedContinuation<Void, Never>
    }

    @ObservationIgnored private var workspaceLinkRestoreWaiters: [UUID: WorkspaceLinkRestoreWaiter] = [:]

    var isLoadingWindowRestoreSnapshot: Bool {
        restoreCoordinator.isLoadingSnapshot
    }

    private var effectiveUnclaimedRestoreEntries: [WindowSessionEntry] {
        #if DEBUG
            if let legacyTestUnclaimedRestoreEntries {
                return legacyTestUnclaimedRestoreEntries
            }
        #endif
        return restoreCoordinator.unclaimedEntries
    }

    func isWindowDurablyLastFocused(_ windowID: Int) -> Bool? {
        guard let lastUserFocusedWindowID,
              allWindows.contains(where: { $0.windowID == lastUserFocusedWindowID && !$0.isClosing })
        else { return nil }
        return lastUserFocusedWindowID == windowID
    }

    func lastUserFocusedAt(forWindowID windowID: Int) -> Date? {
        lastUserFocusedAtByWindowID[windowID]
    }

    func reconcilePendingTabAttachments() {
        for window in allWindows where !window.isClosing {
            window.applyPendingRestorePlacementIfPossible()
        }
    }

    func awaitInitialCatalogForWorkspaceRoutingIfNeeded(workspaceID: UUID) async {
        guard !isTerminating, !Task.isCancelled else { return }
        let windows = allWindows.filter { !$0.isClosing }
        guard !windows.contains(where: { $0.workspaceManager.workspace(withID: workspaceID) != nil }),
              let window = windows.first(where: { !$0.workspaceManager.hasAcceptedDomainCatalogForRestoration })
        else { return }
        await window.awaitWorkspaceRoutingReadiness()
    }

    private func isWaitingForWindowRestore(workspaceID: UUID, openedWindowID: Int?) -> Bool {
        if let openedWindowID {
            return allWindows.contains { $0.windowID == openedWindowID && !$0.isClosing && $0.hasUnfinishedRestoreExecution }
        }
        // A legacy entry without a UUID can still resolve by name or path. Entries with another
        // UUID cannot supply this workspace, so they need not hold the route through restore.
        return isLoadingWindowRestoreSnapshot
            || restoreCoordinator.hasPendingSlotPotentiallyMatching(workspaceID: workspaceID)
            || allWindows.contains { !$0.isClosing && $0.hasUnfinishedRestoreExecution }
    }

    /// Waits only if startup restore can still provide a window. Uses the same grace and failure
    /// transitions as restore itself, so an entry whose window never registers does not block links.
    @discardableResult
    func waitForWindowRestoreBeforeWorkspaceLink(workspaceID: UUID, openedWindowID: Int? = nil) async -> Bool {
        guard !isTerminating, !Task.isCancelled, isWaitingForWindowRestore(workspaceID: workspaceID, openedWindowID: openedWindowID) else { return false }
        let id = UUID()
        await withTaskCancellationHandler {
            while !isTerminating, !Task.isCancelled, isWaitingForWindowRestore(workspaceID: workspaceID, openedWindowID: openedWindowID) {
                await withCheckedContinuation { continuation in
                    workspaceLinkRestoreWaiters[id] = WorkspaceLinkRestoreWaiter(
                        workspaceID: workspaceID, openedWindowID: openedWindowID, continuation: continuation
                    )
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.workspaceLinkRestoreWaiters.removeValue(forKey: id)?.continuation.resume()
            }
        }
        return true
    }

    private func resumeWorkspaceLinkRestoreWaitersIfReady() {
        for (id, waiter) in workspaceLinkRestoreWaiters where isTerminating || !isWaitingForWindowRestore(workspaceID: waiter.workspaceID, openedWindowID: waiter.openedWindowID) {
            workspaceLinkRestoreWaiters.removeValue(forKey: id)
            waiter.continuation.resume()
        }
    }

    /// Why the restore gate became idle, published for automatic oversight restoration.
    ///
    /// The gate itself is unchanged; this only *explains* its idle edge. "All entries consumed" means
    /// the expected window topology was actually observed, so a saved session that is nowhere to be
    /// found is genuinely gone. "Leftovers abandoned" means windows never came back, and absence
    /// proves nothing — an oversight intent in that state must survive rather than be deleted.
    @ObservationIgnored private(set) var agentSessionOversightRestoreTopologyState: AgentSessionOversightRestoreTopologyState = .pending
    @ObservationIgnored private var didBootstrapAgentSessionOversightIntentStore = false

    /// Installs the durable oversight store for this launch.
    ///
    /// Deliberately independent of `loadWindowRestoreSessionIfNeeded()` and its
    /// `autoRestoreWorkspacesEnabled` early return: turning window restoration off must leave saved
    /// oversight dormant, not unread and therefore at risk of being overwritten by the next explicit
    /// Add. Suppressed launches construct the store too — it refuses every filesystem call itself,
    /// which is a stronger guarantee than each call site remembering to check a flag.
    func bootstrapAgentSessionOversightIntentStoreIfNeeded() {
        guard !didBootstrapAgentSessionOversightIntentStore else { return }
        didBootstrapAgentSessionOversightIntentStore = true
        let mode = AppLaunchConfiguration.current.agentSessionOversightPersistenceMode(
            autoRestoreWorkspacesEnabled: autoRestoreWorkspacesEnabled
        )
        let store = AgentSessionOversightIntentStore.production(mode: mode, restorePerfRecorder: AppWorkspaceRestorePerfRecorder())
        // Delegation scopes share the oversight persistence mode: suppressed launches touch no file.
        let scopeStore = DelegationScopeStore.production(mode: mode)
        if mode != .suppressed {
            let directory = OverseerContinuityRepository.production().databaseURL.deletingLastPathComponent()
            AgentSessionLinkRuntimeBridge.shared.installActivityRecorder(
                AgentSessionLinkActivityRecorder(databaseURL: directory.appendingPathComponent("link-activity.sqlite"))
            )
        }
        Task { @MainActor in
            await AgentSessionLinkRuntimeBridge.shared.bootstrapContinuity(scopeStore: scopeStore, intentStore: store)
            await AgentSessionLinkRuntimeBridge.shared.worktreeOwnership.bootstrapProduction(mode: mode)
        }
    }

    /// Recomputes and republishes the reason-aware topology state.
    private func updateWindowRestoreConsumers() {
        resumeWorkspaceLinkRestoreWaitersIfReady()
        let state = computeAgentSessionOversightTopologyState()
        guard state != agentSessionOversightRestoreTopologyState else {
            notifyAgentSessionLinkTopologyChanged()
            return
        }
        agentSessionOversightRestoreTopologyState = state
        notifyAgentSessionLinkTopologyChanged()
    }

    private func computeAgentSessionOversightTopologyState() -> AgentSessionOversightRestoreTopologyState {
        if AppLaunchConfiguration.current.suppressesAgentSessionOversightPersistence { return .suppressed }
        guard autoRestoreWorkspacesEnabled else { return .dormantAutoRestoreDisabled }
        guard hasLoadedRestoreSession else { return .pending }
        let restoringWindows = allWindows.filter { !$0.isClosing }
        return restoreCoordinator.oversightTopologyState(
            hasPendingWindowExecution: restoringWindows.contains { $0.hasUnfinishedRestoreExecution },
            windowAbandonedCount: restoringWindows.reduce(0) { $0 + $1.abandonedRestoreCount }
        )
    }

    private func configureRestoreCoordinator() {
        restoreCoordinator.openWindow = { [weak self] slotID in
            guard let self else { return }
            guard customOpenMainWindow != nil || AppWindowOpener.shared.canRestoreWindows else {
                throw WindowOpenError.openerUnavailable
            }
            try triggerMainWindowOpen(intent: .restore(slotID: slotID))
        }
        restoreCoordinator.discardPendingSlotIntent = { [weak self] slotID in
            self?.discardMainWindowOpenIntent(.restore(slotID: slotID))
        }
        restoreCoordinator.applyEntry = { [weak self] windowID, entry, snapshotIndex, completion in
            guard let self, let state = window(withID: windowID) else {
                completion()
                return
            }
            #if DEBUG
                WorkspaceRestorePerfLog.log(
                    "restore.entry assign windowID=\(state.windowID) workspaceID=\(WorkspaceRestorePerfLog.shortID(entry.workspaceID)) workspaceName=\(entry.workspaceName ?? "nil") isSystem=\(entry.isSystemWorkspace) registeredWindows=\(allWindows.count)"
                )
            #endif
            var placement = placementPlanner.placement(
                for: entry,
                windowID: windowID,
                tabOrderIndex: snapshotIndex,
                isWindowOpen: { [weak self] id in self?.window(withID: id)?.isClosing == false }
            )
            if case let .restore(slotID) = state.openIntent, slotID == restoreCoordinator.preferredSlotID {
                placement.isLaunchFallback = allWindows.count == 1
            }
            reserveRestoredInstanceNumber(for: state, entry: entry)
            state.applyRestorePlacement(placement)
            state.applyWindowRestoreEntry(entry, completion: completion)
        }
        restoreCoordinator.isOpenerAvailable = { [weak self] in
            guard let self else { return false }
            if let customIsOpenerAvailable {
                return customIsOpenerAvailable()
            }
            if customOpenMainWindow != nil {
                return true
            }
            return AppWindowOpener.shared.canRestoreWindows
        }
        restoreCoordinator.onRestoreProgress = { [weak self] in
            guard let self else { return }
            flushDeferredWindowSessionPersistIfRestoreIdle()
            updateWindowRestoreConsumers()
        }
        restoreCoordinator.onPhaseChange = { [weak self] newPhase in
            guard let self else { return }
            if case let .settled(outcome) = newPhase {
                let outcomeCode = switch outcome {
                case .disabled: 0
                case .nothingToRestore: 1
                case .complete: 2
                case .incomplete: 3
                }
                StartupPhaseLog.mark(
                    .restoreCoordinatorSettle,
                    fields: [
                        "outcome": outcomeCode,
                        "slots": restoreCoordinator.slots.count,
                        "failed": restoreCoordinator.failedSlotCount
                    ]
                )
                flushDeferredWindowSessionPersistIfRestoreIdle()
            }
            updateWindowRestoreConsumers()
        }
    }

    private func triggerMainWindowOpen(intent: MainWindowOpenIntent) throws {
        guard !isTerminating else { throw CancellationError() }
        if let customOpenMainWindow {
            try customOpenMainWindow(intent)
        } else {
            try AppWindowOpener.shared.openMainWindow(intent: intent)
        }
    }

    private func discardMainWindowOpenIntent(_ intent: MainWindowOpenIntent) {
        if let customDiscardPendingIntent {
            customDiscardPendingIntent(intent)
        } else if customOpenMainWindow == nil {
            AppWindowOpener.shared.discardPendingIntent(intent)
        }
    }

    func windowRestoreExecutionDidChange() {
        updateWindowRestoreConsumers()
    }

    /// Returns the *most recently added* window if it exists
    var latestWindowState: WindowState? {
        allWindows.last
    }

    /// Returns whether multi-window routing should be enforced (multiple windows are open).
    /// Use this for behavior/error messages, not for UI binding.
    var isMultiWindowModeEffectivelyActive: Bool {
        allWindows.count > 1
    }

    /// Finds a window that's showing a specific workspace
    func findWindowState(showing workspaceId: UUID) -> WindowState? {
        allWindows.first { $0.workspaceManager.activeWorkspace?.id == workspaceId }
    }

    /// Counts how many windows are showing a specific workspace
    func countWindowsShowing(workspaceId: UUID) -> Int {
        allWindows.count(where: { $0.workspaceManager.activeWorkspace?.id == workspaceId })
    }

    func loadWindowRestoreSessionIfNeeded() {
        guard !hasLoadedRestoreSession else { return }
        hasLoadedRestoreSession = true
        // Even the chooser launch persists its live windows. Inspect the existing file before
        // allowing any writes so it can be preserved or backed up without restoring windows.
        let policy = startupRestorePolicy

        #if DEBUG
            let loadStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        let loadSpan = StartupPhaseLog.begin(.restoreSessionLoad)
        restoreCoordinator.beginLoading()
        Task { [weak self] in
            guard let self else { return }
            let loadResult = await windowSessionWriter.loadResult()
            await MainActor.run {
                guard !self.isTerminating else {
                    loadSpan.end()
                    return
                }
                let snapshot: WindowSessionSnapshot?
                let loadStatusCode: Int
                switch loadResult {
                case .missing:
                    snapshot = nil
                    loadStatusCode = 0
                case let .loaded(loadedSnapshot):
                    snapshot = loadedSnapshot
                    loadStatusCode = 1
                case let .unreadable(backupURL):
                    snapshot = nil
                    loadStatusCode = 2
                    if backupURL == nil {
                        self.suppressSessionWritesForRun = true
                    }
                case .unsupportedVersion:
                    snapshot = nil
                    loadStatusCode = 3
                    self.suppressSessionWritesForRun = true
                }

                let entries = snapshot?.windows ?? []
                #if DEBUG
                    if let loadStartMS {
                        WorkspaceRestorePerfLog.log(
                            "restore.session loaded status=\(loadStatusCode) policy=\(policy.rawValue) snapshotEntries=\(entries.count) registeredWindows=\(self.allWindows.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: loadStartMS))"
                        )
                    }
                #endif

                if policy.restoresSavedWindows {
                    self.preseedInstanceNumberState(from: snapshot)
                }
                self.restoreCoordinator.finishLoading(entries: entries, policy: policy)
                loadSpan.end(extraFields: [
                    "status": loadStatusCode,
                    "entries": entries.count,
                    "slots": self.restoreCoordinator.slots.count
                ])
                self.flushDeferredWindowSessionPersistIfRestoreIdle()
                self.updateWindowRestoreConsumers()
            }
        }
    }

    /// Pre-seeds instance number state from a loaded session snapshot.
    /// This ensures that restored windows get the same instance numbers they had before.
    private func preseedInstanceNumberState(from snapshot: WindowSessionSnapshot?) {
        restoredInstanceNumbersByWorkspace.removeAll()
        guard let snapshot else { return }

        var maxByWorkspace: [UUID: Int] = [:]
        for entry in snapshot.windows {
            guard !entry.isEphemeral, let workspaceID = entry.workspaceID else { continue }

            // Only process entries with valid instance numbers
            guard let number = entry.workspaceInstanceNumber, number > 0, number < Int.max else { continue }

            restoredInstanceNumbersByWorkspace[workspaceID, default: []].append(number)
            maxByWorkspace[workspaceID] = max(maxByWorkspace[workspaceID] ?? number, number)
        }

        // Deduplicate malformed snapshots. Exact claims take a number out of this pool before
        // activation. Callers without an exact saved number keep the legacy saved order.
        for (wsID, numbers) in restoredInstanceNumbersByWorkspace {
            var seen: Set<Int> = []
            restoredInstanceNumbersByWorkspace[wsID] = numbers.filter { seen.insert($0).inserted }
        }

        // A window may already have allocated a live number while the snapshot was loading.
        for (wsID, maxNumber) in maxByWorkspace {
            nextInstanceNumberByWorkspace[wsID] = max(nextInstanceNumberByWorkspace[wsID] ?? 1, maxNumber + 1)
        }
    }

    // MARK: - Programmatic Window Creation

    /// Opens a new main window and waits for it to be registered.
    ///
    /// The SwiftUI scene carries this request's identity back to registration. Unrelated
    /// windows cannot fulfill it.
    ///
    /// - Returns: The newly created `WindowState`
    /// - Throws: `WindowOpenError.openerUnavailable` if no opener is installed
    func openNewMainWindow(
        matchingRestoreWorkspaceID: UUID? = nil,
        requestID: UUID = UUID(),
        admitDispatch: (@MainActor () -> Bool)? = nil
    ) async throws -> WindowState {
        try Task.checkCancellation()
        // Capture existing window IDs to identify the new one
        let excludeWindowIDs = Set(allWindows.map(\.windowID))
        let waiterID = UUID()
        let intent = MainWindowOpenIntent.mcp(requestID: requestID)

        // Wait for the new window to be registered
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeout = self.openMainWindowTimeout
                let timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    self?.cancelWindowOpenWaiter(id: waiterID, error: WindowOpenError.timedOut)
                }

                // Add waiter
                windowOpenWaiters.append(WindowOpenWaiter(
                    id: waiterID,
                    intentRequestID: requestID,
                    excludeWindowIDs: excludeWindowIDs,
                    restoreWorkspaceID: matchingRestoreWorkspaceID,
                    timeoutTask: timeoutTask,
                    continuation: continuation
                ))

                // Trigger window creation via SwiftUI
                do {
                    guard admitDispatch?() != false else {
                        cancelWindowOpenWaiter(id: waiterID, error: CancellationError())
                        return
                    }
                    try triggerMainWindowOpen(intent: intent)
                } catch {
                    self.cancelWindowOpenWaiter(id: waiterID, error: error)
                    return
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.cancelWindowOpenWaiter(id: waiterID, error: CancellationError())
            }
        }
    }

    private func cancelWindowOpenWaiter(id waiterID: UUID, error: Error) {
        guard let index = windowOpenWaiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = windowOpenWaiters.remove(at: index)
        waiter.timeoutTask?.cancel()
        discardMainWindowOpenIntent(.mcp(requestID: waiter.intentRequestID))
        waiter.continuation.resume(throwing: error)
    }

    // MARK: - Programmatic Window Close

    func requestCloseWindow(windowID: Int, authorization: WindowCloseAuthorization? = nil) throws {
        guard let state = allWindows.first(where: { $0.windowID == windowID }) else {
            throw NSError(
                domain: "WindowStatesManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unknown window_id \(windowID)"]
            )
        }
        state.requestClose(authorization: authorization)
    }

    /// Notifies waiters when a new window is registered.
    private func notifyWindowOpenWaiters(newState: WindowState) -> UUID? {
        guard let index = windowOpenWaiterIndex(for: newState) else { return nil }

        let waiter = windowOpenWaiters.remove(at: index)
        waiter.timeoutTask?.cancel()
        waiter.continuation.resume(returning: newState)
        return waiter.restoreWorkspaceID
    }

    private func windowOpenWaiterIndex(for newState: WindowState) -> Int? {
        guard let requestID = newState.mcpOpenRequestID else { return nil }
        return windowOpenWaiters.firstIndex { waiter in
            waiter.intentRequestID == requestID && !waiter.excludeWindowIDs.contains(newState.windowID)
        }
    }

    func registerWindowState(_ state: WindowState) {
        guard !isTerminating else {
            state.beginClose()
            return
        }
        closingWindowReferences.removeAll { $0.value == nil || $0.value === state }
        // Prevent duplicate registration
        guard !allWindows.contains(where: { $0 === state }) else { return }

        #if DEBUG
            let registerStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        allWindows.append(state)
        #if DEBUG
            WorkspaceRestorePerfLog.log(
                "restore.window registered windowID=\(state.windowID) intent=\(String(describing: state.openIntent)) registeredWindows=\(allWindows.count) unclaimedRestoreEntries=\(effectiveUnclaimedRestoreEntries.count)"
            )
        #endif

        if touchesProcessWideState {
            // Notify that window count changed
            NotificationCenter.default.post(name: .windowCountDidChange, object: nil)
        }

        // Notify any waiters for programmatic window creation
        let restoreWorkspaceID = notifyWindowOpenWaiters(newState: state)

        // Listen for focus changes in the window state:
        state.onFocusChanged = { [weak self, weak state] isFocused in
            guard let self, let state else { return }
            if isFocused {
                lastUserFocusedWindowID = state.windowID
                lastUserFocusedAtByWindowID[state.windowID] = Date()
            }
            if touchesProcessWideState {
                scheduleKeyboardShortcutsStateUpdate()
            }
            persistWindowSession(reason: "focusChanged:\(isFocused)")
        }

        if state.isCurrentlyFocused, lastUserFocusedWindowID == nil {
            lastUserFocusedWindowID = state.windowID
            lastUserFocusedAtByWindowID[state.windowID] = Date()
        }

        // Hook into workspace switches for this window and assign a sticky instance number
        state.workspaceManager.addWorkspaceDidSwitchListener(label: "windowStateManager") { [weak self, weak state] newWorkspace in
            guard let self, let state else { return }
            let number = recordWorkspaceSwitch(forWindowID: state.windowID, to: newWorkspace)
            // Publish the workspace-qualified pair; the window refreshes its coherent title.
            state.setWorkspaceInstanceAssignment(newWorkspace.flatMap { workspace in
                number.map { WorkspaceInstanceAssignment(workspaceID: workspace.id, number: $0) }
            })
            persistWindowSession(reason: "workspaceSwitch")
        }

        state.workspaceManager.onSettledProjectedWorkspaceSelection = { [weak self, weak state] workspace in
            guard let self, let state else { return }
            @MainActor func canInstall() -> Bool {
                !isTerminating && !state.isClosing
                    && allWindows.contains(where: { $0 === state })
                    && !state.workspaceManager.isSwitchingWorkspace
                    && state.workspaceManager.activeWorkspaceSwitch == nil
                    && state.workspaceManager.activeWorkspaceID == workspace?.id
            }
            guard canInstall() else { return }
            let number = recordWorkspaceSwitch(
                forWindowID: state.windowID, to: workspace, consumeRestoredNumbers: false
            )
            // Allocation posts synchronously: a notification may close or change this window.
            guard canInstall(),
                  assignedInstanceByWindowID[state.windowID]?.workspaceID == workspace?.id,
                  assignedInstanceByWindowID[state.windowID]?.number == number
            else { return }
            state.setWorkspaceInstanceAssignment(workspace.flatMap { workspace in
                number.map { WorkspaceInstanceAssignment(workspaceID: workspace.id, number: $0) }
            })
            persistWindowSession(reason: "settledProjectedWorkspaceSelection")
        }

        restoreCoordinator.windowRegistered(
            windowID: state.windowID,
            intent: state.openIntent,
            matchingRestoreWorkspaceID: restoreWorkspaceID
        )

        // Assign an initial instance number if the workspace is already set
        if let ws = state.workspaceManager.activeWorkspace {
            let n = recordWorkspaceSwitch(forWindowID: state.windowID, to: ws)
            state.setWorkspaceInstanceAssignment(n.map { WorkspaceInstanceAssignment(workspaceID: ws.id, number: $0) })
        }

        // If we have pending URLs that arrived *before* any windows,
        // route them through the app router so scoped routes are parsed before
        // choosing a target window. Drain once and preserve ordering.
        // Skip empty removeAll so Observation does not notify pendingURLs readers.
        let urlsToRoute = pendingURLs
        if !urlsToRoute.isEmpty {
            pendingURLs.removeAll()
            Task { @MainActor in
                for url in urlsToRoute {
                    await AppDeepLinkRouter.shared.route(url: url, preferredLegacyWindow: state)
                }
            }
        }

        if touchesProcessWideState {
            updateKeyboardShortcutsState()
            // Idempotent: the process-wide oversight-link bridge resolves endpoints through this manager.
            attachAgentSessionLinkBridge()
            // Bootstrapped after the bridge has a host, so the launch load's presentation and worklist
            // land on a manager that can already broadcast and enumerate.
            bootstrapAgentSessionOversightIntentStoreIfNeeded()
        }
        updateWindowRestoreConsumers()
        persistWindowSession(reason: "registerWindow")
        #if DEBUG
            if let registerStartMS {
                WorkspaceRestorePerfLog.log(
                    "restore.window registerComplete windowID=\(state.windowID) registeredWindows=\(allWindows.count) unclaimedRestoreEntries=\(effectiveUnclaimedRestoreEntries.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: registerStartMS))"
                )
            }
        #endif
    }

    func unregisterWindowState(_ state: WindowState) {
        state.workspaceManager.onSettledProjectedWorkspaceSelection = nil
        state.beginClose()
        if let idx = allWindows.firstIndex(where: { $0 === state }) {
            allWindows.remove(at: idx)
            closingWindowReferences.removeAll { $0.value == nil || $0.value === state }
            closingWindowReferences.append(WeakWindowState(state))
        }
        lastUserFocusedAtByWindowID.removeValue(forKey: state.windowID)
        if lastUserFocusedWindowID == state.windowID {
            lastUserFocusedWindowID = allWindows
                .filter { !$0.isClosing }
                .compactMap { window -> (Int, Date)? in
                    guard let date = lastUserFocusedAtByWindowID[window.windowID] else { return nil }
                    return (window.windowID, date)
                }
                .max(by: { $0.1 < $1.1 })?.0
        }
        if touchesProcessWideState {
            // Eager revocation for both endpoints of every link this window held. Operation-time identity
            // revalidation still catches a missed hook, but the surviving endpoint should learn now.
            invalidateAgentSessionLinks(forClosedWindowID: state.windowID)
            // Retract every attention notification this window owned; its sessions are gone.
            NotificationService.shared.agentNotifications.removeWindow(state.windowID)
        }
        explicitlyClosingWindowIDs.remove(state.windowID)
        // A window that closes mid-restore must not leave the coordinator or persistence gate held.
        restoreCoordinator.windowUnregistered(windowID: state.windowID)

        // Skip notifications and updates during termination to prevent observation crashes
        guard !isTerminating else { return }
        reconcilePendingTabAttachments()
        updateWindowRestoreConsumers()

        if touchesProcessWideState {
            // Notify that window count changed
            NotificationCenter.default.post(name: .windowCountDidChange, object: nil)

            // Inform the network manager that this window is gone
            Task { await ServerNetworkManager.shared.clearWindowSelectionIfClosed(state.windowID) }

            // Then update shortcuts in case we lost a focused window
            updateKeyboardShortcutsState()
        }

        // Clear instance assignment for this window without reusing numbers
        clearInstanceAssignment(forWindowID: state.windowID)

        Task { @MainActor in
            await self.persistWindowSessionImmediately(reason: "unregisterWindow:\(state.windowID)")
        }
    }

    func markWindowAsExplicitlyClosing(windowID: Int) {
        guard !isTerminating else { return }
        guard let closing = window(withID: windowID) else { return }
        guard explicitlyClosingWindowIDs.insert(windowID).inserted else { return }

        // Capture native membership before AppKit removes the closing window.
        let others = allWindows.filter { !$0.isClosing && $0.windowID != windowID }
        let siblings = closing.tabGroupPosition.map { position in
            others.filter { $0.tabGroupPosition?.group == position.group }
        } ?? []
        let waiting = others.filter { $0.pendingRestorePlacement?.tabHostWindowID == windowID }
        let replacement = placementPlanner.close(windowID: windowID, survivingTabs: (siblings + waiting).map(\.windowID))
        for child in waiting {
            child.pendingRestorePlacement?.tabHostWindowID = replacement == child.windowID ? nil : replacement
        }

        Task { @MainActor in
            await self.persistWindowSessionImmediately(reason: "explicitClose:\(windowID)")
        }
    }

    func persistWindowSession(reason: String = "unspecified") {
        guard !suppressSessionWritesForRun else { return }
        guard !AppLaunchConfiguration.current.suppressesWindowPersistence else { return }
        guard restoreCoordinator.shouldPersistNow(reason: reason) else {
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.persist deferred reason=\(reason)")
            #endif
            return
        }
        let snapshot = captureCurrentSession()
        Task { await windowSessionWriter.scheduleWrite(snapshot) }
    }

    func persistWindowSessionImmediately(reason: String = "unspecified") async {
        guard !suppressSessionWritesForRun else { return }
        guard !AppLaunchConfiguration.current.suppressesWindowPersistence else { return }
        // Once termination cancels the opening loop, a deferred close can never flush.
        // Only merge after loading has validated the snapshot and installed all slots.
        let interrupted = isTerminating && restoreCoordinator.phase == .opening
        guard interrupted || restoreCoordinator.shouldPersistNow(reason: reason) else {
            // Preserve the on-disk snapshot: it is still the authoritative record of
            // the previous session while restore has not finished applying it.
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.persist deferredImmediate reason=\(reason)")
            #endif
            return
        }
        let snapshot = captureCurrentSession(interrupted: interrupted)
        await windowSessionWriter.writeImmediately(snapshot)
    }

    private func flushDeferredWindowSessionPersistIfRestoreIdle() {
        guard !suppressSessionWritesForRun else { return }
        guard let reason = restoreCoordinator.takeFlushableDeferredReason() else { return }
        persistWindowSession(reason: "deferredDuringRestore:\(reason)")
    }

    /// Captures all live windows (keeping native tab groups contiguous in on-screen tab order)
    /// plus any unopened/failed restore slots so a partial restore never shrinks the saved session.
    private func captureCurrentSession(interrupted: Bool = false) -> WindowSessionSnapshot {
        var tabGroupIndices: [ObjectIdentifier: Int] = [:]
        func tabGroupIndex(for window: WindowState) -> Int? {
            guard let identity = window.tabGroupPosition?.group else { return nil }
            if let existing = tabGroupIndices[identity] { return existing }
            let next = tabGroupIndices.count
            tabGroupIndices[identity] = next
            return next
        }

        let orderedWindows = WindowSessionSnapshotBuilder.orderedByTabGroup(
            allWindows,
            group: { $0.tabGroupPosition?.group },
            tabIndex: { $0.tabGroupPosition?.index }
        )

        let candidates = orderedWindows.map { window -> WindowSessionCaptureCandidate in
            var candidate = window.sessionCaptureCandidate()
            if var entry = candidate.entry {
                entry.tabGroup = tabGroupIndex(for: window)
                entry.isSelectedTab = window.tabGroupPosition?.selected
                candidate = WindowSessionCaptureCandidate(windowID: candidate.windowID, entry: entry)
            }
            candidate.awaitingTabPlacement = window.pendingRestorePlacement?.tabOrderIndex != nil
            return candidate
        }

        // SwiftUI can attach the launch window after its workspace has finished loading.
        if interrupted || candidates.contains(where: \.awaitingTabPlacement) {
            return restoreCoordinator.interruptedSnapshot(
                candidates: candidates,
                excluding: explicitlyClosingWindowIDs,
                tabHosts: placementPlanner.tabHostByGroup,
                settledLeftovers: interrupted ? nil : effectiveUnclaimedRestoreEntries
            )
        }
        return WindowSessionSnapshotBuilder.build(
            version: WindowSessionSnapshotBuilder.currentVersion,
            candidates: candidates,
            excludedWindowIDs: explicitlyClosingWindowIDs,
            unclaimedRestoreEntries: effectiveUnclaimedRestoreEntries
        )
    }

    // MARK: - Keyboard Shortcuts Enabling/Disabling

    /// Coalesces rapid bursts of activation, key-window, focus, and defaults notifications into
    /// a single pass on the next main run-loop turn.
    private func scheduleKeyboardShortcutsStateUpdate() {
        guard !isTerminating, !keyboardShortcutsUpdateScheduled else { return }
        keyboardShortcutsUpdateScheduled = true
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.keyboardShortcutsUpdateScheduled = false
                self.updateKeyboardShortcutsState()
            }
        }
    }

    /// Called synchronously after the recorder finishes saving, including same-key edits.
    /// The pinned library registers the chord before returning even when monitoring is off.
    func keyboardShortcutWasRecorded() {
        updateKeyboardShortcutsState(bindingsDirty: true)
    }

    /// Application commands remain available in Settings and after the last main window closes.
    /// Individual workspace/session handlers additionally require a key main window.
    private func updateKeyboardShortcutsState(bindingsDirty: Bool = false) {
        // Skip during termination to prevent observation crashes
        guard !isTerminating else { return }

        let shortcutsEnabled = GlobalSettingsStore.shared.enableKeyboardShortcuts()

        let shouldEnable = NSApplication.shared.isActive && shortcutsEnabled
        if shouldEnable {
            // Register handlers lazily to avoid installing Carbon hotkeys during background/inactive launch.
            GlobalKeyboardShortcutsCoordinator.shared.ensureHandlersRegistered()
        }
        KeyboardShortcuts.isEnabled = shouldEnable
        // Resolve from self: this also runs during singleton initialization, before `.shared`
        // is safe for the coordinator to look up recursively.
        let keyWindow = NSApplication.shared.keyWindow
        let eligible = keyWindow != nil && NSApplication.shared.modalWindow == nil
            && keyWindow?.attachedSheet == nil
            && allWindows.contains { $0.nsWindow === keyWindow && !$0.isClosing }
        GlobalKeyboardShortcutsCoordinator.shared.updateRegistrationContext(
            hasEligibleMainWindow: eligible,
            bindingsDirty: bindingsDirty
        )
    }

    // MARK: - Window Lookup Helpers (for MCP routing)

    /// Lookup a window by its ID.
    func window(withID id: Int) -> WindowState? {
        allWindows.first { $0.windowID == id }
    }

    /// Check if a window with the given ID exists.
    func hasWindow(id: Int) -> Bool {
        allWindows.contains { $0.windowID == id }
    }

    /// Check if a window exists and has MCP tools enabled.
    func hasWindowWithMCPEnabled(_ id: Int) -> Bool {
        allWindows.contains { $0.windowID == id && $0.mcpServer.windowToolsEnabled }
    }

    /// Get a window only if it exists and has MCP tools enabled.
    func mcpEnabledWindow(withID id: Int) -> WindowState? {
        allWindows.first { $0.windowID == id && $0.mcpServer.windowToolsEnabled }
    }

    /// Get all window IDs that have MCP tools enabled.
    func mcpEnabledWindowIDs() -> [Int] {
        allWindows.filter(\.mcpServer.windowToolsEnabled).map(\.windowID)
    }

    // MARK: - App Termination

    /// Signals that the app is terminating. Call this at the START of applicationWillTerminate
    /// to prevent SwiftUI observation crashes during shutdown.
    nonisolated func signalTermination(oracleInvocations: OracleBackgroundInvocationRegistry? = nil) {
        // Use MainActor.assumeIsolated since this is called from applicationWillTerminate
        // which runs on the main thread, but Swift doesn't know that statically.
        MainActor.assumeIsolated {
            self.closingWindowReferences.removeAll { $0.value == nil }
            self.terminationWindowSnapshot = self.deduplicatedWindows(
                self.terminationWindowSnapshot +
                    self.allWindows +
                    self.closingWindowReferences.compactMap(\.value)
            )
            self.isTerminating = true
            self.activationCoordinator.stop()
            if self.touchesProcessWideState { KeyboardShortcuts.isEnabled = false }
            self.restoreCoordinator.cancelForTermination()
            self.resumeWorkspaceLinkRestoreWaitersIfReady()
            // Before any async teardown: `stopAllServers()` clears each window's MCP tools request,
            // and the final session writes must still record the user's per-window switch (#143).
            for window in self.terminationWindowSnapshot {
                window.freezeMCPToolsPreferenceForTermination()
            }
            _ = (oracleInvocations ?? .shared).beginShutdown()
            self.sessionLinkHost.cancelCleanupForTermination()
            self.modelRouterRuntime.cancelAll()
            // Cancel any pending focus/workspace change notifications that might trigger updates
            self.cancellablesDuringTermination()
        }
    }

    #if DEBUG
        /// A test-owned manager whose session snapshots go to `windowSessionFileURL`, never to the
        /// shared Application Support session file. Isolated from process-wide notifications/hooks.
        static func makeForTesting(
            windowSessionFileURL: URL,
            agentRuntimeStore: AgentSessionRuntimeStore? = nil,
            startupRestorePolicy: WindowStartupRestorePolicy = .allSavedWindows,
            restoreConfiguration: WindowRestoreCoordinator.Configuration = WindowRestoreCoordinator.Configuration(),
            openMainWindow: ((MainWindowOpenIntent) throws -> Void)? = nil,
            discardPendingIntent: ((MainWindowOpenIntent) -> Void)? = nil,
            isOpenerAvailable: (() -> Bool)? = nil,
            openMainWindowTimeout: Duration = AppWindowOpener.pendingIntentLifetime
        ) -> WindowStatesManager {
            WindowStatesManager(
                windowSessionFileURL: windowSessionFileURL,
                agentRuntimeStore: agentRuntimeStore,
                touchesProcessWideState: false,
                startupRestorePolicyOverride: startupRestorePolicy,
                restoreConfiguration: restoreConfiguration,
                openMainWindow: openMainWindow,
                discardPendingIntent: discardPendingIntent,
                isOpenerAvailable: isOpenerAvailable,
                openMainWindowTimeout: openMainWindowTimeout
            )
        }

        var restoreCoordinatorPhaseForTesting: WindowRestoreCoordinator.Phase {
            restoreCoordinator.phase
        }

        var restoreCoordinatorSlotsForTesting: [WindowRestoreCoordinator.Slot] {
            restoreCoordinator.slots
        }

        var isSessionWritesSuppressedForTesting: Bool {
            suppressSessionWritesForRun
        }

        func captureCurrentSessionForTesting() -> WindowSessionSnapshot {
            captureCurrentSession()
        }

        func setMCPApprovalHostForTesting(_ windowID: Int?) {
            precondition(!touchesProcessWideState)
            mcpApprovalHostWindowID = windowID
        }

        func recordUserFocusForTesting(windowID: Int, at date: Date = Date()) {
            lastUserFocusedWindowID = windowID
            lastUserFocusedAtByWindowID[windowID] = date
        }

        func setTerminatingForTesting(_ isTerminating: Bool) {
            self.isTerminating = isTerminating
            if !isTerminating {
                terminationWindowSnapshot.removeAll()
            }
        }

        /// Opaque instance-allocator state, so a test can seed exact numbering from an empty
        /// allocator and then restore the process-wide history. Allocation policy is unchanged.
        struct InstanceAllocatorStateForTesting {
            fileprivate var next: [UUID: Int] = [:]
            fileprivate var assigned: [Int: (workspaceID: UUID, number: Int)] = [:]
            fileprivate var history: [Int: [UUID: Int]] = [:]
            fileprivate var restored: [UUID: [Int]] = [:]
            fileprivate var claims: [Int: WorkspaceInstanceAssignment] = [:]

            init() {}
        }

        /// Seeds instance numbers from `snapshot` exactly as session restore does.
        func preseedInstanceNumberStateForTesting(from snapshot: WindowSessionSnapshot?) {
            preseedInstanceNumberState(from: snapshot)
        }

        func setUnclaimedRestoreEntriesForTesting(_ entries: [WindowSessionEntry]) {
            legacyTestUnclaimedRestoreEntries = entries.isEmpty ? nil : entries
        }

        /// Installs `state` (empty by default) and returns the state it replaced.
        @discardableResult
        func replaceInstanceAllocatorStateForTesting(
            _ state: InstanceAllocatorStateForTesting = InstanceAllocatorStateForTesting()
        ) -> InstanceAllocatorStateForTesting {
            var previous = InstanceAllocatorStateForTesting()
            previous.next = nextInstanceNumberByWorkspace
            previous.assigned = assignedInstanceByWindowID
            previous.history = windowWorkspaceNumberHistory
            previous.restored = restoredInstanceNumbersByWorkspace
            previous.claims = restoredInstanceClaimsByWindowID
            nextInstanceNumberByWorkspace = state.next
            assignedInstanceByWindowID = state.assigned
            windowWorkspaceNumberHistory = state.history
            restoredInstanceNumbersByWorkspace = state.restored
            restoredInstanceClaimsByWindowID = state.claims
            return previous
        }
    #endif

    /// Cancels Combine subscriptions and clears state that could trigger updates during shutdown.
    private func cancellablesDuringTermination() {
        focusCancellables.removeAll()
        // Clear callbacks that might trigger view updates
        for window in allWindows {
            window.onFocusChanged = nil
        }
    }

    // MARK: - MCP Server Coordination

    /// Stops MCP servers in **all** windows (unconditionally).
    /// During teardown, "running" state can be stale; we just want tools off.
    func stopAllServers() async {
        let windowIDs = allWindows.map(\.windowID)
        await withTaskGroup(of: Void.self) { group in
            for windowID in windowIDs {
                group.addTask { @MainActor [weak self] in
                    guard let self, let ws = window(withID: windowID) else { return }
                    await ws.mcpServer.stopServer()
                }
            }
        }
    }

    /// Snapshot the existing host census before logout fences/auth teardown begin. A presented
    /// retained host participates once through its runtime owner, never through both adapters.
    static func managedCodexLogoutParticipants(
        presenters: [AgentModeViewModel], retainedHosts: [AgentSessionRuntimeHost]
    ) -> [any CodexManagedSessionShutdownParticipant] {
        let retainedIDs = Set(retainedHosts.map(ObjectIdentifier.init))
        var seen: Set<ObjectIdentifier> = []
        var participants: [any CodexManagedSessionShutdownParticipant] = []
        for host in retainedHosts where seen.insert(ObjectIdentifier(host)).inserted {
            participants.append(host)
        }
        for presenter in presenters where !retainedIDs.contains(ObjectIdentifier(presenter.runtimeHost)) {
            if seen.insert(ObjectIdentifier(presenter.runtimeHost)).inserted { participants.append(presenter) }
        }
        return participants
    }

    func stopCodexSessionsAndSignOut() async -> CodexManagedAuthLogoutResult {
        let participants = Self.managedCodexLogoutParticipants(
            presenters: allWindows.map(\.agentModeViewModel),
            retainedHosts: AgentSessionRuntimeStore.shared.retainedExecutionHosts
        )
        return await CodexManagedLogoutCoordinator.shared.stopSessionsAndSignOut(
            participants: participants,
            additionalTeardown: {
                await CodexModelPollingService.shared.suspendForManagedSignOut()
                await WindowStatesManager.shared.providerQuotaRuntime.codex.handleSignOutOrAccountChange()
            },
            failedLogoutRecovery: {
                await CodexModelPollingService.shared.resumeAfterManagedAuthentication()
                await WindowStatesManager.shared.providerQuotaRuntime.codex.resumeAfterManagedAuthentication()
            }
        )
    }

    /// Shuts down all agent processes (Claude CLI, Codex app-server) across every window.
    /// Called during app termination to prevent orphaned child processes.
    /// Safe to call after `signalTermination()` — fences new work and joins provider/process
    /// teardown before MCP servers stop.
    func shutdownAllAgentSessions(oracleInvocations: OracleBackgroundInvocationRegistry? = nil) async {
        // Snapshot executable owners before any presenter close can clear membership. These
        // hosts include detached epochs that no longer occur in the presentation census.
        sessionLinkHost.clearDeferredVisitTickets()
        let store = agentRuntimeStore
        var seenHosts: Set<ObjectIdentifier> = []
        let retainedHosts = (store.retainedExecutionHosts + store.retainedDrains.compactMap(\.scope.executableHost)).filter {
            seenHosts.insert(ObjectIdentifier($0)).inserted
        }
        let retainedHostIDs = Set(retainedHosts.map(ObjectIdentifier.init))
        var seenDrains: Set<ObjectIdentifier> = []
        let hostDrains = (retainedHosts.map { $0.beginFinalShutdown() } + store.retainedDrains).filter {
            seenDrains.insert(ObjectIdentifier($0)).inserted
        }
        let hostShutdown = Task { await AgentSessionHostDrainRuntime.shutdown(hostDrains) }
        let oracleDrain = (oracleInvocations ?? .shared).beginShutdown()
        _ = await OracleBackgroundInvocationRegistry.awaitDrain(oracleDrain, timeout: 2)
        closingWindowReferences.removeAll { $0.value == nil }
        let windows = deduplicatedWindows(
            terminationWindowSnapshot + allWindows + closingWindowReferences.compactMap(\.value)
        )
        defer {
            terminationWindowSnapshot.removeAll()
            sessionLinkHost.resetAfterShutdown()
        }
        let participatingWindowIdentities = Set(windows.map(ObjectIdentifier.init))

        // The strong snapshot owns every participant until both shutdown paths have joined.
        await withTaskGroup(of: Void.self) { group in
            for window in windows {
                group.addTask { @MainActor [window] in
                    await window.contextBuilderAgentViewModel.shutdownForAppTermination()
                    if !retainedHostIDs.contains(ObjectIdentifier(window.agentModeViewModel.runtimeHost)) {
                        await window.agentModeViewModel.retireRuntimeForClosingOrQuit()
                    }
                }
            }
        }
        // One shared two-second host deadline, not a fresh budget for each controller/window.
        // Timed-out producers and their original hosts remain retained by the canonical store.
        _ = await hostShutdown.value
        closingWindowReferences.removeAll { reference in
            guard let window = reference.value else { return true }
            return participatingWindowIdentities.contains(ObjectIdentifier(window))
        }
        // Stop dedicated CLI model polling so background refreshes cannot race shutdown.
        await CodexModelPollingService.shared.shutdown()
        await providerQuotaRuntime.codex.shutdown()
        await providerQuotaRuntime.claude.shutdown()
        await providerQuotaRuntime.claudeTelemetry.shutdown()
        await OpenCodeACPModelPollingService.shared.shutdown()
        await CursorACPModelPollingService.shared.shutdown()
        await GrokBuildACPModelPollingService.shared.shutdown()
    }

    private func deduplicatedWindows(_ windows: [WindowState]) -> [WindowState] {
        var seenWindowIdentities: Set<ObjectIdentifier> = []
        return windows.filter { window in
            seenWindowIdentities.insert(ObjectIdentifier(window)).inserted
        }
    }

    // MARK: - Instance Number Management

    private func reserveRestoredInstanceNumber(for state: WindowState, entry: WindowSessionEntry) {
        guard !state.isClosing, let workspaceID = entry.workspaceID,
              let number = entry.workspaceInstanceNumber,
              var available = restoredInstanceNumbersByWorkspace[workspaceID],
              let index = available.firstIndex(of: number)
        else { return }
        available.remove(at: index)
        restoredInstanceNumbersByWorkspace[workspaceID] = available
        let windowID = state.windowID
        restoredInstanceClaimsByWindowID[windowID] = WorkspaceInstanceAssignment(workspaceID: workspaceID, number: number)

        // If the window already activated the matching workspace before the session entry
        // arrived, reconcile its claimed instance number now (no new switch callback will fire).
        guard let workspace = state.workspaceManager.activeWorkspace, workspace.id == workspaceID,
              let previous = assignedInstanceByWindowID[windowID], previous.workspaceID == workspaceID,
              previous.number != number, !state.workspaceManager.isSwitchingWorkspace,
              state.workspaceManager.activeWorkspaceSwitch == nil,
              let assigned = recordWorkspaceSwitch(forWindowID: windowID, to: workspace),
              !state.isClosing, window(withID: windowID) === state
        else { return }
        state.setWorkspaceInstanceAssignment(.init(workspaceID: workspaceID, number: assigned))
    }

    /// Records that a window switched to a given workspace and assigns a new sticky instance number.
    /// Returns the assigned number, or nil if workspace is nil.
    @discardableResult
    func recordWorkspaceSwitch(
        forWindowID windowID: Int,
        to workspace: WorkspaceModel?,
        consumeRestoredNumbers: Bool = true
    ) -> Int? {
        // Skip during termination to prevent observation crashes
        guard !isTerminating else { return nil }

        // Preserve previous assignment in history (for reclaim) and clear current assignment
        if let prev = assignedInstanceByWindowID[windowID] {
            var perWS = windowWorkspaceNumberHistory[windowID] ?? [:]
            perWS[prev.workspaceID] = prev.number
            windowWorkspaceNumberHistory[windowID] = perWS
            assignedInstanceByWindowID.removeValue(forKey: windowID)
            // Switching away ends this window's live bindings for the previous workspace. Scope the
            // revocation to this window so another window still on that workspace keeps its links.
            if prev.workspaceID != workspace?.id {
                invalidateAgentSessionLinks(forWindowID: windowID, leavingWorkspaceID: prev.workspaceID)
            }
        }

        guard let ws = workspace else {
            NotificationCenter.default.post(
                name: .repoPromptWindowInstanceNumberDidChange,
                object: nil,
                userInfo: ["windowID": windowID, "number": NSNull()]
            )
            return nil
        }

        let wsID = ws.id
        let occupiedNumbers = Set(assignedInstanceByWindowID.values.lazy.filter { $0.workspaceID == wsID }.map(\.number))
        var reservedNumbers = Set(
            effectiveUnclaimedRestoreEntries.lazy.filter { $0.workspaceID == wsID }.compactMap(\.workspaceInstanceNumber)
        )
        reservedNumbers.formUnion(
            restoredInstanceClaimsByWindowID.values.lazy.filter { $0.workspaceID == wsID }.map(\.number)
        )
        let unavailableNumbers = occupiedNumbers.union(reservedNumbers)

        let assignedNumber: Int
        if let claim = restoredInstanceClaimsByWindowID[windowID], claim.workspaceID == wsID,
           !occupiedNumbers.contains(claim.number)
        {
            assignedNumber = claim.number
        } else if let remembered = windowWorkspaceNumberHistory[windowID]?[wsID],
                  !unavailableNumbers.contains(remembered),
                  consumeRestoredNumbers || restoredInstanceNumbersByWorkspace[wsID]?.contains(remembered) != true
        {
            assignedNumber = remembered
        } else if consumeRestoredNumbers,
                  var restored = restoredInstanceNumbersByWorkspace[wsID],
                  let availableIndex = restored.firstIndex(where: { !unavailableNumbers.contains($0) })
        {
            assignedNumber = restored.remove(at: availableIndex)
            restoredInstanceNumbersByWorkspace[wsID] = restored
        } else {
            var next = nextInstanceNumberByWorkspace[wsID] ?? 1
            while unavailableNumbers.contains(next) {
                guard next < Int.max else { return nil }
                next += 1
            }
            assignedNumber = next
        }

        let successor = assignedNumber < Int.max ? assignedNumber + 1 : Int.max
        nextInstanceNumberByWorkspace[wsID] = max(nextInstanceNumberByWorkspace[wsID] ?? 1, successor)
        assignedInstanceByWindowID[windowID] = (workspaceID: wsID, number: assignedNumber)

        NotificationCenter.default.post(
            name: .repoPromptWindowInstanceNumberDidChange,
            object: nil,
            userInfo: ["windowID": windowID, "number": assignedNumber]
        )
        return assignedNumber
    }

    /// Current assigned instance number for a given window ID, if any.
    func currentInstanceNumber(forWindowID windowID: Int) -> Int? {
        assignedInstanceByWindowID[windowID]?.number
    }

    /// Clears the instance assignment for a given window.
    func clearInstanceAssignment(forWindowID windowID: Int) {
        restoredInstanceClaimsByWindowID.removeValue(forKey: windowID)
        if let prev = assignedInstanceByWindowID.removeValue(forKey: windowID) {
            // Remember last number for reclaim (within this window's lifetime)
            var perWS = windowWorkspaceNumberHistory[windowID] ?? [:]
            perWS[prev.workspaceID] = prev.number
            windowWorkspaceNumberHistory[windowID] = perWS

            // Skip notifications during termination to prevent observation crashes
            guard !isTerminating else { return }

            NotificationCenter.default.post(
                name: .repoPromptWindowInstanceNumberDidChange,
                object: nil,
                userInfo: ["windowID": windowID, "number": NSNull()]
            )
        }
    }

    /// Computes a display name for the specified window, appending " (N)" when N ≥ 2.
    func displayName(for window: WindowState) -> String {
        guard let ws = window.workspaceManager.activeWorkspace else {
            return WindowTitleFormatter.defaultTitle
        }

        let base = ws.name
        if let n = currentInstanceNumber(forWindowID: window.windowID), n >= 2 {
            return "\(base) (\(n))"
        } else {
            return base
        }
    }
}

extension Notification.Name {
    /// Posted when a window's sticky instance number changes.
    /// userInfo: ["windowID": Int, "number": Int or NSNull()]
    static let repoPromptWindowInstanceNumberDidChange = Notification.Name("repoPromptWindowInstanceNumberDidChange")
}

extension WindowStatesManager: WorkspaceWindowRegistry {
    var workspaceWindowHosts: [any WorkspaceWindowHost] {
        allWindows
    }

    var registryWillChange: AnyPublisher<Void, Never> {
        registryChangesSubject.eraseToAnyPublisher()
    }
}

extension WindowStatesManager: SettingsProviderQuotaRuntimeHost, SettingsProviderClaudeUsageRuntimeHost, SettingsRemoteGatewayHost, SettingsManagedAuthHost {
    var codexQuotaUI: ProviderQuotaUIStore {
        providerQuotaRuntime.codexUI
    }

    var claudeQuotaUI: ProviderQuotaUIStore {
        providerQuotaRuntime.claudeUI
    }

    var antigravityQuotaUI: ProviderQuotaUIStore {
        providerQuotaRuntime.antigravityUI
    }

    var currentClaudeUsageProfileID: String {
        providerQuotaRuntime.currentClaudeUsageProfileID
    }

    func invalidateClaudeQuota() async {
        await providerQuotaRuntime.claude.invalidate()
    }

    func applyAcquisitionConsent() {
        providerQuotaRuntime.applyAcquisitionConsent()
    }

    func applyCodexUsageEnabled(_ enabled: Bool) {
        providerQuotaRuntime.applyCodexUsageEnabled(enabled)
    }

    func applyUsageDisplayEnabled(_ enabled: Bool) {
        providerQuotaRuntime.applyUsageDisplayEnabled(enabled)
    }

    func applyAntigravityUsageEnabled(_ enabled: Bool) {
        providerQuotaRuntime.applyAntigravityUsageEnabled(enabled)
    }

    func connectClaudeUsage(startReading: Bool) {
        providerQuotaRuntime.connectClaudeUsage(startReading: startReading)
    }

    func disconnectClaudeUsage() {
        providerQuotaRuntime.disconnectClaudeUsage()
    }

    func prepareClaudeUsageSetup() async throws -> URL {
        try await providerQuotaRuntime.prepareClaudeUsageSetup()
    }

    func completeClaudeUsageSetup() async throws {
        try await providerQuotaRuntime.completeClaudeUsageSetup()
    }

    func configureRemoteGateway() {
        guard !isTerminating else { return }
        remoteGatewayController.configure(windowStatesManager: self)
    }

    // MARK: - Session-Link Bridge Lifecycle

    /// Attaches the process-wide bridge to this manager's session-link host. Idempotent; safe to call on every window registration.
    func attachAgentSessionLinkBridge() {
        AgentSessionLinkRuntimeBridge.shared.attach(host: sessionLinkHost)
    }

    /// Republishes the outer restore topology to the launch coordinator.
    func notifyAgentSessionLinkTopologyChanged() {
        guard !isTerminating else { return }
        AgentSessionLinkRuntimeBridge.shared.noteTopologyMayHaveChanged()
    }

    /// Window close/unregister. Revokes every link with either endpoint in that window.
    func invalidateAgentSessionLinks(forClosedWindowID windowID: Int) {
        guard !isTerminating else { return }
        Task { @MainActor in
            await AgentSessionLinkRuntimeBridge.shared.invalidateWindow(windowID, reason: .windowClosed)
        }
    }

    /// Workspace switch on one window. Parks exact saved ownership before revocation unless deleting.
    func invalidateAgentSessionLinks(forWindowID windowID: Int, leavingWorkspaceID workspaceID: UUID) {
        guard !isTerminating else { return }
        if !workspaceActivityCoordinator.isDeleting(workspaceID: workspaceID) {
            AgentSessionLinkRuntimeBridge.shared.noteOversightWorkspaceSwitching(
                windowID: windowID,
                workspaceID: workspaceID
            )
        }
        Task { @MainActor in
            await AgentSessionLinkRuntimeBridge.shared.invalidateWorkspace(
                workspaceID,
                windowID: windowID,
                reason: .workspaceSwitched
            )
        }
    }
}
