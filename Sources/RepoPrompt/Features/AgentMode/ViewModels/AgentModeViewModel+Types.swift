import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Narrow Combine event bus owned by `AgentModeViewModel` for non-SwiftUI observers
/// (such as Reprompt invalidation and pre-validation hooks) without broad `ObservableObject` fan-out.
@MainActor
final class AgentModeEventBus {
    let sessionsWillChange = PassthroughSubject<Void, Never>()
    let stateChanges = PassthroughSubject<Void, Never>()

    func sendSessionsWillChange() {
        sessionsWillChange.send()
        stateChanges.send()
    }

    func sendStateChange() {
        stateChanges.send()
    }
}

enum NormalizedMCPSessionSelector {
    case exact(tabID: UUID, sessionID: UUID)
    case session(UUID)
    case tab(tabID: UUID, sessionID: UUID?, creation: AgentSessionCreationClaim?)
    case fresh(AgentSessionCreationClaim)

    var intendedSessionID: UUID? {
        switch self {
        case let .exact(_, sessionID), let .session(sessionID):
            sessionID
        case let .fresh(creation):
            creation.sessionID
        case let .tab(_, sessionID, _):
            sessionID
        }
    }
}

struct PendingMCPSessionTargetDiscard {
    let target: AgentModeViewModel.MCPSessionTarget
    let provisionalIndexEntry: AgentSessionIndexEntry?
    var worktreeOwnershipToken: WorkspaceSessionWorktreeOwnershipToken?
    var attempt: (id: UUID, task: Task<AgentModeViewModel.MCPSessionTargetDiscardResult, Never>)?
    var automaticRetryStarted = false
}

struct ProvisionalRuntimeTargetIdentity {
    let sessionObjectIdentifier: ObjectIdentifier
    let lifecycleIdentity: AgentSessionLifecycleAuthority.Identity
}

/// The most recent active workspace ID emission observed from the workspace manager.
struct ActiveWorkspaceEmission {
    let workspaceID: UUID?
    /// Emitted while the manager was switching workspaces.
    let duringSwitch: Bool
    /// The workspace switch operation the ID was emitted inside, if any.
    let switchOperationID: UUID?
}

enum AgentSidebarThreadKey: Hashable, Equatable {
    case session(UUID)
    case tab(UUID)
    /// An overseer's group in the Overseers tab, by tab ID. A separate namespace, so folding a group
    /// there never folds anything in the other tabs.
    case overseerGroup(UUID)
    /// A thread folded inside the Pinned or Active tab, by tab ID. These tabs list matches, so they
    /// start unfolded: folds made on All (and default folds) must never hide a match here.
    case filteredThread(tab: AgentSidebarTab, tabID: UUID)

    static func key(sessionID: UUID?, tabID: UUID) -> AgentSidebarThreadKey {
        if let sessionID {
            return .session(sessionID)
        }
        return .tab(tabID)
    }
}

/// One visible active row.
///
/// `id` is `SidebarSession.id`. The builder sets that to `ComposeTabState.id`
/// and copies it when a snapshot rebuilds depth or thread metadata. It has to
/// stay the same across those rebuilds, re-parenting, and metadata refreshes.
/// A new id destroys the SwiftUI row and cancels an in-flight tap.
struct AgentSidebarRenderedActiveRow: Identifiable {
    let session: AgentModeViewModel.SidebarSession
    let showsHeader: Bool
    let isFirstHeader: Bool
    let headerTitle: String
    /// Typed section identifier for the header when `showsHeader` is true.
    var sectionID: AgentSidebarSectionID?
    /// Section this row belongs to (present on every row for drag/drop and pin suppression).
    var containingSection: AgentSidebarSectionID?
    var isSectionCollapsed = false
    var sectionRowCount = 0
    var sectionContainsActive = false
    var sectionAttentionCount = 0
    /// True when the row renders inside the dedicated `Pinned` section so inline pin icons hide.
    var suppressesInlinePinIndicator = false
    /// A collapsed section's first row carries only the header.
    var hidesRow = false
    /// Set only when a session can render more than once (Overseers tab).
    var occurrenceID: AgentSidebarActiveOccurrenceID?

    /// Convenience accessor for custom group headers.
    var groupName: String? {
        sectionID?.groupName
    }

    var isGroupCollapsed: Bool {
        sectionID?.groupName != nil && isSectionCollapsed
    }

    var groupRowCount: Int {
        sectionID?.groupName != nil ? sectionRowCount : 0
    }

    var id: AgentSidebarActiveOccurrenceID {
        occurrenceID ?? .canonical(session.id)
    }
}

extension AgentModeViewModel {
    /// Source-compatibility alias for the per-tab runtime session.
    typealias TabSession = AgentTabSession

    enum UserTurnSubmissionResult: Equatable {
        case submitted
        case blocked(message: String)
    }

    typealias AgentComposerSubmitClaim = AgentSessionComposerSubmitClaim

    typealias AgentComposerSubmitClaimRejection = AgentSessionComposerSubmitClaimRejection
    typealias AgentComposerSubmitClaimResult = AgentSessionComposerSubmitClaimResult

    typealias UIRefreshScope = AgentSessionPresentationRefreshScope

    struct AssistantPresentationRequest: Equatable {
        let tabID: UUID
        let sessionIdentity: ObjectIdentifier
        let persistentBinding: AgentPersistentSessionBindingIdentity?
        let bindingTransitionGeneration: UInt64
        let sourceItemsRevision: Int
        let flushGeneration: UInt64
    }

    typealias PersistentBindingTransitionToken = AgentPersistentBindingTransitionToken

    struct RemovalPreflightSessionClaim: Equatable {
        let tabID: UUID
        let sessionIdentity: ObjectIdentifier?
        let activeAgentSessionID: UUID?
        let binding: AgentPersistentSessionBindingIdentity?
        let bindingTransitionGeneration: UInt64
        let sourceItemsRevision: Int
        let persistenceMutationGeneration: UInt64
        let saveRequestGeneration: UInt64
    }

    typealias SessionSaveCommitToken = AgentSessionSaveCommitToken

    enum PersistentBindingResolution: Equatable {
        case unique(tabID: UUID)
        case notFound
        case ambiguous(tabIDs: [UUID])
    }

    /// Immutable authority inputs shared by a batch of persistent-session lookups.
    /// Point callers include only requested identities and their conflicting carriers; whole-scope
    /// callers can still supply a full census. Both use identical ambiguity and indexed-fallback rules.
    struct PersistentBindingResolutionSnapshot {
        let liveClaimsByTabID: [UUID: UUID]
        let workspaceClaimsByTabID: [UUID: Set<UUID>]
        let claimedTabIDsBySessionID: [UUID: Set<UUID>]
        let conflictingTabIDsBySessionID: [UUID: Set<UUID>]
        let indexedTabIDBySessionID: [UUID: UUID]
        let composeTabIDs: Set<UUID>
    }

    enum PersistentBindingMutationError: Error, Equatable {
        case staleTransition
        case blockedByOwnership
        case ambiguous
        case tabNotFound
    }

    /// Reason tag emitted by sidebar forced-refresh call sites. Used purely for
    /// diagnostics and fingerprint-skipped events; does not gate publication.
    enum SidebarRefreshReason: String, Equatable, Hashable {
        case sessionList
        case sessionIndex
        case sortDates
        case runState
        case mcpControl
        case sessionName
        case parentRepair
        case metadataUpdated
        case search
        case visibleCount
        case explicit
        case restoreProjection
    }

    /// Reference-backed wrapper for memoized sidebar signature arrays. Identical memo hits
    /// short-circuit in O(1) via pointer/revision equality while still falling back to exact
    /// element equality if two distinct arrays alternate through the single-slot memo.
    final class SidebarSignatureBox<Element: Equatable>: Equatable {
        let revision: UInt64
        let elements: [Element]

        init(revision: UInt64, elements: [Element]) {
            self.revision = revision
            self.elements = elements
        }

        static func == (lhs: SidebarSignatureBox<Element>, rhs: SidebarSignatureBox<Element>) -> Bool {
            if lhs === rhs || lhs.revision == rhs.revision {
                return true
            }
            return lhs.elements == rhs.elements
        }
    }

    struct SidebarComposeTabSignaturesMemo {
        /// Retaining the Swift `Array` value pins its CoW buffer address so an identical
        /// `(bufferAddress, count)` guarantees exact element-for-element equality in O(1).
        let retainedTabs: [ComposeTabState]
        let bufferAddress: UnsafeRawPointer?
        let count: Int
        let foreignWriters: [AgentSidebarWriterObserver.ForeignWriterKey: AgentSidebarWriterObserver.Status]
        let box: SidebarSignatureBox<AgentSessionSidebarTabMetadataSignature>
        /// Subset of tabs with `activeAgentSessionID == nil` so foreground-draft checks
        /// scan only unbound tabs instead of the full workspace tab list.
        let unboundDraftCandidates: [(id: UUID, isForegroundAgentDraft: Bool)]

        var signatures: [AgentSessionSidebarTabMetadataSignature] {
            box.elements
        }
    }

    struct SidebarStashedTabSignaturesMemo {
        let retainedStashedTabs: [StashedTab]
        let bufferAddress: UnsafeRawPointer?
        let count: Int
        let foreignWriters: [AgentSidebarWriterObserver.ForeignWriterKey: AgentSidebarWriterObserver.Status]
        let box: SidebarSignatureBox<AgentSessionSidebarStashedTabSignature>

        var signatures: [AgentSessionSidebarStashedTabSignature] {
            box.elements
        }
    }

    struct SidebarSessionRowsCacheKey: Equatable {
        let workspaceID: UUID?
        let rowContentRevision: Int
        let tabMetadataSignatures: SidebarSignatureBox<AgentSessionSidebarTabMetadataSignature>
        let restorePresentation: SidebarRestorePresentationKey
        var unsentForegroundDraftTabIDs: Set<UUID> = []
    }

    struct ArchivedSidebarProjectionCacheKey: Equatable {
        let workspaceID: UUID?
        let rowContentRevision: Int
        let searchText: String
        let sortConfig: AgentSidebarSortConfiguration
        let isAllTab: Bool
        let stashedTabSignatures: SidebarSignatureBox<AgentSessionSidebarStashedTabSignature>
        let archivedSessionsExpanded: Bool
        let restorePresentation: SidebarRestorePresentationKey
        let dateSectionDayBoundaries: AgentSidebarDateSectionBucket.DayBoundaries
    }

    struct ArchivedSidebarProjection {
        let tabsForHeader: [StashedTab]
        let tabsForRows: [StashedTab]
        let dateInfoByStashedTabID: [UUID: SidebarSessionDateInfo]
        let sessionIDByStashedTabID: [UUID: UUID]
        let renderedRows: [AgentSidebarRenderedArchivedRow]
    }

    struct SidebarListProjectionCacheKey: Equatable {
        let workspaceID: UUID?
        let sidebarSnapshot: AgentSessionSidebarSnapshot
        let composeTabMetadataSignatures: SidebarSignatureBox<AgentSessionSidebarTabMetadataSignature>
        let stashedTabSignatures: SidebarSignatureBox<AgentSessionSidebarStashedTabSignature>
        let archivedSessionsExpanded: Bool
        let showComposeTabsWithoutAgentSessions: Bool
        let restorePresentation: SidebarRestorePresentationKey
        let dateSectionDayBoundaries: AgentSidebarDateSectionBucket.DayBoundaries
        /// Live oversight pairs; non-empty only while the Overseers tab is selected, so link changes
        /// (including a retarget that keeps the same overseers) rebuild that tab and no other.
        var liveOverseerRelations: Set<AgentSidebarOverseerRelation> = []
        /// Live running/waiting tabs; non-empty only while the Active tab is selected.
        var liveActiveTabIDs: Set<UUID> = []
        /// Live run states keyed by tab ID; populated only when Attention sort mode is active.
        var liveAttentionRunStates: [UUID: AgentSessionRunState] = [:]
        /// Live unsent foreground draft tabs (opened via New Session before first send).
        var unsentForegroundDraftTabIDs: Set<UUID> = []
    }

    struct SidebarListProjectionCacheEntry {
        let key: SidebarListProjectionCacheKey
        let currentTabID: UUID?
        /// True when the cached projection depends on `currentTabID` (either a collapsed thread/overseer
        /// branch was held open for it, or a collapsed section header's active indicator reflects it).
        let currentTabIDAffectsCollapsedPresentation: Bool
        /// Tab IDs whose selection would expand a collapsed thread/overseer branch or flip a collapsed
        /// section header's active indicator.
        let collapsedSensitiveTabIDs: Set<UUID>
        let projection: SidebarListProjection
    }

    struct SidebarListProjection {
        let workspaceID: UUID?
        var foreignWriters: [UUID: AgentSessionRuntimeStore.WriterRunState] = [:]
        /// An actual switch/queued adoption is unresolved: no outgoing rows and no target headings (§5.3).
        let isOwnerPending: Bool
        let filteredSessions: [SidebarSession]
        /// Prebuilt rendered active rows (collapsible sections or overseer groups), keyed by row/occurrence id.
        let renderedActiveRows: [AgentSidebarRenderedActiveRow]
        var sectionSummaries: [AgentSidebarSectionID: AgentSidebarSectionSummary] = [:]
        var rootTabIDsBySection: [AgentSidebarSectionID: [UUID]] = [:]
        var availableSectionIDs: [AgentSidebarSectionID] = []
        var availableGroupNames: [String] = []
        var hasManualOrder: Bool = false
        var isRestoringBaseline: Bool = false
        let archivedSessionTabsForHeader: [StashedTab]
        let archivedSessionTabsForRows: [StashedTab]
        let renderedArchivedRows: [AgentSidebarRenderedArchivedRow]
        let archivedDateInfoByStashedTabID: [UUID: SidebarSessionDateInfo]
        let archivedSessionIDByStashedTabID: [UUID: UUID]
        let defaultCollapseSeedKeys: [AgentSidebarThreadKey]
        let existingSelectionIdentities: Set<AgentSidebarSelectionIdentity>
        let renderedSelectionOrder: [AgentSidebarSelectionIdentity]
        /// Overseers tab only: prebuilt occurrences (a session may appear under several overseers).
        /// Nil for every other tab, which renders through the ordinary collapsible sections.
        var overseerRenderedRows: [AgentSidebarRenderedActiveRow]?
    }

    struct SidebarBulkMutationTargets: Equatable {
        let workspaceID: UUID
        let activeDeleteTabIDs: Set<UUID>
        let archivedDeleteTargets: Set<PromptViewModel.ArchivedTabMutationTarget>
        let stashTabIDs: Set<UUID>
        let pinTabIDs: Set<UUID>
        let unpinTabIDs: Set<UUID>

        func presentationTargets(
            for action: AgentSidebarBulkActionKind
        ) -> Set<AgentSidebarSelectionIdentity> {
            switch action {
            case .delete:
                Set(activeDeleteTabIDs.map(AgentSidebarSelectionIdentity.active(tabID:)))
                    .union(archivedDeleteTargets.map {
                        .archived(stashedTabID: $0.stashedTabID, tabID: $0.tabID)
                    })
            case .stash:
                Set(stashTabIDs.map(AgentSidebarSelectionIdentity.active(tabID:)))
            case .pin:
                Set(pinTabIDs.map(AgentSidebarSelectionIdentity.active(tabID:)))
            case .unpin:
                Set(unpinTabIDs.map(AgentSidebarSelectionIdentity.active(tabID:)))
            }
        }
    }

    /// Signature of a compose tab's sidebar-rendered metadata. Captured separately
    /// from live `TabSession` state because sidebar rows resolve titles, pinned
    /// grouping, explicit session IDs, workspace order, and fallback activity dates
    /// from `ComposeTabState` values passed by the sidebar view.
    struct AgentSessionSidebarTabMetadataSignature: Equatable {
        let tabID: UUID
        var foreignWriter: AgentSessionRuntimeStore.WriterRunState?
        let order: Int
        let normalizedName: String
        let activeAgentSessionID: UUID?
        let isPinned: Bool
        let pinnedOrder: Int?
        let sidebarGroup: String?
        let sidebarGroupOrder: Int?
        var sidebarGroupItemOrder: Int?
        let color: String?
        let lastModified: Date
    }

    /// Signature of a stashed tab's archived-sidebar projection inputs and the
    /// fields read from cached `StashedTab` row values. Full compose state is
    /// intentionally excluded because restore/delete resolve the current tab by ID.
    struct AgentSessionSidebarStashedTabSignature: Equatable {
        let stashedTabID: UUID
        let stashedAt: Date
        let rawTabName: String
        let tabMetadata: AgentSessionSidebarTabMetadataSignature
    }

    /// Signature of a single `TabSession`'s sidebar-relevant state. Captured into a
    /// value type so fingerprint comparison is cheap and does not depend on the
    /// class identity of the live `TabSession` reference.
    struct AgentSessionSidebarTabSignature: Equatable {
        let tabID: UUID
        let activeAgentSessionID: UUID?
        let parentSessionID: UUID?
        let hasLoadedPersistedState: Bool
        let itemsIsEmpty: Bool
        let transcriptTurnsIsEmpty: Bool
        let runState: AgentSessionRunState
        let lastActivityAt: Date
        let lastUserMessageAt: Date?
        /// The row builder prefers live bindings and merge operations over the index entry, so a
        /// live change must refresh rows even when no index entry exists to carry it.
        var worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary] = []
        var worktreeMergeAttention: AgentWorktreeMergeAttention?
        var isUnsentForegroundDraft: Bool = false
    }

    /// Fingerprint of every VM-level input that affects the rendered session sidebar.
    /// `syncSidebarUIState(refresh:reason:)` gates forced revisions on changes to
    /// this fingerprint, ensuring duplicate refresh requests during steady provider
    /// output do not bump `AgentSessionSidebarUIStore.revision`.
    ///
    /// The selected tab is deliberately absent: no built row depends on it (the list receives it as a
    /// view input and the projection cache keys on it). Including it forced a full O(sessions) row
    /// rebuild on every session switch (#1373).
    struct AgentSessionSidebarContentFingerprint: Equatable {
        let sessionListCacheReady: Bool
        let tabsWithActiveAgentRun: Set<UUID>
        let mcpControlledTabIDs: Set<UUID>
        let tabMetadataSignatures: [AgentSessionSidebarTabMetadataSignature]
        let sessionSignatures: [AgentSessionSidebarTabSignature]
        let sessionIndex: [UUID: AgentSessionIndexEntry]
        let sessionListSortDates: [UUID: Date]
        /// Baseline revision (nil once released) and owner-pending state; a baseline-only change must
        /// invalidate consumers even when index and transcript inputs are unchanged.
        let sidebarRestorePresentation: SidebarRestorePresentationKey
    }

    /// Positional restoration state that row caches, the list projection and fingerprints key on.
    struct SidebarRestorePresentationKey: Equatable {
        let baselineOwner: AgentWorkspaceSessionIndexStore.SessionIndexOwner?
        let baselineRevision: UInt64?
        let isOwnerPending: Bool

        static let settled = SidebarRestorePresentationKey(baselineOwner: nil, baselineRevision: nil, isOwnerPending: false)
    }

    struct ActiveUIInvalidation: OptionSet {
        let rawValue: Int

        static let composer = ActiveUIInvalidation(rawValue: 1 << 0)
        static let statusPills = ActiveUIInvalidation(rawValue: 1 << 1)
        static let runtimeMetrics = ActiveUIInvalidation(rawValue: 1 << 2)
        static let transcript = ActiveUIInvalidation(rawValue: 1 << 3)
        static let runInteraction = ActiveUIInvalidation(rawValue: 1 << 4)

        static let all: ActiveUIInvalidation = [
            .composer,
            .statusPills,
            .runtimeMetrics,
            .transcript,
            .runInteraction
        ]
    }

    /// Compatibility alias retained while Agent Mode call sites migrate to the
    /// provider binding layer's top-level permission profile model.
    typealias AgentPermissionProfile = AgentProviderPermissionProfile

    typealias AgentRunEpochTransitionIntent = RepoPromptAgentRuntime.AgentRunEpochTransitionIntent
    typealias AgentMCPControlContext = RepoPromptAgentRuntime.AgentMCPControlContext

    /// Internal for cross-file AgentModeViewModel extension access after the mechanical file split.
    enum MCPActiveInstructionDeliverySignalTiming: Equatable {
        /// The instruction can wake MCP waiters as soon as the local optimistic submit is accepted.
        case afterOptimisticSubmit
        /// The runtime has a provider-specific handoff path and wakes MCP waiters after provider send.
        case afterProviderSend
    }

    typealias ActiveProviderSteeringRoute = AgentSessionInputRouting.ActiveSteeringRoute

    typealias MCPInstructionDispatch = AgentMCPInstructionDispatch
    typealias MCPActiveInstructionDispatchPlan = AgentMCPActiveInstructionDispatchPlan

    typealias MCPInteractionResponsePayload = AgentMCPInteractionResponsePayload

    enum MCPSessionCreationKind {
        case mcpControlled
        case oversightLane(creatorSessionID: UUID, workflow: AgentWorkflowDefinition? = nil)
        case human

        /// User-visible top-level creation retains a published identity on partial failure.
        var retainsPublishedSession: Bool {
            switch self {
            case .mcpControlled: false
            case .oversightLane, .human: true
            }
        }
    }

    struct MCPSessionTarget: Equatable {
        /// How this session target was obtained.
        enum Origin: Equatable {
            case existingSession
            case existingTab
            case createdForSessionResume
            case createdNewTab
        }

        let tabID: UUID
        let sessionID: UUID?
        let origin: Origin
        let lifecycleIdentity: AgentSessionLifecycleAuthority.Identity?
        let recoveryClaim: AgentProvisionalAdmissionClaim?
        let discardAuthorityID: UUID?
        let discardRestoreIndexEntry: AgentSessionIndexEntry?
        let creationHandle: AgentSessionCreationHandle?

        init(
            tabID: UUID,
            sessionID: UUID?,
            origin: Origin,
            lifecycleIdentity: AgentSessionLifecycleAuthority.Identity? = nil,
            recoveryClaim: AgentProvisionalAdmissionClaim? = nil,
            discardAuthorityID: UUID? = nil,
            discardRestoreIndexEntry: AgentSessionIndexEntry? = nil,
            creationHandle: AgentSessionCreationHandle? = nil
        ) {
            self.tabID = tabID
            self.sessionID = sessionID
            self.origin = origin
            self.lifecycleIdentity = lifecycleIdentity
            self.recoveryClaim = recoveryClaim
            self.discardAuthorityID = discardAuthorityID
            self.discardRestoreIndexEntry = discardRestoreIndexEntry
            self.creationHandle = creationHandle
        }

        func withDiscardAuthorityID(_ discardAuthorityID: UUID) -> MCPSessionTarget {
            MCPSessionTarget(
                tabID: tabID,
                sessionID: sessionID,
                origin: origin,
                lifecycleIdentity: lifecycleIdentity,
                recoveryClaim: recoveryClaim,
                discardAuthorityID: discardAuthorityID,
                discardRestoreIndexEntry: discardRestoreIndexEntry,
                creationHandle: creationHandle
            )
        }
    }

    enum MCPSessionTargetDiscardResult: Equatable {
        case complete
        case retainedForRetry
    }

    struct AutoEditPermissionGuidance: Equatable {
        enum Provider: Equatable {
            case codex
            case claude
        }

        enum Action: Equatable {
            case setCodexReadOnly
            case setClaudeRequireApproval
        }

        let provider: Provider
        let message: String
        let actionTitle: String
        let action: Action
    }

    typealias NonCodexTurnTokenAccumulator = AgentNonCodexTurnTokenAccumulator

    /// Compatibility alias for app call sites while terminal settlement uses the
    /// provider-neutral domain command vocabulary directly.
    typealias AttachmentTurnDisposition = DomainAgentRunAttachmentTurnDisposition

    struct NativeSlashPreparedUserTurn: Equatable {
        let command: CodexAgentModeCoordinator.NativeSlashCommand
        let argumentsText: String
        let bubbleWorkflow: AgentWorkflowDefinition?
        let shouldEnableCodexComputerUse: Bool
    }

    typealias RequiredSavePhase = AgentSessionRequiredSavePhase

    typealias PendingHandoffState = AgentPendingHandoffState

    typealias CodexWatchdogState = AgentCodexWatchdogState

    typealias CodexNativeStartupDisposition = AgentCodexNativeStartupDisposition

    typealias CodexNativeToolLivenessState = AgentCodexNativeToolLivenessState

    typealias BashLiveExecutionState = AgentBashLiveExecutionState

    typealias AgentTranscriptAutoFollowArmingState = RepoPromptAgentRuntime.AgentTranscriptAutoFollowArmingState

    struct ActiveTranscriptFollowBindingState: Equatable {
        var tabID: UUID?
        var viewportState: AgentTranscriptViewportState = .liveBottom
        var armingState: AgentTranscriptAutoFollowArmingState = .armed
    }

    struct ActivePermissionChromeState: Equatable {
        let permissionProfile: AgentPermissionProfile
        let isSubagent: Bool
        let externallyManagedReason: String?

        static let userConfigured = ActivePermissionChromeState(
            permissionProfile: .userConfigured,
            isSubagent: false,
            externallyManagedReason: nil
        )
    }

    struct SidebarSession: Identifiable, Equatable {
        let id: UUID
        let tabID: UUID
        let title: String
        let lastUserMessageAt: Date?
        let activityDate: Date
        let isPinned: Bool
        /// User-chosen sidebar colour (`ComposeTabState.color`); nil means None.
        let color: WorkspaceColor?
        let sessionID: UUID?
        let canStash: Bool
        let parentSessionID: UUID?
        let createdByOverseerSessionID: UUID?
        let depth: Int
        let isMCPControlled: Bool
        /// Bound-worktree visual identity for this session (Item 10). Nil when
        /// the session has no worktree bindings. Carries the representative
        /// (first) binding when a session is bound to multiple roots.
        let worktree: AgentWorktreeIndicator?
        /// Active worktree merge attention for this session (Item 8). Set when
        /// the session has an awaiting-approval, conflicted, or
        /// awaiting-commit merge operation; nil otherwise.
        let worktreeMergeAttention: AgentWorktreeMergeAttention?
        let threadKey: AgentSidebarThreadKey?
        let hasThreadChildren: Bool
        let isThreadCollapsed: Bool
        let hiddenThreadDescendantCount: Int
        /// Number of hidden descendants (under this collapsed parent) that
        /// currently carry an unseen run-state attention badge. Used to tint
        /// the parent row's collapsed-count chip so a hidden sub-agent chat
        /// completing or needing approval still gets a visible signal.
        let hiddenThreadDescendantAttentionCount: Int
        let threadActivityDate: Date?
        /// Captured restoration date bucket while the sidebar baseline positions this row (§5.4);
        /// nil for settled rows, which keep the ordinary maximum-date heading.
        let restorationDateBucket: AgentSidebarDateSectionBucket?
        /// Deferred search-field inputs. Rows intentionally store the raw source
        /// rather than normalized `AgentSessionSearchFields` so ordinary sidebar
        /// rebuilds never pay ICU folding cost for a search box that is empty.
        /// Use `makeSearchFields()` (or the view model's memoized accessor) to
        /// materialize fields when a query is actually active.
        let searchFieldSource: AgentSessionSearchFieldSource

        init(
            id: UUID,
            tabID: UUID,
            title: String,
            lastUserMessageAt: Date?,
            activityDate: Date,
            isPinned: Bool,
            color: WorkspaceColor? = nil,
            sessionID: UUID?,
            canStash: Bool = false,
            parentSessionID: UUID?,
            createdByOverseerSessionID: UUID? = nil,
            depth: Int,
            isMCPControlled: Bool,
            worktree: AgentWorktreeIndicator? = nil,
            worktreeMergeAttention: AgentWorktreeMergeAttention? = nil,
            threadKey: AgentSidebarThreadKey? = nil,
            hasThreadChildren: Bool = false,
            isThreadCollapsed: Bool = false,
            hiddenThreadDescendantCount: Int = 0,
            hiddenThreadDescendantAttentionCount: Int = 0,
            threadActivityDate: Date? = nil,
            restorationDateBucket: AgentSidebarDateSectionBucket? = nil,
            searchFieldSource: AgentSessionSearchFieldSource = .empty
        ) {
            self.id = id
            self.tabID = tabID
            self.title = title
            self.lastUserMessageAt = lastUserMessageAt
            self.activityDate = activityDate
            self.isPinned = isPinned
            self.color = color
            self.sessionID = sessionID
            self.canStash = canStash
            self.parentSessionID = parentSessionID
            self.createdByOverseerSessionID = createdByOverseerSessionID
            self.depth = depth
            self.isMCPControlled = isMCPControlled
            self.worktree = worktree
            self.worktreeMergeAttention = worktreeMergeAttention
            self.threadKey = threadKey
            self.hasThreadChildren = hasThreadChildren
            self.isThreadCollapsed = isThreadCollapsed
            self.hiddenThreadDescendantCount = hiddenThreadDescendantCount
            self.hiddenThreadDescendantAttentionCount = hiddenThreadDescendantAttentionCount
            self.threadActivityDate = threadActivityDate
            self.restorationDateBucket = restorationDateBucket
            self.searchFieldSource = searchFieldSource
        }

        /// Copies session data unchanged while supplying the thread's presentation fields.
        func withThreadPresentation(
            depth: Int,
            threadKey: AgentSidebarThreadKey?,
            hasThreadChildren: Bool,
            isThreadCollapsed: Bool,
            hiddenThreadDescendantCount: Int,
            hiddenThreadDescendantAttentionCount: Int,
            threadActivityDate: Date
        ) -> Self {
            Self(
                id: id,
                tabID: tabID,
                title: title,
                lastUserMessageAt: lastUserMessageAt,
                activityDate: activityDate,
                isPinned: isPinned,
                color: color,
                sessionID: sessionID,
                canStash: canStash,
                parentSessionID: parentSessionID,
                createdByOverseerSessionID: createdByOverseerSessionID,
                depth: depth,
                isMCPControlled: isMCPControlled,
                worktree: worktree,
                worktreeMergeAttention: worktreeMergeAttention,
                threadKey: threadKey,
                hasThreadChildren: hasThreadChildren,
                isThreadCollapsed: isThreadCollapsed,
                hiddenThreadDescendantCount: hiddenThreadDescendantCount,
                hiddenThreadDescendantAttentionCount: hiddenThreadDescendantAttentionCount,
                threadActivityDate: threadActivityDate,
                restorationDateBucket: restorationDateBucket,
                searchFieldSource: searchFieldSource
            )
        }

        /// Materializes normalized search fields for this row.
        ///
        /// Callers on a repeated path should prefer
        /// `AgentModeViewModel.sidebarSearchFields(for:)`, which memoizes the
        /// result on the main actor.
        func makeSearchFields() -> AgentSessionSearchFields {
            AgentModeSidebarSessionBuilder.searchFields(source: searchFieldSource)
        }
    }

    typealias BuiltTranscriptPresentation = AgentBuiltTranscriptPresentation

    typealias DerivedTranscriptRefreshReason = AgentDerivedTranscriptRefreshReason

    /// Internal for cross-file AgentModeViewModel extension access after the mechanical file split.
    struct SessionTreeNode {
        var parentSessionID: UUID?
        var composeTabIDs: Set<UUID> = []
        var stashedTabIDs: Set<UUID> = []
    }

    typealias AgentExecutionWorktreeSelection = RepoPromptAgentRuntime.AgentExecutionWorktreeSelection

    typealias InitialStartLocation = AgentInitialStartLocation

    typealias ExecutionLocationChangeConfirmation = AgentSessionWorktreeRuntime.Confirmation

    enum ExecutionLocationChangeResult: Equatable {
        case applied
        case unchanged
        case confirmationRequired(ExecutionLocationChangeConfirmation)
        case blocked(String)
    }

    /// Exact routed provider request that initiated an external binding mutation.
    /// This is transient execution identity, never durable binding authority.
    struct WorktreeBindingMutationInvocationIdentity: Equatable {
        let connectionID: UUID
        let sessionID: UUID
        let runID: UUID
        let provider: AgentProviderKind
    }

    typealias WorktreeBindingTransitionIntent = AgentSessionWorktreeRuntime.Intent

    /// Internal for cross-file AgentModeViewModel extension access after the mechanical file split.
    struct PendingUserTurnState: Equatable {
        let workflow: AgentWorkflowDefinition?
        let attachments: [AgentFileAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        let initialStartLocation: InitialStartLocation

        var isEmpty: Bool {
            workflow == nil
                && attachments.isEmpty
                && taggedFileAttachments.isEmpty
                && initialStartLocation == .local
        }
    }

    /// Event emitted when queued steering text needs to be restored to the composer
    /// (e.g., steering send failed, or the user cancelled the run while messages were queued).
    typealias DraftRestorationEvent = AgentComposerDraftRestorationEvent

    typealias SlashSkillToken = AgentSlashSkillToken

    /// Internal for cross-file AgentModeViewModel extension access after the mechanical file split.
    struct ResolvedNativeSlashCommand: Equatable {
        let command: CodexAgentModeCoordinator.NativeSlashCommand
        let token: SlashSkillToken
        let argumentsText: String
    }
}
