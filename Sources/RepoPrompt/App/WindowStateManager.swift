import RepoPromptACPProviders
import RepoPromptPersistence
import RepoPromptSettingsCore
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
import SwiftUI

struct WindowSessionSnapshot: Codable {
    var version: Int
    var windows: [WindowSessionEntry]
}

struct WindowSessionEntry: Codable {
    var windowKind: WindowKind
    var workspaceID: UUID?
    var workspaceName: String?
    var isSystemWorkspace: Bool
    var isEphemeral: Bool
    var primaryRepoPath: String?
    var lastFocused: Bool
    /// Sticky instance number for this workspace in this window (for deterministic restore)
    var workspaceInstanceNumber: Int?
    /// This window's "Enable MCP tools for this window" switch. `nil` (legacy snapshots) keeps
    /// the new-window seeding from the global default; an explicit value is restored per window
    /// and never written back to that default (#143).
    var mcpToolsEnabled: Bool?
}

struct WindowSessionCaptureCandidate {
    let windowID: Int
    let entry: WindowSessionEntry?
}

struct WindowInitialRefreshDeferral: Equatable {
    let id: UUID
    let waiterID: UUID
}

enum WindowSessionSnapshotBuilder {
    static func build(
        version: Int,
        candidates: [WindowSessionCaptureCandidate],
        excludedWindowIDs: Set<Int>,
        unclaimedRestoreEntries: [WindowSessionEntry] = []
    ) -> WindowSessionSnapshot {
        var entries: [WindowSessionEntry] = []
        for candidate in candidates {
            guard !excludedWindowIDs.contains(candidate.windowID) else { continue }
            guard let entry = candidate.entry else { continue }
            entries.append(entry)
        }
        entries.append(contentsOf: unclaimedRestoreEntries)
        return WindowSessionSnapshot(version: version, windows: entries)
    }
}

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

    func load() -> WindowSessionSnapshot? {
        #if DEBUG
            let startMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            let snapshot = try decoder.decode(WindowSessionSnapshot.self, from: data)
            #if DEBUG
                if let startMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.sessionDiskLoad status=success entries=\(snapshot.windows.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path)"
                    )
                }
            #endif
            return snapshot
        } catch {
            #if DEBUG
                if let startMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.sessionDiskLoad status=missingOrFailed duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: startMS)) file=\(fileURL.path) error=\(String(describing: error))"
                    )
                }
            #endif
            return nil
        }
    }
}

@MainActor
final class WorkspaceActivityCoordinator {
    struct ActivationLease: Equatable {
        fileprivate let id: UUID
        fileprivate let workspaceID: UUID
    }

    struct DeletionLease: Equatable {
        fileprivate let id: UUID
        let workspaceIDs: Set<UUID>
    }

    struct DeletionClaim: Equatable {
        let lease: DeletionLease
        let blockedReasonsByWorkspaceID: [UUID: String]
    }

    private final class WeakWorkspaceManager {
        weak var value: WorkspaceManagerViewModel?

        init(_ value: WorkspaceManagerViewModel) {
            self.value = value
        }
    }

    private var workspaceManagersByOwnerID: [UUID: WeakWorkspaceManager] = [:]
    private var activationWorkspaceIDByLeaseID: [UUID: UUID] = [:]
    private var deletionLeaseIDByWorkspaceID: [UUID: UUID] = [:]
    private struct LaneRetirementClaim {
        let id: UUID
        var tabIDs: Set<UUID> = []
    }

    private var laneRetirementClaims: [UUID: LaneRetirementClaim] = [:]
    private let confirmedDeletionTimeout: Duration

    init(confirmedDeletionTimeout: Duration = .seconds(15)) {
        self.confirmedDeletionTimeout = confirmedDeletionTimeout
    }

    func register(ownerID: UUID, workspaceManager: WorkspaceManagerViewModel) {
        workspaceManagersByOwnerID[ownerID] = WeakWorkspaceManager(workspaceManager)
    }

    func unregister(ownerID: UUID) {
        workspaceManagersByOwnerID.removeValue(forKey: ownerID)
    }

    /// Includes the outgoing editor until a switch or the final close save has settled.
    /// Nonvisual session workspace projections never register with this coordinator.
    func hasPresentedComposeTab(workspaceID: UUID, tabIDs: Set<UUID>) -> Bool {
        workspaceManagersByOwnerID.values.contains { entry in
            entry.value?.hasPresentedComposeTab(workspaceID: workspaceID, tabIDs: tabIDs) == true
        }
    }

    func archiveTabsMatchPublishedEdits(workspaceID: UUID, tabs: [UUID: ComposeTabState]) -> Bool {
        !workspaceManagersByOwnerID.values.contains { entry in
            entry.value?.hasUnpublishedArchiveTabEdits(workspaceID: workspaceID, canonicalTabs: tabs) == true
        }
    }

    /// The workspace claim already excludes new activations. Reserve the exact carriers
    /// against selection in windows that already have this workspace open.
    func fenceLaneRetirementPresentation(workspaceID: UUID, tabIDs: Set<UUID>) -> Bool {
        guard var claim = laneRetirementClaims[workspaceID],
              !hasPresentedComposeTab(workspaceID: workspaceID, tabIDs: tabIDs)
        else { return false }
        claim.tabIDs = tabIDs
        laneRetirementClaims[workspaceID] = claim
        return true
    }

    func fencedComposeTabIDs(workspaceID: UUID) -> Set<UUID> {
        laneRetirementClaims[workspaceID]?.tabIDs ?? []
    }

    func isComposeTabFencedForRetirement(workspaceID: UUID, tabID: UUID) -> Bool {
        fencedComposeTabIDs(workspaceID: workspaceID).contains(tabID)
    }

    func beginActivation(workspaceID: UUID) -> ActivationLease? {
        guard deletionLeaseIDByWorkspaceID[workspaceID] == nil,
              laneRetirementClaims[workspaceID] == nil
        else { return nil }
        let lease = ActivationLease(id: UUID(), workspaceID: workspaceID)
        activationWorkspaceIDByLeaseID[lease.id] = workspaceID
        return lease
    }

    func endActivation(_ lease: ActivationLease) {
        guard activationWorkspaceIDByLeaseID[lease.id] == lease.workspaceID else { return }
        activationWorkspaceIDByLeaseID.removeValue(forKey: lease.id)
    }

    func claimLaneRetirement(workspaceID: UUID) -> UUID? {
        guard deletionLeaseIDByWorkspaceID[workspaceID] == nil,
              laneRetirementClaims[workspaceID] == nil,
              !activationWorkspaceIDByLeaseID.values.contains(workspaceID)
        else { return nil }
        let claimID = UUID()
        laneRetirementClaims[workspaceID] = LaneRetirementClaim(id: claimID)
        return claimID
    }

    func hasLaneRetirementClaim(workspaceID: UUID) -> Bool {
        laneRetirementClaims[workspaceID] != nil
    }

    func releaseLaneRetirement(workspaceID: UUID, claimID: UUID) {
        guard laneRetirementClaims[workspaceID]?.id == claimID else { return }
        laneRetirementClaims.removeValue(forKey: workspaceID)
    }

    func claimDeletion(workspaceIDs: Set<UUID>) -> DeletionClaim {
        pruneReleasedWorkspaceManagers()
        let activeWorkspaceIDs = Set(workspaceManagersByOwnerID.values.compactMap { entry -> UUID? in
            guard let manager = entry.value, !manager.isPreparingForWindowClose else { return nil }
            return manager.activeWorkspaceID
        })
        let activatingWorkspaceIDs = Set(activationWorkspaceIDByLeaseID.values)
        let leaseID = UUID()
        var claimedWorkspaceIDs = Set<UUID>()
        var blockedReasonsByWorkspaceID: [UUID: String] = [:]

        for workspaceID in workspaceIDs {
            if activeWorkspaceIDs.contains(workspaceID) {
                blockedReasonsByWorkspaceID[workspaceID] = "Workspace is active in an open window."
            } else if activatingWorkspaceIDs.contains(workspaceID) {
                blockedReasonsByWorkspaceID[workspaceID] = "Workspace is being activated in another window."
            } else if deletionLeaseIDByWorkspaceID[workspaceID] != nil {
                blockedReasonsByWorkspaceID[workspaceID] = "Workspace deletion is already in progress."
            } else if laneRetirementClaims[workspaceID] != nil {
                blockedReasonsByWorkspaceID[workspaceID] = "A lane is being retired in this workspace."
            } else {
                deletionLeaseIDByWorkspaceID[workspaceID] = leaseID
                claimedWorkspaceIDs.insert(workspaceID)
            }
        }

        return DeletionClaim(
            lease: DeletionLease(id: leaseID, workspaceIDs: claimedWorkspaceIDs),
            blockedReasonsByWorkspaceID: blockedReasonsByWorkspaceID
        )
    }

    func releaseDeletion(_ lease: DeletionLease) {
        for workspaceID in lease.workspaceIDs where deletionLeaseIDByWorkspaceID[workspaceID] == lease.id {
            deletionLeaseIDByWorkspaceID.removeValue(forKey: workspaceID)
        }
    }

    /// A confirmed user deletion owns the targets before closing their presentations.
    /// Automatic cleanup continues to use the non-disruptive claim above.
    func claimConfirmedDeletion(workspaceIDs: Set<UUID>) async -> DeletionClaim {
        pruneReleasedWorkspaceManagers()
        let leaseID = UUID()
        var claimed = Set<UUID>()
        var failures: [UUID: String] = [:]
        let timeoutReason = "The workspace did not finish preparing for deletion before the timeout. Try deleting it again."
        let busyReason = "Workspace switch is in progress. Wait for it to finish and try deleting this workspace again."
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: confirmedDeletionTimeout)
        for workspaceID in workspaceIDs {
            if deletionLeaseIDByWorkspaceID[workspaceID] != nil {
                failures[workspaceID] = "Workspace deletion is already in progress."
            } else if laneRetirementClaims[workspaceID] != nil {
                failures[workspaceID] = "A lane is being retired in this workspace."
            } else {
                deletionLeaseIDByWorkspaceID[workspaceID] = leaseID
                claimed.insert(workspaceID)
            }
        }
        var cancellationTokensByWorkspaceID: [UUID: WorkspaceDeletionCancellationToken] = [:]
        for workspaceID in claimed {
            cancellationTokensByWorkspaceID[workspaceID] = WorkspaceDeletionCancellationToken(
                workspaceID: workspaceID
            )
        }
        defer {
            for cancellationToken in cancellationTokensByWorkspaceID.values {
                cancellationToken.cancel()
            }
        }
        let managers = workspaceManagersByOwnerID.values.compactMap(\.value).filter { !$0.isPreparingForWindowClose }
        for manager in managers {
            for workspaceID in claimed.sorted(by: { $0.uuidString < $1.uuidString }) {
                guard failures[workspaceID] == nil else { continue }
                guard !Task.isCancelled, clock.now < deadline else {
                    failures[workspaceID] = timeoutReason
                    continue
                }
                if manager.activeWorkspaceSwitch?.targetWorkspaceID == workspaceID
                    || (manager.activeWorkspaceID == workspaceID && manager.isSwitchingWorkspace)
                {
                    failures[workspaceID] = busyReason
                    continue
                }
                guard let cancellationToken = cancellationTokensByWorkspaceID[workspaceID] else {
                    failures[workspaceID] = timeoutReason
                    continue
                }
                let outcome = await awaitBoundedDeletionOperation(
                    until: deadline,
                    cancellationToken: cancellationToken
                ) {
                    await manager.finishWorkspaceCreation(workspaceIDs: [workspaceID])
                    guard cancellationToken.isActive else { return }
                }
                if case .timedOut = outcome {
                    failures[workspaceID] = timeoutReason
                } else if manager.activeWorkspaceSwitch?.targetWorkspaceID == workspaceID
                    || (manager.activeWorkspaceID == workspaceID && manager.isSwitchingWorkspace)
                {
                    failures[workspaceID] = busyReason
                }
            }
        }
        // A switch can begin after preparation completes but before the activation wait. Recheck
        // the exact target before waiting so confirmed deletion never takes over that user action.
        for manager in managers {
            for workspaceID in claimed where failures[workspaceID] == nil {
                if manager.activeWorkspaceSwitch?.targetWorkspaceID == workspaceID
                    || (manager.activeWorkspaceID == workspaceID && manager.isSwitchingWorkspace)
                {
                    failures[workspaceID] = busyReason
                }
            }
        }
        // Existing activations must relinquish their leases before records can be removed.
        let pendingActivationWorkspaceIDs = Set(claimed.filter { failures[$0] == nil })
        while !pendingActivationWorkspaceIDs.isDisjoint(with: activationWorkspaceIDByLeaseID.values),
              !Task.isCancelled, clock.now < deadline
        {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            try? await Task.sleep(for: min(remaining, .milliseconds(20)))
        }
        for workspaceID in pendingActivationWorkspaceIDs.intersection(activationWorkspaceIDByLeaseID.values) {
            failures[workspaceID] = "The workspace did not finish cancelling its open operation. Try deleting it again."
        }
        if Task.isCancelled || clock.now >= deadline {
            for workspaceID in claimed where failures[workspaceID] == nil {
                failures[workspaceID] = timeoutReason
            }
        }
        for manager in managers {
            guard let workspaceID = manager.activeWorkspaceID,
                  claimed.contains(workspaceID), failures[workspaceID] == nil
            else { continue }
            guard !Task.isCancelled, clock.now < deadline else {
                failures[workspaceID] = timeoutReason
                continue
            }
            guard let cancellationToken = cancellationTokensByWorkspaceID[workspaceID] else {
                failures[workspaceID] = timeoutReason
                continue
            }
            let outcome = await awaitBoundedDeletionOperation(
                until: deadline,
                cancellationToken: cancellationToken
            ) {
                await manager.closeForConfirmedWorkspaceDeletion(
                    workspaceID: workspaceID,
                    deletionToken: cancellationToken
                )
            }
            if case let .completed(error) = outcome, let error {
                failures[workspaceID] = error
            } else if case .timedOut = outcome {
                failures[workspaceID] = timeoutReason
            }
        }
        if Task.isCancelled || clock.now >= deadline {
            for workspaceID in claimed where failures[workspaceID] == nil {
                failures[workspaceID] = timeoutReason
            }
        }
        // Some exact owners no longer have a manager. The existing workspace deletion lease
        // fences new activation while confirmed deletion joins their durable release.
        for workspaceID in claimed.sorted(by: { $0.uuidString < $1.uuidString }) where failures[workspaceID] == nil {
            guard deletionLeaseIDByWorkspaceID[workspaceID] == leaseID,
                  let token = cancellationTokensByWorkspaceID[workspaceID], token.isActive,
                  !Task.isCancelled, clock.now < deadline
            else {
                failures[workspaceID] = timeoutReason
                continue
            }
            let released = await AgentSessionRuntimeHost.drainRetainedHostsForWorkspaceDeletion(workspaceID: workspaceID, until: deadline) {
                self.deletionLeaseIDByWorkspaceID[workspaceID] == leaseID && token.isActive
            }
            if !released || deletionLeaseIDByWorkspaceID[workspaceID] != leaseID || !token.isActive || Task.isCancelled || clock.now >= deadline {
                failures[workspaceID] = "The workspace's Agent runtime has not finished saving and releasing its resources. Try deleting it again."
            }
        }
        for workspaceID in failures.keys {
            cancellationTokensByWorkspaceID[workspaceID]?.cancel()
        }
        for workspaceID in failures.keys where claimed.remove(workspaceID) != nil {
            if deletionLeaseIDByWorkspaceID[workspaceID] == leaseID {
                deletionLeaseIDByWorkspaceID.removeValue(forKey: workspaceID)
            }
        }
        return DeletionClaim(
            lease: DeletionLease(id: leaseID, workspaceIDs: claimed),
            blockedReasonsByWorkspaceID: failures
        )
    }

    private enum BoundedDeletionOperationResult<Value: Sendable> {
        case completed(Value)
        case timedOut
    }

    /// Runs one potentially uncooperative teardown step without allowing its late
    /// completion to continue the confirmed-delete sequence after the lease expires.
    private func awaitBoundedDeletionOperation<Value: Sendable>(
        until deadline: ContinuousClock.Instant,
        cancellationToken: WorkspaceDeletionCancellationToken,
        operation: @escaping @MainActor @Sendable () async -> Value
    ) async -> BoundedDeletionOperationResult<Value> {
        let clock = ContinuousClock()
        let remaining = clock.now.duration(to: deadline)
        guard !Task.isCancelled, remaining > .zero else {
            cancellationToken.cancel()
            return .timedOut
        }

        let (stream, continuation) = AsyncStream<BoundedDeletionOperationResult<Value>>.makeStream()
        let operationTask = Task { @MainActor in
            await continuation.yield(.completed(operation()))
            continuation.finish()
        }
        let outcome = await withTaskGroup(of: BoundedDeletionOperationResult<Value>.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next() ?? .timedOut
            }
            group.addTask {
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return .timedOut
                }
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
        continuation.finish()

        switch outcome {
        case .completed:
            operationTask.cancel()
        case .timedOut:
            cancellationToken.cancel()
            operationTask.cancel()
        }
        return outcome
    }

    private func pruneReleasedWorkspaceManagers() {
        workspaceManagersByOwnerID = workspaceManagersByOwnerID.filter { $0.value.value != nil }
    }
}

/// Manages all the open WindowState objects, letting you easily
/// find the "latest" one or broadcast to all windows if needed.
@MainActor
class WindowStatesManager: ObservableObject {
    private final class WeakWindowState {
        weak var value: WindowState?

        init(_ value: WindowState) {
            self.value = value
        }
    }

    /// 🚀 Single, shared instance for the entire app
    static let shared = WindowStatesManager()

    /// One gateway per application window catalog. Lazy ownership keeps Remote
    /// credentials and availability services out of ordinary window/test setup.
    lazy var remoteGatewayController = RemoteGatewayController()

    /// App-global bundled router registry plus shared backend credential/readiness authorities.
    let modelRouterRuntime = AgentTaskRouterRuntime()

    /// Default-off, app-scoped usage observers; construction starts no provider process.
    let providerQuotaRuntime = ProviderQuotaRuntime()

    /// Serializes workspace activation and deletion claims across every app window.
    let workspaceActivityCoordinator = WorkspaceActivityCoordinator()

    /// Flag indicating the app is terminating. When true, observation-triggering
    /// operations should be skipped to prevent EXC_BAD_ACCESS crashes during shutdown.
    /// This is checked by views and view models before triggering updates.
    private(set) var isTerminating = false

    /// Prevent accidental secondary instances
    let agentRuntimeStore: AgentSessionRuntimeStore

    private init(windowSessionFileURL: URL = WindowSessionStore.sessionFileURL(), agentRuntimeStore: AgentSessionRuntimeStore? = nil) {
        self.agentRuntimeStore = agentRuntimeStore ?? .shared
        windowSessionWriter = WindowSessionDiskWriter(fileURL: windowSessionFileURL)
        modelRouterRuntime.usageBalancer = providerQuotaRuntime.usageAdvisor
        autoRestoreWorkspacesEnabled = UserDefaults.standard.object(forKey: WindowStatesManager.autoRestoreDefaultsKey) as? Bool ?? false
        GlobalSettingsStore.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.isTerminating else { return }
                updateKeyboardShortcutsState()
            }
            .store(in: &focusCancellables)
        for name in [
            NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
            UserDefaults.didChangeNotification
        ] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.updateKeyboardShortcutsState() }
                .store(in: &focusCancellables)
        }
        updateKeyboardShortcutsState()
    }

    // ──────────────────────────────────────────────────────────────
    // Existing stored properties follow (unchanged)
    // ──────────────────────────────────────────────────────────────

    /// All active windows in the order they were created
    @Published var allWindows: [WindowState] = [] {
        didSet {
            modelRoutingWindowIndexes = Dictionary(
                allWindows.enumerated().map { ($1.windowID, $0) },
                uniquingKeysWith: { _, _ in -1 }
            )
        }
    }

    // Admission/visit bookkeeping only. Exact saved execution is retained by the runtime store.
    var preparedOversightPreparationInFlight: [UUID: Int] = [:]
    var preparedOversightUIVisits: Set<UUID> = []
    var preparedOversightCleanupTask: Task<Void, Never>?
    var preparedOversightCleanupDirty = false
    var preparedOversightConsentPairs: [UUID: Set<AgentSessionOversightIntent>] = [:]
    var preparedOversightRunObservations: [UUID: AgentSessionLinkObservationToken] = [:]
    var preparedOversightPendingVisits: [UUID: @MainActor () async -> Void] = [:]
    var canonicalDeferredVisitTickets: [UUID: UUID] = [:]
    #if DEBUG
        var test_scheduleCanonicalVisitResume: ((@escaping @MainActor () async -> Void) -> Void)?
    #endif
    /// Presentation census only; independent routes and writers are resolved by the host store.
    var sessionRuntimeWindows: [WindowState] {
        allWindows
    }

    #if DEBUG
        var test_savedHostProviderEnvironments: [UUID: AppSavedAgentSessionExecution.ProviderEnvironment] = [:]
        var test_savedHostRootProbeCheckpoint: WorkspaceRootDirectoryProbe.Checkpoint?
    #endif

    private var modelRoutingWindowIndexes: [Int: Int] = [:]

    /// Read-only exact lookup for configuration-only routing. Never falls back to discovery.
    func modelRoutingWindow(withID id: Int) -> WindowState? {
        guard !isTerminating else { return nil }
        guard let index = modelRoutingWindowIndexes[id],
              allWindows.indices.contains(index), allWindows[index].windowID == id,
              !allWindows[index].isClosing else { return nil }
        return allWindows[index]
    }

    /// Any incoming URLs that arrived before a window was ready
    @Published var pendingURLs: [URL] = []
    @Published var autoRestoreWorkspacesEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(autoRestoreWorkspacesEnabled, forKey: WindowStatesManager.autoRestoreDefaultsKey)
        }
    }

    /// We keep references to the focus-change cancellables (if we needed direct Combine usage),
    /// but in this example we rely on a callback approach from each WindowState.
    private var focusCancellables = Set<AnyCancellable>()

    private static let autoRestoreDefaultsKey = "autoRestoreWorkspacesEnabled_v2"

    /// Promotes the Pro default for auto-restore only when the user has never
    /// explicitly picked a value for this setting.
    static func applyProAutoRestoreDefaultIfUnset() {
        guard UserDefaults.standard.object(forKey: autoRestoreDefaultsKey) == nil else { return }
        shared.autoRestoreWorkspacesEnabled = true
    }

    /// Monotonically-increasing "next instance number" per workspace ID.
    /// This value only ever increases within the app lifetime; we do not reuse numbers.
    private var nextInstanceNumberByWorkspace: [UUID: Int] = [:]

    /// Current assigned instance number per window ID.
    /// Tuple stores the workspace ID and the assigned instance number for that window.
    private var assignedInstanceByWindowID: [Int: (workspaceID: UUID, number: Int)] = [:]

    /// Remembers a window's previously assigned number per workspace
    /// to support reclaiming the same number when it returns.
    private var windowWorkspaceNumberHistory: [Int: [UUID: Int]] = [:]

    /// Restored instance numbers available for each workspace from the last session.
    /// Numbers are consumed as windows for that workspace are restored.
    private var restoredInstanceNumbersByWorkspace: [UUID: [Int]] = [:]

    /// Waiters for programmatic window creation.
    /// Each waiter is waiting for a new window to be registered that wasn't in the excluded set.
    private struct WindowOpenWaiter {
        let id: UUID
        let excludeWindowIDs: Set<Int>
        let expectedInitialRefreshDeferralID: UUID?
        let restoreWorkspaceID: UUID?
        let continuation: CheckedContinuation<WindowState, Error>

        var defersInitialAgentSystemWorkspaceRefresh: Bool {
            expectedInitialRefreshDeferralID != nil
        }
    }

    private var windowOpenWaiters: [WindowOpenWaiter] = []
    private var pendingInitialRefreshDeferrals: [WindowInitialRefreshDeferral] = []

    private let windowSessionWriter: WindowSessionDiskWriter
    private var explicitlyClosingWindowIDs: Set<Int> = []
    /// A closing window may leave `allWindows` before app termination starts. Weak retention
    /// lets termination join any still-live teardown without extending the window's lifetime.
    private var closingWindowReferences: [WeakWindowState] = []
    // AppKit can unregister and release windows before the asynchronous termination task starts.
    // Capture participants at the synchronous termination fence so their process owners survive
    // until Context Builder and Agent Mode teardown have both joined.
    private var terminationWindowSnapshot: [WindowState] = []
    private var restoreQueue: [WindowSessionEntry] = []
    private var hasLoadedRestoreSession = false
    private var restorePersistenceGate = WindowSessionRestorePersistenceGate()
    private struct WorkspaceLinkRestoreWaiter {
        let workspaceID: UUID
        let openedWindowID: Int?
        let continuation: CheckedContinuation<Void, Never>
    }

    private var workspaceLinkRestoreWaiters: [UUID: WorkspaceLinkRestoreWaiter] = [:]

    var isLoadingWindowRestoreSnapshot: Bool {
        restorePersistenceGate.isRestoreSessionLoadPending
    }

    private func isWaitingForWindowRestore(workspaceID: UUID, openedWindowID: Int?) -> Bool {
        if let openedWindowID {
            return allWindows.contains { $0.windowID == openedWindowID && !$0.isClosing && $0.hasUnfinishedRestoreExecution }
        }
        // A legacy entry without a UUID can still resolve by name or path. Entries with another
        // UUID cannot supply this workspace, so they need not hold the route through the grace.
        return isLoadingWindowRestoreSnapshot || (
            restorePersistenceGate.pendingRestoreEntryCount > 0 && restoreQueue.contains { $0.workspaceID == workspaceID || $0.workspaceID == nil }
        ) || allWindows.contains { !$0.isClosing && $0.hasUnfinishedRestoreExecution }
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
    private(set) var agentSessionOversightRestoreTopologyState: AgentSessionOversightRestoreTopologyState = .pending
    /// How many restore entries the grace valve gave up on. Non-zero makes absence uncertain.
    private var abandonedRestoreEntryCount = 0
    private var didBootstrapAgentSessionOversightIntentStore = false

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
        return restorePersistenceGate.oversightTopologyState(
            hasPendingWindowExecution: restoringWindows.contains { $0.hasUnfinishedRestoreExecution },
            abandonedEntryCount: abandonedRestoreEntryCount + restoringWindows.reduce(0) { $0 + $1.abandonedRestoreCount }
        )
    }

    func windowRestoreExecutionDidChange() {
        updateWindowRestoreConsumers()
    }

    func claimInitialRefreshDeferralForNewWindow() -> WindowInitialRefreshDeferral? {
        guard !pendingInitialRefreshDeferrals.isEmpty else { return nil }
        return pendingInitialRefreshDeferrals.removeFirst()
    }

    private func clearPendingInitialRefreshDeferral(waiterID: UUID) {
        pendingInitialRefreshDeferrals.removeAll { $0.waiterID == waiterID }
    }

    nonisolated static func initialAgentSystemWorkspaceRefreshDeferralClaimMatches(
        waiterID: UUID,
        expectedDeferralID: UUID?,
        claimedWaiterID: UUID?,
        claimedDeferralID: UUID?
    ) -> Bool {
        guard let expectedDeferralID else { return true }
        return claimedWaiterID == waiterID && claimedDeferralID == expectedDeferralID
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
        guard autoRestoreWorkspacesEnabled else {
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.session skipped reason=autoRestoreDisabled registeredWindows=\(allWindows.count)")
            #endif
            updateWindowRestoreConsumers()
            return
        }

        #if DEBUG
            let loadStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        restorePersistenceGate.beginRestoreSessionLoad()
        Task { [weak self] in
            guard let self else { return }
            let snapshot = await windowSessionWriter.load()
            await MainActor.run {
                let entries = snapshot?.windows.filter { !$0.isEphemeral } ?? []
                #if DEBUG
                    if let loadStartMS {
                        WorkspaceRestorePerfLog.log(
                            "restore.session loaded snapshotEntries=\(snapshot?.windows.count ?? 0) restoredEntries=\(entries.count) registeredWindows=\(self.allWindows.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: loadStartMS))"
                        )
                    }
                    let applyStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
                #endif

                // Seed instance-number state from snapshot for deterministic restore
                self.preseedInstanceNumberState(from: snapshot)

                self.restoreQueue = entries
                // Count every restore entry as in-progress before handing any out, so
                // entries destined for windows that have not registered yet keep the
                // persistence gate held (multi-window crash restore).
                self.restorePersistenceGate.finishRestoreSessionLoad(pendingEntryCount: entries.count)
                if !entries.isEmpty {
                    self.applyRestoreEntriesIfPossible()
                }
                self.flushDeferredWindowSessionPersistIfRestoreIdle()
                self.scheduleLeftoverRestoreEntryGraceReleaseIfNeeded()
                self.updateWindowRestoreConsumers()
                #if DEBUG
                    if let applyStartMS {
                        WorkspaceRestorePerfLog.log(
                            "restore.session applied restoredEntries=\(entries.count) registeredWindows=\(self.allWindows.count) remainingQueue=\(self.restoreQueue.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: applyStartMS))"
                        )
                    }
                #endif
            }
        }
    }

    /// Pre-seeds instance number state from a loaded session snapshot.
    /// This ensures that restored windows get the same instance numbers they had before.
    private func preseedInstanceNumberState(from snapshot: WindowSessionSnapshot?) {
        restoredInstanceNumbersByWorkspace.removeAll()
        nextInstanceNumberByWorkspace.removeAll()
        guard let snapshot else { return }

        var maxByWorkspace: [UUID: Int] = [:]
        for entry in snapshot.windows {
            guard !entry.isEphemeral, let workspaceID = entry.workspaceID else { continue }

            // Only process entries with valid instance numbers
            guard let number = entry.workspaceInstanceNumber, number >= 1 else { continue }

            restoredInstanceNumbersByWorkspace[workspaceID, default: []].append(number)
            maxByWorkspace[workspaceID] = max(maxByWorkspace[workspaceID] ?? number, number)
        }

        // Restore consumes entries in saved window order. Sorting numbers would transfer a
        // later window's persisted MCP identity to an earlier window on the same workspace.
        for (wsID, numbers) in restoredInstanceNumbersByWorkspace {
            var seen: Set<Int> = []
            restoredInstanceNumbersByWorkspace[wsID] = numbers.filter { seen.insert($0).inserted }
        }

        // Set "next" counters just past the highest restored instance
        for (wsID, maxNumber) in maxByWorkspace {
            nextInstanceNumberByWorkspace[wsID] = maxNumber + 1
        }
    }

    // MARK: - Programmatic Window Creation

    /// Opens a new main window and waits for it to be registered.
    ///
    /// This method uses `AppWindowOpener` to trigger SwiftUI's `openWindow(id: "main")`,
    /// then waits for the new window to appear in `allWindows`.
    ///
    /// - Returns: The newly created `WindowState`
    /// - Throws: `WindowOpenError.openerUnavailable` if no opener is installed
    func openNewMainWindow(
        deferringInitialAgentSystemWorkspaceRefresh: Bool = false,
        matchingRestoreWorkspaceID: UUID? = nil
    ) async throws -> WindowState {
        // Capture existing window IDs to identify the new one
        let excludeWindowIDs = Set(allWindows.map(\.windowID))
        let waiterID = UUID()
        let refreshDeferral = deferringInitialAgentSystemWorkspaceRefresh
            ? WindowInitialRefreshDeferral(id: UUID(), waiterID: waiterID)
            : nil
        if let refreshDeferral {
            pendingInitialRefreshDeferrals.append(refreshDeferral)
        }

        // Wait for the new window to be registered
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Add waiter
                windowOpenWaiters.append(WindowOpenWaiter(
                    id: waiterID,
                    excludeWindowIDs: excludeWindowIDs,
                    expectedInitialRefreshDeferralID: refreshDeferral?.id,
                    restoreWorkspaceID: matchingRestoreWorkspaceID,
                    continuation: continuation
                ))

                // Trigger window creation via SwiftUI
                do {
                    try AppWindowOpener.shared.openMainWindow()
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
            // If the waiter is already gone, it may have been fulfilled and resumed; do not clear a
            // routed window's claimed deferral from a late cancellation handler.
            clearPendingInitialRefreshDeferral(waiterID: waiterID)
            return
        }
        let waiter = windowOpenWaiters.remove(at: index)
        if waiter.defersInitialAgentSystemWorkspaceRefresh {
            cleanupInitialRefreshDeferral(waiterID: waiter.id, reason: "waiterCancelled")
        }
        waiter.continuation.resume(throwing: error)
    }

    private func cleanupInitialRefreshDeferral(waiterID: UUID, reason: String) {
        clearPendingInitialRefreshDeferral(waiterID: waiterID)
        let claimedWindows = allWindows.filter { $0.claimedInitialRefreshDeferralWaiterID == waiterID }
        for window in claimedWindows {
            #if DEBUG
                WorkspaceRestorePerfLog.log(
                    "agentSessionIndex.initialSystemRefreshDeferral cleanup windowID=\(window.windowID) waiterID=\(waiterID.uuidString.prefix(8)) deferralID=\(window.claimedInitialRefreshDeferralID?.uuidString.prefix(8).description ?? "nil") reason=\(reason)"
                )
            #endif
            window.agentModeViewModel.finishInitialSystemWorkspaceSessionListRefreshDeferral(refreshIfStillSystem: true)
        }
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
        if waiter.defersInitialAgentSystemWorkspaceRefresh {
            verifyInitialRefreshDeferralClaim(waiter: waiter, newState: newState)
        }
        waiter.continuation.resume(returning: newState)
        return waiter.restoreWorkspaceID
    }

    private func windowOpenWaiterIndex(for newState: WindowState) -> Int? {
        if let claimedWaiterID = newState.claimedInitialRefreshDeferralWaiterID,
           let claimedDeferralID = newState.claimedInitialRefreshDeferralID
        {
            if let claimedWaiterIndex = windowOpenWaiters.firstIndex(where: { waiter in
                waiter.id == claimedWaiterID
                    && waiter.expectedInitialRefreshDeferralID == claimedDeferralID
                    && !waiter.excludeWindowIDs.contains(newState.windowID)
            }) {
                return claimedWaiterIndex
            }

            cleanupClaimedInitialRefreshDeferral(
                for: newState,
                reason: "noMatchingClaimedWindowOpenWaiter"
            )
            return windowOpenWaiters.firstIndex(where: { waiter in
                !waiter.defersInitialAgentSystemWorkspaceRefresh
                    && !waiter.excludeWindowIDs.contains(newState.windowID)
            })
        }

        return windowOpenWaiters.firstIndex(where: { waiter in
            !waiter.defersInitialAgentSystemWorkspaceRefresh
                && !waiter.excludeWindowIDs.contains(newState.windowID)
        })
    }

    private func verifyInitialRefreshDeferralClaim(waiter: WindowOpenWaiter, newState: WindowState) {
        clearPendingInitialRefreshDeferral(waiterID: waiter.id)
        let matches = Self.initialAgentSystemWorkspaceRefreshDeferralClaimMatches(
            waiterID: waiter.id,
            expectedDeferralID: waiter.expectedInitialRefreshDeferralID,
            claimedWaiterID: newState.claimedInitialRefreshDeferralWaiterID,
            claimedDeferralID: newState.claimedInitialRefreshDeferralID
        )
        guard !matches else { return }

        #if DEBUG
            WorkspaceRestorePerfLog.log(
                "agentSessionIndex.initialSystemRefreshDeferral attributionMismatch routedWindowID=\(newState.windowID) waiterID=\(waiter.id.uuidString.prefix(8)) expectedDeferralID=\(waiter.expectedInitialRefreshDeferralID?.uuidString.prefix(8).description ?? "nil") claimedWaiterID=\(newState.claimedInitialRefreshDeferralWaiterID?.uuidString.prefix(8).description ?? "nil") claimedDeferralID=\(newState.claimedInitialRefreshDeferralID?.uuidString.prefix(8).description ?? "nil")"
            )
            assertionFailure("Programmatic new-window Agent refresh deferral was claimed by a different window than the routed waiter.")
        #endif

        for window in allWindows where window !== newState && window.claimedInitialRefreshDeferralWaiterID == waiter.id {
            window.agentModeViewModel.finishInitialSystemWorkspaceSessionListRefreshDeferral(refreshIfStillSystem: true)
        }
    }

    private func cleanupClaimedInitialRefreshDeferral(for state: WindowState, reason: String) {
        guard let waiterID = state.claimedInitialRefreshDeferralWaiterID else { return }
        #if DEBUG
            WorkspaceRestorePerfLog.log(
                "agentSessionIndex.initialSystemRefreshDeferral unmatchedClaim windowID=\(state.windowID) waiterID=\(waiterID.uuidString.prefix(8)) deferralID=\(state.claimedInitialRefreshDeferralID?.uuidString.prefix(8).description ?? "nil") reason=\(reason)"
            )
        #endif
        state.agentModeViewModel.finishInitialSystemWorkspaceSessionListRefreshDeferral(refreshIfStillSystem: true)
    }

    private func applyNextRestoreEntryIfAvailable(to state: WindowState, matching workspaceID: UUID? = nil) {
        // A workspace link may open a new window after the startup grace period. It can satisfy
        // an unclaimed entry for its own target without consuming another workspace's entry.
        let index = if let workspaceID {
            restoreQueue.firstIndex { $0.workspaceID == workspaceID }
        } else {
            restoreQueue.indices.first
        }
        guard let index else { return }
        let entry = restoreQueue.remove(at: index)
        #if DEBUG
            WorkspaceRestorePerfLog.log(
                "restore.entry assign windowID=\(state.windowID) workspaceID=\(WorkspaceRestorePerfLog.shortID(entry.workspaceID)) workspaceName=\(entry.workspaceName ?? "nil") isSystem=\(entry.isSystemWorkspace) remainingQueue=\(restoreQueue.count) registeredWindows=\(allWindows.count)"
            )
        #endif
        let windowID = state.windowID
        restorePersistenceGate.consumePendingRestoreEntry()
        restorePersistenceGate.beginRestoringWindow(windowID)
        if restoreQueue.isEmpty {
            leftoverRestoreEntryGraceTask?.cancel()
            leftoverRestoreEntryGraceTask = nil
        }
        state.applyWindowRestoreEntry(entry) { [weak self] in
            guard let self else { return }
            restorePersistenceGate.finishRestoringWindow(windowID)
            flushDeferredWindowSessionPersistIfRestoreIdle()
            updateWindowRestoreConsumers()
        }
    }

    /// Attempt to apply restore entries to any already-registered windows.
    private func applyRestoreEntriesIfPossible() {
        guard !restoreQueue.isEmpty else { return }
        for state in allWindows where !restoreQueue.isEmpty {
            applyNextRestoreEntryIfAvailable(to: state)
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
                "restore.window registered windowID=\(state.windowID) registeredWindows=\(allWindows.count) pendingRestoreEntries=\(restoreQueue.count)"
            )
        #endif

        // Notify that window count changed
        NotificationCenter.default.post(name: .windowCountDidChange, object: nil)

        // Notify any waiters for programmatic window creation
        let restoreWorkspaceID = notifyWindowOpenWaiters(newState: state)

        // Listen for focus changes in the window state:
        state.onFocusChanged = { [weak self] isFocused in
            guard let self else { return }
            updateKeyboardShortcutsState()
            persistWindowSession(reason: "focusChanged:\(isFocused)")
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

        applyNextRestoreEntryIfAvailable(to: state, matching: restoreWorkspaceID)

        // Assign an initial instance number if the workspace is already set
        if let ws = state.workspaceManager.activeWorkspace {
            let n = recordWorkspaceSwitch(forWindowID: state.windowID, to: ws)
            state.setWorkspaceInstanceAssignment(n.map { WorkspaceInstanceAssignment(workspaceID: ws.id, number: $0) })
        }

        // If we have pending URLs that arrived *before* any windows,
        // route them through the app router so scoped routes are parsed before
        // choosing a target window. Drain once and preserve ordering.
        // Only drain when non-empty: assigning the @Published array publishes objectWillChange even
        // for an empty removeAll, which would invalidate every manager observer a second time.
        let urlsToRoute = pendingURLs
        if !urlsToRoute.isEmpty {
            pendingURLs.removeAll()
            Task { @MainActor in
                for url in urlsToRoute {
                    await AppDeepLinkRouter.shared.route(url: url, preferredLegacyWindow: state)
                }
            }
        }

        updateKeyboardShortcutsState()
        // Idempotent: the process-wide oversight-link bridge resolves endpoints through this manager.
        attachAgentSessionLinkBridge()
        // Bootstrapped after the bridge has a host, so the launch load's presentation and worklist
        // land on a manager that can already broadcast and enumerate.
        bootstrapAgentSessionOversightIntentStoreIfNeeded()
        updateWindowRestoreConsumers()
        persistWindowSession(reason: "registerWindow")
        #if DEBUG
            if let registerStartMS {
                WorkspaceRestorePerfLog.log(
                    "restore.window registerComplete windowID=\(state.windowID) registeredWindows=\(allWindows.count) remainingRestoreEntries=\(restoreQueue.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: registerStartMS))"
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
        // Eager revocation for both endpoints of every link this window held. Operation-time identity
        // revalidation still catches a missed hook, but the surviving endpoint should learn now.
        invalidateAgentSessionLinks(forClosedWindowID: state.windowID)
        // Retract every attention notification this window owned; its sessions are gone.
        NotificationService.shared.agentNotifications.removeWindow(state.windowID)
        explicitlyClosingWindowIDs.remove(state.windowID)
        // A window that closes mid-restore must not leave the persistence gate held.
        restorePersistenceGate.finishRestoringWindow(state.windowID)

        // Skip notifications and updates during termination to prevent observation crashes
        guard !isTerminating else { return }
        updateWindowRestoreConsumers()

        // Notify that window count changed
        NotificationCenter.default.post(name: .windowCountDidChange, object: nil)

        // Inform the network manager that this window is gone
        Task { await ServerNetworkManager.shared.clearWindowSelectionIfClosed(state.windowID) }

        // Then update shortcuts in case we lost a focused window
        updateKeyboardShortcutsState()

        // Clear instance assignment for this window without reusing numbers
        clearInstanceAssignment(forWindowID: state.windowID)

        Task { @MainActor in
            await self.persistWindowSessionImmediately(reason: "unregisterWindow:\(state.windowID)")
        }
    }

    func markWindowAsExplicitlyClosing(windowID: Int) {
        guard !isTerminating else { return }
        guard allWindows.contains(where: { $0.windowID == windowID }) else { return }
        guard explicitlyClosingWindowIDs.insert(windowID).inserted else { return }

        Task { @MainActor in
            await self.persistWindowSessionImmediately(reason: "explicitClose:\(windowID)")
        }
    }

    func persistWindowSession(reason: String = "unspecified") {
        guard !AppLaunchConfiguration.current.suppressesWindowPersistence else { return }
        guard restorePersistenceGate.shouldPersistNow(reason: reason) else {
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.persist deferred reason=\(reason)")
            #endif
            return
        }
        let snapshot = captureCurrentSession()
        Task { await windowSessionWriter.scheduleWrite(snapshot) }
    }

    func persistWindowSessionImmediately(reason: String = "unspecified") async {
        guard !AppLaunchConfiguration.current.suppressesWindowPersistence else { return }
        guard restorePersistenceGate.shouldPersistNow(reason: reason) else {
            // Preserve the on-disk snapshot: it is still the authoritative record of
            // the previous session while restore has not finished applying it.
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.persist deferredImmediate reason=\(reason)")
            #endif
            return
        }
        let snapshot = captureCurrentSession()
        await windowSessionWriter.writeImmediately(snapshot)
    }

    private func flushDeferredWindowSessionPersistIfRestoreIdle() {
        guard let reason = restorePersistenceGate.takeFlushableDeferredReason() else { return }
        persistWindowSession(reason: "deferredDuringRestore:\(reason)")
    }

    /// How long leftover restore entries may hold the persistence gate while waiting
    /// for their windows to re-register before the gate is released.
    static let leftoverRestoreEntryGraceNanoseconds: UInt64 = 10_000_000_000

    /// Pending release valve for restore entries whose windows never re-registered
    /// (e.g. macOS reopened fewer windows than the snapshot recorded). Without it,
    /// leftover entries would keep session persistence disabled for the whole run.
    private var leftoverRestoreEntryGraceTask: Task<Void, Never>?

    private func scheduleLeftoverRestoreEntryGraceReleaseIfNeeded() {
        leftoverRestoreEntryGraceTask?.cancel()
        leftoverRestoreEntryGraceTask = nil
        guard !restoreQueue.isEmpty else { return }
        leftoverRestoreEntryGraceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.leftoverRestoreEntryGraceNanoseconds)
            guard !Task.isCancelled else { return }
            self?.releaseLeftoverRestoreEntryGateAfterGrace()
        }
    }

    private func releaseLeftoverRestoreEntryGateAfterGrace() {
        leftoverRestoreEntryGraceTask = nil
        guard restorePersistenceGate.pendingRestoreEntryCount > 0 else { return }
        #if DEBUG
            WorkspaceRestorePerfLog.log(
                "restore.persist leftoverEntriesReleased pendingEntries=\(restorePersistenceGate.pendingRestoreEntryCount) remainingQueue=\(restoreQueue.count)"
            )
        #endif
        abandonedRestoreEntryCount = max(abandonedRestoreEntryCount, restorePersistenceGate.pendingRestoreEntryCount)
        restorePersistenceGate.abandonPendingRestoreEntries()
        flushDeferredWindowSessionPersistIfRestoreIdle()
        updateWindowRestoreConsumers()
    }

    /// Keep queued entries after the grace period releases persistence. Claiming an
    /// entry removes it from the queue, so the restored window supplies its own capture.
    private func captureCurrentSession() -> WindowSessionSnapshot {
        let candidates = allWindows.map { $0.sessionCaptureCandidate() }

        return WindowSessionSnapshotBuilder.build(
            version: 4,
            candidates: candidates,
            excludedWindowIDs: explicitlyClosingWindowIDs,
            unclaimedRestoreEntries: restoreQueue
        )
    }

    // MARK: - Keyboard Shortcuts Enabling/Disabling

    /// Application commands remain available in Settings and after the last main window closes.
    /// Individual workspace/session handlers additionally require a key main window.
    private func updateKeyboardShortcutsState() {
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
        GlobalKeyboardShortcutsCoordinator.shared.updateRegistrationContext(hasEligibleMainWindow: eligible)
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

    /// Get the first window that has MCP tools enabled.
    func firstMCPEnabledWindow() -> WindowState? {
        allWindows.first { $0.mcpServer.windowToolsEnabled }
    }

    /// Get all window IDs that have MCP tools enabled.
    func mcpEnabledWindowIDs() -> [Int] {
        allWindows.filter(\.mcpServer.windowToolsEnabled).map(\.windowID)
    }

    /// Returns window count and multi-window mode status in a single call.
    func windowCountAndMode() -> (count: Int, isMultiWindowActive: Bool) {
        (allWindows.count, allWindows.count > 1)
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
            self.resumeWorkspaceLinkRestoreWaitersIfReady()
            // Before any async teardown: `stopAllServers()` clears each window's MCP tools request,
            // and the final session writes must still record the user's per-window switch (#143).
            for window in self.terminationWindowSnapshot {
                window.freezeMCPToolsPreferenceForTermination()
            }
            _ = (oracleInvocations ?? .shared).beginShutdown()
            self.preparedOversightCleanupTask?.cancel()
            self.modelRouterRuntime.cancelAll()
            // Cancel any pending focus/workspace change notifications that might trigger updates
            self.cancellablesDuringTermination()
        }
    }

    #if DEBUG
        /// A test-owned manager whose session snapshots go to `windowSessionFileURL`, never to the
        /// shared Application Support session file.
        static func makeForTesting(windowSessionFileURL: URL, agentRuntimeStore: AgentSessionRuntimeStore? = nil) -> WindowStatesManager {
            WindowStatesManager(windowSessionFileURL: windowSessionFileURL, agentRuntimeStore: agentRuntimeStore)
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

            init() {}
        }

        /// Seeds instance numbers from `snapshot` exactly as session restore does.
        func preseedInstanceNumberStateForTesting(from snapshot: WindowSessionSnapshot?) {
            preseedInstanceNumberState(from: snapshot)
        }

        func setUnclaimedRestoreEntriesForTesting(_ entries: [WindowSessionEntry]) {
            restoreQueue = entries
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
            nextInstanceNumberByWorkspace = state.next
            assignedInstanceByWindowID = state.assigned
            windowWorkspaceNumberHistory = state.history
            restoredInstanceNumbersByWorkspace = state.restored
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
        canonicalDeferredVisitTickets.removeAll()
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
            preparedOversightConsentPairs.removeAll()
            preparedOversightRunObservations.values.forEach { $0.invalidate() }
            preparedOversightRunObservations.removeAll()
            preparedOversightPendingVisits.removeAll()
            preparedOversightPreparationInFlight.removeAll()
            preparedOversightUIVisits.removeAll()
            preparedOversightCleanupTask?.cancel()
            preparedOversightCleanupTask = nil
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
        // The snapshot still carries these identities. A live switch cannot take
        // an instance number from a saved entry waiting for a window to claim it.
        let unclaimedNumbers = Set(
            restoreQueue.lazy.filter { $0.workspaceID == wsID }.compactMap(\.workspaceInstanceNumber)
        )

        // 1) Try to reclaim a remembered number for this window and workspace if not occupied
        if let remembered = windowWorkspaceNumberHistory[windowID]?[wsID] {
            let isOccupied = assignedInstanceByWindowID.contains { otherWindowID, current in
                otherWindowID != windowID && current.workspaceID == wsID && current.number == remembered
            }
            // Settled adoption must not claim a pending saved window's routing identity.
            let isReserved = unclaimedNumbers.contains(remembered)
                || (!consumeRestoredNumbers && (restoredInstanceNumbersByWorkspace[wsID]?.contains(remembered) ?? false))
            if !isOccupied, !isReserved {
                let assignedNumber = remembered
                assignedInstanceByWindowID[windowID] = (workspaceID: wsID, number: assignedNumber)
                // Ensure 'next' is beyond assigned
                let currentNext = nextInstanceNumberByWorkspace[wsID] ?? 1
                if assignedNumber >= currentNext {
                    nextInstanceNumberByWorkspace[wsID] = assignedNumber + 1
                }
                NotificationCenter.default.post(
                    name: .repoPromptWindowInstanceNumberDidChange,
                    object: nil,
                    userInfo: ["windowID": windowID, "number": assignedNumber]
                )
                return assignedNumber
            }
        }

        // 2) Try to consume a restored instance number for this workspace
        var assignedNumber: Int
        if consumeRestoredNumbers,
           var restored = restoredInstanceNumbersByWorkspace[wsID],
           let availableIndex = restored.firstIndex(where: { !unclaimedNumbers.contains($0) })
        {
            assignedNumber = restored.remove(at: availableIndex)
            restoredInstanceNumbersByWorkspace[wsID] = restored
        } else if let next = nextInstanceNumberByWorkspace[wsID] {
            // 3) Fallback: assign from the monotonic counter (only if seeded from valid data)
            assignedNumber = next
            nextInstanceNumberByWorkspace[wsID] = next + 1
        } else {
            // 4) Completely new workspace (fresh install or newly created)
            // Start numbering at 1
            assignedNumber = 1
            nextInstanceNumberByWorkspace[wsID] = 2
        }

        // Ensure the "next" counter is ahead of whatever we assigned
        let currentNext = nextInstanceNumberByWorkspace[wsID] ?? 1
        if assignedNumber >= currentNext {
            nextInstanceNumberByWorkspace[wsID] = assignedNumber + 1
        }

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

        // Default/system workspace: always show the app name and never append the number
        if ws.isSystemWorkspace {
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
