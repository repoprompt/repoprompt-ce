import Foundation
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

package extension ToolResultDTOs {
    // MARK: - Worktree Management Tool

    struct ManageWorktreeReplyDTO: Codable, Equatable {
        package let op: String
        package let repository: RepositoryDTO?
        package let repositories: [RepositoryDTO]?
        package let worktree: WorktreeDTO?
        package let worktrees: [WorktreeDTO]?
        /// `list` only: usable (non-prunable) worktrees before paging.
        package let totalCount: Int?
        /// `list` only: `true` when worktrees after this page remain; omitted otherwise.
        package let truncated: Bool?
        /// `list` only: offset of the next page when `truncated` is true.
        package let nextOffset: Int?
        package let createdWorktree: WorktreeDTO?
        package let binding: BindingDTO?
        package let bindings: [BindingDTO]?
        package let previousBinding: BindingDTO?
        /// Present when a session changed its own execution worktree from its live turn: the binding
        /// applies after that turn completes and the session then continues automatically.
        package let pendingApplication: PendingApplicationDTO?
        package let graph: GraphDTO?
        package let merge: MergeDTO?
        package let warning: String?
        package let error: String?

        package init(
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

        package struct PendingApplicationDTO: Codable, Equatable {
            /// `scheduled`: recorded, nothing about execution has changed yet.
            package let state: String
            /// `current_turn_completes`: the boundary at which the binding is applied.
            package let appliesAfter: String
            /// `automatic`: the session starts its own continuation turn in the new location.
            package let continuation: String
            package let relocationID: String
            package let detail: String

            private enum CodingKeys: String, CodingKey {
                case state, continuation, detail
                case appliesAfter = "applies_after"
                case relocationID = "relocation_id"
            }

            package init(
                state: String,
                appliesAfter: String,
                continuation: String,
                relocationID: String,
                detail: String
            ) {
                self.state = state
                self.appliesAfter = appliesAfter
                self.continuation = continuation
                self.relocationID = relocationID
                self.detail = detail
            }
        }

        package struct RepositoryDTO: Codable, Equatable {
            package let repositoryID: String?
            package let repoKey: String
            package let displayName: String
            package let rootPath: String
            package let commonGitDir: String?
            package let mainWorktreeRoot: String?

            private enum CodingKeys: String, CodingKey {
                case repositoryID = "repository_id"
                case repoKey = "repo_key"
                case displayName = "display_name"
                case rootPath = "root_path"
                case commonGitDir = "common_git_dir"
                case mainWorktreeRoot = "main_worktree_root"
            }

            package init(
                repositoryID: String?,
                repoKey: String,
                displayName: String,
                rootPath: String,
                commonGitDir: String?,
                mainWorktreeRoot: String?
            ) {
                self.repositoryID = repositoryID
                self.repoKey = repoKey
                self.displayName = displayName
                self.rootPath = rootPath
                self.commonGitDir = commonGitDir
                self.mainWorktreeRoot = mainWorktreeRoot
            }
        }

        package struct WorktreeDTO: Codable, Equatable {
            package let worktreeID: String
            package let specifier: String
            package let path: String
            package let gitDir: String?
            package let name: String?
            package let branch: String?
            package let head: String?
            package let isMain: Bool
            package let isCurrent: Bool
            package let isDetached: Bool
            package let isLocked: Bool
            package let lockReason: String?
            package let isPrunable: Bool
            package let prunableReason: String?
            package let visual: VisualIdentityDTO?
            package let status: StatusDTO?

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

            package init(
                worktreeID: String,
                specifier: String,
                path: String,
                gitDir: String?,
                name: String?,
                branch: String?,
                head: String?,
                isMain: Bool,
                isCurrent: Bool,
                isDetached: Bool,
                isLocked: Bool,
                lockReason: String?,
                isPrunable: Bool,
                prunableReason: String?,
                visual: VisualIdentityDTO?,
                status: StatusDTO?
            ) {
                self.worktreeID = worktreeID
                self.specifier = specifier
                self.path = path
                self.gitDir = gitDir
                self.name = name
                self.branch = branch
                self.head = head
                self.isMain = isMain
                self.isCurrent = isCurrent
                self.isDetached = isDetached
                self.isLocked = isLocked
                self.lockReason = lockReason
                self.isPrunable = isPrunable
                self.prunableReason = prunableReason
                self.visual = visual
                self.status = status
            }
        }

        package struct VisualIdentityDTO: Codable, Equatable {
            package let label: String?
            package let colorHex: String
            package let iconName: String
            package let markerStyle: String

            private enum CodingKeys: String, CodingKey {
                case label
                case colorHex = "color_hex"
                case iconName = "icon_name"
                case markerStyle = "marker_style"
            }

            package init(
                label: String?,
                colorHex: String,
                iconName: String,
                markerStyle: String
            ) {
                self.label = label
                self.colorHex = colorHex
                self.iconName = iconName
                self.markerStyle = markerStyle
            }
        }

        package struct StatusDTO: Codable, Equatable {
            package let staged: Int
            package let modified: Int
            package let untracked: Int
            package let isDirty: Bool

            private enum CodingKeys: String, CodingKey {
                case staged, modified, untracked
                case isDirty = "is_dirty"
            }

            package init(
                staged: Int,
                modified: Int,
                untracked: Int,
                isDirty: Bool
            ) {
                self.staged = staged
                self.modified = modified
                self.untracked = untracked
                self.isDirty = isDirty
            }
        }

        package struct BindingDTO: Codable, Equatable {
            package let id: String
            package let repositoryID: String
            package let repoKey: String
            package let logicalRootPath: String
            package let logicalRootName: String?
            package let worktreeID: String
            package let worktreeRootPath: String
            package let worktreeName: String?
            package let branch: String?
            package let head: String?
            package let visualLabel: String?
            package let visualColorHex: String?
            package let boundAt: String
            package let source: String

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

            package init(
                id: String,
                repositoryID: String,
                repoKey: String,
                logicalRootPath: String,
                logicalRootName: String?,
                worktreeID: String,
                worktreeRootPath: String,
                worktreeName: String?,
                branch: String?,
                head: String?,
                visualLabel: String?,
                visualColorHex: String?,
                boundAt: String,
                source: String
            ) {
                self.id = id
                self.repositoryID = repositoryID
                self.repoKey = repoKey
                self.logicalRootPath = logicalRootPath
                self.logicalRootName = logicalRootName
                self.worktreeID = worktreeID
                self.worktreeRootPath = worktreeRootPath
                self.worktreeName = worktreeName
                self.branch = branch
                self.head = head
                self.visualLabel = visualLabel
                self.visualColorHex = visualColorHex
                self.boundAt = boundAt
                self.source = source
            }
        }

        package struct GraphDTO: Codable, Equatable {
            package let requested: Bool
            package let limit: Int
            package let lines: [String]
            package let lineCount: Int
            package let truncated: Bool
            package let source: String?

            package init(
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

            package init(from decoder: Decoder) throws {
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

        package struct MergeDTO: Codable, Equatable {
            package let status: String
            package let operationID: String?
            package let sessionID: String?
            package let source: EndpointDTO?
            package let target: EndpointDTO?
            package let mergeBase: String?
            package let sourceHead: String?
            package let targetHeadBefore: String?
            package let targetHeadAfter: String?
            package let mergeCommit: String?
            package let visualization: VisualizationDTO?
            package let preflight: PreflightDTO?
            package let summary: SummaryDTO?
            package let artifacts: ArtifactsDTO?
            package let conflictFiles: [String]?
            package let staleReason: String?
            package let errorCode: String?
            package let error: String?
            package let postMerge: String?
            package let sourceWorktreeStatus: String?
            package let nextActions: [String]

            package init(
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

            package struct EndpointDTO: Codable, Equatable {
                package let worktreeID: String
                package let repoKey: String
                package let path: String
                package let name: String?
                package let branch: String?
                package let head: String
                package let shortHead: String
                package let isMain: Bool
                package let label: String

                private enum CodingKeys: String, CodingKey {
                    case worktreeID = "worktree_id"
                    case repoKey = "repo_key"
                    case path, name, branch, head
                    case shortHead = "short_head"
                    case isMain = "is_main"
                    case label
                }

                package init(
                    worktreeID: String,
                    repoKey: String,
                    path: String,
                    name: String?,
                    branch: String?,
                    head: String,
                    shortHead: String,
                    isMain: Bool,
                    label: String
                ) {
                    self.worktreeID = worktreeID
                    self.repoKey = repoKey
                    self.path = path
                    self.name = name
                    self.branch = branch
                    self.head = head
                    self.shortHead = shortHead
                    self.isMain = isMain
                    self.label = label
                }
            }

            package struct VisualizationDTO: Codable, Equatable {
                package let requested: Bool
                package let limit: Int
                package let text: String
                package let lines: [String]
                package let lineCount: Int
                package let truncated: Bool
                package let sourceWorktreeID: String?
                package let targetWorktreeID: String?
                package let source: String?

                package init(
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

            package struct PreflightDTO: Codable, Equatable {
                package let blocked: Bool
                package let blockers: [BlockerDTO]
                package let conflictPrediction: ConflictPredictionDTO?

                private enum CodingKeys: String, CodingKey {
                    case blocked, blockers
                    case conflictPrediction = "conflict_prediction"
                }

                package init(
                    blocked: Bool,
                    blockers: [BlockerDTO],
                    conflictPrediction: ConflictPredictionDTO?
                ) {
                    self.blocked = blocked
                    self.blockers = blockers
                    self.conflictPrediction = conflictPrediction
                }
            }

            package struct BlockerDTO: Codable, Equatable {
                package let code: String
                package let message: String
                package let paths: [String]

                package init(
                    code: String,
                    message: String,
                    paths: [String]
                ) {
                    self.code = code
                    self.message = message
                    self.paths = paths
                }
            }

            package struct ConflictPredictionDTO: Codable, Equatable {
                package let status: String
                package let files: [String]
                package let message: String?

                package init(
                    status: String,
                    files: [String],
                    message: String?
                ) {
                    self.status = status
                    self.files = files
                    self.message = message
                }
            }

            package struct SummaryDTO: Codable, Equatable {
                package let commits: Int
                package let files: Int
                package let insertions: Int
                package let deletions: Int

                package init(
                    commits: Int,
                    files: Int,
                    insertions: Int,
                    deletions: Int
                ) {
                    self.commits = commits
                    self.files = files
                    self.insertions = insertions
                    self.deletions = deletions
                }
            }

            package struct ArtifactsDTO: Codable, Equatable {
                package let snapshotID: String
                package let snapshotDirectory: String
                package let manifestPath: String
                package let mapPath: String
                package let allPatchPath: String?
                package let sidecarPath: String

                private enum CodingKeys: String, CodingKey {
                    case snapshotID = "snapshot_id"
                    case snapshotDirectory = "snapshot_directory"
                    case manifestPath = "manifest_path"
                    case mapPath = "map_path"
                    case allPatchPath = "all_patch_path"
                    case sidecarPath = "sidecar_path"
                }

                package init(
                    snapshotID: String,
                    snapshotDirectory: String,
                    manifestPath: String,
                    mapPath: String,
                    allPatchPath: String?,
                    sidecarPath: String
                ) {
                    self.snapshotID = snapshotID
                    self.snapshotDirectory = snapshotDirectory
                    self.manifestPath = manifestPath
                    self.mapPath = mapPath
                    self.allPatchPath = allPatchPath
                    self.sidecarPath = sidecarPath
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
        package let op: String

        /// Multi-root support
        /// Per-repo results for multi-root operations (nil when single repo)
        package let repos: [RepoResultDTO]?
        /// Aggregated results across all repos (for multi-root diff operations)
        package let aggregate: AggregateDTO?

        /// Status op payload (single repo)
        package let status: StatusDTO?

        /// Diff op payload (single repo)
        package let diff: DiffDTO?

        /// Log op payload (single repo)
        package let log: LogDTO?

        /// Show op payload (single repo)
        package let show: ShowDTO?

        /// Blame op payload (single repo)
        package let blame: BlameDTO?

        /// Worktree metadata (single repo)
        package let worktree: WorktreeDTO?

        // Artifact info (diff with artifacts: true)
        package let snapshotId: String?
        package let snapshotDir: String?

        package let artifacts: ArtifactsDTO?
        package let primaryArtifacts: PrimaryArtifactsDTO?
        package let summary: SummaryDTO?
        package let oneliner: String?
        package let inputs: DiffInputsDTO?
        package let modeDetails: String?
        package let inline: InlineDTO?

        // Common
        package let warning: String?
        package let emptyReason: String?
        package let error: String?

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
        package init(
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
        package struct RepoResultDTO: Codable, Equatable {
            /// Canonical absolute path of the git repository root
            package let repoRoot: String
            /// Stable repo key for storage/identification
            package let repoKey: String
            /// Human-readable repo name (typically last path component)
            package let repoName: String?

            // Op-specific payloads (at most one populated per repo)
            package let status: StatusDTO?
            package let diff: DiffDTO?
            package let log: LogDTO?
            package let show: ShowDTO?
            package let blame: BlameDTO?

            /// Worktree metadata (per repo)
            package let worktree: WorktreeDTO?

            // Artifact info (for diff with artifacts)
            package let snapshotId: String?
            package let snapshotDir: String?
            package let artifacts: ArtifactsDTO?
            package let primaryArtifacts: PrimaryArtifactsDTO?
            package let summary: SummaryDTO?
            package let oneliner: String?
            package let inputs: DiffInputsDTO?
            package let modeDetails: String?
            package let inline: InlineDTO?

            // Per-repo status
            package let warning: String?
            package let emptyReason: String?
            package let error: String?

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

            package init(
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
        package struct AggregateDTO: Codable, Equatable {
            /// Combined totals across all repos
            package let totals: TotalsDTO?
            /// Combined status breakdown across all repos
            package let byStatus: [String: Int]?
            /// Summary one-liner (e.g., "3 repos: 15 files (+200 -50)")
            package let oneliner: String?
            /// Number of repos included in aggregation
            package let repoCount: Int?

            package init(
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

        package struct WorktreeDTO: Codable, Equatable {
            package let isWorktree: Bool
            package let worktreeName: String?
            package let worktreeRoot: String
            package let commonGitDir: String?
            package let mainWorktreeRoot: String?
            package let worktreeBranch: String?
            package let mainBranch: String?
            package let worktreeHead: String?
            package let mainHead: String?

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

            package init(
                isWorktree: Bool,
                worktreeName: String?,
                worktreeRoot: String,
                commonGitDir: String?,
                mainWorktreeRoot: String?,
                worktreeBranch: String?,
                mainBranch: String?,
                worktreeHead: String?,
                mainHead: String?
            ) {
                self.isWorktree = isWorktree
                self.worktreeName = worktreeName
                self.worktreeRoot = worktreeRoot
                self.commonGitDir = commonGitDir
                self.mainWorktreeRoot = mainWorktreeRoot
                self.worktreeBranch = worktreeBranch
                self.mainBranch = mainBranch
                self.worktreeHead = worktreeHead
                self.mainHead = mainHead
            }
        }

        package struct StatusDTO: Codable, Equatable {
            package let branch: String?
            package let upstream: String?
            package let ahead: Int?
            package let behind: Int?
            package let staged: [String]
            package let modified: [String]
            package let untracked: [String]
            package let summary: String

            private enum CodingKeys: String, CodingKey {
                case branch, upstream, ahead, behind, staged, modified, untracked, summary
            }

            package init(
                branch: String?,
                upstream: String?,
                ahead: Int?,
                behind: Int?,
                staged: [String],
                modified: [String],
                untracked: [String],
                summary: String
            ) {
                self.branch = branch
                self.upstream = upstream
                self.ahead = ahead
                self.behind = behind
                self.staged = staged
                self.modified = modified
                self.untracked = untracked
                self.summary = summary
            }
        }

        package struct DiffDTO: Codable, Equatable {
            package let compare: String
            package let detail: String?
            package let files: [DiffFileDTO]?
            package let totals: TotalsDTO
            package let byStatus: [String: Int]?
            package let oneliner: String
            package let truncated: Bool?
            package let truncationNote: String?

            private enum CodingKeys: String, CodingKey {
                case compare, detail, files, totals, oneliner, truncated
                case byStatus = "by_status"
                case truncationNote = "truncation_note"
            }

            package init(
                compare: String,
                detail: String?,
                files: [DiffFileDTO]?,
                totals: TotalsDTO,
                byStatus: [String: Int]?,
                oneliner: String,
                truncated: Bool?,
                truncationNote: String?
            ) {
                self.compare = compare
                self.detail = detail
                self.files = files
                self.totals = totals
                self.byStatus = byStatus
                self.oneliner = oneliner
                self.truncated = truncated
                self.truncationNote = truncationNote
            }
        }

        package struct DiffFileDTO: Codable, Equatable {
            package let path: String
            package let status: String
            package let insertions: Int?
            package let deletions: Int?
            package let hunks: [DiffHunkDTO]?

            private enum CodingKeys: String, CodingKey {
                case path, status, insertions, deletions, hunks
            }

            package init(
                path: String,
                status: String,
                insertions: Int?,
                deletions: Int?,
                hunks: [DiffHunkDTO]?
            ) {
                self.path = path
                self.status = status
                self.insertions = insertions
                self.deletions = deletions
                self.hunks = hunks
            }
        }

        package struct DiffHunkDTO: Codable, Equatable {
            package let header: String
            package let oldStart: Int
            package let newStart: Int
            package let patch: String

            private enum CodingKeys: String, CodingKey {
                case header, patch
                case oldStart = "old_start"
                case newStart = "new_start"
            }

            package init(
                header: String,
                oldStart: Int,
                newStart: Int,
                patch: String
            ) {
                self.header = header
                self.oldStart = oldStart
                self.newStart = newStart
                self.patch = patch
            }
        }

        package struct TotalsDTO: Codable, Equatable {
            package let files: Int
            package let insertions: Int
            package let deletions: Int

            package init(
                files: Int,
                insertions: Int,
                deletions: Int
            ) {
                self.files = files
                self.insertions = insertions
                self.deletions = deletions
            }
        }

        package struct LogDTO: Codable, Equatable {
            package let commits: [CommitSummaryDTO]

            package init(
                commits: [CommitSummaryDTO]
            ) {
                self.commits = commits
            }
        }

        package struct CommitSummaryDTO: Codable, Equatable {
            package let sha: String
            package let shortSha: String
            package let author: String
            package let date: String
            package let message: String
            package let filesChanged: Int
            package let insertions: Int
            package let deletions: Int

            private enum CodingKeys: String, CodingKey {
                case sha, author, date, message, insertions, deletions
                case shortSha = "short_sha"
                case filesChanged = "files_changed"
            }

            package init(
                sha: String,
                shortSha: String,
                author: String,
                date: String,
                message: String,
                filesChanged: Int,
                insertions: Int,
                deletions: Int
            ) {
                self.sha = sha
                self.shortSha = shortSha
                self.author = author
                self.date = date
                self.message = message
                self.filesChanged = filesChanged
                self.insertions = insertions
                self.deletions = deletions
            }
        }

        package struct ShowDTO: Codable, Equatable {
            package let sha: String
            package let shortSha: String
            package let author: String
            package let date: String
            package let message: String
            package let files: [DiffFileDTO]?
            package let totals: TotalsDTO
            package let hunks: [DiffHunkDTO]?

            private enum CodingKeys: String, CodingKey {
                case sha, author, date, message, files, totals, hunks
                case shortSha = "short_sha"
            }

            package init(
                sha: String,
                shortSha: String,
                author: String,
                date: String,
                message: String,
                files: [DiffFileDTO]?,
                totals: TotalsDTO,
                hunks: [DiffHunkDTO]?
            ) {
                self.sha = sha
                self.shortSha = shortSha
                self.author = author
                self.date = date
                self.message = message
                self.files = files
                self.totals = totals
                self.hunks = hunks
            }
        }

        package struct BlameDTO: Codable, Equatable {
            package let path: String
            package let lines: [BlameLineDTO]

            package init(
                path: String,
                lines: [BlameLineDTO]
            ) {
                self.path = path
                self.lines = lines
            }
        }

        package struct BlameLineDTO: Codable, Equatable {
            package let num: Int
            package let sha: String
            package let author: String
            package let date: String
            package let content: String

            package init(
                num: Int,
                sha: String,
                author: String,
                date: String,
                content: String
            ) {
                self.num = num
                self.sha = sha
                self.author = author
                self.date = date
                self.content = content
            }
        }

        package struct SummaryDTO: Codable, Equatable {
            package let files: Int
            package let insertions: Int
            package let deletions: Int
            package let byStatus: [String: Int]?

            private enum CodingKeys: String, CodingKey {
                case files, insertions, deletions
                case byStatus = "by_status"
            }

            package init(
                files: Int,
                insertions: Int,
                deletions: Int,
                byStatus: [String: Int]?
            ) {
                self.files = files
                self.insertions = insertions
                self.deletions = deletions
                self.byStatus = byStatus
            }
        }

        package struct ArtifactsDTO: Codable, Equatable {
            package let manifest: String
            package let map: String
            package let filesTsv: String
            package let changedLines: String?
            package let tree: String
            package let selectionPaths: String?
            package let allPatch: String?
            package let deepHunks: String?
            package let deepChangedLines: String?

            private enum CodingKeys: String, CodingKey {
                case manifest, map, tree
                case filesTsv = "files_tsv"
                case changedLines = "changed_lines"
                case selectionPaths = "selection_paths"
                case allPatch = "all_patch"
                case deepHunks = "deep_hunks"
                case deepChangedLines = "deep_changed_lines"
            }

            package init(
                manifest: String,
                map: String,
                filesTsv: String,
                changedLines: String?,
                tree: String,
                selectionPaths: String?,
                allPatch: String?,
                deepHunks: String?,
                deepChangedLines: String?
            ) {
                self.manifest = manifest
                self.map = map
                self.filesTsv = filesTsv
                self.changedLines = changedLines
                self.tree = tree
                self.selectionPaths = selectionPaths
                self.allPatch = allPatch
                self.deepHunks = deepHunks
                self.deepChangedLines = deepChangedLines
            }
        }

        package struct PrimaryArtifactsDTO: Codable, Equatable {
            package struct PerFilePatchDTO: Codable, Equatable {
                package let jumpIndex: Int
                package let gitPath: String
                package let selectionPath: String
                package let status: String?
                package let additions: Int?
                package let deletions: Int?

                private enum CodingKeys: String, CodingKey {
                    case status, additions, deletions
                    case jumpIndex = "jump_index"
                    case gitPath = "git_path"
                    case selectionPath = "selection_path"
                }

                package init(
                    jumpIndex: Int,
                    gitPath: String,
                    selectionPath: String,
                    status: String?,
                    additions: Int?,
                    deletions: Int?
                ) {
                    self.jumpIndex = jumpIndex
                    self.gitPath = gitPath
                    self.selectionPath = selectionPath
                    self.status = status
                    self.additions = additions
                    self.deletions = deletions
                }
            }

            package let map: String
            package let allPatch: String?
            package let autoSelected: [String]?
            package let perFilePatches: [PerFilePatchDTO]?

            private enum CodingKeys: String, CodingKey {
                case map
                case allPatch = "all_patch"
                case autoSelected = "auto_selected"
                case perFilePatches = "per_file_patches"
            }

            package init(
                map: String,
                allPatch: String?,
                autoSelected: [String]?,
                perFilePatches: [PerFilePatchDTO]?
            ) {
                self.map = map
                self.allPatch = allPatch
                self.autoSelected = autoSelected
                self.perFilePatches = perFilePatches
            }
        }

        package struct InlineDTO: Codable, Equatable {
            package let mapExcerpt: String
            package let truncated: Bool
            package let totalLines: Int
            package let returnedLines: Int

            private enum CodingKeys: String, CodingKey {
                case mapExcerpt = "map_excerpt"
                case truncated
                case totalLines = "total_lines"
                case returnedLines = "returned_lines"
            }

            package init(
                mapExcerpt: String,
                truncated: Bool,
                totalLines: Int,
                returnedLines: Int
            ) {
                self.mapExcerpt = mapExcerpt
                self.truncated = truncated
                self.totalLines = totalLines
                self.returnedLines = returnedLines
            }
        }

        package struct DiffInputsDTO: Codable, Equatable {
            package let compare: String
            package let compareInput: String?
            package let scope: String
            package let requestedPathsCount: Int?
            package let contextLines: Int
            package let detectRenames: Bool

            private enum CodingKeys: String, CodingKey {
                case compare, scope
                case compareInput = "compare_input"
                case requestedPathsCount = "requested_paths_count"
                case contextLines = "context_lines"
                case detectRenames = "detect_renames"
            }

            package init(
                compare: String,
                compareInput: String?,
                scope: String,
                requestedPathsCount: Int?,
                contextLines: Int,
                detectRenames: Bool
            ) {
                self.compare = compare
                self.compareInput = compareInput
                self.scope = scope
                self.requestedPathsCount = requestedPathsCount
                self.contextLines = contextLines
                self.detectRenames = detectRenames
            }
        }
    }

    // MARK: - Git Diff (legacy)

    struct GitDiffPublishReplyDTO: Codable, Equatable {
        package let op: String
        package let snapshotId: String?
        package let snapshotDir: String?
        package let artifacts: ArtifactsDTO?
        package let summary: SummaryDTO?
        package let oneliner: String?
        package let inputs: InputsDTO?
        package let modeDetails: String?
        package let warning: String?
        package let emptyReason: String?
        package let inline: InlineDTO?
        package let snapshots: [SnapshotEntryDTO]?
        package let deleted: [String]?
        package let notFound: [String]?

        package struct ArtifactsDTO: Codable, Equatable {
            package let manifest: String
            package let map: String
            package let filesTsv: String
            package let changedLines: String?
            package let tree: String
            package let selectionPaths: String?
            package let allPatch: String?
            package let deepHunks: String?
            package let deepChangedLines: String?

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

            package init(
                manifest: String,
                map: String,
                filesTsv: String,
                changedLines: String?,
                tree: String,
                selectionPaths: String?,
                allPatch: String?,
                deepHunks: String?,
                deepChangedLines: String?
            ) {
                self.manifest = manifest
                self.map = map
                self.filesTsv = filesTsv
                self.changedLines = changedLines
                self.tree = tree
                self.selectionPaths = selectionPaths
                self.allPatch = allPatch
                self.deepHunks = deepHunks
                self.deepChangedLines = deepChangedLines
            }
        }

        package struct SummaryDTO: Codable, Equatable {
            package let files: Int
            package let insertions: Int
            package let deletions: Int
            package let byStatus: [String: Int]?

            private enum CodingKeys: String, CodingKey {
                case files
                case insertions
                case deletions
                case byStatus = "by_status"
            }

            package init(
                files: Int,
                insertions: Int,
                deletions: Int,
                byStatus: [String: Int]?
            ) {
                self.files = files
                self.insertions = insertions
                self.deletions = deletions
                self.byStatus = byStatus
            }
        }

        package struct InputsDTO: Codable, Equatable {
            package let compare: String
            package let compareInput: String?
            package let scope: String
            package let requestedPathsCount: Int?
            package let contextLines: Int
            package let detectRenames: Bool

            private enum CodingKeys: String, CodingKey {
                case compare
                case compareInput = "compare_input"
                case scope
                case requestedPathsCount = "requested_paths_count"
                case contextLines = "context_lines"
                case detectRenames = "detect_renames"
            }

            package init(
                compare: String,
                compareInput: String?,
                scope: String,
                requestedPathsCount: Int?,
                contextLines: Int,
                detectRenames: Bool
            ) {
                self.compare = compare
                self.compareInput = compareInput
                self.scope = scope
                self.requestedPathsCount = requestedPathsCount
                self.contextLines = contextLines
                self.detectRenames = detectRenames
            }
        }

        package struct SnapshotEntryDTO: Codable, Equatable {
            package let snapshotId: String
            package let repoKey: String?
            package let snapshotDir: String?
            package let generatedAt: String
            package let mode: String
            package let compare: String
            package let scope: String
            package let summary: SummaryDTO
            package let oneliner: String?
            package let current: Bool?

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

            package init(
                snapshotId: String,
                repoKey: String?,
                snapshotDir: String?,
                generatedAt: String,
                mode: String,
                compare: String,
                scope: String,
                summary: SummaryDTO,
                oneliner: String?,
                current: Bool?
            ) {
                self.snapshotId = snapshotId
                self.repoKey = repoKey
                self.snapshotDir = snapshotDir
                self.generatedAt = generatedAt
                self.mode = mode
                self.compare = compare
                self.scope = scope
                self.summary = summary
                self.oneliner = oneliner
                self.current = current
            }
        }

        package struct InlineDTO: Codable, Equatable {
            package let mapExcerpt: String
            package let truncated: Bool
            package let totalLines: Int
            package let returnedLines: Int

            private enum CodingKeys: String, CodingKey {
                case mapExcerpt = "map_excerpt"
                case truncated
                case totalLines = "total_lines"
                case returnedLines = "returned_lines"
            }

            package init(
                mapExcerpt: String,
                truncated: Bool,
                totalLines: Int,
                returnedLines: Int
            ) {
                self.mapExcerpt = mapExcerpt
                self.truncated = truncated
                self.totalLines = totalLines
                self.returnedLines = returnedLines
            }
        }

        package init(
            op: String,
            snapshotId: String?,
            snapshotDir: String?,
            artifacts: ArtifactsDTO?,
            summary: SummaryDTO?,
            oneliner: String?,
            inputs: InputsDTO?,
            modeDetails: String?,
            warning: String?,
            emptyReason: String?,
            inline: InlineDTO?,
            snapshots: [SnapshotEntryDTO]?,
            deleted: [String]?,
            notFound: [String]?
        ) {
            self.op = op
            self.snapshotId = snapshotId
            self.snapshotDir = snapshotDir
            self.artifacts = artifacts
            self.summary = summary
            self.oneliner = oneliner
            self.inputs = inputs
            self.modeDetails = modeDetails
            self.warning = warning
            self.emptyReason = emptyReason
            self.inline = inline
            self.snapshots = snapshots
            self.deleted = deleted
            self.notFound = notFound
        }
    }
}
