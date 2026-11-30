import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Explicit app-process physical capability adapters used by domain-owned tool bindings.
/// Presentation and AppKit interactions remain on MainActor; schema, policy, and catalog
/// authority remain in RepoPromptDomainRuntime.
struct MCPFileActionMutationAcknowledgement {
    let warning: String?
    let operationID: String
    let mutationState: String
    let freshness: String
}

enum MCPAppFileReadResult {
    case workspace(
        reply: ToolResultDTOs.ReadFileReply,
        absolutePhysicalPath: String
    )
    case nonSelecting(reply: ToolResultDTOs.ReadFileReply)
}

enum MCPStoreBackedFileTreeEmptyReason: Equatable {
    case requestedPathOutsideLoadedRoots
    case selectionEmpty
    case rootProjectionEmpty
}

/// Namespace for independently injected app-process capability families.
/// No provider receives an unrestricted aggregate of every app capability.
enum MCPAppPhysicalCapabilityAdapters {
    enum PromptExportPhaseHookPoint: String, Hashable {
        case beforeDurableWrite
        case afterDurableWrite
    }

    typealias PromptExportPhaseHook = @MainActor @Sendable (PromptExportPhaseHookPoint) async -> Void

    #if DEBUG
        @MainActor private static var promptExportPhaseHookForTesting: PromptExportPhaseHook?

        @MainActor
        static func setPromptExportPhaseHookForTesting(_ hook: PromptExportPhaseHook?) {
            promptExportPhaseHookForTesting = hook
        }
    #endif

    struct ContextBuilderTabResolution {
        let identity: WorkspaceSelectionIdentity
        let nestedTabContext: MCPTabContextSnapshot
        let agentModeSessionID: UUID?
        let agentModeRunID: UUID?
        let bindCaller: Bool
        let lookupContext: WorkspaceLookupContext
        let workspaceContext: ContextBuilderWorkspaceContext?
        let reviewGitContext: FrozenPromptGitReviewContext
    }

    typealias ExecuteTool = @Sendable (_ args: [String: Value]) async throws -> Value
    typealias LiveRunPurpose = @Sendable (_ connectionID: UUID) async -> MCPRunPurpose
    typealias SupportsProgressNotifications = @Sendable (_ connectionID: UUID) async -> Bool
    typealias SendHeartbeatProgress = @Sendable (_ connectionID: UUID, _ tool: String, _ stage: String, _ message: String) async -> Void
    typealias WorkspaceSearch = @Sendable (
        _ pattern: String,
        _ mode: SearchMode,
        _ isRegex: Bool,
        _ caseInsensitive: Bool,
        _ maxPaths: Int,
        _ maxMatches: Int,
        _ paths: [String]?,
        _ includeExtensions: [String],
        _ excludePatterns: [String],
        _ contextLines: Int,
        _ wholeWord: Bool,
        _ countOnly: Bool,
        _ fuzzySpaceMatching: Bool,
        _ rootScope: WorkspaceLookupRootScope
    ) async throws -> SearchResults
    typealias RequireTargetWindow = @MainActor @Sendable () throws -> WindowState
    typealias RequireCurrentTabContext = @MainActor @Sendable (_ toolName: String) async throws -> MCPTabContextSnapshot
    typealias RequireAgentModeConnection = @Sendable (_ context: ToolInvocationContext, _ toolName: String) async throws -> UUID
    typealias ResolveAgentModeTabID = @Sendable (
        _ args: [String: Value],
        _ connectionID: UUID?,
        _ intent: AgentSessionLifecycleAuthority.Intent
    ) async throws -> AgentSessionLifecycleAuthority.MutationTarget
    typealias ResolveContextBuilderTab = @MainActor @Sendable (
        _ args: [String: Value],
        _ targetWindow: WindowState,
        _ connectionID: UUID?
    ) async throws -> ContextBuilderTabResolution
    typealias BindTabForConnection = @MainActor @Sendable (
        _ connectionID: UUID,
        _ clientName: String?,
        _ tabID: UUID,
        _ workspaceID: UUID,
        _ windowID: Int
    ) throws -> Void
    typealias BuildTabSelectionReply = @MainActor @Sendable (
        _ resultTab: ComposeTabState,
        _ resultWorkspaceID: UUID,
        _ includeBlocks: Bool,
        _ display: FilePathDisplay,
        _ codeMapUsageOverride: CodeMapUsage?,
        _ lookupContextOverride: WorkspaceLookupContext?,
        _ reviewGitContextOverride: FrozenPromptGitReviewContext?
    ) async throws -> ToolResultDTOs.SelectionReply
    typealias SendStageProgress = @Sendable (
        _ connectionID: UUID?,
        _ tool: String,
        _ stage: String,
        _ message: String
    ) async -> Void
    typealias MakeOracleExportDestination = @MainActor @Sendable (
        _ workspace: WorkspaceModel?,
        _ windowID: Int,
        _ tabID: UUID?,
        _ lookupContext: WorkspaceLookupContext
    ) throws -> OracleExportDestination
    typealias ResolveDefaultOracleExportPath = @MainActor @Sendable (
        _ mode: String,
        _ chatID: String?,
        _ destination: OracleExportDestination
    ) throws -> String
    typealias WriteGeneratedOracleExportFile = @Sendable (
        _ path: String,
        _ content: String,
        _ destination: OracleExportDestination
    ) async throws -> String
    typealias BeforeContextBuilderFinalReviewAuthorization = @MainActor @Sendable () async -> Void
    typealias DidFinalizeContextBuilderReview = @MainActor @Sendable (
        _ authorization: ContextBuilderFinalReviewAuthorization
    ) async -> Void
    typealias RunMCPPlanOrQuestion = @MainActor @Sendable (
        _ contextBuilderVM: ContextBuilderAgentViewModel,
        _ identity: WorkspaceSelectionIdentity,
        _ agentModeSessionID: UUID?,
        _ agentModeRunID: UUID?,
        _ mode: HeadlessMode,
        _ execution: ResolvedOracleExecution,
        _ prompt: String,
        _ selection: StoredSelection,
        _ lookupContext: WorkspaceLookupContext?,
        _ reviewGitContext: FrozenPromptGitReviewContext,
        _ finalReviewAuthorization: ContextBuilderFinalReviewAuthorization?,
        _ progressReporter: ContextBuilderMCPProgressReporter?,
        _ activityReporter: ContextBuilderMCPActivityReporter?
    ) async throws -> ChatSendReply
    typealias CaptureRequestMetadata = @MainActor @Sendable () async -> MCPRequestMetadata
    typealias ResolveImplicitContextBuilderGitTarget = @MainActor @Sendable (
        _ metadata: MCPRequestMetadata
    ) async throws -> ContextBuilderReviewTargetResolution?
    typealias ValidateContextBuilderGitArtifactSelection = @MainActor @Sendable (
        _ metadata: MCPRequestMetadata,
        _ target: ContextBuilderReviewTarget
    ) async throws -> Void
    typealias ResolveTabContextSnapshot = @MainActor @Sendable (
        _ metadata: MCPRequestMetadata,
        _ toolName: String
    ) throws -> MCPResolvedTabContextSnapshot
    typealias UpdateCurrentTabPrompt = @MainActor @Sendable (
        _ toolName: String,
        _ mutation: (inout String) -> Void
    ) async throws -> String
    typealias SelectedRecordsForCurrentTabContext = @MainActor @Sendable (
        _ metadata: MCPRequestMetadata,
        _ lookupContextOverride: WorkspaceLookupContext?
    ) async throws -> [WorkspaceFileRecord]
    typealias PhysicalSelectionForCurrentTabContext = @MainActor @Sendable (
        _ metadata: MCPRequestMetadata,
        _ lookupContextOverride: WorkspaceLookupContext?
    ) async throws -> StoredSelection
    typealias ResolveSelectedFilesForCodeStructure = @MainActor @Sendable (
        _ metadata: MCPRequestMetadata,
        _ lookupContext: WorkspaceLookupContext,
        _ maximumSeedCount: Int
    ) async throws -> [WorkspaceFileRecord]
    typealias BoundTabID = @MainActor @Sendable (_ connectionID: UUID?) -> UUID?
    typealias MapFileManagerErrorToMCP = @MainActor @Sendable (_ error: FileManagerError, _ action: String, _ path: String?) async -> MCPError
    typealias EnsureGitDataRootLoaded = @MainActor @Sendable (
        _ workspace: WorkspaceModel,
        _ workspaceManager: WorkspaceManagerViewModel
    ) async throws -> WorkspaceRootRef
    typealias DebugLog = @Sendable (_ message: String) -> Void
    typealias CommitPrimaryGitDiffArtifactsToCurrentTab = @MainActor @Sendable (
        _ toolName: String,
        _ candidates: [GitDiffPublishedArtifact],
        _ sourceSelection: StoredSelection?,
        _ capturedContext: MCPServerViewModel.DomainReadAppExecutionContext?
    ) async throws -> MCPServerViewModel.PrimaryGitArtifactCommitResult
    typealias ReplaceAdvertisedGitArtifactsForCurrentTab = @MainActor @Sendable (
        _ toolName: String,
        _ artifacts: [GitDiffPublishedArtifact],
        _ expectedSelectionRevision: UInt64?,
        _ capturedContext: MCPServerViewModel.DomainReadAppExecutionContext?
    ) async throws -> MCPGitArtifactAdvertisementSnapshot
    typealias InvalidateAdvertisedGitArtifactsForCurrentTab = @MainActor @Sendable (
        _ toolName: String,
        _ capturedContext: MCPServerViewModel.DomainReadAppExecutionContext?
    ) async -> Void
    typealias FreezePromptGitReviewContext = @MainActor @Sendable (
        _ context: MCPTabContextSnapshot
    ) async -> FrozenPromptGitReviewContext
    typealias ParseManageSelectionInputs = @Sendable (_ rawPaths: [String], _ slicesValue: Value?) -> MCPSelectionArguments.Inputs
    typealias ResolveFileToolLookupContext = @MainActor @Sendable (_ metadata: MCPRequestMetadata) async -> WorkspaceLookupContext
    typealias RequiredFileToolLookupContext = @MainActor @Sendable (_ metadata: MCPRequestMetadata) async throws -> MCPFrozenFileToolAuthority
    typealias ResolveMutationFileToolContext = @MainActor @Sendable (
        _ metadata: MCPRequestMetadata,
        _ toolName: String
    ) async throws -> (
        resolvedContext: MCPResolvedTabContextSnapshot,
        lookupContext: WorkspaceLookupContext
    )
    typealias StabilizedVirtualSelection = @MainActor @Sendable (_ context: MCPTabContextSnapshot) async -> StoredSelection
    typealias BuildCurrentSelectionReply = @MainActor @Sendable (
        _ includeBlocks: Bool,
        _ display: FilePathDisplay,
        _ extraInvalid: [String],
        _ viewMode: String?,
        _ resolvedContext: MCPResolvedTabContextSnapshot,
        _ lookupContext: WorkspaceLookupContext
    ) async throws -> ToolResultDTOs.SelectionReply
    typealias BuildSelectionPreviewReply = @MainActor @Sendable (
        _ selection: StoredSelection,
        _ includeBlocks: Bool,
        _ display: FilePathDisplay,
        _ extraInvalid: [String],
        _ viewMode: String?,
        _ codeMapUsageOverride: CodeMapUsage?,
        _ lookupContext: WorkspaceLookupContext,
        _ virtualContext: MCPTabContextSnapshot?,
        _ reviewGitContext: FrozenPromptGitReviewContext?
    ) async throws -> ToolResultDTOs.SelectionReply
    typealias BuildSelectionMutationReply = @MainActor @Sendable (
        _ selection: StoredSelection,
        _ includeBlocks: Bool,
        _ display: FilePathDisplay,
        _ extraInvalid: [String],
        _ viewMode: String?,
        _ codeMapUsageOverride: CodeMapUsage?,
        _ virtualContext: MCPTabContextSnapshot?,
        _ lookupContext: WorkspaceLookupContext,
        _ reviewGitContext: FrozenPromptGitReviewContext?
    ) async throws -> ToolResultDTOs.SelectionReply
    typealias BuildManageSelectionSetSelection = @MainActor @Sendable (
        _ inputs: MCPSelectionArguments.Inputs,
        _ mode: String,
        _ existing: StoredSelection,
        _ hasFullFileArtifactInputs: Bool,
        _ lookupRootScope: WorkspaceLookupRootScope
    ) async -> MCPServerViewModel.BuildStoredSelectionResult
    typealias ResolveManageSelectionArtifactInputs = @MainActor @Sendable (
        _ request: MCPManageSelectionArtifactResolutionRequest
    ) async -> MCPManageSelectionArtifactResolution
    typealias ValidateManageSelectionArtifactFence = @MainActor @Sendable (
        _ fence: MCPManageSelectionArtifactAuthorizationFence
    ) async -> Bool
    typealias MutatePreResolvedFullFilePaths = @MainActor @Sendable (
        _ base: StoredSelection,
        _ absolutePaths: [String],
        _ mode: WorkspacePreResolvedFullFileMutationMode
    ) -> StoredSelection
    typealias CommitManageSelectionArtifactMutation = @MainActor @Sendable (
        _ resolvedContext: MCPResolvedTabContextSnapshot,
        _ metadata: MCPRequestMetadata,
        _ expectedPhysicalSelection: StoredSelection,
        _ requestedPhysicalSelection: StoredSelection,
        _ lookupContext: WorkspaceLookupContext,
        _ fence: MCPManageSelectionArtifactAuthorizationFence
    ) async -> MCPServerViewModel.MCPManageSelectionArtifactCommitResult
    typealias AddStoredSelectionPaths = @MainActor @Sendable (
        _ existing: StoredSelection,
        _ paths: [String],
        _ rawPaths: [String],
        _ mode: String,
        _ lookupRootScope: WorkspaceLookupRootScope
    ) async -> MCPServerViewModel.AddStoredSelectionResult
    typealias RemoveStoredSelectionPaths = @MainActor @Sendable (
        _ existing: StoredSelection,
        _ paths: [String],
        _ rawPaths: [String],
        _ mode: String,
        _ lookupRootScope: WorkspaceLookupRootScope
    ) async -> (StoredSelection, [String], [String: String], Bool)
    typealias PromoteStoredSelectionPaths = @MainActor @Sendable (
        _ existing: StoredSelection,
        _ paths: [String],
        _ rawPaths: [String],
        _ strict: Bool,
        _ lookupRootScope: WorkspaceLookupRootScope
    ) async -> (selection: StoredSelection, invalidPaths: [String], mutated: Bool, validCandidateCount: Int)
    typealias DemoteStoredSelectionPaths = @MainActor @Sendable (
        _ existing: StoredSelection,
        _ paths: [String],
        _ rawPaths: [String],
        _ strict: Bool,
        _ lookupRootScope: WorkspaceLookupRootScope
    ) async -> MCPServerViewModel.DemoteStoredSelectionResult
    typealias ComputeSelectionSlicesVirtual = @MainActor @Sendable (
        _ base: StoredSelection,
        _ entries: [WorkspaceSelectionSliceInput],
        _ mode: SliceMutationMode,
        _ lookupRootScope: WorkspaceLookupRootScope
    ) async -> (selection: StoredSelection, result: MCPServerViewModel.MCPSelectionSlicesMutationResult, mutated: Bool)
    typealias PersistResolvedTabContextSnapshot = @MainActor @Sendable (
        _ resolvedContext: MCPResolvedTabContextSnapshot,
        _ metadata: MCPRequestMetadata,
        _ mutated: Bool
    ) async -> MCPServerViewModel.MCPSelectionPersistenceVerification?
    typealias SelectCreatedFile = @MainActor @Sendable (
        _ file: WorkspaceFileRecord?,
        _ resolvedContext: MCPResolvedTabContextSnapshot,
        _ metadata: MCPRequestMetadata,
        _ lookupContext: WorkspaceLookupContext
    ) async -> String?
    typealias MakeSelectionHintError = @MainActor @Sendable (_ paths: [String], _ operation: String, _ lookupContext: WorkspaceLookupContext) async -> String
    typealias PerformFileAction = @MainActor @Sendable (_ action: String, _ path: String, _ content: String?, _ newPath: String?, _ ifExists: String?, _ operationID: String) async throws -> MCPFileActionMutationAcknowledgement
    typealias BuildCodeStructureDTO = @MainActor @Sendable (_ files: [WorkspaceFileRecord], _ request: WorkspaceCodemapStructureRequest, _ includePathNotFoundIssue: Bool, _ requestedPaths: [String], _ lookupContext: WorkspaceLookupContext) async throws -> ToolResultDTOs.CodeStructureReplyDTO
    typealias ResolveFilesForCodeStructure = @MainActor @Sendable (_ paths: [String], _ lookupRootScope: WorkspaceLookupRootScope, _ maximumSeedCount: Int) async throws -> [WorkspaceFileRecord]
    typealias BuildStoreBackedFileTreeResult = @MainActor @Sendable (_ mode: String, _ maxDepth: Int?, _ startPath: String?, _ lookupContext: WorkspaceLookupContext) async throws -> (result: FileTreeResult, rootCount: Int, emptyReason: MCPStoreBackedFileTreeEmptyReason?)
    typealias ReadFile = @MainActor @Sendable (
        _ input: WorkspaceExactFileInput,
        _ startLine1Based: Int?,
        _ lineCount: Int?,
        _ lookupContext: WorkspaceLookupContext
    ) async throws -> MCPAppFileReadResult
    typealias ReadSelectedAuthorizedGitArtifact = @MainActor @Sendable (
        _ requestedPath: String,
        _ translatedLookupPath: String,
        _ startLine1Based: Int?,
        _ lineCount: Int?,
        _ metadata: MCPRequestMetadata,
        _ lookupContext: WorkspaceLookupContext
    ) async throws -> ToolResultDTOs.ReadFileReply?
    typealias EnqueueReadFileAutoSelection = @MainActor @Sendable (
        _ reply: ToolResultDTOs.ReadFileReply,
        _ requestedPath: String,
        _ absolutePhysicalPath: String,
        _ metadata: MCPRequestMetadata,
        _ authority: MCPFrozenFileToolAuthority
    ) async throws -> Bool
    typealias DrainReadFileAutoSelection = @MainActor @Sendable (_ metadata: MCPRequestMetadata, _ requirement: MCPReadFileAutoSelectionCoordinator.DrainRequirement) async throws -> MCPReadFileAutoSelectionCoordinator.DrainResult
    typealias EnqueueFileSearchAutoSelection = @MainActor @Sendable (
        _ mode: SearchMode,
        _ contextLines: Int,
        _ reply: ToolResultDTOs.SearchResultDTO,
        _ resolvedPhysicalPaths: [String],
        _ metadata: MCPRequestMetadata,
        _ authority: MCPFrozenFileToolAuthority
    ) async throws -> Bool
    typealias WorkspaceContextMessage = @MainActor @Sendable (_ operation: String?, _ path: String?) async -> String
    typealias ParseCopyPresetSelector = @Sendable (_ value: Value?) -> MCPServerViewModel.CopyPresetSelector?
    typealias ResolveCopyPreset = @MainActor @Sendable (_ selector: MCPServerViewModel.CopyPresetSelector) -> CopyPreset?
    typealias BuildTabWorkspaceContext = @MainActor @Sendable (_ context: MCPTabContextSnapshot, _ include: Set<String>, _ display: FilePathDisplay, _ copyPresetOverride: CopyPreset?, _ presentationActiveContext: Bool) async throws -> ToolResultDTOs.PromptContextDTO
    typealias SelectedFilesWithStats = @MainActor @Sendable (_ resolvedContext: MCPResolvedTabContextSnapshot) async throws -> ToolResultDTOs.SelectedFilesReply
    typealias SelectionCollectionsForCurrentTabContext = @MainActor @Sendable () async throws -> MCPServerViewModel.SelectionReplyAssembler.SelectionCollections
    typealias BuildCopyPresetContextDTO = @MainActor @Sendable (_ active: CopyPreset, _ effective: CopyPreset) -> ToolResultDTOs.CopyPresetContextDTO
    typealias BuildCopyPresetsListDTO = @MainActor @Sendable () -> [ToolResultDTOs.CopyPresetListItemDTO]
    typealias CopyPresetDescriptorDTO = @MainActor @Sendable (_ preset: CopyPreset) -> ToolResultDTOs.CopyPresetDescriptorDTO
    typealias BuildExportSelectedFileInfos = @MainActor @Sendable (
        _ resolvedContext: MCPResolvedTabContextSnapshot?,
        _ cfg: PromptContextResolved,
        _ selectionOverride: StoredSelection?,
        _ display: FilePathDisplay,
        _ lookupContextOverride: WorkspaceLookupContext?
    ) async throws -> [ToolResultDTOs.SelectedFileInfo]
    typealias BuildTabClipboardContent = @MainActor @Sendable (
        _ cfg: PromptContextResolved,
        _ context: MCPTabContextSnapshot,
        _ lookupContextOverride: WorkspaceLookupContext?
    ) async throws -> String
    typealias WritePromptExportFile = @MainActor @Sendable (
        _ path: String,
        _ content: String,
        _ lookupRootScope: WorkspaceLookupRootScope,
        _ mutationRootMappings: [DomainMutationPhysicalRootMapping]
    ) async throws -> WorkspaceFileWriteDestination
    typealias LatestTokenBreakdown = @MainActor @Sendable () -> TokenCountingViewModel.TokenBreakdown

    struct Execution {
        let executeOracleUtils: ExecuteTool
        let executeAskOracle: ExecuteTool
        let executeOracleSend: ExecuteTool
        let executeOracleChatLog: ExecuteTool
        let executeAgentExplore: ExecuteTool
        let executeAgentRun: ExecuteTool
        let executeAgentManage: ExecuteTool
        let executeAgentSessionLink: ExecuteTool
        let executeBecomeOverseer: ExecuteTool
        let executeAgentSelf: ExecuteTool
        let executeSessionAdmin: ExecuteTool
        let requireTargetWindow: RequireTargetWindow
        let requireCurrentTabContext: RequireCurrentTabContext
        let requireAgentModeConnection: RequireAgentModeConnection
        let liveRunPurpose: LiveRunPurpose
        let supportsProgressNotifications: SupportsProgressNotifications
        let sendHeartbeatProgress: SendHeartbeatProgress
        let resolveAgentModeTabID: ResolveAgentModeTabID
        let resolveContextBuilderTab: ResolveContextBuilderTab
        let bindTabForConnection: BindTabForConnection
        let buildTabSelectionReply: BuildTabSelectionReply
        let sendStageProgress: SendStageProgress
        let makeOracleExportDestination: MakeOracleExportDestination
        let resolveDefaultOracleExportPath: ResolveDefaultOracleExportPath
        let writeGeneratedOracleExportFile: WriteGeneratedOracleExportFile
        let beforeContextBuilderFinalReviewAuthorization: BeforeContextBuilderFinalReviewAuthorization
        let didFinalizeContextBuilderReview: DidFinalizeContextBuilderReview
        let runMCPPlanOrQuestion: RunMCPPlanOrQuestion

        /// Compatibility for args-only app bindings: capture before the injected operation suspends.
        /// Never infer a local origin or fetch a successor request's routing on a missing bridge.
        func requireAgentModeConnection(_ toolName: String) async throws -> UUID {
            let invocationContext = try MCPInvocationContextBridge.require(toolName: toolName)
            return try await requireAgentModeConnection(invocationContext, toolName)
        }
    }

    struct Context {
        let windowID: Int
        // A complete catalog may outlive its presentation. Physical dispatch still requires its
        // original server; capability storage must not secretly extend the presentation lifetime.
        weak var promptVM: PromptViewModel?
        weak var workspaceManager: WorkspaceManagerViewModel?
        weak var selectionCoordinator: WorkspaceSelectionCoordinator?
        let applyEditsApprovalStore: ApplyEditsApprovalStore
        let captureRequestMetadata: CaptureRequestMetadata
        let resolveImplicitContextBuilderGitTarget: ResolveImplicitContextBuilderGitTarget
        let validateContextBuilderGitArtifactSelection: ValidateContextBuilderGitArtifactSelection
        let resolveTabContextSnapshot: ResolveTabContextSnapshot
        let updateCurrentTabPrompt: UpdateCurrentTabPrompt
        let selectedRecordsForCurrentTabContext: SelectedRecordsForCurrentTabContext
        let physicalSelectionForCurrentTabContext: PhysicalSelectionForCurrentTabContext
        let resolveSelectedFilesForCodeStructure: ResolveSelectedFilesForCodeStructure
        let boundTabID: BoundTabID
        let mapFileManagerErrorToMCP: MapFileManagerErrorToMCP
        let ensureGitDataRootLoaded: EnsureGitDataRootLoaded
        let logDebug: DebugLog
        let commitPrimaryGitDiffArtifactsToCurrentTab: CommitPrimaryGitDiffArtifactsToCurrentTab
        let replaceAdvertisedGitArtifactsForCurrentTab: ReplaceAdvertisedGitArtifactsForCurrentTab
        let invalidateAdvertisedGitArtifactsForCurrentTab: InvalidateAdvertisedGitArtifactsForCurrentTab

        @MainActor
        func requirePromptVM() throws -> PromptViewModel {
            guard let promptVM else {
                throw MCPError.internalError("Physical prompt capability is unavailable")
            }
            return promptVM
        }
    }

    struct Selection {
        let workspaceSearch: WorkspaceSearch
        let parseManageSelectionInputs: ParseManageSelectionInputs
        let resolveFileToolLookupContext: ResolveFileToolLookupContext
        let requiredFileToolLookupContext: RequiredFileToolLookupContext
        let resolveMutationFileToolContext: ResolveMutationFileToolContext
        let stabilizedVirtualSelection: StabilizedVirtualSelection
        let freezePromptGitReviewContext: FreezePromptGitReviewContext
        let buildCurrentSelectionReply: BuildCurrentSelectionReply
        let buildSelectionPreviewReply: BuildSelectionPreviewReply
        let buildSelectionMutationReply: BuildSelectionMutationReply
        let buildManageSelectionSetSelection: BuildManageSelectionSetSelection
        let resolveManageSelectionArtifactInputs: ResolveManageSelectionArtifactInputs
        let validateManageSelectionArtifactFence: ValidateManageSelectionArtifactFence
        let mutatePreResolvedFullFilePaths: MutatePreResolvedFullFilePaths
        let commitManageSelectionArtifactMutation: CommitManageSelectionArtifactMutation
        let addStoredSelectionPaths: AddStoredSelectionPaths
        let removeStoredSelectionPaths: RemoveStoredSelectionPaths
        let promoteStoredSelectionPaths: PromoteStoredSelectionPaths
        let demoteStoredSelectionPaths: DemoteStoredSelectionPaths
        let computeSelectionSlicesVirtual: ComputeSelectionSlicesVirtual
        let persistResolvedTabContextSnapshot: PersistResolvedTabContextSnapshot
        let selectCreatedFile: SelectCreatedFile
        let makeSelectionHintError: MakeSelectionHintError
    }

    struct Files {
        let performFileAction: PerformFileAction
        let buildCodeStructureDTO: BuildCodeStructureDTO
        let resolveFilesForCodeStructure: ResolveFilesForCodeStructure
        let buildStoreBackedFileTreeResult: BuildStoreBackedFileTreeResult
        let readSelectedAuthorizedGitArtifact: ReadSelectedAuthorizedGitArtifact
        let readFile: ReadFile
        let enqueueReadFileAutoSelection: EnqueueReadFileAutoSelection
        let drainReadFileAutoSelection: DrainReadFileAutoSelection
        let enqueueFileSearchAutoSelection: EnqueueFileSearchAutoSelection
        let workspaceContextMessage: WorkspaceContextMessage
    }

    struct Prompt {
        let parseCopyPresetSelector: ParseCopyPresetSelector
        let resolveCopyPreset: ResolveCopyPreset
        let buildTabWorkspaceContext: BuildTabWorkspaceContext
        let selectedFilesWithStats: SelectedFilesWithStats
        let selectionCollectionsForCurrentTabContext: SelectionCollectionsForCurrentTabContext
        let buildCopyPresetContextDTO: BuildCopyPresetContextDTO
        let buildCopyPresetsListDTO: BuildCopyPresetsListDTO
        let copyPresetDescriptorDTO: CopyPresetDescriptorDTO
        let buildExportSelectedFileInfos: BuildExportSelectedFileInfos
        let buildTabClipboardContent: BuildTabClipboardContent
        let writePromptExportFile: WritePromptExportFile
        let latestTokenBreakdown: LatestTokenBreakdown

        @MainActor
        func reachExportPhaseHook(_ phase: PromptExportPhaseHookPoint) async {
            #if DEBUG
                await MCPAppPhysicalCapabilityAdapters.promptExportPhaseHookForTesting?(phase)
            #endif
        }
    }
}
