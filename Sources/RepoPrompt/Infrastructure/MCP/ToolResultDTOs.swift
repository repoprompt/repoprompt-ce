import Foundation
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

/// Namespace for MCP Tool result DTOs.
/// Using a namespace avoids name collisions with existing private structs
/// in MCPServerViewModel during the migration phase.
enum ToolResultDTOs {
    // MARK: - Worktree Scope

    struct WorktreeScopeDTO: Codable, Equatable {
        struct RootMappingDTO: Codable, Equatable {
            let logicalRootName: String
            let logicalRootPath: String
            let effectiveRootName: String
            let effectiveRootPath: String
            let worktreeID: String
            let worktreeName: String?
            let branch: String?
            let label: String?

            private enum CodingKeys: String, CodingKey {
                case logicalRootName = "logical_root_name"
                case logicalRootPath = "logical_root_path"
                case effectiveRootName = "effective_root_name"
                case effectiveRootPath = "effective_root_path"
                case worktreeID = "worktree_id"
                case worktreeName = "worktree_name"
                case branch
                case label
            }
        }

        let kind: String
        let displayIdentity: String
        let effectiveIdentity: String
        let rootMappings: [RootMappingDTO]

        static func sessionBound(from projection: WorkspaceRootBindingProjection?) -> WorktreeScopeDTO? {
            guard let projection, !projection.isEmpty else { return nil }
            let orderedMetadataBoundRoots = projection.boundRootsForMetadata
            var seenLabelSourcePhysicalRootIDs = Set<UUID>()
            let labelSourceBoundRoots = orderedMetadataBoundRoots.filter { boundRoot in
                seenLabelSourcePhysicalRootIDs.insert(boundRoot.physicalRoot.id).inserted
            }
            let rootLabels = WorkspaceLogicalRootIdentity.labels(
                for: labelSourceBoundRoots.map { boundRoot in
                    WorkspaceLogicalRootIdentity.RootDescriptor(
                        physicalRootID: boundRoot.physicalRoot.id,
                        rootEpoch: WorkspaceCodemapRootEpoch(
                            rootID: boundRoot.logicalRoot.id,
                            rootLifetimeID: boundRoot.physicalRoot.id
                        ),
                        preferredName: boundRoot.logicalRoot.name
                    )
                }
            )
            let mappings = orderedMetadataBoundRoots.compactMap { boundRoot -> RootMappingDTO? in
                let logicalPath = boundRoot.logicalRoot.standardizedFullPath
                let effectivePath = boundRoot.physicalRoot.standardizedFullPath
                guard logicalPath != effectivePath else { return nil }
                let logicalRootLabel = rootLabels[boundRoot.physicalRoot.id] ?? boundRoot.logicalRoot.name
                return RootMappingDTO(
                    logicalRootName: logicalRootLabel,
                    logicalRootPath: logicalRootLabel,
                    effectiveRootName: effectiveRootName(for: boundRoot),
                    effectiveRootPath: "session-bound",
                    worktreeID: boundRoot.binding.worktreeID,
                    worktreeName: boundRoot.binding.worktreeName,
                    branch: boundRoot.binding.branch,
                    label: boundRoot.binding.visualLabel
                )
            }
            guard !mappings.isEmpty else { return nil }
            return WorktreeScopeDTO(
                kind: "session_bound_worktree",
                displayIdentity: "logical_canonical_root",
                effectiveIdentity: "bound_worktree_root",
                rootMappings: mappings
            )
        }

        private static func effectiveRootName(for boundRoot: WorkspaceRootBindingProjection.BoundRoot) -> String {
            if let worktreeName = nonEmpty(boundRoot.binding.worktreeName) {
                return worktreeName
            }
            let basename = URL(fileURLWithPath: boundRoot.binding.worktreeRootPath).lastPathComponent
            if !basename.isEmpty {
                return basename
            }
            return boundRoot.physicalRoot.name
        }

        private static func nonEmpty(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }

        private enum CodingKeys: String, CodingKey {
            case kind
            case displayIdentity = "display_identity"
            case effectiveIdentity = "effective_identity"
            case rootMappings = "root_mappings"
        }
    }

    // MARK: - Search

    struct PerFileCount: Codable, Equatable {
        let path: String
        let count: Int
    }

    struct SearchResultDTO: Codable, Equatable {
        struct ContentMatchGroup: Codable, Equatable {
            struct ContextLine: Codable, Equatable, Hashable {
                let lineNumber: Int
                let lineText: String

                private enum CodingKeys: String, CodingKey {
                    case lineNumber = "line_number"
                    case lineText = "line_text"
                }
            }

            struct Line: Codable, Equatable {
                let lineNumber: Int
                let lineText: String
                let contextBefore: [ContextLine]?
                let contextAfter: [ContextLine]?

                private enum CodingKeys: String, CodingKey {
                    case lineNumber = "line_number"
                    case lineText = "line_text"
                    case contextBefore = "context_before"
                    case contextAfter = "context_after"
                }
            }

            let path: String
            let lines: [Line]

            private enum CodingKeys: String, CodingKey {
                case path
                case lines
            }
        }

        let totalMatches: Int
        let totalFiles: Int
        let matchedFiles: Int?
        let searchedFiles: Int?
        let contentMatches: Int
        let pathMatches: Int
        let limitHit: Bool
        let perFileCounts: [PerFileCount]
        let pathMatchLines: [String]
        let contentMatchGroups: [ContentMatchGroup]

        // NEW (optional, default nil) — indicates size-based trimming
        let sizeLimitHit: Bool?
        let omittedTotal: Int?
        let omittedContentMatches: Int?
        let omittedPathMatches: Int?
        let errorMessage: String?
        let errorCode: String?
        let retryable: Bool?
        let retryAfterMilliseconds: Int?
        let suggestion: String?
        let warning: String?
        let perFileTotals: [PerFileCount]?
        let worktreeScope: WorktreeScopeDTO?

        /// Custom initializer to keep existing call sites source-compatible while allowing optional size-cap fields.
        init(
            totalMatches: Int,
            totalFiles: Int,
            matchedFiles: Int? = nil,
            searchedFiles: Int? = nil,
            contentMatches: Int,
            pathMatches: Int,
            limitHit: Bool,
            perFileCounts: [PerFileCount],
            pathMatchLines: [String],
            contentMatchGroups: [ContentMatchGroup],
            sizeLimitHit: Bool? = nil,
            omittedTotal: Int? = nil,
            omittedContentMatches: Int? = nil,
            omittedPathMatches: Int? = nil,
            errorMessage: String? = nil,
            errorCode: String? = nil,
            retryable: Bool? = nil,
            retryAfterMilliseconds: Int? = nil,
            suggestion: String? = nil,
            warning: String? = nil,
            perFileTotals: [PerFileCount]? = nil,
            worktreeScope: WorktreeScopeDTO? = nil
        ) {
            self.totalMatches = totalMatches
            self.totalFiles = totalFiles
            self.matchedFiles = matchedFiles
            self.searchedFiles = searchedFiles
            self.contentMatches = contentMatches
            self.pathMatches = pathMatches
            self.limitHit = limitHit
            self.perFileCounts = perFileCounts
            self.pathMatchLines = pathMatchLines
            self.contentMatchGroups = contentMatchGroups
            self.sizeLimitHit = sizeLimitHit
            self.omittedTotal = omittedTotal
            self.omittedContentMatches = omittedContentMatches
            self.omittedPathMatches = omittedPathMatches
            self.errorMessage = errorMessage
            self.errorCode = errorCode
            self.retryable = retryable
            self.retryAfterMilliseconds = retryAfterMilliseconds
            self.suggestion = suggestion
            self.warning = warning
            self.perFileTotals = perFileTotals
            self.worktreeScope = worktreeScope
        }

        private enum CodingKeys: String, CodingKey {
            case totalMatches = "total_matches"
            case totalFiles = "total_files"
            case matchedFiles = "matched_files"
            case searchedFiles = "searched_files"
            case contentMatches = "content_matches"
            case pathMatches = "path_matches"
            case limitHit = "limit_hit"
            case perFileCounts = "per_file_counts"
            case pathMatchLines = "path_match_lines"
            case contentMatchGroups = "content_match_groups"

            // NEW keys
            case sizeLimitHit = "size_limit_hit"
            case omittedTotal = "omitted_total"
            case omittedContentMatches = "omitted_content_matches"
            case omittedPathMatches = "omitted_path_matches"
            case errorMessage = "error"
            case errorCode = "error_code"
            case retryable
            case retryAfterMilliseconds = "retry_after_ms"
            case suggestion
            case warning
            case perFileTotals = "per_file_totals"
            case worktreeScope = "worktree_scope"
        }
    }

    // MARK: - File Tree

    struct FileTreeDTO: Codable, Equatable {
        let rootsCount: Int
        let usesLegend: Bool
        let tree: String
        let note: String?
        let wasTruncated: Bool?
        let worktreeScope: WorktreeScopeDTO?
        let errorMessage: String?
        let errorCode: String?
        let retryable: Bool?
        let retryAfterMilliseconds: Int?

        init(
            rootsCount: Int,
            usesLegend: Bool,
            tree: String,
            note: String? = nil,
            wasTruncated: Bool? = nil,
            worktreeScope: WorktreeScopeDTO? = nil,
            errorMessage: String? = nil,
            errorCode: String? = nil,
            retryable: Bool? = nil,
            retryAfterMilliseconds: Int? = nil
        ) {
            self.rootsCount = rootsCount
            self.usesLegend = usesLegend
            self.tree = tree
            self.note = note
            self.wasTruncated = wasTruncated
            self.worktreeScope = worktreeScope
            self.errorMessage = errorMessage
            self.errorCode = errorCode
            self.retryable = retryable
            self.retryAfterMilliseconds = retryAfterMilliseconds
        }

        private enum CodingKeys: String, CodingKey {
            case rootsCount = "roots_count"
            case usesLegend = "uses_legend"
            case tree
            case note
            case wasTruncated = "was_truncated"
            case worktreeScope = "worktree_scope"
            case errorMessage = "error"
            case errorCode = "error_code"
            case retryable
            case retryAfterMilliseconds = "retry_after_ms"
        }
    }

    // MARK: - Code Structure

    struct CodeStructureReplyDTO: Codable, Equatable {
        enum Status: String, Codable {
            case ok
            case partial
            case pending
            case unavailable
        }

        enum SeedState: String, Codable {
            case covered
            case pending
            case notIndexed = "not_indexed"
            case excluded
        }

        enum IndexState: String, Codable {
            case complete
            case indexing
            case stopped
        }

        enum UnresolvedReason: String, Codable {
            case notIndexedYet = "not_indexed_yet"
            case missing
            case tooCommon = "too_common"
        }

        struct FileDTO: Codable, Equatable {
            let path: String
            let role: String
            let depth: Int
            let reachedBy: [String]
            let content: String
            let tokens: Int

            private enum CodingKeys: String, CodingKey {
                case path, role, depth, content, tokens
                case reachedBy = "reached_by"
            }
        }

        struct IndexDTO: Codable, Equatable {
            let state: IndexState
            let indexed: UInt64
            let total: UInt64
            var reason: String?
            var attempted: Int?
            var limit: Int?
        }

        struct SeedDTO: Codable, Equatable {
            let path: String
            let state: SeedState
        }

        struct NodeDTO: Codable, Equatable {
            let path: String
            let depth: Int
            let seed: Bool?
            let reachedBy: [String]

            private enum CodingKeys: String, CodingKey {
                case path, depth, seed
                case reachedBy = "reached_by"
            }
        }

        struct EdgeDTO: Codable, Equatable {
            let from: String
            let to: String
            let symbols: [String]
            let ambiguous: Bool?
        }

        struct UnresolvedDTO: Codable, Equatable {
            let from: String
            let name: String
            let reason: UnresolvedReason
        }

        struct TruncatedDTO: Codable, Equatable {
            let reason: String
            let droppedNodes: Int

            private enum CodingKeys: String, CodingKey {
                case reason
                case droppedNodes = "dropped_nodes"
            }
        }

        struct IssueDTO: Codable, Equatable {
            let code: String
            let phase: String
            let path: String?
            let retryable: Bool
            let retryAfterMilliseconds: Int?
            let attempted: Int?
            let limit: Int?
            let message: String

            private enum CodingKeys: String, CodingKey {
                case code, phase, path, retryable, attempted, limit, message
                case retryAfterMilliseconds = "retry_after_ms"
            }
        }

        struct RootDTO: Codable, Equatable {
            let root: String
            let status: Status
            let index: IndexDTO
            let updatesPending: Bool?
            let seeds: [SeedDTO]
            let nodes: [NodeDTO]
            let edges: [EdgeDTO]
            let unresolved: [UnresolvedDTO]
            let truncated: TruncatedDTO?
            let issues: [IssueDTO]

            private enum CodingKeys: String, CodingKey {
                case root, status, index, seeds, nodes, edges, unresolved, truncated, issues
                case updatesPending = "updates_pending"
            }
        }

        struct SummaryDTO: Codable, Equatable {
            let seeds: Int
            let nodes: Int
            let edges: Int
            let files: Int
            let tokens: Int
        }

        struct RetryDTO: Codable, Equatable {
            let retryable: Bool
            let retryAfterMilliseconds: Int?

            private enum CodingKeys: String, CodingKey {
                case retryable
                case retryAfterMilliseconds = "retry_after_ms"
            }
        }

        let status: Status
        let size: WorkspaceCodemapGraphOutputSize
        let roots: [RootDTO]
        let files: [FileDTO]
        let summary: SummaryDTO
        let issues: [IssueDTO]
        let retry: RetryDTO?
        let worktreeScope: WorktreeScopeDTO?

        init(
            status: Status,
            size: WorkspaceCodemapGraphOutputSize,
            roots: [RootDTO],
            files: [FileDTO],
            summary: SummaryDTO,
            issues: [IssueDTO],
            retry: RetryDTO?,
            worktreeScope: WorktreeScopeDTO?
        ) {
            self.status = status
            self.size = size
            self.roots = roots
            self.files = files
            self.summary = summary
            self.issues = issues
            self.retry = retry
            self.worktreeScope = worktreeScope
        }

        private enum CodingKeys: String, CodingKey {
            case status, size, roots, files, summary, issues, retry
            case worktreeScope = "worktree_scope"
        }
    }

    struct SelectedCodeStructureDTO: Codable, Equatable {
        let fileCount: Int
        let content: String
        /// Paths (display-form) that are selected but have **no codemap** available
        let unmappedPaths: [String]?
        /// Paths still awaiting a codemap after repair scheduling
        let pendingPaths: [String]?
        /// Number of additional files with codemaps omitted due to `max_results` cap
        let omittedCount: Int?
        /// Total number of codemaps omitted due to all limits
        let omittedTotal: Int?
        /// Number of codemaps omitted due to the response token budget
        let tokenBudgetOmittedCount: Int?
        /// Indicates the response token budget prevented more codemaps from being emitted
        let tokenBudgetHit: Bool?
        let worktreeScope: WorktreeScopeDTO?

        init(
            fileCount: Int,
            content: String,
            unmappedPaths: [String]? = nil,
            pendingPaths: [String]? = nil,
            omittedCount: Int? = nil,
            omittedTotal: Int? = nil,
            tokenBudgetOmittedCount: Int? = nil,
            tokenBudgetHit: Bool? = nil,
            worktreeScope: WorktreeScopeDTO? = nil
        ) {
            self.fileCount = fileCount
            self.content = content
            self.unmappedPaths = unmappedPaths
            self.pendingPaths = pendingPaths
            self.omittedCount = omittedCount
            self.omittedTotal = omittedTotal
            self.tokenBudgetOmittedCount = tokenBudgetOmittedCount
            self.tokenBudgetHit = tokenBudgetHit
            self.worktreeScope = worktreeScope
        }

        private enum CodingKeys: String, CodingKey {
            case fileCount = "file_count"
            case content
            case unmappedPaths = "unmapped_paths"
            case pendingPaths = "pending_paths"
            case omittedCount = "codemaps_omitted"
            case omittedTotal = "omitted_total"
            case tokenBudgetOmittedCount = "token_budget_omitted"
            case tokenBudgetHit = "token_budget_hit"
            case worktreeScope = "worktree_scope"
        }
    }

    // MARK: - Selected Files Content (bulk read)

    // (Removed) SelectedFilesContentDTO — superseded by workspace_context `file_blocks`

    // MARK: - Prompt State (legacy)

    struct PromptStateReply: Codable, Equatable {
        let prompt: String
        let selectedPaths: [String]
        /// Optional line-range slices for selected files.
        /// Only includes paths with actual slices; full-file selections are represented only in `selectedPaths`.
        let fileSlices: [FileSliceDTO]?

        private enum CodingKeys: String, CodingKey {
            case prompt
            case selectedPaths = "selected_paths"
            case fileSlices = "file_slices"
        }
    }

    // MARK: - Selection (list and mutations)

    struct LineRangeDTO: Codable, Equatable {
        let startLine: Int
        let endLine: Int
        /// Optional description explaining what this slice contains and why it's relevant
        let description: String?

        init(startLine: Int, endLine: Int, description: String? = nil) {
            self.startLine = startLine
            self.endLine = endLine
            self.description = description
        }

        init(range: LineRange) {
            self.init(startLine: range.start, endLine: range.end, description: range.description)
        }

        private enum CodingKeys: String, CodingKey {
            case startLine = "start_line"
            case endLine = "end_line"
            case description
        }
    }

    struct FileSliceDTO: Codable, Equatable {
        let path: String
        let ranges: [LineRangeDTO]
        /// Absolute workspace/root path for markdown grouping. `path` remains the requested display path.
        let rootPath: String?
        /// File path relative to `rootPath`, used for markdown tree rendering.
        let pathWithinRoot: String?

        init(
            path: String,
            ranges: [LineRangeDTO],
            rootPath: String? = nil,
            pathWithinRoot: String? = nil
        ) {
            self.path = path
            self.ranges = ranges
            self.rootPath = rootPath
            self.pathWithinRoot = pathWithinRoot
        }

        private enum CodingKeys: String, CodingKey {
            case path
            case ranges
            case rootPath = "root_path"
            case pathWithinRoot = "path_within_root"
        }
    }

    struct SelectedFileInfo: Codable, Equatable {
        /// How a file would render under the user's copy preset (when different from auto view)
        struct CopyPresetProjection: Codable, Equatable {
            let tokens: Int
            let renderMode: String // "full" | "slice" | "codemap" | "hidden"
            let ranges: [LineRangeDTO]? // for slice
            let codemapOrigin: String? // if codemap: "selected_mode", etc.

            private enum CodingKeys: String, CodingKey {
                case tokens
                case renderMode = "render_mode"
                case ranges
                case codemapOrigin = "codemap_origin"
            }
        }

        let path: String
        let tokens: Int
        let renderMode: String
        let ranges: [LineRangeDTO]?
        let isAuto: Bool
        /// Why this file is rendered as a codemap: "auto", "manual", or "selected_mode". Nil for non-codemap files.
        let codemapOrigin: String?
        /// How this file would render under the user's copy preset (only set when it differs from auto view)
        let copyPreset: CopyPresetProjection?
        /// Absolute workspace/root path for markdown grouping. `path` remains the requested display path.
        let rootPath: String?
        /// File path relative to `rootPath`, used for markdown tree rendering.
        let pathWithinRoot: String?

        init(
            path: String,
            tokens: Int,
            renderMode: String,
            ranges: [LineRangeDTO]?,
            isAuto: Bool,
            codemapOrigin: String?,
            copyPreset: CopyPresetProjection?,
            rootPath: String? = nil,
            pathWithinRoot: String? = nil
        ) {
            self.path = path
            self.tokens = tokens
            self.renderMode = renderMode
            self.ranges = ranges
            self.isAuto = isAuto
            self.codemapOrigin = codemapOrigin
            self.copyPreset = copyPreset
            self.rootPath = rootPath
            self.pathWithinRoot = pathWithinRoot
        }

        private enum CodingKeys: String, CodingKey {
            case path
            case tokens
            case renderMode = "render_mode"
            case ranges
            case isAuto = "is_auto"
            case codemapOrigin = "codemap_origin"
            case copyPreset = "copy_preset"
            case rootPath = "root_path"
            case pathWithinRoot = "path_within_root"
        }
    }

    struct SelectionSummary: Codable, Equatable {
        let fullCount: Int
        let sliceCount: Int
        let codemapCount: Int
        let fullTokens: Int
        let sliceTokens: Int
        let codemapTokens: Int

        private enum CodingKeys: String, CodingKey {
            case fullCount = "full_count"
            case sliceCount = "slice_count"
            case codemapCount = "codemap_count"
            case fullTokens = "full_tokens"
            case sliceTokens = "slice_tokens"
            case codemapTokens = "codemap_tokens"
        }
    }

    struct SelectedFilesReply: Codable, Equatable {
        let files: [SelectedFileInfo]
        let totalTokens: Int
        let fileSlices: [FileSliceDTO]?
        let summary: SelectionSummary?
        /// The active codemap usage mode: "auto", "complete", "selected", or "none"
        var codeMapUsage: String? = nil

        // MARK: - User Preset State Indicators (for virtual contexts)

        /// User's copy preset codemap mode (so builder knows user's actual view)
        var userCopyCodeMapUsage: String? = nil
        /// User's chat preset codemap mode
        var userChatCodeMapUsage: String? = nil
        /// Token count under user's copy preset settings
        var userCopyTokens: Int? = nil
        /// Token count under user's chat preset settings
        var userChatTokens: Int? = nil
        /// What this reply uses (e.g. "auto" for virtual contexts, nil if live)
        var normalizedCodeMapUsage: String? = nil
        /// Summary of how selection would render under the effective copy preset (when it differs from auto)
        var copyPresetProjection: CopyPresetProjectionSummaryDTO? = nil
        /// Content tokens (full + slice) under user's copy preset settings
        var userCopyContentTokens: Int? = nil
        /// Codemap tokens under user's copy preset settings (0 when codemaps disabled)
        var userCopyCodemapTokens: Int? = nil

        private enum CodingKeys: String, CodingKey {
            case files
            case totalTokens = "total_tokens"
            case fileSlices = "file_slices"
            case summary
            case codeMapUsage = "code_map_usage"
            case userCopyCodeMapUsage = "user_copy_codemap_usage"
            case userChatCodeMapUsage = "user_chat_codemap_usage"
            case userCopyTokens = "user_copy_tokens"
            case userChatTokens = "user_chat_tokens"
            case normalizedCodeMapUsage = "normalized_codemap_usage"
            case copyPresetProjection = "copy_preset_projection"
            case userCopyContentTokens = "user_copy_content_tokens"
            case userCopyCodemapTokens = "user_copy_codemap_tokens"
        }
    }

    struct SelectionReply: Codable, Equatable {
        let files: [SelectedFileInfo]?
        let totalTokens: Int?
        let status: String
        let invalidPaths: [String]?
        /// When `manage_selection` action=`list` and `include_content=true`
        let blocks: [String]?
        /// Compact code-map summary for the current selection (no large content)
        let codeStructure: SelectedCodeStructureDTO?
        let fileSlices: [FileSliceDTO]?
        let codemapAutoEnabled: Bool?
        let summary: SelectionSummary?
        /// The active codemap usage mode: "auto", "complete", "selected", or "none"
        let codeMapUsage: String?

        // MARK: - User Preset State Indicators (for virtual contexts)

        /// User's copy preset codemap mode (so builder knows user's actual view)
        let userCopyCodeMapUsage: String?
        /// User's chat preset codemap mode
        let userChatCodeMapUsage: String?
        /// Token count under user's copy preset settings
        let userCopyTokens: Int?
        /// Token count under user's chat preset settings
        let userChatTokens: Int?
        /// What this reply uses (e.g. "auto" for virtual contexts, nil if live)
        let normalizedCodeMapUsage: String?
        /// Workspace token breakdown (total includes prompt, file tree, meta, git, etc.)
        let tokenStats: TokenStats?
        /// Cache freshness and pending refresh state for token fields.
        let tokenAccounting: TokenAccountingDTO?
        /// Summary of how selection would render under the effective copy preset (when it differs from auto)
        let copyPresetProjection: CopyPresetProjectionSummaryDTO?

        /// Explicit initializer with tokenStats defaulting to nil for source compatibility
        init(
            files: [SelectedFileInfo]?,
            totalTokens: Int?,
            status: String,
            invalidPaths: [String]? = nil,
            blocks: [String]? = nil,
            codeStructure: SelectedCodeStructureDTO? = nil,
            fileSlices: [FileSliceDTO]? = nil,
            codemapAutoEnabled: Bool? = nil,
            summary: SelectionSummary? = nil,
            codeMapUsage: String? = nil,
            userCopyCodeMapUsage: String? = nil,
            userChatCodeMapUsage: String? = nil,
            userCopyTokens: Int? = nil,
            userChatTokens: Int? = nil,
            normalizedCodeMapUsage: String? = nil,
            tokenStats: TokenStats? = nil,
            tokenAccounting: TokenAccountingDTO? = nil,
            copyPresetProjection: CopyPresetProjectionSummaryDTO? = nil
        ) {
            self.files = files
            self.totalTokens = totalTokens
            self.status = status
            self.invalidPaths = invalidPaths
            self.blocks = blocks
            self.codeStructure = codeStructure
            self.fileSlices = fileSlices
            self.codemapAutoEnabled = codemapAutoEnabled
            self.summary = summary
            self.codeMapUsage = codeMapUsage
            self.userCopyCodeMapUsage = userCopyCodeMapUsage
            self.userChatCodeMapUsage = userChatCodeMapUsage
            self.userCopyTokens = userCopyTokens
            self.userChatTokens = userChatTokens
            self.normalizedCodeMapUsage = normalizedCodeMapUsage
            self.tokenStats = tokenStats
            self.tokenAccounting = tokenAccounting
            self.copyPresetProjection = copyPresetProjection
        }

        private enum CodingKeys: String, CodingKey {
            case files
            case totalTokens = "total_tokens"
            case status
            case invalidPaths = "invalid_paths"
            case blocks
            case codeStructure = "code_structure"
            case fileSlices = "file_slices"
            case codemapAutoEnabled = "codemap_auto_enabled"
            case summary
            case codeMapUsage = "code_map_usage"
            case userCopyCodeMapUsage = "user_copy_codemap_usage"
            case userChatCodeMapUsage = "user_chat_codemap_usage"
            case userCopyTokens = "user_copy_tokens"
            case userChatTokens = "user_chat_tokens"
            case normalizedCodeMapUsage = "normalized_codemap_usage"
            case tokenStats = "token_stats"
            case tokenAccounting = "token_accounting"
            case copyPresetProjection = "copy_preset_projection"
        }
    }

    // MARK: - Read File

    /// Reply structure for read_file tool, carrying slice metadata
    struct ReadFileReply: Codable, Equatable {
        let content: String
        let totalLines: Int
        let firstLine: Int
        let lastLine: Int
        let message: String?
        let displayPath: String?
        let worktreeScope: WorktreeScopeDTO?
        let errorMessage: String?
        let errorCode: String?
        let retryable: Bool?
        let retryAfterMilliseconds: Int?

        init(
            content: String,
            totalLines: Int,
            firstLine: Int,
            lastLine: Int,
            message: String? = nil,
            displayPath: String? = nil,
            worktreeScope: WorktreeScopeDTO? = nil,
            errorMessage: String? = nil,
            errorCode: String? = nil,
            retryable: Bool? = nil,
            retryAfterMilliseconds: Int? = nil
        ) {
            self.content = content
            self.totalLines = totalLines
            self.firstLine = firstLine
            self.lastLine = lastLine
            self.message = message
            self.displayPath = displayPath
            self.worktreeScope = worktreeScope
            self.errorMessage = errorMessage
            self.errorCode = errorCode
            self.retryable = retryable
            self.retryAfterMilliseconds = retryAfterMilliseconds
        }

        private enum CodingKeys: String, CodingKey {
            case content
            case totalLines = "total_lines"
            case firstLine = "first_line"
            case lastLine = "last_line"
            case message
            case displayPath = "display_path"
            case worktreeScope = "worktree_scope"
            case errorMessage = "error"
            case errorCode = "error_code"
            case retryable
            case retryAfterMilliseconds = "retry_after_ms"
        }
    }
}

extension ToolResultDTOs.SelectionReply {
    /// Post-filter a SelectionReply for "codemaps" view.
    func filtered(view: String) -> ToolResultDTOs.SelectionReply {
        guard view == "codemaps", let files else { return self }

        let filteredFiles = files.filter { $0.renderMode == "codemap" }
        let filteredPaths = Set(filteredFiles.map(\.path))
        let filteredSlices = fileSlices?.filter { filteredPaths.contains($0.path) }
        let totalTokens = filteredFiles.reduce(0) { $0 + $1.tokens }

        // Recompute a minimal summary for the filtered view to avoid confusing totals
        let summary = ToolResultDTOs.SelectionSummary(
            fullCount: 0,
            sliceCount: 0,
            codemapCount: filteredFiles.count,
            fullTokens: 0,
            sliceTokens: 0,
            codemapTokens: totalTokens
        )

        return ToolResultDTOs.SelectionReply(
            files: filteredFiles,
            totalTokens: totalTokens,
            status: status,
            invalidPaths: invalidPaths,
            // No content blocks for codemaps view
            blocks: nil,
            codeStructure: codeStructure,
            fileSlices: filteredSlices,
            codemapAutoEnabled: codemapAutoEnabled,
            summary: summary,
            codeMapUsage: codeMapUsage,
            // Preserve user preset state indicators
            userCopyCodeMapUsage: userCopyCodeMapUsage,
            userChatCodeMapUsage: userChatCodeMapUsage,
            userCopyTokens: userCopyTokens,
            userChatTokens: userChatTokens,
            normalizedCodeMapUsage: normalizedCodeMapUsage,
            // Preserve workspace token stats (total breakdown stays the same even for filtered view)
            tokenStats: tokenStats,
            tokenAccounting: tokenAccounting,
            copyPresetProjection: copyPresetProjection
        )
    }
}

extension ToolResultDTOs.SelectedFileInfo.CopyPresetProjection {
    static func copyProjection(renderMode: String, usage: CodeMapUsage, codemapTokens: Int) -> Self? {
        if renderMode == "codemap" {
            return usage == .none || usage == .selected ? .init(tokens: 0, renderMode: "hidden", ranges: nil, codemapOrigin: nil) : nil
        }
        guard codemapTokens > 0, usage == .selected || usage == .complete else { return nil }
        return .init(tokens: codemapTokens, renderMode: "codemap", ranges: nil, codemapOrigin: usage == .selected ? "selected_mode" : "complete_mode")
    }
}

extension ToolResultDTOs.SelectedFilesReply {
    static func accounted(files: [ToolResultDTOs.SelectedFileInfo], slices: [ToolResultDTOs.FileSliceDTO], usage: CodeMapUsage, copyUsage: CodeMapUsage?) -> Self {
        var full = (count: 0, tokens: 0), sliced = full, maps = full
        var copyContent = 0, copyMaps = 0
        for file in files {
            switch file.renderMode {
            case "codemap": maps.count += 1
                maps.tokens += file.tokens
            case "slice": sliced.count += 1
                sliced.tokens += file.tokens
            default: full.count += 1
                full.tokens += file.tokens
            }
            let tokens = file.copyPreset?.tokens ?? file.tokens
            switch file.copyPreset?.renderMode ?? file.renderMode {
            case "codemap": copyMaps += tokens
            case "hidden": break
            default: copyContent += tokens
            }
        }
        let summary = ToolResultDTOs.SelectionSummary(fullCount: full.count, sliceCount: sliced.count, codemapCount: maps.count, fullTokens: full.tokens, sliceTokens: sliced.tokens, codemapTokens: maps.tokens)
        var reply = Self(files: files, totalTokens: full.tokens + sliced.tokens + maps.tokens, fileSlices: slices.isEmpty ? nil : slices, summary: summary, codeMapUsage: usage.rawValue)
        if let copyUsage {
            reply.userCopyCodeMapUsage = copyUsage.rawValue
            reply.userCopyTokens = copyContent + copyMaps
            reply.userCopyContentTokens = copyContent
            reply.userCopyCodemapTokens = copyMaps
        }
        return reply
    }

    mutating func projectCopyPreset(includeFiles: Bool, usage: CodeMapUsage) {
        let projected = includeFiles ? userCopyTokens ?? totalTokens : usage == .none ? 0 : summary?.codemapTokens ?? 0
        copyPresetProjection = .init(codeMapUsage: usage.rawValue, includesFiles: includeFiles, totalTokens: projected)
    }
}
