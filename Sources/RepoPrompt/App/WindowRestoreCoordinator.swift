import Foundation
import RepoPromptAgentRuntime

/// Where a restored window goes: into the tab group of an earlier restored window, or onto its
/// own frame. Tabbed windows share one saved frame, so without this they reopened as separate
/// windows stacked exactly on top of each other.
struct WindowRestorePlacementPlanner {
    struct Placement: Equatable {
        /// The window's own frame; for a tab, only the fallback if joining the group fails.
        var frame: NSRect?
        /// Registered window whose tab group this window joins.
        var tabHostWindowID: Int?
        /// Snapshot-relative tab order so foreground-first restore still preserves saved tab order.
        var tabOrderIndex: Int?
        var isMiniaturized = false

        var isLaunchFallback = false

        enum Presentation { case unchanged, background, initial, miniaturized }

        func presentation(for intent: MainWindowOpenIntent?, canPresentInitialWindow: Bool = false) -> Presentation {
            switch intent {
            case .restore:
                if isMiniaturized {
                    .miniaturized
                } else {
                    isLaunchFallback && canPresentInitialWindow ? .initial : .background
                }
            case nil: isMiniaturized ? .miniaturized : .unchanged
            case .empty, .mcp: .unchanged
            }
        }
    }

    private(set) var tabHostByGroup: [Int: Int] = [:]
    private var groupByWindow: [Int: Int] = [:]

    /// A surviving native sibling or an unattached child can take over. Never
    /// pull a tab the user detached back into the group just because it was saved there.
    mutating func close(windowID: Int, survivingTabs: [Int]) -> Int? {
        guard let group = groupByWindow.removeValue(forKey: windowID),
              tabHostByGroup[group] == windowID else { return nil }
        let replacement = survivingTabs.first { groupByWindow[$0] == group }
        tabHostByGroup[group] = replacement
        return replacement
    }

    mutating func placement(
        for entry: WindowSessionEntry,
        windowID: Int,
        tabOrderIndex: Int? = nil,
        isWindowOpen: (Int) -> Bool
    ) -> Placement {
        let savedFrame = entry.frame.map(NSRectFromString).flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        // Equal frames are valid (for example, two maximized windows). Only explicit
        // group membership is evidence that a window belongs in a tab stack.
        var result = Placement(frame: savedFrame, isMiniaturized: entry.isMiniaturized == true)
        if let group = entry.tabGroup {
            groupByWindow[windowID] = group
            result.tabOrderIndex = tabOrderIndex
            if let host = tabHostByGroup[group], host != windowID, isWindowOpen(host) {
                result.tabHostWindowID = host
            } else {
                tabHostByGroup[group] = windowID
            }
        }
        return result
    }
}

/// Why a main window is being created. Only `.restore` windows, plus the single un-intended
/// launch window, may receive saved session entries. User and MCP windows never do (except an
/// explicit workspace deep link matching an unopened slot for its own target UUID).
enum MainWindowOpenIntent: Equatable {
    /// Opened by `WindowRestoreCoordinator` for one saved session slot.
    case restore(slotID: UUID)
    /// File ▸ New Workspace Window, Dock ▸ New Window, or queued URL bootstrap: never steals a restore slot.
    case empty
    /// Programmatic MCP / Remote / Command Center / workspace deep-link window; the request ID pairs it with its waiter.
    case mcp(requestID: UUID)
}

/// The single explicit state machine for launch-time window restoration.
///
/// `idle → loading → opening → settled(outcome)`.
///
/// Rules:
/// 1. RepoPrompt, not AppKit, owns restoration. Main windows are not AppKit-restorable, so launch
///    starts with one SwiftUI window. That un-intended launch window claims the preferred
///    (durably last-active) slot first so foreground work starts immediately; under `.allSavedWindows`,
///    the coordinator opens every other eligible slot itself in snapshot order.
/// 2. Windows opened with `.empty` or `.mcp` intent never steal arbitrary saved entries, before or
///    after `settled`. (A scoped workspace deep link may still claim an exact matching UUID slot.)
/// 3. Persistence stays deferred until settled. Slots that failed to open are preserved in every
///    later capture so a timeout or partial restore never truncates the saved session.
@MainActor
final class WindowRestoreCoordinator {
    enum Outcome: Equatable {
        case disabled
        case nothingToRestore
        case complete
        case incomplete(unopened: Int)
    }

    enum Phase: Equatable {
        case idle
        case loading
        case opening
        case settled(Outcome)
    }

    enum SlotState: Equatable {
        case awaitingWindow
        case opening
        case applying(windowID: Int)
        case applied(windowID: Int)
        case closedByUser
        case failed

        var isTerminal: Bool {
            switch self {
            case .applied, .closedByUser, .failed: true
            case .awaitingWindow, .opening, .applying: false
            }
        }
    }

    struct Slot: Equatable {
        let id: UUID
        let snapshotIndex: Int
        let entry: WindowSessionEntry
        var state: SlotState
    }

    struct Configuration {
        /// Longest wait for one coordinator-opened window to register.
        var slotOpenTimeout: Duration = .seconds(15)
        /// How long to wait for the SwiftUI launch window before opening every slot ourselves.
        var launchWindowGrace: Duration = .seconds(5)
        /// Maximum wait without an active restore attempt completing and freeing capacity.
        var settleDeadline: Duration = .seconds(90)
        /// Saved-entry workspace activations allowed in flight at once. A hard limit: a slot waits
        /// for capacity until the settle deadline and is preserved (not opened) if none frees up.
        var maxConcurrentApplies = 2
        var pollInterval: Duration = .milliseconds(25)
        var sleepForDeadline: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    }

    /// Requests a main window tagged `.restore(slotID)`. Registration arrives separately.
    typealias OpenWindow = @MainActor (UUID) throws -> Void
    /// Hands `entry` (and its snapshot order index) to the registered window; the window calls `completion` exactly once.
    typealias ApplyEntry = @MainActor (Int, WindowSessionEntry, Int, @escaping @MainActor () -> Void) -> Void

    private(set) var phase: Phase = .idle
    private(set) var slots: [Slot] = []
    private(set) var preferredSlotID: UUID?
    private(set) var persistenceGate = WindowSessionRestorePersistenceGate()

    var openWindow: OpenWindow?
    var discardPendingSlotIntent: (@MainActor (UUID) -> Void)?
    var applyEntry: ApplyEntry?
    /// Whether the SwiftUI window-opening action is installed yet (it arrives with the first window).
    var isOpenerAvailable: (@MainActor () -> Bool)?
    var onPhaseChange: (@MainActor (Phase) -> Void)?
    /// Called when a restoring window finishes or state changes, so deferred persistence & consumers update.
    var onRestoreProgress: (@MainActor () -> Void)?

    private let configuration: Configuration
    private var firstTabByGroup: [Int: Int] = [:]
    private var launchWindowClaimed = false
    private var pendingLaunchWindowID: Int?
    private var openingTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var openingLoopFinished = false
    private var isTerminating = false
    private var skippedEntryCount = 0

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    var isRestoreInProgress: Bool {
        switch phase {
        case .loading, .opening: true
        case .idle, .settled: false
        }
    }

    var isLoadingSnapshot: Bool {
        phase == .loading
    }

    /// Number of slots that failed to open (leftovers that never received a window).
    var failedSlotCount: Int {
        slots.count { $0.state == .failed }
    }

    /// Entries currently waiting to be opened or preserved after failure, in snapshot order.
    /// Used both to reserve saved `workspaceInstanceNumber`s and to preserve unopened entries on disk.
    var unclaimedEntries: [WindowSessionEntry] {
        slots.compactMap { slot in
            switch slot.state {
            case .awaitingWindow, .opening:
                return slot.entry
            case .failed:
                var entry = slot.entry
                entry.restoreFailureCount = (entry.restoreFailureCount ?? 0) + 1
                entry.lastFocused = false
                // Tab-group numbers are only meaningful within the snapshot that recorded them.
                entry.tabGroup = nil
                entry.isSelectedTab = nil
                return entry
            case .applying, .applied, .closedByUser:
                return nil
            }
        }
    }

    /// Entries that must survive in every capture after restore settles because their windows never opened.
    var preservedEntries: [WindowSessionEntry] {
        slots.compactMap { slot in
            guard slot.state == .failed else { return nil }
            var entry = slot.entry
            entry.restoreFailureCount = (entry.restoreFailureCount ?? 0) + 1
            entry.lastFocused = false
            entry.tabGroup = nil
            entry.isSelectedTab = nil
            return entry
        }
    }

    /// Returns true if an unopened/opening slot could still supply `workspaceID` (including UUID-less legacy entries).
    func hasPendingSlotPotentiallyMatching(workspaceID: UUID) -> Bool {
        guard phase == .opening else { return false }
        return slots.contains { slot in
            (slot.state == .awaitingWindow || slot.state == .opening)
                && (slot.entry.workspaceID == workspaceID || slot.entry.workspaceID == nil)
        }
    }

    // MARK: - Selection Helpers

    /// Prefer a visible launch window when reopening the whole session. The single-window
    /// policy still selects the last active workspace even if it was minimized.
    static func preferredEntryIndex(in entries: [WindowSessionEntry], preferVisible: Bool = true) -> Int? {
        let hasVisibleWindow = preferVisible && entries.contains { $0.isMiniaturized != true }
        var firstEligible: Int?
        var focused: Int?
        var bestTimestampIndex: Int?
        var bestTimestamp: Date?
        for (index, entry) in entries.enumerated() {
            if hasVisibleWindow, entry.isMiniaturized == true { continue }
            if firstEligible == nil { firstEligible = index }
            if focused == nil, entry.lastFocused { focused = index }
            guard let timestamp = entry.lastFocusedAt else { continue }
            if let currentBest = bestTimestamp {
                if timestamp > currentBest {
                    bestTimestamp = timestamp
                    bestTimestampIndex = index
                } else if timestamp == currentBest,
                          entry.lastFocused,
                          bestTimestampIndex.map({ !entries[$0].lastFocused }) ?? false
                {
                    bestTimestampIndex = index
                }
            } else {
                bestTimestamp = timestamp
                bestTimestampIndex = index
            }
        }
        return bestTimestampIndex ?? focused ?? firstEligible
    }

    /// Open a group's selected tab first so attaching its siblings never needs to
    /// change selection. Older snapshots only have per-window focus history.
    private static func firstTabs(in entries: [WindowSessionEntry]) -> [Int: Int] {
        var groups: [Int: [Int]] = [:]
        for (index, entry) in entries.enumerated() {
            if let group = entry.tabGroup { groups[group, default: []].append(index) }
        }
        return groups.compactMapValues { indices in
            if let selected = indices.first(where: { entries[$0].isSelectedTab == true }) { return selected }
            let members = indices.map { entries[$0] }
            return preferredEntryIndex(in: members, preferVisible: false).map { indices[$0] }
        }
    }

    // MARK: - Lifecycle

    func disable() {
        guard phase == .idle else { return }
        pendingLaunchWindowID = nil
        transition(to: .settled(.disabled))
    }

    func beginLoading() {
        guard phase == .idle else { return }
        persistenceGate.beginRestoreSessionLoad()
        transition(to: .loading)
    }

    func finishLoading(
        entries loaded: [WindowSessionEntry],
        policy: WindowStartupRestorePolicy = .allSavedWindows
    ) {
        guard !isTerminating, phase == .loading else { return }
        guard policy.restoresSavedWindows else {
            persistenceGate.finishRestoreSessionLoad(pendingEntryCount: 0)
            pendingLaunchWindowID = nil
            transition(to: .settled(.disabled))
            return
        }
        // Saved entries are never dropped automatically: an entry whose window failed to reopen
        // (on any number of launches) is retried and preserved until the user closes its window.
        // Legacy system-workspace ("Default") entries from pre-refactor snapshots are skipped so
        // empty chooser windows do not allocate restore slots.
        let eligible = loaded.filter { !$0.isEphemeral && !$0.isSystemWorkspace }
        guard let preferredIndex = Self.preferredEntryIndex(in: eligible, preferVisible: policy == .allSavedWindows) else {
            slots = []
            preferredSlotID = nil
            persistenceGate.finishRestoreSessionLoad(pendingEntryCount: 0)
            pendingLaunchWindowID = nil
            transition(to: .settled(.nothingToRestore))
            return
        }

        switch policy {
        case .allSavedWindows:
            slots = eligible.enumerated().map { offset, entry in
                Slot(id: UUID(), snapshotIndex: offset, entry: entry, state: .awaitingWindow)
            }
            firstTabByGroup = Self.firstTabs(in: eligible)
            let first = eligible[preferredIndex].tabGroup.flatMap { firstTabByGroup[$0] } ?? preferredIndex
            preferredSlotID = slots[first].id
        case .lastActiveWindow:
            skippedEntryCount = eligible.count - 1
            let preferredEntry = eligible[preferredIndex]
            let slot = Slot(id: UUID(), snapshotIndex: 0, entry: preferredEntry, state: .awaitingWindow)
            slots = [slot]
            preferredSlotID = slot.id
        case .workspaceChooser:
            slots = []
            preferredSlotID = nil
        }

        persistenceGate.finishRestoreSessionLoad(pendingEntryCount: slots.count)
        guard !slots.isEmpty else {
            pendingLaunchWindowID = nil
            transition(to: .settled(.nothingToRestore))
            return
        }

        transition(to: .opening)
        guard !isTerminating else { return }
        if let launchWindowID = pendingLaunchWindowID {
            pendingLaunchWindowID = nil
            if let initialIndex = initialSlotIndexForLaunchWindow() {
                assign(slotIndex: initialIndex, to: launchWindowID)
            }
        }
        guard !isTerminating else { return }
        startOpeningLoop()
        startSettleDeadline()
    }

    /// Cancels background tasks during app shutdown without mutating preserved slots.
    func cancelForTermination() {
        isTerminating = true
        openingTask?.cancel()
        openingTask = nil
        deadlineTask?.cancel()
        deadlineTask = nil
    }

    // MARK: - Window events

    /// Called for every registered main window. Returns true when the window was (or, for a
    /// launch window registering while the session loads, will be) given a saved entry.
    @discardableResult
    func windowRegistered(
        windowID: Int,
        intent: MainWindowOpenIntent?,
        matchingRestoreWorkspaceID: UUID? = nil
    ) -> Bool {
        guard !isTerminating else { return false }
        switch intent {
        case let .restore(slotID):
            guard phase == .opening,
                  let index = slots.firstIndex(where: { $0.id == slotID }),
                  slots[index].state == .opening || slots[index].state == .awaitingWindow
            else { return false }
            assign(slotIndex: index, to: windowID)
            return true
        case .empty:
            return false
        case .mcp:
            // A scoped workspace deep link may satisfy an exact matching unopened or previously-failed
            // slot for its target workspace so it inherits that slot's saved routing identity without
            // ever stealing another workspace's slot.
            guard let workspaceID = matchingRestoreWorkspaceID,
                  let index = slots.firstIndex(where: { slot in
                      slot.entry.workspaceID == workspaceID
                          && (slot.state == .awaitingWindow || slot.state == .failed)
                  })
            else { return false }
            let wasFailed = slots[index].state == .failed
            assign(slotIndex: index, to: windowID, consumePendingEntry: !wasFailed)
            return true
        case nil:
            guard !launchWindowClaimed else {
                return false
            }
            switch phase {
            case .idle, .loading:
                launchWindowClaimed = true
                pendingLaunchWindowID = windowID
                return true
            case .opening:
                launchWindowClaimed = true
                guard let index = initialSlotIndexForLaunchWindow() else { return false }
                assign(slotIndex: index, to: windowID)
                return true
            case .settled:
                return false
            }
        }
    }

    func windowUnregistered(windowID: Int) {
        guard !isTerminating else { return }
        if pendingLaunchWindowID == windowID {
            pendingLaunchWindowID = nil
            launchWindowClaimed = false
        }
        var freedCapacity = false
        for index in slots.indices {
            if case .applying(windowID) = slots[index].state {
                slots[index].state = .closedByUser
                freedCapacity = true
            }
        }
        finishAttempt(windowID: windowID, freedCapacity: freedCapacity)
    }

    /// Called by the window when its restore attempt finished (successfully or not).
    func entryApplied(windowID: Int) {
        guard !isTerminating else { return }
        let index = slots.firstIndex { $0.state == .applying(windowID: windowID) }
        if let index {
            slots[index].state = .applied(windowID: windowID)
        }
        finishAttempt(windowID: windowID, freedCapacity: index != nil)
    }

    private func finishAttempt(windowID: Int, freedCapacity: Bool) {
        persistenceGate.finishRestoringWindow(windowID)
        onRestoreProgress?()
        checkSettled()
        // Closing an applying window releases the same slot as completing it. A duplicate
        // completion or an unrelated close must never extend a stalled restore.
        if freedCapacity, phase == .opening, deadlineTask != nil {
            startSettleDeadline()
        }
    }

    // MARK: - Persistence

    /// Workspaces can finish restoring before the native tab host attaches. Keep
    /// only unfinished groups in snapshot order. Respect the live placement of
    /// windows the user has since moved out of an unfinished group.
    func interruptedSnapshot(
        candidates: [WindowSessionCaptureCandidate],
        excluding closed: Set<Int>,
        tabHosts: [Int: Int],
        settledLeftovers: [WindowSessionEntry]? = nil
    ) -> WindowSessionSnapshot {
        let live = Dictionary(uniqueKeysWithValues: candidates.filter { !closed.contains($0.windowID) }.map { ($0.windowID, $0) })
        var pendingGroups = Set<Int>()
        for slot in slots {
            guard let group = slot.entry.tabGroup else { continue }
            switch slot.state {
            case .awaitingWindow, .opening, .failed:
                if settledLeftovers == nil { pendingGroups.insert(group) }
            case let .applying(id), let .applied(id):
                if live[id]?.awaitingTabPlacement == true { pendingGroups.insert(group) }
            case .closedByUser: break
            }
        }
        // Live group indices are compact and smaller than the number of candidates.
        var destination: [Int: Int] = [:]
        for group in pendingGroups.sorted() {
            let host = tabHosts[group].flatMap { live[$0]?.entry }
            destination[group] = host?.tabGroup ?? (candidates.count + destination.count)
        }

        var consumed = closed
        var entries = slots.compactMap { slot -> WindowSessionEntry? in
            var entry = slot.entry
            let group = slot.entry.tabGroup
            let hostID = group.flatMap { tabHosts[$0] }
            let host = hostID.flatMap { live[$0]?.entry }
            let pendingGroup = group.flatMap { destination[$0] }
            switch slot.state {
            case .closedByUser: return nil
            case .awaitingWindow, .opening, .failed:
                guard settledLeftovers == nil else { return nil }
            case let .applying(id), let .applied(id):
                guard let candidate = live[id] else { return nil }
                if let current = candidate.entry {
                    guard pendingGroup != nil,
                          candidate.awaitingTabPlacement || id == hostID ||
                          (host?.tabGroup != nil && current.tabGroup == host?.tabGroup)
                    else { return nil } // Append detached windows below in live order.
                    entry = current
                    // AppKit has no selected-tab marker until the second tab joins.
                    if current.isSelectedTab == nil {
                        entry.isSelectedTab = id == hostID || slot.entry.isSelectedTab == true
                    }
                } else if slot.state == .applied(windowID: id) { return nil }
                consumed.insert(id)
            }
            entry.tabGroup = pendingGroup
            if let host, pendingGroup != nil {
                entry.frame = host.frame ?? entry.frame
                entry.isMiniaturized = host.isMiniaturized ?? entry.isMiniaturized
            }
            return entry
        }
        entries.append(contentsOf: candidates.compactMap { consumed.contains($0.windowID) ? nil : $0.entry })
        entries.append(contentsOf: settledLeftovers ?? [])
        return WindowSessionSnapshot(version: WindowSessionSnapshotBuilder.currentVersion, windows: entries)
    }

    func shouldPersistNow(reason: String) -> Bool {
        persistenceGate.shouldPersistNow(reason: reason)
    }

    func takeFlushableDeferredReason() -> String? {
        persistenceGate.takeFlushableDeferredReason()
    }

    /// Computes the oversight restore topology state from coordinator phase and per-window execution.
    func oversightTopologyState(
        hasPendingWindowExecution: Bool,
        windowAbandonedCount: Int
    ) -> AgentSessionOversightRestoreTopologyState {
        switch phase {
        case .idle, .loading, .opening:
            return .pending
        case .settled(.disabled):
            return .dormantAutoRestoreDisabled
        case .settled(.nothingToRestore), .settled(.complete), .settled(.incomplete):
            guard !hasPendingWindowExecution, !persistenceGate.isRestoreInProgress else { return .pending }
            // A launch that restores only one window cannot prove the omitted windows' sessions are gone.
            let unobservedEntryCount = failedSlotCount + windowAbandonedCount + skippedEntryCount
            guard unobservedEntryCount == 0 else {
                return .incompleteLeftoversAbandoned(count: unobservedEntryCount)
            }
            return .completeAllEntriesConsumed
        }
    }

    // MARK: - Private

    private func initialSlotIndexForLaunchWindow() -> Int? {
        if let preferredSlotID,
           let preferredIndex = slots.firstIndex(where: { $0.id == preferredSlotID && $0.state == .awaitingWindow })
        {
            return preferredIndex
        }
        return slots.firstIndex(where: { $0.state == .awaitingWindow })
    }

    private func assign(slotIndex index: Int, to windowID: Int, consumePendingEntry: Bool = true) {
        slots[index].state = .applying(windowID: windowID)
        if consumePendingEntry {
            persistenceGate.consumePendingRestoreEntry()
        }
        persistenceGate.beginRestoringWindow(windowID)
        let slot = slots[index]
        guard let applyEntry else {
            entryApplied(windowID: windowID)
            return
        }
        applyEntry(windowID, slot.entry, slot.snapshotIndex) { [weak self] in
            self?.entryApplied(windowID: windowID)
        }
    }

    private func startOpeningLoop() {
        openingTask?.cancel()
        openingTask = Task { @MainActor [weak self] in
            await self?.runOpeningLoop()
        }
    }

    private func runOpeningLoop() async {
        // Give the SwiftUI launch window a chance to claim the preferred slot first.
        let clock = ContinuousClock()
        let graceDeadline = clock.now.advanced(by: configuration.launchWindowGrace)
        while !launchWindowClaimed, clock.now < graceDeadline, phase == .opening, !Task.isCancelled {
            try? await Task.sleep(for: configuration.pollInterval)
        }

        // If the launch window never arrived during grace, open the preferred slot first so
        // foreground work leads, followed by the remaining slots in snapshot order.
        let orderedSlotIDs = orderedSlotIDsToOpen()
        for slotID in orderedSlotIDs {
            guard phase == .opening, !Task.isCancelled else { break }
            guard let index = slots.firstIndex(where: { $0.id == slotID }),
                  slots[index].state == .awaitingWindow
            else { continue }
            await waitForOpener()
            await waitForApplyCapacity()
            guard !Task.isCancelled, phase == .opening else { return }
            guard let currentIndex = slots.firstIndex(where: { $0.id == slotID }),
                  slots[currentIndex].state == .awaitingWindow
            else { continue }
            // The native launch window can still claim a slot while the opener is unavailable.
            launchWindowClaimed = true
            slots[currentIndex].state = .opening
            await openWithTimeout(slotID: slotID)
            guard !Task.isCancelled else { return }
            if let afterOpen = slots.firstIndex(where: { $0.id == slotID }),
               slots[afterOpen].state == .opening
            {
                discardPendingSlotIntent?(slotID)
                markFailed(slotIndex: afterOpen)
            }
        }
        openingLoopFinished = true
        checkSettled()
    }

    private func orderedSlotIDsToOpen() -> [UUID] {
        var ids: [UUID] = []
        if let preferredSlotID,
           let preferred = slots.first(where: { $0.id == preferredSlotID && $0.state == .awaitingWindow })
        {
            ids.append(preferred.id)
        }
        var scheduled = Set(ids)
        for slot in slots where slot.state == .awaitingWindow {
            if let group = slot.entry.tabGroup, let index = firstTabByGroup[group],
               slots[index].state == .awaitingWindow, scheduled.insert(slots[index].id).inserted
            {
                ids.append(slots[index].id)
            }
            if scheduled.insert(slot.id).inserted { ids.append(slot.id) }
        }
        return ids
    }

    /// Waits for real capacity. Only the settle deadline (which cancels the opening loop and
    /// preserves every unopened slot) ends the wait early; a slow restore never lets a third
    /// activation start alongside two in flight.
    private func waitForApplyCapacity() async {
        while applyingCount >= configuration.maxConcurrentApplies, phase == .opening, !Task.isCancelled {
            try? await Task.sleep(for: configuration.pollInterval)
        }
    }

    private func waitForOpener() async {
        guard let isOpenerAvailable else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: configuration.slotOpenTimeout)
        while !isOpenerAvailable(), clock.now < deadline, phase == .opening, !Task.isCancelled {
            try? await Task.sleep(for: configuration.pollInterval)
        }
    }

    private var applyingCount: Int {
        slots.count { slot in
            if case .applying = slot.state { true } else { false }
        }
    }

    private func openWithTimeout(slotID: UUID) async {
        guard let openWindow else { return }
        do {
            try openWindow(slotID)
        } catch {
            return
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: configuration.slotOpenTimeout)
        while clock.now < deadline, !Task.isCancelled,
              let index = slots.firstIndex(where: { $0.id == slotID }),
              slots[index].state == .opening
        {
            try? await Task.sleep(for: configuration.pollInterval)
        }
    }

    private func markFailed(slotIndex index: Int) {
        guard !slots[index].state.isTerminal else { return }
        if case let .applying(windowID) = slots[index].state {
            // The window exists and keeps capturing its own live state.
            persistenceGate.finishRestoringWindow(windowID)
            slots[index].state = .applied(windowID: windowID)
            return
        }
        slots[index].state = .failed
        persistenceGate.consumePendingRestoreEntry()
    }

    private func startSettleDeadline() {
        deadlineTask?.cancel()
        let deadline = configuration.settleDeadline
        let sleep = configuration.sleepForDeadline
        deadlineTask = Task { @MainActor [weak self] in
            try? await sleep(deadline)
            guard !Task.isCancelled, let self, phase == .opening else { return }
            openingTask?.cancel()
            for index in slots.indices where !slots[index].state.isTerminal {
                if slots[index].state == .opening {
                    discardPendingSlotIntent?(slots[index].id)
                }
                markFailed(slotIndex: index)
            }
            openingLoopFinished = true
            onRestoreProgress?()
            checkSettled()
        }
    }

    private func checkSettled() {
        guard !isTerminating, phase == .opening, openingLoopFinished, slots.allSatisfy(\.state.isTerminal) else { return }
        deadlineTask?.cancel()
        deadlineTask = nil
        let failed = failedSlotCount
        // The launch window already claimed the preferred slot. Focus now belongs to the user.
        transition(to: .settled(failed == 0 ? .complete : .incomplete(unopened: failed)))
    }

    private func transition(to newPhase: Phase) {
        guard phase != newPhase else { return }
        phase = newPhase
        onPhaseChange?(newPhase)
    }
}
