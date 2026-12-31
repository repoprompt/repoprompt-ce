import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptInstrumentation

enum AgentSidebarDateSectionBucket: String, CaseIterable, Hashable, Codable, Identifiable {
    case pinned
    case today
    case yesterday
    case previous

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .pinned:
            "Pinned"
        case .today:
            "Today"
        case .yesterday:
            "Yesterday"
        case .previous:
            "Previous"
        }
    }

    var sortOrder: Int {
        switch self {
        case .pinned:
            0
        case .today:
            1
        case .yesterday:
            2
        case .previous:
            3
        }
    }

    /// Precomputed day boundaries for bucketing many dates against a single `(now, calendar)`
    /// without repeated `Calendar` ICU calls per row.
    struct DayBoundaries: Equatable {
        let now: Date
        let todayStart: Date
        let yesterdayStart: Date?

        init(now: Date = Date(), calendar: Calendar = .current) {
            self.now = now
            let today = calendar.startOfDay(for: now)
            todayStart = today
            yesterdayStart = calendar
                .date(byAdding: .day, value: -1, to: today)
                .map { calendar.startOfDay(for: $0) }
        }

        func bucket(for date: Date) -> AgentSidebarDateSectionBucket {
            let clampedDate = min(date, now)
            if clampedDate >= todayStart {
                return .today
            }
            if let yesterdayStart, clampedDate >= yesterdayStart {
                return .yesterday
            }
            return .previous
        }

        /// Calendar-day identity for projection caches: `now` changes on every clock read,
        /// whereas day boundaries only change across midnight or a timezone/calendar change.
        static func == (lhs: DayBoundaries, rhs: DayBoundaries) -> Bool {
            lhs.todayStart == rhs.todayStart && lhs.yesterdayStart == rhs.yesterdayStart
        }
    }

    static func bucket(
        for date: Date,
        relativeTo now: Date = Date(),
        calendar: Calendar = .current
    ) -> AgentSidebarDateSectionBucket {
        DayBoundaries(now: now, calendar: calendar).bucket(for: date)
    }

    /// Model identity for one contiguous run of this bucket.
    ///
    /// The sidebar list does not use this as a `ForEach` key. Each row is keyed
    /// by its own id. `ordinal` keeps repeated runs of a day distinct during restoration.
    func sectionID(ordinal: Int) -> UUID {
        let bucketByte: UInt8 = switch self {
        case .pinned:
            0
        case .today:
            1
        case .yesterday:
            2
        case .previous:
            3
        }
        return UUID(uuid: (
            0xB7, 0xA1, 0xD0, bucketByte,
            0x00, 0x00,
            0x40, 0x00,
            0x80, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, UInt8(clamping: ordinal)
        ))
    }
}

/// Settlement of the selected tab's restoration, derived from the same presentation records and loader
/// exits as the pane (§5.5 selected side). Read-only; shared with the sidebar baseline join.
enum AgentSelectedRestorationSettlement: Equatable {
    enum Reason: Equatable {
        case payloadApplied
        case fresh
        case unbound
        case missing
        case loadFailed
        case persistenceSuppressed
        case interrupted
        case localStateReclassified
        case noSelection
        case workspaceUnavailable
    }

    case pending
    case settled(Reason)
}

/// Store-owned sidebar restoration baseline (§5.2): captured once per index owner from persisted
/// metadata only, then extended by admission. It stabilizes unpinned placement and date headings
/// and is never persisted. Manual pin ranks are retained independently of the selected sidebar sort.
struct AgentSidebarRestoreBaseline: Equatable {
    struct Entry: Equatable {
        let ordinal: Int
        let persistedLastModified: Date
        let bucket: AgentSidebarDateSectionBucket
    }

    let owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner
    let capturedAt: Date
    let calendar: Calendar
    private(set) var entries: [UUID: Entry] = [:]
    /// Monotonic in-memory revision; consumers fingerprint it instead of the entries.
    var revision: UInt64

    init(
        owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner,
        capturedAt: Date,
        calendar: Calendar,
        orderedTabs: [ComposeTabState],
        revision: UInt64 = 0
    ) {
        self.owner = owner
        self.capturedAt = capturedAt
        self.calendar = calendar
        self.revision = revision
        _ = admit(orderedTabs)
    }

    /// Bucket of `date` against the captured clock/calendar, so headings cannot relabel mid-restore.
    func bucket(for date: Date) -> AgentSidebarDateSectionBucket {
        .bucket(for: date, relativeTo: capturedAt, calendar: calendar)
    }

    /// Appends uncovered tabs in their given order without renumbering; returns whether coverage grew.
    /// Removed rows keep their reservation, so a reappearing row returns to its original ordinal.
    mutating func admit(_ tabs: [ComposeTabState]) -> Bool {
        var admitted = false
        for tab in tabs where entries[tab.id] == nil {
            entries[tab.id] = Entry(
                ordinal: entries.count,
                persistedLastModified: tab.lastModified,
                bucket: bucket(for: tab.lastModified)
            )
            admitted = true
        }
        return admitted
    }
}

/// Two-sided restore join (§5.2/§5.5): normal release waits for index and selection.
/// A bounded positional deadline may release the baseline without settling either producer.
struct AgentSidebarRestoreJoin: Equatable {
    enum IndexOutcome: Equatable {
        case success
        case skipped
        case failed
        case cancelled
    }

    enum DeferralReason: Equatable {
        case agentModeInactive
    }

    enum IndexSide: Equatable {
        /// Awaiting the owner's refresh; `generation` is the existing refresh token once one started.
        case pending(generation: UInt64?)
        case deferred(DeferralReason)
        /// Staged final metadata; the latest local overlay is applied at release.
        case terminal(
            generation: UInt64?,
            outcome: IndexOutcome,
            entries: [UUID: AgentSessionIndexEntry],
            ready: Bool
        )

        var isTerminal: Bool {
            if case .terminal = self { true } else { false }
        }
    }

    enum SelectedReason: Equatable {
        case restoration(AgentSelectedRestorationSettlement.Reason)
        case selectionChanged
        case bindingChanged
        case notPresented
    }

    enum SelectedSide: Equatable {
        case discovering
        case waiting
        case settled(SelectedReason)

        var isSettled: Bool {
            if case .settled = self { true } else { false }
        }
    }

    /// The initially selected restoration target the selected side follows (never a later selection).
    let initialTabID: UUID?
    let initialBindingID: UUID?
    var index: IndexSide
    var selected: SelectedSide

    var isReleasable: Bool {
        index.isTerminal && selected.isSettled
    }
}

/// Reasons the session-index state changed, used by the store to notify the
/// delegate (the view model) so it can trigger sidebar UI sync.
enum SessionIndexStateChangeReason {
    case sessionIndex
    /// A row changed without changing the child-parent census.
    case sessionMetadata
    case sortDates
    case sessionList
    /// Coalesced restoration release or baseline-only change (§5.6): exactly one notification after the
    /// final index, dates, readiness and baseline removal are installed together.
    case restoreProjection
}

/// Delegate protocol for `AgentWorkspaceSessionIndexStore`. The view model
/// conforms to provide workspace queries and receive change notifications.
@MainActor
protocol AgentWorkspaceSessionIndexStoreDelegate: AnyObject {
    /// The active workspace ID used for owner-validation. Mirrors
    /// `AgentModeViewModel.activeWorkspaceIDForSessionIndexOwnership`.
    var activeWorkspaceIDForSessionIndexOwnership: UUID? { get }

    /// The manager's active workspace ID without last-known snapshot fallback.
    /// Used to validate an explicit nil workspace activation so unload cleanup
    /// is not rejected by a stale snapshot from the previous workspace.
    var activeWorkspaceIDForWorkspaceUnloadValidation: UUID? { get }

    /// Whether the active-workspace-ID check should be enforced for non-nil
    /// workspace activations. Mirrors the pre-extraction behavior: the check
    /// is enforced only when a workspace manager is present or a DEBUG test
    /// override is set. Without either (e.g. tests that drive
    /// `handleWorkspaceSwitch` directly with no manager), the check is skipped
    /// so owner validation does not fall back to a stale or nil
    /// `lastKnownWorkspaceSnapshot`.
    var enforcesActiveWorkspaceIDForSessionIndexOwnership: Bool { get }

    /// Captures the metadata-only sidebar restoration baseline for `workspace` (§5.3). Mirrors
    /// `AgentModeViewModel.makeSidebarRestoreBaseline(for:owner:now:calendar:)`.
    func makeSidebarRestoreBaseline(
        for workspace: WorkspaceModel,
        owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner,
        now: Date,
        calendar: Calendar
    ) -> AgentSidebarRestoreBaseline

    /// Called when `sessionIndex`, `sessionListSortDates`, or
    /// `sessionListCacheReady` changes. The delegate dispatches to
    /// `syncSidebarUIState` as appropriate for the reason.
    func sessionIndexStore(
        _ store: AgentWorkspaceSessionIndexStore,
        didChangeStateWithReason reason: SessionIndexStateChangeReason
    )
}

/// Owns the session-index data and workspace-owner epoch machinery previously
/// embedded in `AgentModeViewModel`. The store publishes the three data
/// properties (`sessionIndex`, `sessionListSortDates`, `sessionListCacheReady`)
/// and validates owner currency before exposing them via `ownerValidated*`
/// projections.
///
/// The refresh-token machinery and the `refreshSessionListCache` flow remain on
/// the view model because they are deeply coupled to the refresh pipeline
/// (~500 lines, 107 references). The store owns the DATA and OWNER VALIDATION;
/// the view model owns the REFRESH FLOW that populates the data.
@MainActor
final class AgentWorkspaceSessionIndexStore {
    private let perfRecorder: any AgentModePerfRecording

    private let restorationDeadlineWait: @Sendable () async throws -> Void

    init(
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        restorationDeadlineWait: @escaping @Sendable () async throws -> Void = {
            try await Task.sleep(for: .seconds(10))
        }
    ) {
        self.perfRecorder = perfRecorder
        self.restorationDeadlineWait = restorationDeadlineWait
    }

    /// Owner epoch tracking which workspace activation produced the current
    /// session index. Moved out of `AgentModeViewModel` to reduce
    /// workspace-specific state on the view model. The VM retains a typealias
    /// for backward compatibility.
    struct SessionIndexOwner: Equatable {
        let workspaceID: UUID?
        let activationEpoch: UInt64
    }

    weak var delegate: AgentWorkspaceSessionIndexStoreDelegate?

    private var suppressDelegateNotifications = false
    private var isApplyingSessionIndexDelta = false
    private var isPublishingStructuralChange = false
    private var sessionIDsByTabID: [UUID: Set<UUID>] = [:]
    #if DEBUG
        var test_metadataRowsVisited = 0
    #endif

    // MARK: - Indexed session data (formerly @Published on AgentModeViewModel)

    private let censusIndexChangesSubject = PassthroughSubject<Void, Never>()
    var censusIndexChanges: AnyPublisher<Void, Never> {
        censusIndexChangesSubject.eraseToAnyPublisher()
    }

    /// Two stores can have the same write count but different sidebar content.
    let revisionScope = UUID()
    private var sessionIndexRevision: UInt64 = 0
    private var sessionListSortDatesRevision: UInt64 = 0

    private static func advance(_ revision: inout UInt64) {
        revision &+= 1
        if revision == 0 { revision = 1 }
    }

    private(set) var sessionIndex: [UUID: AgentSessionIndexEntry] = [:] {
        didSet {
            Self.advance(&sessionIndexRevision)
            guard !isApplyingSessionIndexDelta else { return }
            sessionIDsByTabID.removeAll(keepingCapacity: true)
            for entry in sessionIndex.values {
                sessionIDsByTabID[entry.tabID, default: []].insert(entry.id)
            }
            censusIndexChangesSubject.send()
            guard !suppressDelegateNotifications else { return }
            delegate?.sessionIndexStore(self, didChangeStateWithReason: .sessionIndex)
        }
    }

    private(set) var sessionListSortDates: [UUID: Date] = [:] {
        didSet {
            Self.advance(&sessionListSortDatesRevision)
            guard !suppressDelegateNotifications else { return }
            delegate?.sessionIndexStore(self, didChangeStateWithReason: .sortDates)
        }
    }

    private(set) var sessionListCacheReady: Bool = false {
        didSet {
            guard sessionListCacheReady != oldValue else { return }
            censusIndexChangesSubject.send()
            guard !suppressDelegateNotifications else { return }
            delegate?.sessionIndexStore(self, didChangeStateWithReason: .sessionList)
        }
    }

    // MARK: - Owner / epoch state

    private(set) var sessionIndexActivationEpoch: UInt64 = 0
    private(set) var latestSessionIndexOwner: SessionIndexOwner?
    private(set) var sessionIndexOwner: SessionIndexOwner?
    private var indexWorkspace: AgentSessionWorkspaceDescriptor?
    private(set) var sessionListSortDatesOwner: SessionIndexOwner?
    private(set) var sessionListCacheReadyOwner: SessionIndexOwner?

    // MARK: - Local overlay (optimistic upserts/removals before refresh completes)

    private(set) var sessionIndexLocalUpserts: [UUID: AgentSessionIndexEntry] = [:]
    private(set) var sessionIndexLocalRemovals: Set<UUID> = []

    // MARK: - Sidebar restoration baseline and join (§5.2)

    /// Positional baseline for the installed owner's restoration; nil once released or abandoned.
    private(set) var sidebarRestoreBaseline: AgentSidebarRestoreBaseline?
    /// Index/selected join gating the baseline's single release.
    private(set) var sidebarRestoreJoin: AgentSidebarRestoreJoin?
    private var sidebarRestoreBaselineRevision: UInt64 = 0
    /// Armed once at owner installation; same-owner refreshes never extend the ten-second bound.
    private var sidebarRestoreDeadlineTask: Task<Void, Never>?

    deinit {
        sidebarRestoreDeadlineTask?.cancel()
    }

    private func armSidebarRestoreDeadline(for owner: SessionIndexOwner) {
        let wait = restorationDeadlineWait
        sidebarRestoreDeadlineTask = Task { [weak self] in
            do {
                try await wait()
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.releaseSidebarRestore(owner: owner, allowIncomplete: true)
        }
    }

    private func cancelSidebarRestoreDeadline() {
        sidebarRestoreDeadlineTask?.cancel()
        sidebarRestoreDeadlineTask = nil
    }

    // MARK: - Workspace switch / owner creation

    @discardableResult
    func receiveWorkspaceSwitchNotification(_ workspace: WorkspaceModel?) -> SessionIndexOwner {
        sessionIndexActivationEpoch &+= 1
        let owner = SessionIndexOwner(
            workspaceID: workspace?.id,
            activationEpoch: sessionIndexActivationEpoch
        )
        latestSessionIndexOwner = owner
        return owner
    }

    // MARK: - Owner validation

    func isWorkspaceActivationCurrent(
        _ owner: SessionIndexOwner,
        workspace: WorkspaceModel?
    ) -> Bool {
        guard latestSessionIndexOwner == owner,
              owner.workspaceID == workspace?.id
        else {
            return false
        }
        if let delegate {
            if owner.workspaceID == nil, workspace == nil {
                return delegate.activeWorkspaceIDForWorkspaceUnloadValidation == nil
            }
            // Mirror the pre-extraction behavior: only enforce the
            // active-workspace-ID check when a workspace manager is present
            // or a DEBUG test override is set. Otherwise (e.g. tests that
            // drive `handleWorkspaceSwitch` with no manager) skip the check
            // so a stale/nil `lastKnownWorkspaceSnapshot` cannot reject a
            // fresh owner.
            guard delegate.enforcesActiveWorkspaceIDForSessionIndexOwnership else { return true }
            return delegate.activeWorkspaceIDForSessionIndexOwnership == owner.workspaceID
        }
        return true
    }

    func isOwnerCurrent(_ owner: SessionIndexOwner) -> Bool {
        guard latestSessionIndexOwner == owner,
              sessionIndexOwner == owner
        else {
            return false
        }
        return delegate?.activeWorkspaceIDForSessionIndexOwnership == owner.workspaceID
    }

    // MARK: - Owner-validated projections

    /// A storage move can keep the same UUID and activation epoch. The old location
    /// cannot supply either children or proof that the new history has been loaded.
    func censusIndex(for workspace: AgentSessionWorkspaceDescriptor) -> (entries: [UUID: AgentSessionIndexEntry], ready: Bool) {
        guard indexWorkspace == workspace else { return ([:], false) }
        return (ownerValidatedSessionIndex, ownerValidatedSessionListCacheReady)
    }

    var ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry] {
        guard let owner = sessionIndexOwner,
              isOwnerCurrent(owner)
        else {
            return [:]
        }
        return sessionIndex
    }

    /// Monotonic revision of raw `sessionIndex` mutations (independent of owner validation),
    /// allowing readers such as `RemoteGatewayController` to detect unchanged index dictionaries in O(1).
    var rawSessionIndexRevision: UInt64 {
        sessionIndexRevision
    }

    /// Monotonic revision for `ownerValidatedSessionIndex`, returning `0` whenever the
    /// validated dictionary is empty or unowned. Enables O(1) sidebar fingerprinting
    /// without retaining or deep-comparing thousands of `AgentSessionIndexEntry` values.
    var ownerValidatedSessionIndexRevision: UInt64 {
        guard let owner = sessionIndexOwner,
              isOwnerCurrent(owner),
              !sessionIndex.isEmpty
        else {
            return 0
        }
        return sessionIndexRevision
    }

    func ownerValidatedEntries(forTabID tabID: UUID) -> [AgentSessionIndexEntry] {
        guard let owner = sessionIndexOwner, isOwnerCurrent(owner) else { return [] }
        return (sessionIDsByTabID[tabID] ?? []).compactMap { id in
            #if DEBUG
                test_metadataRowsVisited += 1
            #endif
            return sessionIndex[id]
        }
    }

    var ownerValidatedSessionListSortDates: [UUID: Date] {
        guard let owner = sessionListSortDatesOwner,
              isOwnerCurrent(owner)
        else {
            return [:]
        }
        return sessionListSortDates
    }

    /// Monotonic revision for `ownerValidatedSessionListSortDates`, returning `0` whenever
    /// the validated dictionary is empty or unowned.
    var ownerValidatedSessionListSortDatesRevision: UInt64 {
        guard let owner = sessionListSortDatesOwner,
              isOwnerCurrent(owner),
              !sessionListSortDates.isEmpty
        else {
            return 0
        }
        return sessionListSortDatesRevision
    }

    var ownerValidatedSessionListCacheReady: Bool {
        guard let owner = sessionListCacheReadyOwner,
              isOwnerCurrent(owner)
        else {
            return false
        }
        return sessionListCacheReady
    }

    var ownerValidatedSidebarRestoreBaseline: AgentSidebarRestoreBaseline? {
        guard let baseline = sidebarRestoreBaseline,
              isOwnerCurrent(baseline.owner)
        else {
            return nil
        }
        return baseline
    }

    /// The current owner's unreleased join, if any.
    var ownerValidatedSidebarRestoreJoin: AgentSidebarRestoreJoin? {
        guard let join = sidebarRestoreJoin, ownerValidatedSidebarRestoreBaseline != nil else { return nil }
        return join
    }

    func sidebarAutoArchiveOwner(workspaceID: UUID) -> SessionIndexOwner? {
        guard sessionListCacheReady,
              let owner = sessionListCacheReadyOwner,
              owner.workspaceID == workspaceID,
              isOwnerCurrent(owner)
        else {
            return nil
        }
        return owner
    }

    // MARK: - Mutation

    /// Installs a new owner, clearing all data and overlay state, and captures its restoration
    /// baseline/join together with the cleared index before one delegate notification (§5.3). The caller
    /// (the view model) is responsible for calling `cancelSessionIndexRefresh()` before this and
    /// resetting `lastSidebarContentFingerprint` after.
    func installOwner(
        _ owner: SessionIndexOwner,
        workspace: WorkspaceModel?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        cancelSidebarRestoreDeadline()
        suppressDelegateNotifications = true
        defer {
            suppressDelegateNotifications = false
            delegate?.sessionIndexStore(self, didChangeStateWithReason: .sessionIndex)
        }
        sessionIndexOwner = owner
        indexWorkspace = workspace.map { AgentSessionWorkspaceDescriptor($0) }
        sessionListSortDatesOwner = owner
        sessionListCacheReadyOwner = owner
        sessionIndexLocalUpserts.removeAll()
        sessionIndexLocalRemovals.removeAll()
        if !sessionIndex.isEmpty {
            sessionIndex.removeAll()
        }
        if !sessionListSortDates.isEmpty {
            sessionListSortDates.removeAll()
        }
        sessionListCacheReady = false
        if let workspace, var baseline = delegate?.makeSidebarRestoreBaseline(
            for: workspace,
            owner: owner,
            now: now,
            calendar: calendar
        ) {
            sidebarRestoreBaselineRevision &+= 1
            baseline.revision = sidebarRestoreBaselineRevision
            sidebarRestoreBaseline = baseline
            let selectedTabID = workspace.activeComposeTabID
            sidebarRestoreJoin = AgentSidebarRestoreJoin(
                initialTabID: selectedTabID,
                initialBindingID: selectedTabID.flatMap { tabID in
                    workspace.composeTabs.first { $0.id == tabID }?.activeAgentSessionID
                },
                index: .pending(generation: nil),
                // No selection has nothing to restore: settle immediately (§5.5).
                selected: selectedTabID == nil ? .settled(.restoration(.noSelection)) : .discovering
            )
            armSidebarRestoreDeadline(for: owner)
        } else {
            sidebarRestoreBaseline = nil
            sidebarRestoreJoin = nil
        }
    }

    // MARK: - Restoration join operations (all owner/token checked)

    private func currentJoin(for owner: SessionIndexOwner) -> AgentSidebarRestoreJoin? {
        guard let join = sidebarRestoreJoin,
              sidebarRestoreBaseline?.owner == owner,
              isOwnerCurrent(owner)
        else { return nil }
        return join
    }

    /// The owner's refresh with `generation` started; a pending, deferred or staged-but-unreleased
    /// index side transfers to it without releasing the baseline. No-op after release.
    func beginSidebarRestoreIndex(generation: UInt64, owner: SessionIndexOwner) {
        guard currentJoin(for: owner) != nil else { return }
        sidebarRestoreJoin?.index = .pending(generation: generation)
    }

    /// Index work stopped without a terminal outcome (Agent Mode inactive, deferred System launch). A
    /// staged-but-unreleased terminal projection is discarded too: deactivation is never a release, and
    /// the same owner's replacement refresh restages it on reactivation (§5.5).
    func deferSidebarRestoreIndex(_ reason: AgentSidebarRestoreJoin.DeferralReason, owner: SessionIndexOwner) {
        guard currentJoin(for: owner) != nil else { return }
        sidebarRestoreJoin?.index = .deferred(reason)
    }

    /// Stages the owner's terminal index projection. Returns true when the active join absorbed it
    /// (the caller must not publish entries/readiness itself); false when no join is active.
    @discardableResult
    func recordSidebarRestoreIndexTerminal(
        generation: UInt64?,
        owner: SessionIndexOwner,
        outcome: AgentSidebarRestoreJoin.IndexOutcome,
        entries: [UUID: AgentSessionIndexEntry],
        ready: Bool
    ) -> Bool {
        guard let join = currentJoin(for: owner) else { return false }
        switch join.index {
        case let .pending(pendingGeneration):
            // A replacement refresh owns the transaction; a stale token cannot stage it.
            if let pendingGeneration, pendingGeneration != generation { return true }
        case .deferred:
            break
        case .terminal:
            // Duplicate terminal callbacks are idempotent.
            return true
        }
        sidebarRestoreJoin?.index = .terminal(generation: generation, outcome: outcome, entries: entries, ready: ready)
        releaseSidebarRestoreIfSettled()
        return true
    }

    /// Records the initially selected restoration's progress; once settled it never re-arms.
    func recordSidebarRestoreSelected(_ side: AgentSidebarRestoreJoin.SelectedSide, owner: SessionIndexOwner) {
        guard let join = currentJoin(for: owner),
              !join.selected.isSettled,
              join.selected != side
        else { return }
        sidebarRestoreJoin?.selected = side
        releaseSidebarRestoreIfSettled()
    }

    /// Admits rows the baseline does not cover (new chats, late tabs) in the given order, appending
    /// ordinals without renumbering. Called on the VM synchronization path before row publication;
    /// it never notifies, but advances the baseline revision consumers fingerprint.
    @discardableResult
    func admitSidebarRestoreCoverage(_ tabs: [ComposeTabState]) -> Bool {
        guard var baseline = ownerValidatedSidebarRestoreBaseline,
              tabs.contains(where: { baseline.entries[$0.id] == nil })
        else { return false }
        guard baseline.admit(tabs) else { return false }
        sidebarRestoreBaselineRevision &+= 1
        baseline.revision = sidebarRestoreBaselineRevision
        sidebarRestoreBaseline = baseline
        return true
    }

    /// Drops the restoration transaction for `owner` (nil: any) without publishing into a successor:
    /// teardown, mismatched restart or owner abandonment. Baseline removal notifies once.
    func abandonSidebarRestore(owner: SessionIndexOwner?) {
        guard sidebarRestoreBaseline != nil || sidebarRestoreJoin != nil else { return }
        if let owner, sidebarRestoreBaseline?.owner != owner { return }
        let hadBaseline = sidebarRestoreBaseline != nil
        cancelSidebarRestoreDeadline()
        sidebarRestoreBaseline = nil
        sidebarRestoreJoin = nil
        guard hadBaseline, !suppressDelegateNotifications else { return }
        delegate?.sessionIndexStore(self, didChangeStateWithReason: .restoreProjection)
    }

    private func releaseSidebarRestoreIfSettled() {
        guard let owner = sidebarRestoreBaseline?.owner else { return }
        releaseSidebarRestore(owner: owner, allowIncomplete: false)
    }

    /// One non-suspending transaction for normal settlement or positional expiry. Expiry preserves
    /// provisional metadata and honest readiness; it does not settle/cancel index or transcript work.
    private func releaseSidebarRestore(owner: SessionIndexOwner, allowIncomplete: Bool) {
        guard let join = currentJoin(for: owner),
              allowIncomplete || join.isReleasable
        else { return }
        let entries: [UUID: AgentSessionIndexEntry]
        let ready: Bool
        switch join.index {
        case let .terminal(_, _, staged, stagedReady):
            entries = staged
            ready = stagedReady
        case .pending, .deferred:
            entries = sessionIndex
            ready = false
        }
        cancelSidebarRestoreDeadline()
        do {
            let wasSuppressed = suppressDelegateNotifications
            suppressDelegateNotifications = true
            defer { suppressDelegateNotifications = wasSuppressed }
            let final = sessionIndexEntriesApplyingLocalOverlay(to: entries)
            if sessionIndex != final {
                sessionIndex = final
            }
            rebuildSessionSortDatesFromIndex()
            sessionListCacheReadyOwner = owner
            sessionListCacheReady = ready
            sidebarRestoreBaseline = nil
            sidebarRestoreJoin = nil
        }
        guard !suppressDelegateNotifications else { return }
        delegate?.sessionIndexStore(self, didChangeStateWithReason: .restoreProjection)
    }

    func setSessionListCacheReady(_ ready: Bool, for owner: SessionIndexOwner) {
        guard isOwnerCurrent(owner) else { return }
        sessionListCacheReadyOwner = owner
        sessionListCacheReady = ready
    }

    func sessionIndexEntriesApplyingLocalOverlay(
        to base: [UUID: AgentSessionIndexEntry]
    ) -> [UUID: AgentSessionIndexEntry] {
        var result = base
        for (sessionID, entry) in sessionIndexLocalUpserts {
            result[sessionID] = entry
        }
        for sessionID in sessionIndexLocalRemovals {
            result.removeValue(forKey: sessionID)
        }
        return result
    }

    /// Sets `sessionIndex` to the replacement value (if different) and
    /// rebuilds sort dates. Used by the view model's
    /// `publishSessionIndexReplacement` after checking the refresh token.
    func setSessionIndexAndRebuildSortDates(_ replacement: [UUID: AgentSessionIndexEntry]) {
        let indexChanged = sessionIndex != replacement
        let previousSortDatesRevision = sessionListSortDatesRevision

        // The index and its derived sort dates are one logical sidebar state.
        // Publishing their didSet notifications separately exposed an
        // intermediate index/new + dates/old fingerprint and rebuilt every row
        // twice per restore batch. Settle both values first, then notify once.
        do {
            suppressDelegateNotifications = true
            defer { suppressDelegateNotifications = false }
            if indexChanged {
                sessionIndex = replacement
            }
            rebuildSessionSortDatesFromIndex()
        }

        let sortDatesChanged = previousSortDatesRevision != sessionListSortDatesRevision
        guard indexChanged || sortDatesChanged else { return }
        delegate?.sessionIndexStore(
            self,
            didChangeStateWithReason: indexChanged ? .sessionIndex : .sortDates
        )
    }

    func applyLocalUpsert(_ entry: AgentSessionIndexEntry) {
        guard let owner = sessionIndexOwner, isOwnerCurrent(owner) else { return }
        sessionIndexLocalRemovals.remove(entry.id)
        sessionIndexLocalUpserts[entry.id] = entry
        let previous = sessionIndex[entry.id]
        guard previous != entry else { return }
        if let previous, previous.tabID != entry.tabID {
            removeTabMembership(previous)
        }
        isApplyingSessionIndexDelta = true
        sessionIDsByTabID[entry.tabID, default: []].insert(entry.id)
        sessionIndex[entry.id] = entry
        isApplyingSessionIndexDelta = false
        let datesChanged = previous?.tabID != entry.tabID || previous?.lastUserMessageAt != entry.lastUserMessageAt || previous?.savedAt != entry.savedAt
        let reason: SessionIndexStateChangeReason = previous != nil && previous?.parentSessionID == entry.parentSessionID ? .sessionMetadata : .sessionIndex
        finishLocalChange(affectedTabs: datesChanged ? Set([previous?.tabID, entry.tabID].compactMap(\.self)) : [], reason: reason)
    }

    func applyLocalRemoval(sessionID: UUID) {
        guard let owner = sessionIndexOwner,
              isOwnerCurrent(owner)
        else {
            return
        }
        sessionIndexLocalUpserts.removeValue(forKey: sessionID)
        sessionIndexLocalRemovals.insert(sessionID)
        guard let removed = sessionIndex[sessionID] else { return }
        removeTabMembership(removed)
        isApplyingSessionIndexDelta = true
        sessionIndex.removeValue(forKey: sessionID)
        isApplyingSessionIndexDelta = false
        finishLocalChange(affectedTabs: [removed.tabID], reason: .sessionIndex)
    }

    private func removeTabMembership(_ entry: AgentSessionIndexEntry) {
        sessionIDsByTabID[entry.tabID]?.remove(entry.id)
        if sessionIDsByTabID[entry.tabID]?.isEmpty == true {
            sessionIDsByTabID.removeValue(forKey: entry.tabID)
        }
    }

    /// Publish only after the reverse lookup and the affected dates agree. A census
    /// subscriber can synchronously install a replacement index during delivery.
    private func finishLocalChange(affectedTabs: Set<UUID>, reason: SessionIndexStateChangeReason) {
        let wasSuppressed = suppressDelegateNotifications
        suppressDelegateNotifications = true
        sessionListSortDatesOwner = sessionIndexOwner
        for tabID in affectedTabs {
            let entries = ownerValidatedEntries(forTabID: tabID)
            let dates = AgentSessionRestoreSupport.sidebarSortDates(from: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }))
            if sessionListSortDates[tabID] != dates[tabID] { sessionListSortDates[tabID] = dates[tabID] }
        }
        suppressDelegateNotifications = wasSuppressed
        // Only the newest nested write notifies the delegate. A synchronous
        // rename must still rebuild the census if it interrupted a removal.
        let revision = sessionIndexRevision
        let wasPublishingStructuralChange = isPublishingStructuralChange
        isPublishingStructuralChange = wasPublishingStructuralChange || reason == .sessionIndex
        censusIndexChangesSubject.send()
        isPublishingStructuralChange = wasPublishingStructuralChange
        guard !wasSuppressed, revision == sessionIndexRevision else { return }
        delegate?.sessionIndexStore(self, didChangeStateWithReason: wasPublishingStructuralChange ? .sessionIndex : reason)
    }

    @discardableResult
    func applyLocalRemovals(sessionIDs: Set<UUID>) -> Bool {
        guard let owner = sessionIndexOwner, isOwnerCurrent(owner), !sessionIDs.isEmpty else { return false }
        var replacement = sessionIndex
        for id in sessionIDs {
            sessionIndexLocalUpserts.removeValue(forKey: id)
            sessionIndexLocalRemovals.insert(id)
            replacement.removeValue(forKey: id)
        }
        guard replacement.count != sessionIndex.count else { return false }
        setSessionIndexAndRebuildSortDates(replacement)
        return true
    }

    func rebuildSessionSortDatesFromIndex() {
        #if DEBUG
            let rebuildStartMS = perfRecorder.timestampMSIfEnabled()
            let debugSessionIndexCount = sessionIndex.count
        #endif
        let sortDates = AgentSessionRestoreSupport.sidebarSortDates(from: sessionIndex)
        sessionListSortDatesOwner = sessionIndexOwner
        if sessionListSortDates != sortDates {
            sessionListSortDates = sortDates
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.vm.rebuildSessionSortDates",
                startMS: rebuildStartMS,
                fields: [
                    "sessionIndexCount": String(debugSessionIndexCount),
                    "sortDateCount": String(sortDates.count)
                ]
            )
        #endif
    }

    // MARK: - Direct data setters (for refresh flow + test helpers)

    /// Sets `sessionIndex` directly, bypassing the local overlay. Used by the
    /// view model's `publishSessionIndexReplacement` after it has already
    /// applied the overlay and validated the refresh token.
    func setSessionIndex(_ entries: [UUID: AgentSessionIndexEntry]) {
        guard sessionIndex != entries else { return }
        sessionIndex = entries
    }

    /// Removes a sort-date entry for a tab. Used by session teardown paths
    /// that previously called `sessionListSortDates.removeValue(forKey:)`.
    func removeSortDate(forTabID tabID: UUID) {
        guard sessionListSortDates[tabID] != nil else {
            // Clearing a chat can change the live row even when it never had a sort date.
            // Recheck the fingerprint without manufacturing a date change.
            if !suppressDelegateNotifications {
                delegate?.sessionIndexStore(self, didChangeStateWithReason: .sortDates)
            }
            return
        }
        sessionListSortDates.removeValue(forKey: tabID)
    }

    /// Sets a sort-date entry for a tab. Used by session hydration paths
    /// that previously called `sessionListSortDates[tabID] = date`.
    func setSortDate(_ date: Date, forTabID tabID: UUID) {
        guard sessionListSortDates[tabID] != date else { return }
        sessionListSortDates[tabID] = date
    }

    /// Sets `sessionListCacheReady` directly without owner validation. Used by
    /// test helpers.
    func setSessionListCacheReadyDirectly(_ ready: Bool) {
        sessionListCacheReady = ready
    }

    /// Directly installs owner state for test helpers.
    func test_installOwnerState(
        owner: SessionIndexOwner,
        latestOwner: SessionIndexOwner
    ) {
        latestSessionIndexOwner = latestOwner
        sessionIndexOwner = owner
        sessionListSortDatesOwner = owner
        sessionListCacheReadyOwner = owner
    }
}
