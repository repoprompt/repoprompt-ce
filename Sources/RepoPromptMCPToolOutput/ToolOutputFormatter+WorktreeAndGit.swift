import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptWorkspaceContext

package extension ToolOutputFormatter {
    // MARK: - Worktree Tool Formatter

    static func formatManageWorktree(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        guard let dto = value.decode(ToolResultDTOs.ManageWorktreeReplyDTO.self) else {
            return formatGeneric(value: value)
        }

        if let error = dto.error, !error.isEmpty {
            return [.text(text: "## Manage Worktree \(dto.op.capitalized) ❌\n- **Error**: \(error)", annotations: nil, _meta: nil)]
        }
        if let merge = dto.merge {
            return formatManageWorktreeMerge(op: dto.op, dto: merge)
        }

        var out: [String] = []
        out.append("## Manage Worktree \(dto.op.capitalized) \(statusIcon(success: true))")
        if let repo = dto.repository {
            out.append("- **Repository**: \(repo.displayName) (`\(repo.repoKey)`)")
            out.append("- **Root**: `\(repo.rootPath)`")
            if let repositoryID = repo.repositoryID {
                out.append("- **Repository ID**: `\(repositoryID)`")
            }
        }

        switch dto.op.lowercased() {
        case "list":
            appendManageWorktreeList(&out, worktrees: dto.worktrees ?? [], totalCount: dto.totalCount)
        case "show":
            if let worktree = dto.worktree ?? dto.worktrees?.first {
                appendManageWorktreeDetails(&out, worktree: worktree)
            }
        case "create":
            if let worktree = dto.createdWorktree ?? dto.worktree {
                out.append("")
                out.append("### Created")
                appendManageWorktreeDetails(&out, worktree: worktree)
                appendManageWorktreeNextSteps(&out, op: "create", worktree: worktree, binding: dto.binding)
            }
            appendManageWorktreeBinding(&out, title: "Binding", binding: dto.binding)
            appendManageWorktreeBinding(&out, title: "Previous Binding", binding: dto.previousBinding)
        case "bind", "select":
            if let worktree = dto.worktree ?? dto.worktrees?.first {
                out.append("")
                out.append("### Worktree")
                appendManageWorktreeDetails(&out, worktree: worktree)
            }
            appendManageWorktreeBinding(&out, title: "Binding", binding: dto.binding)
            appendManageWorktreeBinding(&out, title: "Previous Binding", binding: dto.previousBinding)
            if let worktree = dto.worktree ?? dto.worktrees?.first {
                appendManageWorktreeNextSteps(&out, op: dto.op.lowercased(), worktree: worktree, binding: dto.binding)
            }
        case "unbind":
            let removed = dto.bindings ?? dto.binding.map { [$0] } ?? []
            out.append("")
            out.append("### Removed Bindings")
            if removed.isEmpty {
                out.append("_None_")
            } else {
                for binding in removed {
                    out.append("- `\(binding.logicalRootName ?? binding.logicalRootPath)` → `\(binding.worktreeRootPath)` (`\(binding.worktreeID)`)")
                }
            }
        default:
            break
        }
        if let pending = dto.pendingApplication {
            out.append("")
            out.append("### Pending Switch")
            out.append("- **State**: \(pending.state) (applies after: \(pending.appliesAfter); continuation: \(pending.continuation))")
            out.append("- **Relocation ID**: `\(pending.relocationID)`")
            out.append("- \(pending.detail)")
        }

        if let graph = dto.graph {
            out.append("")
            out.append("### Commit / Worktree Graph")
            var metadata = "_bounded to \(graph.limit) line\(graph.limit == 1 ? "" : "s")"
            if let source = graph.source, !source.isEmpty {
                metadata += " · `\(source)`"
            }
            metadata += "_"
            out.append(metadata)
            out.append("```text")
            out.append(contentsOf: graph.lines)
            out.append("```")
        }
        if let warning = dto.warning, !warning.isEmpty {
            out.append("")
            let lines = warning.components(separatedBy: .newlines).filter { !$0.isEmpty }
            for (index, line) in lines.enumerated() {
                out.append(index == 0 ? "> ⚠️ \(line)" : "> \(line)")
            }
        }
        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func appendManageWorktreeList(
        _ out: inout [String],
        worktrees: [ToolResultDTOs.ManageWorktreeReplyDTO.WorktreeDTO],
        totalCount: Int?
    ) {
        out.append("")
        if let totalCount, totalCount != worktrees.count {
            out.append("### Worktrees (\(worktrees.count) of \(totalCount))")
        } else {
            out.append("### Worktrees (\(worktrees.count))")
        }
        guard !worktrees.isEmpty else {
            out.append("_No worktrees found._")
            return
        }
        for (index, worktree) in worktrees.enumerated() {
            let connector = index == worktrees.count - 1 ? "└─" : "├─"
            let marker = worktree.isMain ? "\(connector) main" : "\(connector) linked"
            var line = "\(marker) `\(worktree.worktreeID)`"
            if let branch = worktree.branch {
                line += " branch `\(branch)`"
            } else if worktree.isDetached {
                line += " detached"
            }
            if let label = worktree.visual?.label {
                line += " · \(label)"
            }
            if let color = worktree.visual?.colorHex {
                line += " · \(color)"
            }
            out.append(line)
            let childPrefix = index == worktrees.count - 1 ? "   " : "│  "
            out.append("\(childPrefix)path: `\(worktree.path)`")
            out.append("\(childPrefix)next: `manage_worktree {\"op\":\"show\",\"worktree_id\":\"\(worktree.worktreeID)\"}`")
            if let status = worktree.status {
                out.append("\(childPrefix)status: \(status.isDirty ? "dirty" : "clean") (\(status.staged) staged, \(status.modified) modified, \(status.untracked) untracked)")
            }
        }
    }

    private static func appendManageWorktreeDetails(
        _ out: inout [String],
        worktree: ToolResultDTOs.ManageWorktreeReplyDTO.WorktreeDTO
    ) {
        out.append("- **Worktree ID**: `\(worktree.worktreeID)`")
        out.append("- **Specifier**: `\(worktree.specifier)`")
        out.append("- **Path**: `\(worktree.path)`")
        if let branch = worktree.branch { out.append("- **Branch**: `\(branch)`") }
        if let head = worktree.head { out.append("- **HEAD**: `\(head)`") }
        out.append("- **Kind**: \(worktree.isMain ? "main" : "linked")\(worktree.isDetached ? " · detached" : "")")
        if worktree.isLocked { out.append("- **Locked**: \(worktree.lockReason ?? "yes")") }
        if worktree.isPrunable { out.append("- **Prunable**: \(worktree.prunableReason ?? "yes")") }
        if let visual = worktree.visual {
            out.append("- **Visual**: \(visual.label ?? "worktree") · \(visual.colorHex) · \(visual.iconName) · \(visual.markerStyle)")
        }
        if let status = worktree.status {
            out.append("- **Status**: \(status.isDirty ? "dirty" : "clean") (\(status.staged) staged, \(status.modified) modified, \(status.untracked) untracked)")
        }
    }

    private static func appendManageWorktreeNextSteps(
        _ out: inout [String],
        op: String,
        worktree: ToolResultDTOs.ManageWorktreeReplyDTO.WorktreeDTO,
        binding: ToolResultDTOs.ManageWorktreeReplyDTO.BindingDTO?
    ) {
        out.append("")
        out.append("### Next Steps")
        out.append("- Inspect: `manage_worktree {\"op\":\"show\",\"worktree_id\":\"\(worktree.worktreeID)\"}`")
        out.append("- List with graph: `manage_worktree {\"op\":\"list\",\"include_graph\":true,\"graph_limit\":24}`")
        if binding == nil {
            out.append("- Bind to an agent session: `manage_worktree {\"op\":\"bind\",\"worktree_id\":\"\(worktree.worktreeID)\",\"session_id\":\"<session_id>\"}`")
        }
        if op == "create" || binding != nil {
            out.append("- Start an agent here: `agent_run {\"op\":\"start\",\"worktree_id\":\"\(worktree.worktreeID)\",\"message\":\"<task>\"}`")
        }
    }

    private static func appendManageWorktreeBinding(
        _ out: inout [String],
        title: String,
        binding: ToolResultDTOs.ManageWorktreeReplyDTO.BindingDTO?
    ) {
        guard let binding else { return }
        out.append("")
        out.append("### \(title)")
        out.append("- **Logical root**: `\(binding.logicalRootName ?? binding.logicalRootPath)`")
        out.append("- **Worktree**: `\(binding.worktreeID)` at `\(binding.worktreeRootPath)`")
        if let branch = binding.branch { out.append("- **Branch**: `\(branch)`") }
        if let label = binding.visualLabel { out.append("- **Label**: \(label)") }
        if let color = binding.visualColorHex { out.append("- **Color**: \(color)") }
        out.append("- **Source**: \(binding.source)")
    }

    // MARK: - Worktree Merge Formatting

    private static func formatManageWorktreeMerge(
        op: String,
        dto: ToolResultDTOs.ManageWorktreeReplyDTO.MergeDTO
    ) -> [MCP.Tool.Content] {
        var out: [String] = []
        out.append("## Manage Worktree \(op.capitalized) \(worktreeMergeStatusIcon(dto.status))")
        out.append("")
        out.append("### Merge")
        out.append("- **Status**: `\(dto.status)`")
        if let operationID = dto.operationID { out.append("- **Operation ID**: `\(operationID)`") }
        if let sessionID = dto.sessionID { out.append("- **Session ID**: `\(sessionID)`") }

        if let source = dto.source, let target = dto.target {
            out.append("")
            out.append("### Endpoints")
            appendWorktreeMergeEndpoint(&out, title: "Source", endpoint: source)
            appendWorktreeMergeEndpoint(&out, title: "Target", endpoint: target)
        }

        if let visualization = dto.visualization {
            out.append("")
            out.append("### ASCII Visualization")
            out.append("_bounded to \(visualization.limit) line\(visualization.limit == 1 ? "" : "s")\(visualization.truncated ? ", truncated" : "")_")
            out.append("```text")
            if visualization.lines.isEmpty {
                out.append(visualization.text)
            } else {
                out.append(contentsOf: visualization.lines)
            }
            out.append("```")
        }

        if let preflight = dto.preflight {
            out.append("")
            out.append("### Preflight")
            out.append("- **Blocked**: \(preflight.blocked ? "yes" : "no")")
            if let prediction = preflight.conflictPrediction {
                var line = "- **Conflict prediction**: `\(prediction.status)`"
                if !prediction.files.isEmpty { line += " (\(prediction.files.count) file\(prediction.files.count == 1 ? "" : "s"))" }
                out.append(line)
                if let message = prediction.message, !message.isEmpty { out.append("  - \(message)") }
            }
            if !preflight.blockers.isEmpty {
                out.append("- **Blockers**:")
                for blocker in preflight.blockers {
                    var line = "  - `\(blocker.code)`: \(blocker.message)"
                    if !blocker.paths.isEmpty { line += " (\(blocker.paths.joined(separator: ", ")))" }
                    out.append(line)
                }
            }
        }

        if let summary = dto.summary {
            out.append("")
            out.append("### Summary")
            out.append("- **Commits**: \(summary.commits)")
            out.append("- **Files**: \(summary.files)")
            out.append("- **Changes**: +\(summary.insertions) -\(summary.deletions)")
        }

        let resultLines = worktreeMergeResultLines(dto)
        if !resultLines.isEmpty {
            out.append("")
            out.append("### Result")
            out.append(contentsOf: resultLines)
        }

        if let artifacts = dto.artifacts {
            out.append("")
            out.append("### Artifacts")
            out.append("- **Snapshot**: `\(artifacts.snapshotID)`")
            out.append("- **Directory**: `\(artifacts.snapshotDirectory)`")
            out.append("- **MAP**: `\(artifacts.mapPath)`")
            if let patch = artifacts.allPatchPath { out.append("- **Patch**: `\(patch)`") }
            out.append("- **Metadata**: `\(artifacts.sidecarPath)`")
        }

        if let conflictFiles = dto.conflictFiles, !conflictFiles.isEmpty {
            out.append("")
            out.append("### Conflicts")
            for path in conflictFiles {
                out.append("- `\(path)`")
            }
        }

        if let staleReason = dto.staleReason, !staleReason.isEmpty {
            out.append("")
            out.append("> ⚠️ Stale preview: \(staleReason)")
        }
        if let error = dto.error, !error.isEmpty {
            out.append("")
            out.append("> ❌ \(error)")
            if let errorCode = dto.errorCode { out.append("> error_code: `\(errorCode)`") }
        }
        if let postMerge = dto.postMerge {
            out.append("")
            out.append("### Post-merge")
            out.append("- **post_merge**: `\(postMerge)`")
            if let sourceWorktreeStatus = dto.sourceWorktreeStatus {
                out.append("- **source_worktree_status**: `\(sourceWorktreeStatus)`")
            }
        }
        if !dto.nextActions.isEmpty {
            out.append("")
            out.append("### Next Actions")
            for action in dto.nextActions {
                out.append("- \(action)")
            }
        }

        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func appendWorktreeMergeEndpoint(
        _ out: inout [String],
        title: String,
        endpoint: ToolResultDTOs.ManageWorktreeReplyDTO.MergeDTO.EndpointDTO
    ) {
        var line = "- **\(title)**: \(endpoint.label) (`\(endpoint.worktreeID)`)"
        if let branch = endpoint.branch { line += " branch `\(branch)`" }
        line += " @ `\(endpoint.shortHead)`"
        out.append(line)
        out.append("  - path: `\(endpoint.path)`")
    }

    private static func worktreeMergeStatusIcon(_ status: String) -> String {
        switch status.lowercased() {
        case "preview", "completed", "aborted":
            statusIcon(success: true)
        case "blocked", "conflicted", "stale", "awaiting_approval", "applying", "awaiting_commit":
            "⚠️"
        default:
            "❌"
        }
    }

    private static func worktreeMergeResultLines(_ dto: ToolResultDTOs.ManageWorktreeReplyDTO.MergeDTO) -> [String] {
        var lines: [String] = []
        if let sourceHead = dto.sourceHead { lines.append("- **Source HEAD**: `\(sourceHead)`") }
        if let targetHeadBefore = dto.targetHeadBefore { lines.append("- **Target before**: `\(targetHeadBefore)`") }
        if let targetHeadAfter = dto.targetHeadAfter { lines.append("- **Target after**: `\(targetHeadAfter)`") }
        if let mergeCommit = dto.mergeCommit { lines.append("- **Merge commit**: `\(mergeCommit)`") }
        return lines
    }

    // MARK: - Git Tool Formatters

    static func formatGit(args: [String: Value], value: Value, emitResources: Bool) -> [MCP.Tool.Content] {
        guard let dto = value.decode(ToolResultDTOs.GitToolReplyDTO.self) else {
            return formatGeneric(value: value)
        }

        // Check for error first
        if let error = dto.error, !error.isEmpty {
            var out: [String] = []
            out.append("## Git \(dto.op.capitalized) ❌")
            out.append("- **Error**: \(error)")
            if let warning = dto.warning { out.append("- **Warning**: \(warning)") }
            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }

        let op = dto.op.lowercased()
        var blocks: [MCP.Tool.Content]

        // Check for multi-root response (repos array present or aggregate provided)
        let isMultiRoot = (dto.repos != nil) || (dto.aggregate != nil)

        switch op {
        case "status":
            if isMultiRoot {
                blocks = [.text(text: formatGitStatusMulti(dto), annotations: nil, _meta: nil)]
            } else {
                blocks = [.text(text: formatGitStatus(dto), annotations: nil, _meta: nil)]
            }
        case "diff":
            if isMultiRoot {
                blocks = formatGitDiffMulti(dto, emitResources: emitResources)
            } else {
                blocks = formatGitDiff(dto, emitResources: emitResources)
            }
        case "log":
            blocks = [.text(text: formatGitLog(dto), annotations: nil, _meta: nil)]
        case "show":
            blocks = formatGitShow(dto, emitResources: emitResources)
        case "blame":
            blocks = [.text(text: formatGitBlame(dto), annotations: nil, _meta: nil)]
        default:
            blocks = formatGeneric(value: value)
        }

        // Append common footer if present
        if let warning = dto.warning, !warning.isEmpty {
            blocks.append(.text(text: "\n> ⚠️ **Warning**: \(warning)", annotations: nil, _meta: nil))
        }
        if let emptyReason = dto.emptyReason, !emptyReason.isEmpty {
            blocks.append(.text(text: "\n> ℹ️ **Empty result**: \(emptyReason)", annotations: nil, _meta: nil))
        }

        return blocks
    }

    // MARK: Git Status

    private static func formatGitStatus(_ dto: ToolResultDTOs.GitToolReplyDTO) -> String {
        guard let status = dto.status else {
            return "## Git Status ⚠️\nNo status data available."
        }

        var out: [String] = []
        out.append("## Git Status \(statusIcon(success: true))")

        if let worktree = dto.worktree, worktree.isWorktree {
            appendWorktreeInfo(&out, worktree: worktree)
        }

        // Branch info
        if let branch = status.branch {
            var branchLine = "**\(branch)**"
            if let upstream = status.upstream {
                branchLine += " → \(upstream)"
            }
            if let ahead = status.ahead, let behind = status.behind {
                if ahead > 0 || behind > 0 {
                    branchLine += " (+\(ahead) -\(behind))"
                }
            }
            out.append(branchLine)
        }

        out.append("")

        // Summary counts
        var counts: [String] = []
        if !status.staged.isEmpty { counts.append("\(status.staged.count) staged") }
        if !status.modified.isEmpty { counts.append("\(status.modified.count) modified") }
        if !status.untracked.isEmpty { counts.append("\(status.untracked.count) untracked") }
        if counts.isEmpty {
            out.append("_No changes_")
        } else {
            out.append(counts.joined(separator: " · "))
        }

        // File lists (compact format)
        if !status.staged.isEmpty {
            out.append("")
            out.append("### Staged")
            for file in status.staged.prefix(20) {
                out.append("• `\(file)`")
            }
            if status.staged.count > 20 {
                out.append("_...and \(status.staged.count - 20) more_")
            }
        }

        if !status.modified.isEmpty {
            out.append("")
            out.append("### Modified")
            for file in status.modified.prefix(20) {
                out.append("• `\(file)`")
            }
            if status.modified.count > 20 {
                out.append("_...and \(status.modified.count - 20) more_")
            }
        }

        if !status.untracked.isEmpty {
            out.append("")
            out.append("### Untracked")
            for file in status.untracked.prefix(20) {
                out.append("• `\(file)`")
            }
            if status.untracked.count > 20 {
                out.append("_...and \(status.untracked.count - 20) more_")
            }
        }

        return out.joined(separator: "\n")
    }

    // MARK: Git Status Multi-root

    private static func formatGitStatusMulti(_ dto: ToolResultDTOs.GitToolReplyDTO) -> String {
        guard let repos = dto.repos, !repos.isEmpty else {
            return "## Git Status \(statusIcon(success: true)) (0 repos)\nNo repo data available."
        }

        var out: [String] = []
        out.append("## Git Status \(statusIcon(success: true)) (\(repos.count) repos)")
        out.append("")

        for repo in repos {
            let repoName = repo.repoName ?? repo.repoKey
            out.append("### \(repoName)")
            out.append("`\(repo.repoRoot)`")

            if let worktree = repo.worktree, worktree.isWorktree {
                appendWorktreeInfo(&out, worktree: worktree)
            }

            if let error = repo.error {
                out.append("❌ Error: \(error)")
                out.append("")
                continue
            }

            if let status = repo.status {
                // Branch info
                if let branch = status.branch {
                    var branchLine = "**\(branch)**"
                    if let upstream = status.upstream {
                        branchLine += " → \(upstream)"
                    }
                    if let ahead = status.ahead, let behind = status.behind {
                        if ahead > 0 || behind > 0 {
                            branchLine += " (+\(ahead) -\(behind))"
                        }
                    }
                    out.append(branchLine)
                }

                // Summary counts
                var counts: [String] = []
                if !status.staged.isEmpty { counts.append("\(status.staged.count) staged") }
                if !status.modified.isEmpty { counts.append("\(status.modified.count) modified") }
                if !status.untracked.isEmpty { counts.append("\(status.untracked.count) untracked") }
                if counts.isEmpty {
                    out.append("_No changes_")
                } else {
                    out.append(counts.joined(separator: " · "))
                }
            } else {
                out.append("_No status data_")
            }
            out.append("")
        }

        return out.joined(separator: "\n")
    }

    // MARK: Git Diff

    private static func gitPerFilePatchSummary(_ patch: ToolResultDTOs.GitToolReplyDTO.PrimaryArtifactsDTO.PerFilePatchDTO) -> String? {
        var parts: [String] = []
        if let status = patch.status, !status.isEmpty {
            parts.append(status)
        }
        if let additions = patch.additions {
            parts.append("+\(additions)")
        }
        if let deletions = patch.deletions {
            parts.append("-\(deletions)")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " ")
    }

    private static func gitPerFilePatchPreviewLines(
        patches: [ToolResultDTOs.GitToolReplyDTO.PrimaryArtifactsDTO.PerFilePatchDTO],
        limit: Int
    ) -> [String] {
        guard !patches.isEmpty else { return [] }
        let indexWidth = max(2, String(patches.map(\.jumpIndex).max() ?? 0).count)
        var lines: [String] = []
        lines.append("_Per-file patches below are selection-ready paths. They are not auto-selected, and you do not need to reconstruct the snapshot directory or `__` filename encoding._")
        for patch in patches.prefix(limit) {
            let idxText = String(format: "%0*d", indexWidth, patch.jumpIndex)
            let summarySuffix = gitPerFilePatchSummary(patch).map { " (\($0))" } ?? ""
            lines.append("- [\(idxText)] `\(patch.gitPath)`\(summarySuffix) → `\(patch.selectionPath)`")
        }
        if patches.count > limit {
            lines.append("- ...and \(patches.count - limit) more in `MAP.txt` under `SECTION: PER_FILE_PATCH_SELECTION_PATHS`")
        }
        return lines
    }

    private static func formatGitDiff(_ dto: ToolResultDTOs.GitToolReplyDTO, emitResources: Bool) -> [MCP.Tool.Content] {
        guard let diff = dto.diff else {
            return [.text(text: "## Git Diff ⚠️\nNo diff data available.", annotations: nil, _meta: nil)]
        }

        var out: [String] = []
        out.append("## Git Diff \(statusIcon(success: true))")
        if let worktree = dto.worktree, worktree.isWorktree {
            appendWorktreeInfo(&out, worktree: worktree)
        }
        out.append("**Compare**: \(diff.compare)")

        // Totals
        let totals = diff.totals
        out.append("**\(totals.files) file\(totals.files == 1 ? "" : "s")** (+\(totals.insertions) -\(totals.deletions))")

        // By status breakdown
        if let byStatus = diff.byStatus, !byStatus.isEmpty {
            let statusParts = byStatus.sorted(by: { $0.key < $1.key }).map { "\($0.key):\($0.value)" }
            out.append("Status: \(statusParts.joined(separator: " "))")
        }

        // Truncation note
        if diff.truncated == true, let note = diff.truncationNote {
            out.append("")
            out.append("> ⚠️ \(note)")
        }

        // Files list
        let isFullDetail = diff.detail == "full"
        if let files = diff.files, !files.isEmpty {
            out.append("")
            out.append("### Files")

            let maxFilesToShow = isFullDetail ? Int.max : 30
            for file in files.prefix(maxFilesToShow) {
                let ins = file.insertions ?? 0
                let del = file.deletions ?? 0
                out.append("• `\(file.path)` \(file.status) +\(ins) -\(del)")
            }
            if files.count > maxFilesToShow {
                out.append("_...and \(files.count - maxFilesToShow) more files_")
            }

            // Hunks (if detail: patches or full)
            let filesWithHunks = files.filter { $0.hunks != nil && !($0.hunks?.isEmpty ?? true) }
            if !filesWithHunks.isEmpty {
                out.append("")
                out.append("### Patches")

                // detail="full" lifts formatter caps; detail="patches" keeps them
                let maxFilesWithPatches = isFullDetail ? Int.max : 10
                let maxHunksPerFile = isFullDetail ? Int.max : 5
                for file in filesWithHunks.prefix(maxFilesWithPatches) {
                    guard let hunks = file.hunks, !hunks.isEmpty else { continue }
                    out.append("")
                    out.append("#### `\(file.path)`")
                    out.append("```diff")
                    for hunk in hunks.prefix(maxHunksPerFile) {
                        out.append(hunk.header)
                        out.append(hunk.patch)
                    }
                    if hunks.count > maxHunksPerFile {
                        out.append("... [\(hunks.count - maxHunksPerFile) more hunks]")
                    }
                    out.append("```")
                }
                if filesWithHunks.count > maxFilesWithPatches {
                    out.append("")
                    out.append("_Omitted patches for \(filesWithHunks.count - maxFilesWithPatches) more files_")
                }
            }
        }

        var blocks: [MCP.Tool.Content] = [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]

        // Artifacts section (when artifacts: true was used)
        if let snapshotId = dto.snapshotId {
            var artifactOut: [String] = []
            artifactOut.append("")
            artifactOut.append("### Snapshot")
            artifactOut.append("- **ID**: `\(snapshotId)`")
            // Include _git_data/ prefix so agents can construct full paths
            let gitDataDir = dto.snapshotDir.map { "_git_data/\($0)" }
            if let dir = gitDataDir {
                artifactOut.append("- **Dir**: `\(dir)`")
            }

            if let modeDetails = dto.modeDetails {
                artifactOut.append("- **Mode**: \(modeDetails)")
            }

            // Artifacts list with full selectable paths
            if let artifacts = dto.artifacts, let baseDir = gitDataDir {
                artifactOut.append("")
                artifactOut.append("**Artifacts**:")
                if let allPatch = artifacts.allPatch {
                    artifactOut.append("- all.patch: `\(baseDir)/\(allPatch)`")
                }
                if let perFilePatches = dto.primaryArtifacts?.perFilePatches, !perFilePatches.isEmpty {
                    artifactOut.append("- per-file: `\(baseDir)/diff/per-file/`")
                }
                artifactOut.append("- map: `\(baseDir)/\(artifacts.map)`")
            }
            if let primary = dto.primaryArtifacts {
                artifactOut.append("")
                artifactOut.append("**Primary review artifacts (auto-selected when possible):**")
                let autoSelected = Set(primary.autoSelected ?? [])
                let mapSuffix = autoSelected.contains(primary.map) ? " (auto-selected)" : ""
                artifactOut.append("- MAP.txt: `\(primary.map)`\(mapSuffix)")
                if let allPatch = primary.allPatch {
                    let allPatchSuffix = autoSelected.contains(allPatch) ? " (auto-selected)" : ""
                    artifactOut.append("- all.patch: `\(allPatch)`\(allPatchSuffix)")
                }
                if let perFilePatches = primary.perFilePatches, !perFilePatches.isEmpty {
                    artifactOut.append("")
                    artifactOut.append(contentsOf: gitPerFilePatchPreviewLines(patches: perFilePatches, limit: 10))
                }
            }

            blocks.append(.text(text: artifactOut.joined(separator: "\n"), annotations: nil, _meta: nil))

            // Inline map excerpt
            if let inline = dto.inline, !inline.mapExcerpt.isEmpty {
                var inlineOut: [String] = []
                inlineOut.append("")
                inlineOut.append("### MAP Excerpt")
                if inline.truncated {
                    inlineOut.append("_Showing \(inline.returnedLines) of \(inline.totalLines) lines_")
                }
                inlineOut.append("```text")
                inlineOut.append(inline.mapExcerpt)
                inlineOut.append("```")
                blocks.append(.text(text: inlineOut.joined(separator: "\n"), annotations: nil, _meta: nil))
            }
        }

        return blocks
    }

    // MARK: Git Diff Multi-root

    private static func formatGitDiffMulti(_ dto: ToolResultDTOs.GitToolReplyDTO, emitResources: Bool) -> [MCP.Tool.Content] {
        guard let repos = dto.repos, !repos.isEmpty else {
            return [.text(text: "## Git Diff \(statusIcon(success: true)) (0 repos)\nNo repo data available.", annotations: nil, _meta: nil)]
        }

        var out: [String] = []

        // Aggregate header
        if let aggregate = dto.aggregate {
            let repoCount = aggregate.repoCount ?? repos.count
            out.append("## Git Diff \(statusIcon(success: true)) (\(repoCount) repos)")

            if let totals = aggregate.totals {
                out.append("**Total: \(totals.files) file\(totals.files == 1 ? "" : "s")** (+\(totals.insertions) -\(totals.deletions))")
            }
            if let byStatus = aggregate.byStatus, !byStatus.isEmpty {
                let statusParts = byStatus.sorted(by: { $0.key < $1.key }).map { "\($0.key):\($0.value)" }
                out.append("Status: \(statusParts.joined(separator: " "))")
            }
            if let oneliner = aggregate.oneliner {
                out.append("_\(oneliner)_")
            }
        } else {
            out.append("## Git Diff \(statusIcon(success: true)) (\(repos.count) repos)")
        }

        out.append("")

        // Per-repo sections
        for repo in repos {
            let repoName = repo.repoName ?? repo.repoKey
            out.append("### \(repoName)")
            out.append("`\(repo.repoRoot)`")

            if let worktree = repo.worktree, worktree.isWorktree {
                appendWorktreeInfo(&out, worktree: worktree)
            }

            if let error = repo.error {
                out.append("❌ Error: \(error)")
                out.append("")
                continue
            }

            if let diff = repo.diff {
                out.append("**Compare**: \(diff.compare)")
                let totals = diff.totals
                out.append("**\(totals.files) file\(totals.files == 1 ? "" : "s")** (+\(totals.insertions) -\(totals.deletions))")

                if let byStatus = diff.byStatus, !byStatus.isEmpty {
                    let statusParts = byStatus.sorted(by: { $0.key < $1.key }).map { "\($0.key):\($0.value)" }
                    out.append("Status: \(statusParts.joined(separator: " "))")
                }

                // Files list (compact for multi-root)
                if let files = diff.files, !files.isEmpty {
                    let maxFilesToShow = 15
                    for file in files.prefix(maxFilesToShow) {
                        let ins = file.insertions ?? 0
                        let del = file.deletions ?? 0
                        out.append("• `\(file.path)` \(file.status) +\(ins) -\(del)")
                    }
                    if files.count > maxFilesToShow {
                        out.append("_...and \(files.count - maxFilesToShow) more files_")
                    }
                }
            }

            // Snapshot/artifacts info
            if let snapshotId = repo.snapshotId {
                out.append("")
                out.append("**Snapshot**: `\(snapshotId)`")
                // Include _git_data/ prefix so agents can construct full paths
                let gitDataDir = repo.snapshotDir.map { "_git_data/\($0)" }
                if let dir = gitDataDir {
                    out.append("**Dir**: `\(dir)`")
                }
                // Show key artifact paths for selection
                if let artifacts = repo.artifacts, let baseDir = gitDataDir {
                    out.append("**Artifacts** (use with `manage_selection`):")
                    out.append("- map: `\(baseDir)/\(artifacts.map)`")
                    if let allPatch = artifacts.allPatch {
                        out.append("- all.patch: `\(baseDir)/\(allPatch)`")
                    }
                    if let perFilePatches = repo.primaryArtifacts?.perFilePatches, !perFilePatches.isEmpty {
                        out.append("- per-file: `\(baseDir)/diff/per-file/`")
                    }
                }
                if let primary = repo.primaryArtifacts {
                    out.append("**Primary review artifacts**:")
                    let autoSelected = Set(primary.autoSelected ?? [])
                    let mapSuffix = autoSelected.contains(primary.map) ? " (auto-selected)" : ""
                    out.append("- MAP.txt: `\(primary.map)`\(mapSuffix)")
                    if let allPatch = primary.allPatch {
                        let allPatchSuffix = autoSelected.contains(allPatch) ? " (auto-selected)" : ""
                        out.append("- all.patch: `\(allPatch)`\(allPatchSuffix)")
                    }
                    if let perFilePatches = primary.perFilePatches, !perFilePatches.isEmpty {
                        out.append(contentsOf: gitPerFilePatchPreviewLines(patches: perFilePatches, limit: 5))
                    }
                }
            }

            // Inline map excerpt (abbreviated for multi-root)
            if let inline = repo.inline, !inline.mapExcerpt.isEmpty {
                let excerpt = inline.mapExcerpt
                out.append("")
                out.append("**MAP excerpt** (\(inline.returnedLines)/\(inline.totalLines) lines):")
                out.append("```")
                // Show first 20 lines for multi-root
                let lines = excerpt.components(separatedBy: "\n")
                for line in lines.prefix(20) {
                    out.append(line)
                }
                if lines.count > 20 {
                    out.append("... [\(lines.count - 20) more lines]")
                }
                out.append("```")
            }

            if let emptyReason = repo.emptyReason {
                out.append("_Empty: \(emptyReason)_")
            }

            out.append("")
        }

        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func appendWorktreeInfo(_ out: inout [String], worktree: ToolResultDTOs.GitToolReplyDTO.WorktreeDTO) {
        var label = "**Worktree**"
        if let name = worktree.worktreeName, !name.isEmpty {
            label += " `\(name)`"
        }
        let branch = worktree.worktreeBranch ?? "detached"
        let head = worktree.worktreeHead.map { "@\($0)" } ?? ""
        out.append("\(label): \(branch)\(head)")
        if let mainRoot = worktree.mainWorktreeRoot {
            var mainLine = "Main checkout: `\(mainRoot)`"
            if let mainBranch = worktree.mainBranch {
                let mainHead = worktree.mainHead.map { "@\($0)" } ?? ""
                mainLine += " (\(mainBranch)\(mainHead))"
            }
            out.append(mainLine)
        }
        out.append("")
    }

    // MARK: Git Log

    private static func formatGitLog(_ dto: ToolResultDTOs.GitToolReplyDTO) -> String {
        guard let log = dto.log else {
            return "## Git Log ⚠️\nNo log data available."
        }

        var out: [String] = []
        out.append("## Git Log \(statusIcon(success: true))")
        if let worktree = dto.worktree, worktree.isWorktree {
            appendWorktreeInfo(&out, worktree: worktree)
        }
        out.append("**\(log.commits.count) commit\(log.commits.count == 1 ? "" : "s")**")
        out.append("")

        for commit in log.commits {
            let stats = "+\(commit.insertions) -\(commit.deletions)"
            let files = "\(commit.filesChanged) file\(commit.filesChanged == 1 ? "" : "s")"
            // Truncate long messages
            let msg = commit.message.count > 72 ? String(commit.message.prefix(69)) + "..." : commit.message
            out.append("• `\(commit.shortSha)` \(msg)")
            out.append("  _\(commit.author), \(formatGitDate(commit.date))_ — \(files) \(stats)")
        }

        return out.joined(separator: "\n")
    }

    // MARK: Git Show

    private static func formatGitShow(_ dto: ToolResultDTOs.GitToolReplyDTO, emitResources: Bool) -> [MCP.Tool.Content] {
        guard let show = dto.show else {
            return [.text(text: "## Git Show ⚠️\nNo commit data available.", annotations: nil, _meta: nil)]
        }

        var out: [String] = []
        out.append("## Git Show \(statusIcon(success: true))")
        if let worktree = dto.worktree, worktree.isWorktree {
            appendWorktreeInfo(&out, worktree: worktree)
        }
        out.append("**Commit**: `\(show.sha)`")
        out.append("**Author**: \(show.author)")
        out.append("**Date**: \(formatGitDate(show.date))")
        out.append("")

        // Message
        let messageLines = show.message.components(separatedBy: "\n")
        if messageLines.count == 1 {
            out.append("**Message**: \(show.message)")
        } else {
            out.append("**Message**:")
            out.append("```text")
            out.append(show.message)
            out.append("```")
        }

        // Totals
        let totals = show.totals
        out.append("")
        out.append("**\(totals.files) file\(totals.files == 1 ? "" : "s")** (+\(totals.insertions) -\(totals.deletions))")

        // Files
        if let files = show.files, !files.isEmpty {
            out.append("")
            out.append("### Files")
            for file in files.prefix(30) {
                let ins = file.insertions ?? 0
                let del = file.deletions ?? 0
                out.append("• `\(file.path)` \(file.status) +\(ins) -\(del)")
            }
            if files.count > 30 {
                out.append("_...and \(files.count - 30) more_")
            }
        }

        // Hunks
        if let hunks = show.hunks, !hunks.isEmpty {
            out.append("")
            out.append("### Diff")
            out.append("```diff")
            for hunk in hunks.prefix(10) {
                out.append(hunk.header)
                out.append(hunk.patch)
            }
            if hunks.count > 10 {
                out.append("... [\(hunks.count - 10) more hunks]")
            }
            out.append("```")
        }

        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    // MARK: Git Blame

    private static func formatGitBlame(_ dto: ToolResultDTOs.GitToolReplyDTO) -> String {
        guard let blame = dto.blame else {
            return "## Git Blame ⚠️\nNo blame data available."
        }

        var out: [String] = []
        out.append("## Git Blame \(statusIcon(success: true))")
        if let worktree = dto.worktree, worktree.isWorktree {
            appendWorktreeInfo(&out, worktree: worktree)
        }
        out.append("**Path**: `\(blame.path)`")
        out.append("**Lines**: \(blame.lines.count)")
        out.append("")

        // Render as a table-like format
        out.append("```")
        for line in blame.lines.prefix(100) {
            let lineNum = String(format: "%4d", line.num)
            let sha = line.sha.prefix(7)
            let author = String(line.author.prefix(12)).padding(toLength: 12, withPad: " ", startingAt: 0)
            let date = formatGitDateShort(line.date)
            let content = truncateSnippetLine(line.content, limit: 80)
            out.append("\(lineNum) │ \(sha) │ \(author) │ \(date) │ \(content)")
        }
        if blame.lines.count > 100 {
            out.append("... [\(blame.lines.count - 100) more lines]")
        }
        out.append("```")

        return out.joined(separator: "\n")
    }

    // MARK: Git Date Helpers

    private static func formatGitDate(_ isoDate: String) -> String {
        // Try to parse ISO8601 and format nicely, fallback to raw string
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: isoDate) {
            let display = DateFormatter()
            display.dateStyle = .medium
            display.timeStyle = .short
            return display.string(from: date)
        }
        // Try without fractional seconds
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: isoDate) {
            let display = DateFormatter()
            display.dateStyle = .medium
            display.timeStyle = .short
            return display.string(from: date)
        }
        return isoDate
    }

    private static func formatGitDateShort(_ isoDate: String) -> String {
        // Short date only (for blame)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: isoDate) {
            let display = DateFormatter()
            display.dateFormat = "yyyy-MM-dd"
            return display.string(from: date)
        }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: isoDate) {
            let display = DateFormatter()
            display.dateFormat = "yyyy-MM-dd"
            return display.string(from: date)
        }
        // Fallback: try to extract just the date part
        if isoDate.count >= 10 {
            return String(isoDate.prefix(10))
        }
        return isoDate
    }
}
