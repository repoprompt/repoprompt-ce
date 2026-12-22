import Foundation
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

/// Namespace for MCP Tool result DTOs.
/// Using a namespace avoids name collisions with existing private structs
/// in MCPServerViewModel during the migration phase.
package enum ToolResultDTOs {
    // MARK: - Worktree Scope

    package struct WorktreeScopeDTO: Codable, Equatable {
        package struct RootMappingDTO: Codable, Equatable {
            package let logicalRootName: String
            package let logicalRootPath: String
            package let effectiveRootName: String
            package let effectiveRootPath: String
            package let worktreeID: String
            package let worktreeName: String?
            package let branch: String?
            package let label: String?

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

            package init(
                logicalRootName: String,
                logicalRootPath: String,
                effectiveRootName: String,
                effectiveRootPath: String,
                worktreeID: String,
                worktreeName: String?,
                branch: String?,
                label: String?
            ) {
                self.logicalRootName = logicalRootName
                self.logicalRootPath = logicalRootPath
                self.effectiveRootName = effectiveRootName
                self.effectiveRootPath = effectiveRootPath
                self.worktreeID = worktreeID
                self.worktreeName = worktreeName
                self.branch = branch
                self.label = label
            }
        }

        package let kind: String
        package let displayIdentity: String
        package let effectiveIdentity: String
        package let rootMappings: [RootMappingDTO]

        package static func sessionBound(from projection: WorkspaceRootBindingProjection?) -> WorktreeScopeDTO? {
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

        package init(
            kind: String,
            displayIdentity: String,
            effectiveIdentity: String,
            rootMappings: [RootMappingDTO]
        ) {
            self.kind = kind
            self.displayIdentity = displayIdentity
            self.effectiveIdentity = effectiveIdentity
            self.rootMappings = rootMappings
        }
    }

    // MARK: - Search

    package struct PerFileCount: Codable, Equatable {
        package let path: String
        package let count: Int

        package init(
            path: String,
            count: Int
        ) {
            self.path = path
            self.count = count
        }
    }

    package struct SearchResultDTO: Codable, Equatable {
        package struct ContentMatchGroup: Codable, Equatable {
            package struct ContextLine: Codable, Equatable, Hashable {
                package let lineNumber: Int
                package let lineText: String

                private enum CodingKeys: String, CodingKey {
                    case lineNumber = "line_number"
                    case lineText = "line_text"
                }

                package init(
                    lineNumber: Int,
                    lineText: String
                ) {
                    self.lineNumber = lineNumber
                    self.lineText = lineText
                }
            }

            package struct Line: Codable, Equatable {
                package let lineNumber: Int
                package let lineText: String
                package let contextBefore: [ContextLine]?
                package let contextAfter: [ContextLine]?

                private enum CodingKeys: String, CodingKey {
                    case lineNumber = "line_number"
                    case lineText = "line_text"
                    case contextBefore = "context_before"
                    case contextAfter = "context_after"
                }

                package init(
                    lineNumber: Int,
                    lineText: String,
                    contextBefore: [ContextLine]?,
                    contextAfter: [ContextLine]?
                ) {
                    self.lineNumber = lineNumber
                    self.lineText = lineText
                    self.contextBefore = contextBefore
                    self.contextAfter = contextAfter
                }
            }

            package let path: String
            package let lines: [Line]

            private enum CodingKeys: String, CodingKey {
                case path
                case lines
            }

            package init(
                path: String,
                lines: [Line]
            ) {
                self.path = path
                self.lines = lines
            }
        }

        package let totalMatches: Int
        package let totalFiles: Int
        package let matchedFiles: Int?
        package let searchedFiles: Int?
        package let contentMatches: Int
        package let pathMatches: Int
        package let limitHit: Bool
        package let perFileCounts: [PerFileCount]
        package let pathMatchLines: [String]
        package let contentMatchGroups: [ContentMatchGroup]

        // NEW (optional, default nil) — indicates size-based trimming
        package let sizeLimitHit: Bool?
        package let omittedTotal: Int?
        package let omittedContentMatches: Int?
        package let omittedPathMatches: Int?
        package let errorMessage: String?
        package let errorCode: String?
        package let retryable: Bool?
        package let retryAfterMilliseconds: Int?
        package let suggestion: String?
        package let warning: String?
        package let perFileTotals: [PerFileCount]?
        package let worktreeScope: WorktreeScopeDTO?

        /// Custom initializer to keep existing call sites source-compatible while allowing optional size-cap fields.
        package init(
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

    package struct FileTreeDTO: Codable, Equatable {
        package let rootsCount: Int
        package let usesLegend: Bool
        package let tree: String
        package let note: String?
        package let wasTruncated: Bool?
        package let worktreeScope: WorktreeScopeDTO?
        package let errorMessage: String?
        package let errorCode: String?
        package let retryable: Bool?
        package let retryAfterMilliseconds: Int?

        package init(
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

    package struct CodeStructureReplyDTO: Codable, Equatable {
        package enum Status: String, Codable {
            case ok
            case partial
            case pending
            case unavailable
        }

        package enum SeedState: String, Codable {
            case covered
            case pending
            case notIndexed = "not_indexed"
            case excluded
        }

        package enum IndexState: String, Codable {
            case complete
            /// Enumeration finished, but some files could not be indexed; see `excluded`.
            case incomplete
            case indexing
            case stopped
        }

        package enum UnresolvedReason: String, Codable {
            case notIndexedYet = "not_indexed_yet"
            case missing
            case tooCommon = "too_common"
        }

        package struct FileDTO: Codable, Equatable {
            package let path: String
            package let role: String
            package let depth: Int
            package let reachedBy: [String]
            package let content: String
            package let tokens: Int

            private enum CodingKeys: String, CodingKey {
                case path, role, depth, content, tokens
                case reachedBy = "reached_by"
            }

            package init(
                path: String,
                role: String,
                depth: Int,
                reachedBy: [String],
                content: String,
                tokens: Int
            ) {
                self.path = path
                self.role = role
                self.depth = depth
                self.reachedBy = reachedBy
                self.content = content
                self.tokens = tokens
            }
        }

        package struct ExcludedFilesDTO: Codable, Equatable {
            package let reason: String
            package let count: Int

            package init(reason: String, count: Int) {
                self.reason = reason
                self.count = count
            }
        }

        package struct IndexDTO: Codable, Equatable {
            package let state: IndexState
            package let indexed: UInt64
            package let total: UInt64
            package var reason: String?
            /// The specific fault behind `reason`, when indexing stopped after retries.
            package var cause: String?
            /// When a stopped root is next tried automatically.
            package var nextRetryMilliseconds: Int?
            package var attempted: Int?
            package var limit: Int?
            package var excluded: [ExcludedFilesDTO]?

            private enum CodingKeys: String, CodingKey {
                case state, indexed, total, reason, cause, attempted, limit, excluded
                case nextRetryMilliseconds = "next_retry_ms"
            }

            package init(
                state: IndexState,
                indexed: UInt64,
                total: UInt64,
                reason: String? = nil,
                cause: String? = nil,
                nextRetryMilliseconds: Int? = nil,
                attempted: Int? = nil,
                limit: Int? = nil,
                excluded: [ExcludedFilesDTO]? = nil
            ) {
                self.excluded = excluded
                self.state = state
                self.indexed = indexed
                self.total = total
                self.reason = reason
                self.cause = cause
                self.nextRetryMilliseconds = nextRetryMilliseconds
                self.attempted = attempted
                self.limit = limit
            }
        }

        package struct SeedDTO: Codable, Equatable {
            package let path: String
            package let state: SeedState

            package init(
                path: String,
                state: SeedState
            ) {
                self.path = path
                self.state = state
            }
        }

        package struct NodeDTO: Codable, Equatable {
            package let path: String
            package let depth: Int
            package let seed: Bool?
            package let reachedBy: [String]

            private enum CodingKeys: String, CodingKey {
                case path, depth, seed
                case reachedBy = "reached_by"
            }

            package init(
                path: String,
                depth: Int,
                seed: Bool?,
                reachedBy: [String]
            ) {
                self.path = path
                self.depth = depth
                self.seed = seed
                self.reachedBy = reachedBy
            }
        }

        package struct EdgeDTO: Codable, Equatable {
            package let from: String
            package let to: String
            package let symbols: [String]
            package let ambiguous: Bool?

            package init(
                from: String,
                to: String,
                symbols: [String],
                ambiguous: Bool?
            ) {
                self.from = from
                self.to = to
                self.symbols = symbols
                self.ambiguous = ambiguous
            }
        }

        package struct UnresolvedDTO: Codable, Equatable {
            package let from: String
            package let name: String
            package let reason: UnresolvedReason

            package init(
                from: String,
                name: String,
                reason: UnresolvedReason
            ) {
                self.from = from
                self.name = name
                self.reason = reason
            }
        }

        package struct TruncatedDTO: Codable, Equatable {
            package let reason: String
            package let droppedNodes: Int

            private enum CodingKeys: String, CodingKey {
                case reason
                case droppedNodes = "dropped_nodes"
            }

            package init(
                reason: String,
                droppedNodes: Int
            ) {
                self.reason = reason
                self.droppedNodes = droppedNodes
            }
        }

        package struct IssueDTO: Codable, Equatable {
            package let code: String
            package let phase: String
            package let path: String?
            package let retryable: Bool
            package let retryAfterMilliseconds: Int?
            package let attempted: Int?
            package let limit: Int?
            package let message: String

            private enum CodingKeys: String, CodingKey {
                case code, phase, path, retryable, attempted, limit, message
                case retryAfterMilliseconds = "retry_after_ms"
            }

            package init(
                code: String,
                phase: String,
                path: String?,
                retryable: Bool,
                retryAfterMilliseconds: Int?,
                attempted: Int?,
                limit: Int?,
                message: String
            ) {
                self.code = code
                self.phase = phase
                self.path = path
                self.retryable = retryable
                self.retryAfterMilliseconds = retryAfterMilliseconds
                self.attempted = attempted
                self.limit = limit
                self.message = message
            }
        }

        package struct RootDTO: Codable, Equatable {
            package let root: String
            package let status: Status
            package let index: IndexDTO
            package let updatesPending: Bool?
            package let seeds: [SeedDTO]
            package let nodes: [NodeDTO]
            package let edges: [EdgeDTO]
            package let unresolved: [UnresolvedDTO]
            package let truncated: TruncatedDTO?
            package let issues: [IssueDTO]

            private enum CodingKeys: String, CodingKey {
                case root, status, index, seeds, nodes, edges, unresolved, truncated, issues
                case updatesPending = "updates_pending"
            }

            package init(
                root: String,
                status: Status,
                index: IndexDTO,
                updatesPending: Bool?,
                seeds: [SeedDTO],
                nodes: [NodeDTO],
                edges: [EdgeDTO],
                unresolved: [UnresolvedDTO],
                truncated: TruncatedDTO?,
                issues: [IssueDTO]
            ) {
                self.root = root
                self.status = status
                self.index = index
                self.updatesPending = updatesPending
                self.seeds = seeds
                self.nodes = nodes
                self.edges = edges
                self.unresolved = unresolved
                self.truncated = truncated
                self.issues = issues
            }
        }

        package struct SummaryDTO: Codable, Equatable {
            package let seeds: Int
            package let nodes: Int
            package let edges: Int
            package let files: Int
            package let tokens: Int

            package init(
                seeds: Int,
                nodes: Int,
                edges: Int,
                files: Int,
                tokens: Int
            ) {
                self.seeds = seeds
                self.nodes = nodes
                self.edges = edges
                self.files = files
                self.tokens = tokens
            }
        }

        package struct RetryDTO: Codable, Equatable {
            package let retryable: Bool
            package let retryAfterMilliseconds: Int?

            private enum CodingKeys: String, CodingKey {
                case retryable
                case retryAfterMilliseconds = "retry_after_ms"
            }

            package init(
                retryable: Bool,
                retryAfterMilliseconds: Int?
            ) {
                self.retryable = retryable
                self.retryAfterMilliseconds = retryAfterMilliseconds
            }
        }

        /// Answer to `retry_indexing` for one requested root.
        package struct IndexRetryDTO: Codable, Equatable {
            package let root: String
            package let outcome: String
            package let retryAfterMilliseconds: Int?

            private enum CodingKeys: String, CodingKey {
                case root, outcome
                case retryAfterMilliseconds = "retry_after_ms"
            }

            package init(root: String, outcome: String, retryAfterMilliseconds: Int?) {
                self.root = root
                self.outcome = outcome
                self.retryAfterMilliseconds = retryAfterMilliseconds
            }
        }

        package let status: Status
        package let size: WorkspaceCodemapGraphOutputSize
        package let roots: [RootDTO]
        package let files: [FileDTO]
        package let summary: SummaryDTO
        package let issues: [IssueDTO]
        package let retry: RetryDTO?
        /// Present only when the request asked for `retry_indexing`.
        package var indexRetries: [IndexRetryDTO]?
        package let worktreeScope: WorktreeScopeDTO?

        package init(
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
            case indexRetries = "index_retries"
            case worktreeScope = "worktree_scope"
        }
    }

    package struct SelectedCodeStructureDTO: Codable, Equatable {
        package let fileCount: Int
        package let content: String
        /// Paths (display-form) that are selected but have **no codemap** available
        package let unmappedPaths: [String]?
        /// Paths still awaiting a codemap after repair scheduling
        package let pendingPaths: [String]?
        /// Number of additional files with codemaps omitted due to `max_results` cap
        package let omittedCount: Int?
        /// Total number of codemaps omitted due to all limits
        package let omittedTotal: Int?
        /// Number of codemaps omitted due to the response token budget
        package let tokenBudgetOmittedCount: Int?
        /// Indicates the response token budget prevented more codemaps from being emitted
        package let tokenBudgetHit: Bool?
        package let worktreeScope: WorktreeScopeDTO?

        package init(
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

    package struct PromptStateReply: Codable, Equatable {
        package let prompt: String
        package let selectedPaths: [String]
        /// Optional line-range slices for selected files.
        /// Only includes paths with actual slices; full-file selections are represented only in `selectedPaths`.
        package let fileSlices: [FileSliceDTO]?

        private enum CodingKeys: String, CodingKey {
            case prompt
            case selectedPaths = "selected_paths"
            case fileSlices = "file_slices"
        }

        package init(
            prompt: String,
            selectedPaths: [String],
            fileSlices: [FileSliceDTO]?
        ) {
            self.prompt = prompt
            self.selectedPaths = selectedPaths
            self.fileSlices = fileSlices
        }
    }

    // MARK: - Selection (list and mutations)

    package struct LineRangeDTO: Codable, Equatable {
        package let startLine: Int
        package let endLine: Int
        /// Optional description explaining what this slice contains and why it's relevant
        package let description: String?

        package init(startLine: Int, endLine: Int, description: String? = nil) {
            self.startLine = startLine
            self.endLine = endLine
            self.description = description
        }

        package init(range: LineRange) {
            self.init(startLine: range.start, endLine: range.end, description: range.description)
        }

        private enum CodingKeys: String, CodingKey {
            case startLine = "start_line"
            case endLine = "end_line"
            case description
        }
    }

    package struct FileSliceDTO: Codable, Equatable {
        package let path: String
        package let ranges: [LineRangeDTO]
        /// Absolute workspace/root path for markdown grouping. `path` remains the requested display path.
        package let rootPath: String?
        /// File path relative to `rootPath`, used for markdown tree rendering.
        package let pathWithinRoot: String?

        package init(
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

    package struct SelectedFileInfo: Codable, Equatable {
        /// How a file would render under the user's copy preset (when different from auto view)
        package struct CopyPresetProjection: Codable, Equatable {
            package let tokens: Int
            package let renderMode: String // "full" | "slice" | "codemap" | "hidden"
            package let ranges: [LineRangeDTO]? // for slice
            package let codemapOrigin: String? // if codemap: "selected_mode", etc.

            private enum CodingKeys: String, CodingKey {
                case tokens
                case renderMode = "render_mode"
                case ranges
                case codemapOrigin = "codemap_origin"
            }

            package init(
                tokens: Int,
                renderMode: String,
                ranges: [LineRangeDTO]?,
                codemapOrigin: String?
            ) {
                self.tokens = tokens
                self.renderMode = renderMode
                self.ranges = ranges
                self.codemapOrigin = codemapOrigin
            }
        }

        package let path: String
        package let tokens: Int
        package let renderMode: String
        package let ranges: [LineRangeDTO]?
        package let isAuto: Bool
        /// Why this file is rendered as a codemap: "auto", "manual", or "selected_mode". Nil for non-codemap files.
        package let codemapOrigin: String?
        /// How this file would render under the user's copy preset (only set when it differs from auto view)
        package let copyPreset: CopyPresetProjection?
        /// Absolute workspace/root path for markdown grouping. `path` remains the requested display path.
        package let rootPath: String?
        /// File path relative to `rootPath`, used for markdown tree rendering.
        package let pathWithinRoot: String?

        package init(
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

    package struct SelectionSummary: Codable, Equatable {
        package let fullCount: Int
        package let sliceCount: Int
        package let codemapCount: Int
        package let fullTokens: Int
        package let sliceTokens: Int
        package let codemapTokens: Int

        private enum CodingKeys: String, CodingKey {
            case fullCount = "full_count"
            case sliceCount = "slice_count"
            case codemapCount = "codemap_count"
            case fullTokens = "full_tokens"
            case sliceTokens = "slice_tokens"
            case codemapTokens = "codemap_tokens"
        }

        package init(
            fullCount: Int,
            sliceCount: Int,
            codemapCount: Int,
            fullTokens: Int,
            sliceTokens: Int,
            codemapTokens: Int
        ) {
            self.fullCount = fullCount
            self.sliceCount = sliceCount
            self.codemapCount = codemapCount
            self.fullTokens = fullTokens
            self.sliceTokens = sliceTokens
            self.codemapTokens = codemapTokens
        }
    }

    package struct SelectedFilesReply: Codable, Equatable {
        package let files: [SelectedFileInfo]
        package let totalTokens: Int
        package let fileSlices: [FileSliceDTO]?
        package let summary: SelectionSummary?
        /// The active codemap usage mode: "auto", "complete", "selected", or "none"
        package var codeMapUsage: String? = nil

        // MARK: - User Preset State Indicators (for virtual contexts)

        /// User's copy preset codemap mode (so builder knows user's actual view)
        package var userCopyCodeMapUsage: String? = nil
        /// User's chat preset codemap mode
        package var userChatCodeMapUsage: String? = nil
        /// Token count under user's copy preset settings
        package var userCopyTokens: Int? = nil
        /// Token count under user's chat preset settings
        package var userChatTokens: Int? = nil
        /// What this reply uses (e.g. "auto" for virtual contexts, nil if live)
        package var normalizedCodeMapUsage: String? = nil
        /// Summary of how selection would render under the effective copy preset (when it differs from auto)
        package var copyPresetProjection: CopyPresetProjectionSummaryDTO? = nil
        /// Content tokens (full + slice) under user's copy preset settings
        package var userCopyContentTokens: Int? = nil
        /// Codemap tokens under user's copy preset settings (0 when codemaps disabled)
        package var userCopyCodemapTokens: Int? = nil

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

        package init(
            files: [SelectedFileInfo],
            totalTokens: Int,
            fileSlices: [FileSliceDTO]?,
            summary: SelectionSummary?,
            codeMapUsage: String? = nil,
            userCopyCodeMapUsage: String? = nil,
            userChatCodeMapUsage: String? = nil,
            userCopyTokens: Int? = nil,
            userChatTokens: Int? = nil,
            normalizedCodeMapUsage: String? = nil,
            copyPresetProjection: CopyPresetProjectionSummaryDTO? = nil,
            userCopyContentTokens: Int? = nil,
            userCopyCodemapTokens: Int? = nil
        ) {
            self.files = files
            self.totalTokens = totalTokens
            self.fileSlices = fileSlices
            self.summary = summary
            self.codeMapUsage = codeMapUsage
            self.userCopyCodeMapUsage = userCopyCodeMapUsage
            self.userChatCodeMapUsage = userChatCodeMapUsage
            self.userCopyTokens = userCopyTokens
            self.userChatTokens = userChatTokens
            self.normalizedCodeMapUsage = normalizedCodeMapUsage
            self.copyPresetProjection = copyPresetProjection
            self.userCopyContentTokens = userCopyContentTokens
            self.userCopyCodemapTokens = userCopyCodemapTokens
        }
    }

    package struct SelectionReply: Codable, Equatable {
        package let files: [SelectedFileInfo]?
        package let totalTokens: Int?
        package let status: String
        package let invalidPaths: [String]?
        /// When `manage_selection` action=`list` and `include_content=true`
        package let blocks: [String]?
        /// Compact code-map summary for the current selection (no large content)
        package let codeStructure: SelectedCodeStructureDTO?
        package let fileSlices: [FileSliceDTO]?
        package let codemapAutoEnabled: Bool?
        package let summary: SelectionSummary?
        /// The active codemap usage mode: "auto", "complete", "selected", or "none"
        package let codeMapUsage: String?

        // MARK: - User Preset State Indicators (for virtual contexts)

        /// User's copy preset codemap mode (so builder knows user's actual view)
        package let userCopyCodeMapUsage: String?
        /// User's chat preset codemap mode
        package let userChatCodeMapUsage: String?
        /// Token count under user's copy preset settings
        package let userCopyTokens: Int?
        /// Token count under user's chat preset settings
        package let userChatTokens: Int?
        /// What this reply uses (e.g. "auto" for virtual contexts, nil if live)
        package let normalizedCodeMapUsage: String?
        /// Workspace token breakdown (total includes prompt, file tree, meta, git, etc.)
        package let tokenStats: TokenStats?
        /// Cache freshness and pending refresh state for token fields.
        package let tokenAccounting: TokenAccountingDTO?
        /// Summary of how selection would render under the effective copy preset (when it differs from auto)
        package let copyPresetProjection: CopyPresetProjectionSummaryDTO?

        /// Explicit initializer with tokenStats defaulting to nil for source compatibility
        package init(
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
    package struct ReadFileReply: Codable, Equatable {
        package let content: String
        package let totalLines: Int
        package let firstLine: Int
        package let lastLine: Int
        package let message: String?
        package let displayPath: String?
        package let worktreeScope: WorktreeScopeDTO?
        package let errorMessage: String?
        package let errorCode: String?
        package let retryable: Bool?
        package let retryAfterMilliseconds: Int?

        package init(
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

package extension ToolResultDTOs.SelectionReply {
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

package extension ToolResultDTOs.SelectedFileInfo.CopyPresetProjection {
    static func copyProjection(renderMode: String, usage: CodeMapUsage, codemapTokens: Int) -> Self? {
        if renderMode == "codemap" {
            return usage == .none || usage == .selected ? .init(tokens: 0, renderMode: "hidden", ranges: nil, codemapOrigin: nil) : nil
        }
        guard codemapTokens > 0, usage == .selected || usage == .complete else { return nil }
        return .init(tokens: codemapTokens, renderMode: "codemap", ranges: nil, codemapOrigin: usage == .selected ? "selected_mode" : "complete_mode")
    }
}

package extension ToolResultDTOs.SelectedFilesReply {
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
