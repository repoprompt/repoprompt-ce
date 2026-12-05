import Foundation
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

extension ToolResultDTOs {
    // MARK: - Worktree Management Tool

    struct ManageWorktreeReplyDTO: Codable, Equatable {
        let op: String
        let repository: RepositoryDTO?
        let repositories: [RepositoryDTO]?
        let worktree: WorktreeDTO?
        let worktrees: [WorktreeDTO]?
        /// `list` only: usable (non-prunable) worktrees before paging.
        let totalCount: Int?
        /// `list` only: `true` when worktrees after this page remain; omitted otherwise.
        let truncated: Bool?
        /// `list` only: offset of the next page when `truncated` is true.
        let nextOffset: Int?
        let createdWorktree: WorktreeDTO?
        let binding: BindingDTO?
        let bindings: [BindingDTO]?
        let previousBinding: BindingDTO?
        /// Present when a session changed its own execution worktree from its live turn: the binding
        /// applies after that turn completes and the session then continues automatically.
        let pendingApplication: PendingApplicationDTO?
        let graph: GraphDTO?
        let merge: MergeDTO?
        let warning: String?
        let error: String?

        init(
            op: String,
            repository: RepositoryDTO? = nil,
            repositories: [RepositoryDTO]? = nil,
            worktree: WorktreeDTO? = nil,
            worktrees: [WorktreeDTO]? = nil,
            totalCount: Int? = nil,
            truncated: Bool? = nil,
            nextOffset: Int? = nil,
            createdWorktree: WorktreeDTO? = nil,
            binding: BindingDTO? = nil,
            bindings: [BindingDTO]? = nil,
            previousBinding: BindingDTO? = nil,
            pendingApplication: PendingApplicationDTO? = nil,
            graph: GraphDTO? = nil,
            merge: MergeDTO? = nil,
            warning: String? = nil,
            error: String? = nil
        ) {
            self.op = op
            self.repository = repository
            self.repositories = repositories
            self.worktree = worktree
            self.worktrees = worktrees
            self.totalCount = totalCount
            self.truncated = truncated
            self.nextOffset = nextOffset
            self.createdWorktree = createdWorktree
            self.binding = binding
            self.bindings = bindings
            self.previousBinding = previousBinding
            self.pendingApplication = pendingApplication
            self.graph = graph
            self.merge = merge
            self.warning = warning
            self.error = error
        }

        private enum CodingKeys: String, CodingKey {
            case op, repository, repositories, worktree, worktrees, truncated, binding, bindings, graph, merge, warning, error
            case totalCount = "total_count"
            case nextOffset = "next_offset"
            case createdWorktree = "created_worktree"
            case previousBinding = "previous_binding"
            case pendingApplication = "pending_application"
        }

        struct PendingApplicationDTO: Codable, Equatable {
            /// `scheduled`: recorded, nothing about execution has changed yet.
            let state: String
            /// `current_turn_completes`: the boundary at which the binding is applied.
            let appliesAfter: String
            /// `automatic`: the session starts its own continuation turn in the new location.
            let continuation: String
            let relocationID: String
            let detail: String

            private enum CodingKeys: String, CodingKey {
                case state, continuation, detail
                case appliesAfter = "applies_after"
                case relocationID = "relocation_id"
            }
        }

        struct RepositoryDTO: Codable, Equatable {
            let repositoryID: String?
            let repoKey: String
            let displayName: String
            let rootPath: String
            let commonGitDir: String?
            let mainWorktreeRoot: String?

            private enum CodingKeys: String, CodingKey {
                case repositoryID = "repository_id"
                case repoKey = "repo_key"
                case displayName = "display_name"
                case rootPath = "root_path"
                case commonGitDir = "common_git_dir"
                case mainWorktreeRoot = "main_worktree_root"
            }
        }

        struct WorktreeDTO: Codable, Equatable {
            let worktreeID: String
            let specifier: String
            let path: String
            let gitDir: String?
            let name: String?
            let branch: String?
            let head: String?
            let isMain: Bool
            let isCurrent: Bool
            let isDetached: Bool
            let isLocked: Bool
            let lockReason: String?
            let isPrunable: Bool
            let prunableReason: String?
            let visual: VisualIdentityDTO?
            let status: StatusDTO?

            private enum CodingKeys: String, CodingKey {
                case worktreeID = "worktree_id"
                case specifier, path
                case gitDir = "git_dir"
                case name, branch, head
                case isMain = "is_main"
                case isCurrent = "is_current"
                case isDetached = "is_detached"
                case isLocked = "is_locked"
                case lockReason = "lock_reason"
                case isPrunable = "is_prunable"
                case prunableReason = "prunable_reason"
                case visual, status
            }
        }

        struct VisualIdentityDTO: Codable, Equatable {
            let label: String?
            let colorHex: String
            let iconName: String
            let markerStyle: String

            private enum CodingKeys: String, CodingKey {
                case label
                case colorHex = "color_hex"
                case iconName = "icon_name"
                case markerStyle = "marker_style"
            }
        }

        struct StatusDTO: Codable, Equatable {
            let staged: Int
            let modified: Int
            let untracked: Int
            let isDirty: Bool

            private enum CodingKeys: String, CodingKey {
                case staged, modified, untracked
                case isDirty = "is_dirty"
            }
        }

        struct BindingDTO: Codable, Equatable {
            let id: String
            let repositoryID: String
            let repoKey: String
            let logicalRootPath: String
            let logicalRootName: String?
            let worktreeID: String
            let worktreeRootPath: String
            let worktreeName: String?
            let branch: String?
            let head: String?
            let visualLabel: String?
            let visualColorHex: String?
            let boundAt: String
            let source: String

            private enum CodingKeys: String, CodingKey {
                case id
                case repositoryID = "repository_id"
                case repoKey = "repo_key"
                case logicalRootPath = "logical_root_path"
                case logicalRootName = "logical_root_name"
                case worktreeID = "worktree_id"
                case worktreeRootPath = "worktree_root_path"
                case worktreeName = "worktree_name"
                case branch, head
                case visualLabel = "visual_label"
                case visualColorHex = "visual_color_hex"
                case boundAt = "bound_at"
                case source
            }
        }

        struct GraphDTO: Codable, Equatable {
            let requested: Bool
            let limit: Int
            let lines: [String]
            let lineCount: Int
            let truncated: Bool
            let source: String?

            init(
                requested: Bool,
                limit: Int,
                lines: [String],
                lineCount: Int? = nil,
                truncated: Bool = false,
                source: String? = nil
            ) {
                self.requested = requested
                self.limit = limit
                self.lines = lines
                self.lineCount = lineCount ?? lines.count
                self.truncated = truncated
                self.source = source
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                requested = try container.decode(Bool.self, forKey: .requested)
                limit = try container.decode(Int.self, forKey: .limit)
                lines = try container.decode([String].self, forKey: .lines)
                lineCount = try container.decodeIfPresent(Int.self, forKey: .lineCount) ?? lines.count
                truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
                source = try container.decodeIfPresent(String.self, forKey: .source)
            }

            private enum CodingKeys: String, CodingKey {
                case requested, limit, lines, truncated, source
                case lineCount = "line_count"
            }
        }

        struct MergeDTO: Codable, Equatable {
            let status: String
            let operationID: String?
            let sessionID: String?
            let source: EndpointDTO?
            let target: EndpointDTO?
            let mergeBase: String?
            let sourceHead: String?
            let targetHeadBefore: String?
            let targetHeadAfter: String?
            let mergeCommit: String?
            let visualization: VisualizationDTO?
            let preflight: PreflightDTO?
            let summary: SummaryDTO?
            let artifacts: ArtifactsDTO?
            let conflictFiles: [String]?
            let staleReason: String?
            let errorCode: String?
            let error: String?
            let postMerge: String?
            let sourceWorktreeStatus: String?
            let nextActions: [String]

            init(
                status: String,
                operationID: String? = nil,
                sessionID: String? = nil,
                source: EndpointDTO? = nil,
                target: EndpointDTO? = nil,
                mergeBase: String? = nil,
                sourceHead: String? = nil,
                targetHeadBefore: String? = nil,
                targetHeadAfter: String? = nil,
                mergeCommit: String? = nil,
                visualization: VisualizationDTO? = nil,
                preflight: PreflightDTO? = nil,
                summary: SummaryDTO? = nil,
                artifacts: ArtifactsDTO? = nil,
                conflictFiles: [String]? = nil,
                staleReason: String? = nil,
                errorCode: String? = nil,
                error: String? = nil,
                postMerge: String? = nil,
                sourceWorktreeStatus: String? = nil,
                nextActions: [String] = []
            ) {
                self.status = status
                self.operationID = operationID
                self.sessionID = sessionID
                self.source = source
                self.target = target
                self.mergeBase = mergeBase
                self.sourceHead = sourceHead
                self.targetHeadBefore = targetHeadBefore
                self.targetHeadAfter = targetHeadAfter
                self.mergeCommit = mergeCommit
                self.visualization = visualization
                self.preflight = preflight
                self.summary = summary
                self.artifacts = artifacts
                self.conflictFiles = conflictFiles
                self.staleReason = staleReason
                self.errorCode = errorCode
                self.error = error
                self.postMerge = postMerge
                self.sourceWorktreeStatus = sourceWorktreeStatus
                self.nextActions = nextActions
            }

            private enum CodingKeys: String, CodingKey {
                case status, source, target, visualization, preflight, summary, artifacts, error
                case operationID = "operation_id"
                case sessionID = "session_id"
                case mergeBase = "merge_base"
                case sourceHead = "source_head"
                case targetHeadBefore = "target_head_before"
                case targetHeadAfter = "target_head_after"
                case mergeCommit = "merge_commit"
                case conflictFiles = "conflict_files"
                case staleReason = "stale_reason"
                case errorCode = "error_code"
                case postMerge = "post_merge"
                case sourceWorktreeStatus = "source_worktree_status"
                case nextActions = "next_actions"
            }

            struct EndpointDTO: Codable, Equatable {
                let worktreeID: String
                let repoKey: String
                let path: String
                let name: String?
                let branch: String?
                let head: String
                let shortHead: String
                let isMain: Bool
                let label: String

                private enum CodingKeys: String, CodingKey {
                    case worktreeID = "worktree_id"
                    case repoKey = "repo_key"
                    case path, name, branch, head
                    case shortHead = "short_head"
                    case isMain = "is_main"
                    case label
                }
            }

            struct VisualizationDTO: Codable, Equatable {
                let requested: Bool
                let limit: Int
                let text: String
                let lines: [String]
                let lineCount: Int
                let truncated: Bool
                let sourceWorktreeID: String?
                let targetWorktreeID: String?
                let source: String?

                init(
                    requested: Bool,
                    limit: Int,
                    text: String,
                    lines: [String],
                    lineCount: Int? = nil,
                    truncated: Bool = false,
                    sourceWorktreeID: String? = nil,
                    targetWorktreeID: String? = nil,
                    source: String? = nil
                ) {
                    self.requested = requested
                    self.limit = limit
                    self.text = text
                    self.lines = lines
                    self.lineCount = lineCount ?? lines.count
                    self.truncated = truncated
                    self.sourceWorktreeID = sourceWorktreeID
                    self.targetWorktreeID = targetWorktreeID
                    self.source = source
                }

                private enum CodingKeys: String, CodingKey {
                    case requested, limit, text, lines, truncated, source
                    case lineCount = "line_count"
                    case sourceWorktreeID = "source_worktree_id"
                    case targetWorktreeID = "target_worktree_id"
                }
            }

            struct PreflightDTO: Codable, Equatable {
                let blocked: Bool
                let blockers: [BlockerDTO]
                let conflictPrediction: ConflictPredictionDTO?

                private enum CodingKeys: String, CodingKey {
                    case blocked, blockers
                    case conflictPrediction = "conflict_prediction"
                }
            }

            struct BlockerDTO: Codable, Equatable {
                let code: String
                let message: String
                let paths: [String]
            }

            struct ConflictPredictionDTO: Codable, Equatable {
                let status: String
                let files: [String]
                let message: String?
            }

            struct SummaryDTO: Codable, Equatable {
                let commits: Int
                let files: Int
                let insertions: Int
                let deletions: Int
            }

            struct ArtifactsDTO: Codable, Equatable {
                let snapshotID: String
                let snapshotDirectory: String
                let manifestPath: String
                let mapPath: String
                let allPatchPath: String?
                let sidecarPath: String

                private enum CodingKeys: String, CodingKey {
                    case snapshotID = "snapshot_id"
                    case snapshotDirectory = "snapshot_directory"
                    case manifestPath = "manifest_path"
                    case mapPath = "map_path"
                    case allPatchPath = "all_patch_path"
                    case sidecarPath = "sidecar_path"
                }
            }
        }
    }

    // MARK: - Unified Git Tool

    /// Main reply DTO for the unified `git` MCP tool.
    /// The `op` field indicates which operation was performed and which
    /// payload fields are populated.
    ///
    /// Multi-root support:
    /// - When operating on a single repo, the existing flat structure is used (status, diff, log, etc.)
    /// - When operating on multiple repos, the `repos` array contains per-repo results
    /// - The `aggregate` field contains combined totals across all repos (for multi-root diff)
    struct GitToolReplyDTO: Codable, Equatable {
        let op: String

        /// Multi-root support
        /// Per-repo results for multi-root operations (nil when single repo)
        let repos: [RepoResultDTO]?
        /// Aggregated results across all repos (for multi-root diff operations)
        let aggregate: AggregateDTO?

        /// Status op payload (single repo)
        let status: StatusDTO?

        /// Diff op payload (single repo)
        let diff: DiffDTO?

        /// Log op payload (single repo)
        let log: LogDTO?

        /// Show op payload (single repo)
        let show: ShowDTO?

        /// Blame op payload (single repo)
        let blame: BlameDTO?

        /// Worktree metadata (single repo)
        let worktree: WorktreeDTO?

        // Artifact info (diff with artifacts: true)
        let snapshotId: String?
        let snapshotDir: String?

        let artifacts: ArtifactsDTO?
        let primaryArtifacts: PrimaryArtifactsDTO?
        let summary: SummaryDTO?
        let oneliner: String?
        let inputs: DiffInputsDTO?
        let modeDetails: String?
        let inline: InlineDTO?

        // Common
        let warning: String?
        let emptyReason: String?
        let error: String?

        private enum CodingKeys: String, CodingKey {
            case op, repos, aggregate, status, diff, log, show, blame, worktree
            case artifacts, summary, oneliner, inputs, inline, warning, error
            case primaryArtifacts = "primary_artifacts"
            case snapshotId = "snapshot_id"
            case snapshotDir = "snapshot_dir"

            case modeDetails = "mode_details"
            case emptyReason = "empty_reason"
        }

        /// Explicit initializer to allow default values for new optional fields
        init(
            op: String,
            repos: [RepoResultDTO]? = nil,
            aggregate: AggregateDTO? = nil,
            status: StatusDTO? = nil,
            diff: DiffDTO? = nil,
            log: LogDTO? = nil,
            show: ShowDTO? = nil,
            blame: BlameDTO? = nil,
            worktree: WorktreeDTO? = nil,
            snapshotId: String? = nil,
            snapshotDir: String? = nil,
            artifacts: ArtifactsDTO? = nil,
            primaryArtifacts: PrimaryArtifactsDTO? = nil,
            summary: SummaryDTO? = nil,
            oneliner: String? = nil,
            inputs: DiffInputsDTO? = nil,
            modeDetails: String? = nil,
            inline: InlineDTO? = nil,
            warning: String? = nil,
            emptyReason: String? = nil,
            error: String? = nil
        ) {
            self.op = op
            self.repos = repos
            self.aggregate = aggregate
            self.status = status
            self.diff = diff
            self.log = log
            self.show = show
            self.blame = blame
            self.worktree = worktree
            self.snapshotId = snapshotId
            self.snapshotDir = snapshotDir
            self.artifacts = artifacts
            self.primaryArtifacts = primaryArtifacts
            self.summary = summary
            self.oneliner = oneliner
            self.inputs = inputs
            self.modeDetails = modeDetails
            self.inline = inline
            self.warning = warning
            self.emptyReason = emptyReason
            self.error = error
        }

        // MARK: - Nested DTOs

        // MARK: Multi-root DTOs

        /// Per-repo result for multi-root operations
        struct RepoResultDTO: Codable, Equatable {
            /// Canonical absolute path of the git repository root
            let repoRoot: String
            /// Stable repo key for storage/identification
            let repoKey: String
            /// Human-readable repo name (typically last path component)
            let repoName: String?

            // Op-specific payloads (at most one populated per repo)
            let status: StatusDTO?
            let diff: DiffDTO?
            let log: LogDTO?
            let show: ShowDTO?
            let blame: BlameDTO?

            /// Worktree metadata (per repo)
            let worktree: WorktreeDTO?

            // Artifact info (for diff with artifacts)
            let snapshotId: String?
            let snapshotDir: String?
            let artifacts: ArtifactsDTO?
            let primaryArtifacts: PrimaryArtifactsDTO?
            let summary: SummaryDTO?
            let oneliner: String?
            let inputs: DiffInputsDTO?
            let modeDetails: String?
            let inline: InlineDTO?

            // Per-repo status
            let warning: String?
            let emptyReason: String?
            let error: String?

            private enum CodingKeys: String, CodingKey {
                case repoRoot = "repo_root"
                case repoKey = "repo_key"
                case repoName = "repo_name"
                case status, diff, log, show, blame, worktree
                case snapshotId = "snapshot_id"
                case snapshotDir = "snapshot_dir"
                case artifacts, summary, oneliner, inputs
                case primaryArtifacts = "primary_artifacts"
                case modeDetails = "mode_details"
                case inline
                case warning
                case emptyReason = "empty_reason"
                case error
            }

            init(
                repoRoot: String,
                repoKey: String,
                repoName: String? = nil,
                status: StatusDTO? = nil,
                diff: DiffDTO? = nil,
                log: LogDTO? = nil,
                show: ShowDTO? = nil,
                blame: BlameDTO? = nil,
                worktree: WorktreeDTO? = nil,
                snapshotId: String? = nil,
                snapshotDir: String? = nil,
                artifacts: ArtifactsDTO? = nil,
                primaryArtifacts: PrimaryArtifactsDTO? = nil,
                summary: SummaryDTO? = nil,
                oneliner: String? = nil,
                inputs: DiffInputsDTO? = nil,
                modeDetails: String? = nil,
                inline: InlineDTO? = nil,
                warning: String? = nil,
                emptyReason: String? = nil,
                error: String? = nil
            ) {
                self.repoRoot = repoRoot
                self.repoKey = repoKey
                self.repoName = repoName
                self.status = status
                self.diff = diff
                self.log = log
                self.show = show
                self.blame = blame
                self.worktree = worktree
                self.snapshotId = snapshotId
                self.snapshotDir = snapshotDir
                self.artifacts = artifacts
                self.primaryArtifacts = primaryArtifacts
                self.summary = summary
                self.oneliner = oneliner
                self.inputs = inputs
                self.modeDetails = modeDetails
                self.inline = inline
                self.warning = warning
                self.emptyReason = emptyReason
                self.error = error
            }
        }

        /// Aggregated results across multiple repos (for multi-root diff)
        struct AggregateDTO: Codable, Equatable {
            /// Combined totals across all repos
            let totals: TotalsDTO?
            /// Combined status breakdown across all repos
            let byStatus: [String: Int]?
            /// Summary one-liner (e.g., "3 repos: 15 files (+200 -50)")
            let oneliner: String?
            /// Number of repos included in aggregation
            let repoCount: Int?

            init(
                totals: TotalsDTO? = nil,
                byStatus: [String: Int]? = nil,
                oneliner: String? = nil,
                repoCount: Int? = nil
            ) {
                self.totals = totals
                self.byStatus = byStatus
                self.oneliner = oneliner
                self.repoCount = repoCount
            }

            private enum CodingKeys: String, CodingKey {
                case totals
                case byStatus = "by_status"
                case oneliner
                case repoCount = "repo_count"
            }
        }

        struct WorktreeDTO: Codable, Equatable {
            let isWorktree: Bool
            let worktreeName: String?
            let worktreeRoot: String
            let commonGitDir: String?
            let mainWorktreeRoot: String?
            let worktreeBranch: String?
            let mainBranch: String?
            let worktreeHead: String?
            let mainHead: String?

            private enum CodingKeys: String, CodingKey {
                case isWorktree = "is_worktree"
                case worktreeName = "worktree_name"
                case worktreeRoot = "worktree_root"
                case commonGitDir = "common_git_dir"
                case mainWorktreeRoot = "main_worktree_root"
                case worktreeBranch = "worktree_branch"
                case mainBranch = "main_branch"
                case worktreeHead = "worktree_head"
                case mainHead = "main_head"
            }
        }

        struct StatusDTO: Codable, Equatable {
            let branch: String?
            let upstream: String?
            let ahead: Int?
            let behind: Int?
            let staged: [String]
            let modified: [String]
            let untracked: [String]
            let summary: String

            private enum CodingKeys: String, CodingKey {
                case branch, upstream, ahead, behind, staged, modified, untracked, summary
            }
        }

        struct DiffDTO: Codable, Equatable {
            let compare: String
            let detail: String?
            let files: [DiffFileDTO]?
            let totals: TotalsDTO
            let byStatus: [String: Int]?
            let oneliner: String
            let truncated: Bool?
            let truncationNote: String?

            private enum CodingKeys: String, CodingKey {
                case compare, detail, files, totals, oneliner, truncated
                case byStatus = "by_status"
                case truncationNote = "truncation_note"
            }
        }

        struct DiffFileDTO: Codable, Equatable {
            let path: String
            let status: String
            let insertions: Int?
            let deletions: Int?
            let hunks: [DiffHunkDTO]?

            private enum CodingKeys: String, CodingKey {
                case path, status, insertions, deletions, hunks
            }
        }

        struct DiffHunkDTO: Codable, Equatable {
            let header: String
            let oldStart: Int
            let newStart: Int
            let patch: String

            private enum CodingKeys: String, CodingKey {
                case header, patch
                case oldStart = "old_start"
                case newStart = "new_start"
            }
        }

        struct TotalsDTO: Codable, Equatable {
            let files: Int
            let insertions: Int
            let deletions: Int
        }

        struct LogDTO: Codable, Equatable {
            let commits: [CommitSummaryDTO]
        }

        struct CommitSummaryDTO: Codable, Equatable {
            let sha: String
            let shortSha: String
            let author: String
            let date: String
            let message: String
            let filesChanged: Int
            let insertions: Int
            let deletions: Int

            private enum CodingKeys: String, CodingKey {
                case sha, author, date, message, insertions, deletions
                case shortSha = "short_sha"
                case filesChanged = "files_changed"
            }
        }

        struct ShowDTO: Codable, Equatable {
            let sha: String
            let shortSha: String
            let author: String
            let date: String
            let message: String
            let files: [DiffFileDTO]?
            let totals: TotalsDTO
            let hunks: [DiffHunkDTO]?

            private enum CodingKeys: String, CodingKey {
                case sha, author, date, message, files, totals, hunks
                case shortSha = "short_sha"
            }
        }

        struct BlameDTO: Codable, Equatable {
            let path: String
            let lines: [BlameLineDTO]
        }

        struct BlameLineDTO: Codable, Equatable {
            let num: Int
            let sha: String
            let author: String
            let date: String
            let content: String
        }

        struct SummaryDTO: Codable, Equatable {
            let files: Int
            let insertions: Int
            let deletions: Int
            let byStatus: [String: Int]?

            private enum CodingKeys: String, CodingKey {
                case files, insertions, deletions
                case byStatus = "by_status"
            }
        }

        struct ArtifactsDTO: Codable, Equatable {
            let manifest: String
            let map: String
            let filesTsv: String
            let changedLines: String?
            let tree: String
            let selectionPaths: String?
            let allPatch: String?
            let deepHunks: String?
            let deepChangedLines: String?

            private enum CodingKeys: String, CodingKey {
                case manifest, map, tree
                case filesTsv = "files_tsv"
                case changedLines = "changed_lines"
                case selectionPaths = "selection_paths"
                case allPatch = "all_patch"
                case deepHunks = "deep_hunks"
                case deepChangedLines = "deep_changed_lines"
            }
        }

        struct PrimaryArtifactsDTO: Codable, Equatable {
            struct PerFilePatchDTO: Codable, Equatable {
                let jumpIndex: Int
                let gitPath: String
                let selectionPath: String
                let status: String?
                let additions: Int?
                let deletions: Int?

                private enum CodingKeys: String, CodingKey {
                    case status, additions, deletions
                    case jumpIndex = "jump_index"
                    case gitPath = "git_path"
                    case selectionPath = "selection_path"
                }
            }

            let map: String
            let allPatch: String?
            let autoSelected: [String]?
            let perFilePatches: [PerFilePatchDTO]?

            private enum CodingKeys: String, CodingKey {
                case map
                case allPatch = "all_patch"
                case autoSelected = "auto_selected"
                case perFilePatches = "per_file_patches"
            }
        }

        struct InlineDTO: Codable, Equatable {
            let mapExcerpt: String
            let truncated: Bool
            let totalLines: Int
            let returnedLines: Int

            private enum CodingKeys: String, CodingKey {
                case mapExcerpt = "map_excerpt"
                case truncated
                case totalLines = "total_lines"
                case returnedLines = "returned_lines"
            }
        }

        struct DiffInputsDTO: Codable, Equatable {
            let compare: String
            let compareInput: String?
            let scope: String
            let requestedPathsCount: Int?
            let contextLines: Int
            let detectRenames: Bool

            private enum CodingKeys: String, CodingKey {
                case compare, scope
                case compareInput = "compare_input"
                case requestedPathsCount = "requested_paths_count"
                case contextLines = "context_lines"
                case detectRenames = "detect_renames"
            }
        }
    }

    // MARK: - Git Diff (legacy)

    struct GitDiffPublishReplyDTO: Codable, Equatable {
        let op: String
        let snapshotId: String?
        let snapshotDir: String?
        let artifacts: ArtifactsDTO?
        let summary: SummaryDTO?
        let oneliner: String?
        let inputs: InputsDTO?
        let modeDetails: String?
        let warning: String?
        let emptyReason: String?
        let inline: InlineDTO?
        let snapshots: [SnapshotEntryDTO]?
        let deleted: [String]?
        let notFound: [String]?

        struct ArtifactsDTO: Codable, Equatable {
            let manifest: String
            let map: String
            let filesTsv: String
            let changedLines: String?
            let tree: String
            let selectionPaths: String?
            let allPatch: String?
            let deepHunks: String?
            let deepChangedLines: String?

            private enum CodingKeys: String, CodingKey {
                case manifest
                case map
                case filesTsv = "files_tsv"
                case changedLines = "changed_lines"
                case tree
                case selectionPaths = "selection_paths"
                case allPatch = "all_patch"
                case deepHunks = "deep_hunks"
                case deepChangedLines = "deep_changed_lines"
            }
        }

        struct SummaryDTO: Codable, Equatable {
            let files: Int
            let insertions: Int
            let deletions: Int
            let byStatus: [String: Int]?

            private enum CodingKeys: String, CodingKey {
                case files
                case insertions
                case deletions
                case byStatus = "by_status"
            }
        }

        struct InputsDTO: Codable, Equatable {
            let compare: String
            let compareInput: String?
            let scope: String
            let requestedPathsCount: Int?
            let contextLines: Int
            let detectRenames: Bool

            private enum CodingKeys: String, CodingKey {
                case compare
                case compareInput = "compare_input"
                case scope
                case requestedPathsCount = "requested_paths_count"
                case contextLines = "context_lines"
                case detectRenames = "detect_renames"
            }
        }

        struct SnapshotEntryDTO: Codable, Equatable {
            let snapshotId: String
            let repoKey: String?
            let snapshotDir: String?
            let generatedAt: String
            let mode: String
            let compare: String
            let scope: String
            let summary: SummaryDTO
            let oneliner: String?
            let current: Bool?

            private enum CodingKeys: String, CodingKey {
                case snapshotId = "snapshot_id"
                case repoKey = "repo_key"
                case snapshotDir = "snapshot_dir"
                case generatedAt = "generated_at"
                case mode
                case compare
                case scope
                case summary
                case oneliner
                case current
            }
        }

        struct InlineDTO: Codable, Equatable {
            let mapExcerpt: String
            let truncated: Bool
            let totalLines: Int
            let returnedLines: Int

            private enum CodingKeys: String, CodingKey {
                case mapExcerpt = "map_excerpt"
                case truncated
                case totalLines = "total_lines"
                case returnedLines = "returned_lines"
            }
        }
    }
}
