import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodeMapCore
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import SwiftUI

enum GitArtifactPublishError: LocalizedError {
    case noActiveWorkspace
    case noGitRepository
    case noDiffModeSelected
    case noFilesSelected

    var errorDescription: String? {
        switch self {
        case .noActiveWorkspace: "No active workspace"
        case .noGitRepository: "No git repository found"
        case .noDiffModeSelected: "No diff mode selected"
        case .noFilesSelected: "No changed files selected"
        }
    }
}

@MainActor
enum FilesTabSelection: Equatable {
    case followDefault
    case explicit(FilesTab)
}

@MainActor
enum FilesTabChangeSource {
    case user
    case workspaceApply
    case restore
}

/// Who is switching tabs, which decides whether the composer may end typing in another field.
enum ComposeTabFocusIntent {
    case userInitiated
    /// MCP and other automated switches must never interrupt the user's typing.
    case preservesLiveText
}

extension Notification.Name {
    static let activeComposeTabChanged = Notification.Name("activeComposeTabChanged")
    static let composerActivationRequested = Notification.Name("composerActivationRequested")
}

extension PromptViewModel {
    // MARK: - Type Definitions and Enums

    typealias PlanActMode = SettingsPlanActMode

    enum FileEditFormat: String, CaseIterable {
        case diff = "Diff"
        case whole = "Whole"
        case none = "None"
    }

    enum FileTreeType {
        case full
        case foldersOnly
        case excluded
    }

    enum PromptSelectionContext {
        case copy
        case chat
    }

    typealias StoredPrompt = StoredPromptRecord

    enum StoredPromptCreateResult: Equatable {
        case created(StoredPrompt)
        case persistenceFailed
    }

    enum StoredPromptEditResult: Equatable {
        case updated
        case unchanged
        case targetMissing
        case targetChanged
        case targetProtected
        case invalidTitle
        case persistenceFailed
    }

    enum StoredPromptDeleteResult: Equatable {
        case deleted
        case targetMissing
        case targetChanged
        case targetProtected
        case persistenceFailed
    }

    struct SidebarWorkspaceSnapshot: Equatable {
        let workspaceID: UUID
        let composeTabs: [ComposeTabState]
        let stashedTabs: [StashedTab]
    }

    struct ProvisionalAgentAdmissionProjectionRemoval {
        let composeTabs: [ComposeTabState]
        let activeComposeTabID: UUID?
        let dirtyTabIDs: Set<UUID>
        let sidebarWorkspaceSnapshot: SidebarWorkspaceSnapshot?
    }

    enum ComposeTabRemovalReason: Hashable {
        case close
        case stash
        case deleteStashed
    }

    enum ComposeTabMutationRejectionReason: Equatable {
        case workspaceUnavailable
        case mutationContextChanged
        case requiredSessionPreflight
    }

    struct ComposeTabMutationRejection: Equatable {
        let kind: ComposeTabRemovalReason
        let reason: ComposeTabMutationRejectionReason
        let tabID: UUID?
        let message: String
    }

    struct ComposeTabPostRemovalIssue: Equatable {
        let tabID: UUID
        let reason: ComposeTabRemovalReason
        let message: String
    }

    struct ComposeTabMutationReport: Equatable {
        var removedComposeTabIDs: Set<UUID> = []
        var stashIDsByComposeTabID: [UUID: UUID] = [:]
        var removedStashedTabIDs: Set<UUID> = []
        var noOpReasons: Set<ComposeTabRemovalReason> = []
        var rejections: [ComposeTabMutationRejection] = []
        var cleanupIssues: [ComposeTabPostRemovalIssue] = []

        var didMutateProjection: Bool {
            !removedComposeTabIDs.isEmpty || !removedStashedTabIDs.isEmpty
        }

        mutating func merge(_ other: Self) {
            removedComposeTabIDs.formUnion(other.removedComposeTabIDs)
            stashIDsByComposeTabID.merge(other.stashIDsByComposeTabID) { _, newer in newer }
            removedStashedTabIDs.formUnion(other.removedStashedTabIDs)
            noOpReasons.formUnion(other.noOpReasons)
            rejections.append(contentsOf: other.rejections)
            cleanupIssues.append(contentsOf: other.cleanupIssues)
        }
    }

    struct ComposeTabPinMutationReport: Equatable {
        let updatedTabIDs: Set<UUID>
        let contextRejected: Bool
    }

    struct AgentSessionCascadePlan: Equatable {
        var composeTabIDs: Set<UUID> = []
        var archivedTargets: Set<ArchivedTabMutationTarget> = []
    }

    struct ArchivedTabMutationTarget: Hashable {
        let stashedTabID: UUID
        let tabID: UUID
    }

    enum ComposeTabRemovalFailureStage: String, Equatable {
        case requiredSessionFlush
    }

    struct ComposeTabRemovalFailure: Error, Equatable {
        let stage: ComposeTabRemovalFailureStage
        let tabID: UUID?
        let message: String
    }

    enum ComposeTabRemovalDecision: Equatable {
        case proceed
        case abort(ComposeTabRemovalFailure)
    }

    enum ForegroundComposeTabCreationResult: Equatable {
        case created(ComposeTabState)
        case failed
    }

    typealias DurableBackgroundComposeTabCreationResult = WorkspaceAgentFreshAdmission.Result

    typealias ComposeTabsWillCloseListener = @Sendable (_ tabIDs: Set<UUID>, _ reason: ComposeTabRemovalReason) async -> Void
    typealias ComposeTabsProjectionRemovalCallback = @MainActor (_ actualRemovedTabIDs: Set<UUID>) -> Void
    typealias ComposeTabsDidRemoveListener = @MainActor @Sendable (
        _ tabIDs: Set<UUID>,
        _ reason: ComposeTabRemovalReason,
        _ workspaceID: UUID
    ) async -> [ComposeTabPostRemovalIssue]
    typealias ComposeTabsRemovalHook = @MainActor @Sendable (
        _ tabIDs: Set<UUID>,
        _ reason: ComposeTabRemovalReason,
        _ workspaceID: UUID
    ) async -> ComposeTabRemovalDecision
    typealias ComposeTabCascadeResolver = @Sendable (_ tabIDs: Set<UUID>, _ reason: ComposeTabRemovalReason) async -> AgentSessionCascadePlan
    typealias StashedTabCascadeResolver = @Sendable (_ stashedTabIDs: Set<UUID>) async -> AgentSessionCascadePlan
    typealias AgentSessionCascadeSnapshotResolver = @MainActor (
        _ composeTabIDs: Set<UUID>,
        _ archivedTargets: Set<ArchivedTabMutationTarget>,
        _ reason: ComposeTabRemovalReason
    ) -> AgentSessionCascadePlan

    enum MCPOraclePlanningModelResolution: Equatable {
        case configured(AIModel)
        case unconfigured
        case invalid(rawValue: String)
        case unavailable(AIModel)
    }

    struct ChatPromptEntriesCacheKey: Hashable {
        let codeMapUsage: CodeMapUsage
        let selectionVersion: UInt64
        let slicesVersion: UInt64
        let autoCodemapVersion: UInt64
        let codemapAuthorityVersion: UInt64
    }

    struct ChatPresetTokenBaselineKey: Equatable {
        let id: UUID
        let mode: ChatPresetMode
        let modelPresetName: String?
        let fileTreeMode: FileTreeOption?
        let codeMapUsage: CodeMapUsage?
        let gitInclusion: GitInclusion?
        let storedPromptIds: [UUID]
        let useStoredPromptsAsSystem: Bool
    }

    struct PromptContextTokenBaselineKey: Equatable {
        let includeFiles: Bool
        let includeUserPrompt: Bool
        let includeMetaPrompts: Bool
        let includeFileTree: Bool
        let fileTreeMode: FileTreeOption
        let codeMapUsage: CodeMapUsage
        let gitInclusion: GitInclusion
        let storedPromptIds: [UUID]
    }

    struct StoredPromptTokenBaselineKey: Equatable {
        let id: UUID
        let title: String
        let content: String
        let isUserEdited: Bool
    }

    struct RootTokenBaselineKey: Equatable {
        let id: UUID
        let fullPath: String
        let name: String
        let isSystemRoot: Bool
    }

    struct ChatContextTokenBaselineCacheKey: Equatable {
        let workspaceID: UUID?
        let selectedChatPresetID: UUID?
        let chatPreset: ChatPresetTokenBaselineKey
        let resolvedContext: PromptContextTokenBaselineKey
        let fileTreeOptionForChat: FileTreeOption
        let codeMapUsageForChat: CodeMapUsage
        let gitDiffInclusionModeForChat: GitDiffInclusionMode
        let codeMapsGloballyDisabled: Bool
        let filePathDisplayOption: FilePathDisplay
        let selectedFilesSortMethod: SortMethod
        let fileTreeSortMethod: SortMethod
        let onlyIncludeRootsWithSelectedFiles: Bool
        let includeDatetimeInUserInstructions: Bool
        let promptSectionsOrder: [PromptSection]
        let disabledPromptSections: [PromptSection]
        let duplicateUserInstructionsAtTop: Bool
        let selectedPromptIDsForChat: [UUID]
        let hasManualChatPromptSelection: Bool
        let storedPrompts: [StoredPromptTokenBaselineKey]
        let hierarchyGenerationSignature: UInt64
        let rootOrder: [RootTokenBaselineKey]
        let selectionVersion: UInt64
        let slicesVersion: UInt64
        let autoCodemapVersion: UInt64
        let codemapAuthorityVersion: UInt64
        let fileSystemDeltaVersion: UInt64
    }

    struct ChatContextTokenBaselineCache {
        let key: ChatContextTokenBaselineCacheKey
        let baseTokensWithoutPromptText: Int
        /// The base token value only safely supports prompt deltas if it was derived
        /// from a payload that actually contained a user-instructions prompt block.
        let supportsPromptTextDeltas: Bool
        /// Exact value for the empty-prompt shape when the cold miss observed it.
        let emptyPromptTokenCount: Int?
    }

    enum ComposeTabCreationStrategy {
        case duplicateCurrent
        case blank
        case foregroundAgentDraft
        case preset(WorkspacePreset)
        /// Like `duplicateCurrent` but clears session bindings (agent + chat)
        /// so the forked tab gets fresh sessions instead of aliasing the source.
        /// Takes an explicit source tab ID to avoid racing with active-tab changes during async fork flows.
        case forkDuplicate(sourceTabID: UUID)
    }

    struct ProvisionalAgentAdmissionTabsRemoval {
        let composeTabs: [ComposeTabState]
        let activeComposeTabID: UUID?
    }

    struct ProvisionalAgentSessionTabRollbackCheckpoint {
        let identity: AgentProvisionalAdmissionIdentity
        let preAdmissionForegroundStoredTab: ComposeTabState?
        let preAdmissionForegroundLiveSnapshot: ComposeTabState?
    }

    struct ProvisionalAgentSessionTabRollbackPlan {
        enum RestorationAction {
            case preserveCurrentForeground
            case restoreOpenTab(tabID: UUID)
            case selectOpenFallback(tabID: UUID)
            case createBlankReplacement
        }

        let workspaceID: UUID
        let provisionalTabID: UUID
        let replacementTabID: UUID
        let provisionalTabWasForeground: Bool
        let composeTabs: [ComposeTabState]
        let stashedTabs: [StashedTab]
        let activeComposeTabID: UUID?
        let restorationAction: RestorationAction
    }

    // Transactional primitive used by Agent-session lifecycle admission.
    // The tab is created already bound to its intended durable session identity and
    // is not returned to provider-start callers until the workspace authority accepts it.
}

extension Array {
    func asyncCompactMap<T>(_ transform: (Element) async -> T?) async -> [T] {
        var values = [T]()
        for element in self {
            if let transformed = await transform(element) {
                values.append(transformed)
            }
        }
        return values
    }
}

enum PromptError: Error {
    case aiServiceNotAvailable
    case composeInputContextChanged
}

enum AIResponseError: Error {
    case invalidData
}
