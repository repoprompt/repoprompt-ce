import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptWorkspaceContext

package extension ToolOutputFormatter {
    // MARK: - Prompt

    static func formatPrompt(value: Value) -> [MCP.Tool.Content] {
        // Try envelope first (new format)
        if let envelope = value.decode(ToolResultDTOs.PromptToolEnvelope.self) {
            if let exportReply = envelope.export {
                return formatPromptExport(exportReply)
            } else if let promptReply = envelope.prompt {
                return formatPromptReply(promptReply)
            } else if let presetsList = envelope.presetsList {
                return formatPresetsList(presetsList.presets)
            } else if let selectedPreset = envelope.selectedPreset {
                return formatSelectedPreset(selectedPreset)
            }
        }
        // Fallback: try direct PromptExportReply (legacy)
        if let dto = value.decode(ToolResultDTOs.PromptExportReply.self) {
            return formatPromptExport(dto)
        }
        // Fallback: try direct PromptReply (legacy)
        if let dto = value.decode(ToolResultDTOs.PromptReply.self) {
            return formatPromptReply(dto)
        }
        return formatGeneric(value: value)
    }

    private static func formatPromptExport(_ dto: ToolResultDTOs.PromptExportReply) -> [MCP.Tool.Content] {
        var out: [String] = []
        out.reserveCapacity(10 + dto.files.count * 2)
        out.append("## Prompt Export \(statusIcon(success: true))")
        out.append("- **Path**: `\(dto.path)`")
        if let preset = dto.copyPreset {
            let kindInfo = preset.kind != nil ? " (\(preset.kind!))" : ""
            out.append("- **Copy Preset**: \(preset.name)\(kindInfo)")
        }
        out.append("- **Files**: \(dto.files.count)")
        out.append("- **Tokens**: \(formatTokenCount(dto.tokens))")
        out.append("- **Bytes**: \(dto.bytes)")
        if !dto.files.isEmpty {
            out.append("")
            out.append(contentsOf: selectionFolderGroupedLines(files: dto.files))
        }
        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func formatPresetsList(_ presets: [ToolResultDTOs.CopyPresetListItemDTO]) -> [MCP.Tool.Content] {
        var out: [String] = []
        out.reserveCapacity(presets.count * 4 + 5)
        out.append("## Copy Presets \(statusIcon(success: true))")
        out.append("**\(presets.count) presets available**")
        out.append("")

        for preset in presets {
            let icon = preset.icon ?? ""
            let kindInfo = preset.preset.kind != nil ? " (\(preset.preset.kind!))" : ""
            let builtInTag = preset.preset.isBuiltIn ? " [built-in]" : ""
            out.append("### \(icon) \(preset.preset.name)\(kindInfo)\(builtInTag)")
            out.append("- **ID**: `\(preset.preset.id)`")
            if let desc = preset.description, !desc.isEmpty {
                out.append("- \(desc)")
            }

            // Configuration summary
            var config: [String] = []
            if let includeFiles = preset.includeFiles {
                config.append("files: \(includeFiles ? "yes" : "no")")
            }
            if let codeMapUsage = preset.codeMapUsage, codeMapUsage != "auto" {
                config.append("codemap: \(codeMapUsage)")
            }
            if let fileTreeMode = preset.fileTreeMode, fileTreeMode != "auto" {
                config.append("tree: \(fileTreeMode)")
            }
            if let gitInclusion = preset.gitInclusion, gitInclusion != "none" {
                config.append("git: \(gitInclusion)")
            }
            if !config.isEmpty {
                out.append("- Config: \(config.joined(separator: ", "))")
            }
            out.append("")
        }

        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func formatSelectedPreset(_ preset: ToolResultDTOs.CopyPresetDescriptorDTO) -> [MCP.Tool.Content] {
        var out: [String] = []
        out.append("## Copy Preset Selected \(statusIcon(success: true))")
        let kindInfo = preset.kind != nil ? " (\(preset.kind!))" : ""
        let builtInTag = preset.isBuiltIn ? " [built-in]" : ""
        out.append("- **Preset**: \(preset.name)\(kindInfo)\(builtInTag)")
        out.append("- **ID**: `\(preset.id)`")
        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func formatPromptReply(_ dto: ToolResultDTOs.PromptReply) -> [MCP.Tool.Content] {
        var out: [String] = []
        out.reserveCapacity(18)
        out.append("## Prompt \(statusIcon(success: true))")
        out.append("- **Lines**: \(dto.lines)")

        // Preset information
        if let copyPresetName = dto.copyPresetName,
           let chatPresetName = dto.chatPresetName,
           let chatMode = dto.chatMode
        {
            out.append("")
            out.append("### Active Presets")
            out.append("- **Copy Preset**: \(copyPresetName)")
            out.append("- **Chat Preset**: \(chatPresetName)")
            out.append("- **Chat Mode**: \(chatMode)")
        }

        // Configuration breakdown
        if let includesFiles = dto.includesFiles {
            out.append("")
            out.append("### Configuration")

            // What's included
            var includes: [String] = []
            if includesFiles { includes.append("Files") }
            if dto.includesFileTree == true { includes.append("File Tree") }
            if dto.includesCodemaps == true { includes.append("Code Maps") }
            if dto.includesGitDiff == true { includes.append("Git Diff") }
            if dto.includesUserPrompt == true { includes.append("User Prompt") }
            if dto.includesMetaPrompts == true { includes.append("Meta Prompts") }
            if dto.includesStoredPrompts == true { includes.append("Stored Prompts") }

            if !includes.isEmpty {
                out.append("- **Includes**: \(includes.joined(separator: ", "))")
            }

            // Detailed settings
            if let fileTreeMode = dto.fileTreeMode {
                out.append("- **File Tree Mode**: \(fileTreeMode)")
            }
            if let codeMapUsage = dto.codeMapUsage, codeMapUsage != "none" {
                out.append("- **Code Map Usage**: \(codeMapUsage)")
            }
            if let gitInclusion = dto.gitInclusion, gitInclusion != "none" {
                out.append("- **Git Inclusion**: \(gitInclusion)")
            }
        }

        // Token counts
        if let effectiveTokens = dto.effectiveTokens {
            out.append("")
            out.append("### Token Counts")
            out.append("- **Effective Tokens**: \(effectiveTokens) (current context)")
            if let fullFilesTokens = dto.fullFilesTokens, fullFilesTokens != effectiveTokens {
                out.append("- **Full Files Tokens**: \(fullFilesTokens) (if full files included)")
            }
        }

        // Code maps — concise, consistent, not verbose here
        if let codeMapFileCount = dto.codeMapFileCount, codeMapFileCount > 0 {
            out.append("")
            out.append("### Code Maps")
            if let codeMapTokens = dto.codeMapTokens {
                out.append("- **Files**: \(codeMapFileCount) • **Tokens**: \(codeMapTokens)")
            } else {
                out.append("- **Files**: \(codeMapFileCount)")
            }
            // Deliberately avoid listing files here to keep this surface lean.
            out.append("- To see which files have codemaps, use `manage_selection` (op=`get`, view=`files`) or `workspace_context` (include=`[\"selection\",\"code\"]`) for more detail.")
        }

        // Prompt content
        if !dto.prompt.isEmpty {
            out.append("")
            out.append("### Prompt")
            out.append("```text\n\(dto.prompt)\n```")
        }

        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    static func formatCodeStructure(value: Value) -> [MCP.Tool.Content] {
        guard let dto = value.decode(ToolResultDTOs.CodeStructureReplyDTO.self) else {
            return formatGeneric(value: value)
        }
        let reply = formatCodeStructureReply(dto)
        guard let retries = dto.indexRetries, !retries.isEmpty else { return reply }
        let lines = ["### Index retry"] + retries.map { "- `\($0.root)`: \(codeStructureRetryOutcome($0))" }
        return [.text(text: lines.joined(separator: "\n"), annotations: nil, _meta: nil)] + reply
    }

    private static func codeStructureRetryOutcome(
        _ retry: ToolResultDTOs.CodeStructureReplyDTO.IndexRetryDTO
    ) -> String {
        switch retry.outcome {
        case "started": "retry started; call again shortly without `retry_indexing`"
        case "not_stopped": "nothing to retry; indexing has not stopped"
        case "paused": "not retried; the user paused Code Maps for this root"
        case "rate_limited":
            "not retried; already retried recently, try again in \(max(1, ((retry.retryAfterMilliseconds ?? 0) + 999) / 1000)) s"
        case "budget_limited": "the root exceeds an indexing resource limit. Reduce indexed scope or resource usage before reloading the root."
        default: "could not be retried"
        }
    }

    private static func formatCodeStructureReply(
        _ dto: ToolResultDTOs.CodeStructureReplyDTO
    ) -> [MCP.Tool.Content] {
        let allIssues = dto.issues + dto.roots.flatMap(\.issues)
        let stoppedRoots = dto.roots.filter { $0.index.state == .stopped }
        let answeredRoots = Set(dto.indexRetries?.map(\.root) ?? [])
        let externalEdgeCount = dto.roots.reduce(0) { count, root in
            count + root.edges.count(where: { $0.from != $0.to })
        }
        let relatedCount = dto.roots.reduce(0) { count, root in
            count + root.nodes.count(where: { $0.seed != true })
        }
        let hasUsefulResult = dto.summary.nodes > 0 || dto.summary.files > 0
        let resultSummary = codeStructureResultSummary(
            dto: dto,
            relatedCount: relatedCount,
            externalEdgeCount: externalEdgeCount
        )

        if dto.status == .unavailable {
            var out = ["## Code Structure ❌ unavailable — \(codeStructureUnavailableCause(issues: allIssues))"]
            if let requested = allIssues.first(where: { $0.code == "path_not_found" })?.path {
                out.append("- Requested: `\(requested)`")
            }
            let incompleteRoots = dto.roots.filter { $0.index.state == .incomplete }
            for root in incompleteRoots {
                if let issue = root.issues.first(where: { $0.code == "files_excluded" }) {
                    out.append("- \(root.root) — \(issue.message)")
                }
            }
            if !incompleteRoots.isEmpty, stoppedRoots.isEmpty, !allIssues.contains(where: { $0.code == "path_not_found" }) {
                if incompleteRoots.contains(where: { !answeredRoots.contains($0.root) }) {
                    out.append("- Use `retry_indexing: true` to recheck skipped files now.")
                }
            } else if stoppedRoots.isEmpty || stoppedRoots.contains(where: { !answeredRoots.contains($0.root) }) {
                out.append("- \(codeStructureUnavailableAction(issues: allIssues))")
            }
            if dto.worktreeScope != nil {
                out.append("- Scope: session-bound worktree. Displayed paths use logical/canonical roots; codemap scans use the bound checkout.")
            }
            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }

        if dto.status == .pending, !hasUsefulResult {
            let path = codeStructurePendingSeedPath(dto: dto, issues: allIssues)
            var out = stoppedRoots.isEmpty ? [
                "## Code Structure ⏳ pending — `\(path)` is not in the code graph yet",
                "- Retry shortly. If this persists, the file may be excluded or of an unsupported type."
            ] : [
                "## Code Structure ⏳ pending — active roots are still indexing; other roots stopped",
                "- Waiting for `\(path)`. Retry shortly for active roots only."
            ]
            for root in stoppedRoots {
                out.append("- Stopped `\(root.root)`: \(codeStructureUnavailableCause(issues: root.issues)).")
                if !answeredRoots.contains(root.root) {
                    out.append("- \(codeStructureUnavailableAction(issues: root.issues))")
                }
            }
            if dto.worktreeScope != nil {
                if dto.roots.count == 1, let root = dto.roots.first {
                    out.append(codeStructureRootDeclaration(root.root, scope: dto.worktreeScope))
                } else {
                    out.append("- Scope: session-bound worktree. Displayed paths use logical/canonical roots; codemap scans use the bound checkout.")
                }
            }
            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }

        let graphTruncated = dto.roots.contains { $0.truncated != nil }
        var out: [String]
        switch dto.status {
        case .ok:
            let suffix = hasUsefulResult ? " — \(resultSummary)" : ""
            out = ["## Code Structure ✅\(suffix)"]
        case .partial, .pending:
            let incompleteOnly = dto.issues.isEmpty && dto.roots.allSatisfy { root in
                root.status == .ok || root.index.state == .incomplete && !root.issues.contains(where: \.retryable)
            }
            var title = if incompleteOnly {
                "## Code Structure ⚠️ partial — some files could not be indexed"
            } else if stoppedRoots.isEmpty {
                "## Code Structure ⚠️ partial — a retry may return more relationships"
            } else {
                "## Code Structure ⚠️ partial — indexing stopped; committed relationships remain available"
            }
            if graphTruncated {
                title += "; \(codeStructureSizeAction(size: dto.size))"
            }
            out = [title]
            if hasUsefulResult { out.append("- Result: \(resultSummary)") }
            if !stoppedRoots.isEmpty {
                let stopIssues = stoppedRoots.flatMap(\.issues)
                out.append("- \(codeStructureUnavailableCause(issues: stopIssues)).")
                if stoppedRoots.contains(where: { !answeredRoots.contains($0.root) }) {
                    out.append("- \(codeStructureUnavailableAction(issues: stopIssues))")
                }
                if dto.roots.contains(where: { $0.index.state == .indexing }) {
                    out.append("- Other roots are still indexing.")
                }
            }
        case .unavailable:
            preconditionFailure("Unavailable replies return above")
        }

        if dto.roots.count == 1, let root = dto.roots.first {
            out.append(codeStructureRootDeclaration(root.root, scope: dto.worktreeScope))
        } else if !dto.roots.isEmpty {
            let counts = Dictionary(grouping: dto.roots, by: \.status)
                .map { "\($0.value.count) \($0.key.rawValue)" }
                .sorted()
                .joined(separator: ", ")
            out.append("- Roots: \(dto.roots.count) (\(counts))")
        }
        if dto.worktreeScope != nil {
            out.append("- Scope: session-bound worktree. Displayed paths use logical/canonical roots; codemap scans use the bound checkout.")
        }

        for root in dto.roots {
            let rootFiles = dto.files.filter { codeStructurePath($0.path, belongsTo: root.root) }
            let externalEdges = root.edges.filter { $0.from != $0.to }
            let singleEdgeNeedsAttribution = externalEdges.count == 1
                && (root.seeds.count > 1 || root.nodes.count > 2)
            let shouldRenderGraph = rootFiles.isEmpty || externalEdges.count > 1
                || externalEdges.contains(where: { $0.ambiguous == true })
                || singleEdgeNeedsAttribution
            if dto.roots.count > 1 {
                out.append("")
                out.append("### \(codeStructureRootDeclaration(root.root, scope: dto.worktreeScope, bullet: false))")
            }
            if shouldRenderGraph, !root.nodes.isEmpty || !externalEdges.isEmpty {
                out.append("")
                out.append(dto.roots.count == 1 ? "### Graph" : "#### Graph")
                appendCodeStructureGraph(root: root, edges: externalEdges, to: &out)
            }
            let renderedPaths = Set(rootFiles.map(\.path))
            let omittedSignatureNodes = root.nodes.filter { !renderedPaths.contains($0.path) }
            let rootIssues = dto.issues + root.issues
            let signatureOmissionReported = rootIssues.contains { $0.code.hasPrefix("signature_") }
            if !rootFiles.isEmpty || signatureOmissionReported && !omittedSignatureNodes.isEmpty {
                out.append("")
                out.append(dto.roots.count == 1 ? "### Signatures" : "#### Signatures")
                appendCodeStructureSignatures(root: root.root, files: rootFiles, to: &out)
                if signatureOmissionReported, !omittedSignatureNodes.isEmpty {
                    let shown = omittedSignatureNodes.prefix(3).map {
                        "`\(codeStructureRelativePath($0.path, root: root.root))`"
                    }.joined(separator: ", ")
                    let remainder = omittedSignatureNodes.count > 3 ? " … +\(omittedSignatureNodes.count - 3) more" : ""
                    var omission = "- Omitted (\(omittedSignatureNodes.count)): \(shown)\(remainder)"
                    if rootIssues.contains(where: { $0.code == "signature_size_limit" }) {
                        omission += " — \(codeStructureSizeAction(size: dto.size))"
                    }
                    out.append(omission)
                }
            }
        }

        let unmatchedFiles = dto.files.filter { file in
            !dto.roots.contains(where: { codeStructurePath(file.path, belongsTo: $0.root) })
        }
        if !unmatchedFiles.isEmpty {
            out.append("")
            out.append("### Signatures")
            appendCodeStructureSignatures(root: nil, files: unmatchedFiles, to: &out)
        }

        let visibleIssues = allIssues.filter {
            !codeStructureIssueIsPresentedElsewhere($0)
        }
        let hasDiagnostics = !visibleIssues.isEmpty || dto.roots.contains { root in
            root.truncated != nil || hasUsefulResult && root.seeds.contains(where: { $0.state != .covered })
        }
        if hasDiagnostics {
            out.append("")
            out.append("### Diagnostics")
            appendCodeStructureDiagnostics(dto: dto, visibleIssues: visibleIssues, to: &out)
        }
        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func codeStructureResultSummary(
        dto: ToolResultDTOs.CodeStructureReplyDTO,
        relatedCount: Int,
        externalEdgeCount: Int
    ) -> String {
        var summary = "\(dto.summary.seeds) seed\(dto.summary.seeds == 1 ? "" : "s")"
        if relatedCount > 0 { summary += " + \(relatedCount) related" }
        summary += " • \(externalEdgeCount) edge\(externalEdgeCount == 1 ? "" : "s")"
        if dto.summary.files > 0 {
            summary += " • signatures \(dto.summary.files) file\(dto.summary.files == 1 ? "" : "s"), \(dto.summary.tokens) tokens"
        }
        return summary
    }

    private static func codeStructurePendingSeedPath(
        dto: ToolResultDTOs.CodeStructureReplyDTO,
        issues: [ToolResultDTOs.CodeStructureReplyDTO.IssueDTO]
    ) -> String {
        for root in dto.roots {
            if let seed = root.seeds.first(where: { $0.state != .covered }) {
                return codeStructureRelativePath(seed.path, root: root.root)
            }
        }
        if let issuePath = issues.compactMap(\.path).first {
            if let root = dto.roots.first(where: { codeStructurePath(issuePath, belongsTo: $0.root) }) {
                return codeStructureRelativePath(issuePath, root: root.root)
            }
            return issuePath
        }
        return "requested seed"
    }

    private static func codeStructureUnavailableCause(
        issues: [ToolResultDTOs.CodeStructureReplyDTO.IssueDTO]
    ) -> String {
        if let terminal = issues.first(where: { $0.code == "graph_budget_exhausted" })
            ?? issues.first(where: { $0.code == "graph_retry_exhausted" || $0.code == "graph_worker_recovery_exhausted" })
        {
            return codeStructureSentenceFragment(terminal.message)
        }
        if issues.contains(where: { $0.code == "path_not_found" }) {
            return "no requested path resolved"
        }
        if issues.contains(where: { $0.code == "codemaps_disabled" }) {
            return "codemap generation is disabled"
        }
        if issues.contains(where: { $0.code == "git_root_unavailable" }) {
            return "requested root is unavailable"
        }
        return issues.first.map { codeStructureSentenceFragment($0.message) } ?? "code structure is unavailable"
    }

    private static func codeStructureUnavailableAction(
        issues: [ToolResultDTOs.CodeStructureReplyDTO.IssueDTO]
    ) -> String {
        if issues.contains(where: { $0.code == "graph_budget_exhausted" }) {
            return "This generation cannot be resumed with Retry. Reduce indexed scope or resource usage before reloading the root."
        }
        if issues.contains(where: { $0.code == "graph_retry_exhausted" || $0.code == "graph_worker_recovery_exhausted" }) {
            return "Call again with `retry_indexing: true`, or use Code Map Retry, to restart indexing now; polling cannot restart it."
        }
        if issues.contains(where: { $0.code == "path_not_found" }) {
            return "Check spelling with get_file_tree, then retry root-relative or root-prefixed."
        }
        if issues.contains(where: { $0.code == "codemaps_disabled" }) {
            return "Enable codemaps, then retry."
        }
        if issues.contains(where: { $0.code == "git_root_unavailable" }) {
            return "Resolve the reported root issue, then retry."
        }
        return "Resolve the reported issue, then retry."
    }

    private static func codeStructureSizeAction(size: WorkspaceCodemapGraphOutputSize) -> String {
        switch size {
        case .small: "rerun with size: medium"
        case .medium: "rerun with size: large"
        case .large: "narrow paths or reduce depth; size is already large"
        }
    }

    private static func appendCodeStructureGraph(
        root: ToolResultDTOs.CodeStructureReplyDTO.RootDTO,
        edges: [ToolResultDTOs.CodeStructureReplyDTO.EdgeDTO],
        to output: inout [String]
    ) {
        let relativeNodes = root.nodes.map { codeStructureRelativePath($0.path, root: root.root) }
        let relativeEdges = edges.flatMap {
            [codeStructureRelativePath($0.from, root: root.root), codeStructureRelativePath($0.to, root: root.root)]
        }
        let base = codeStructureSharedBase(paths: relativeNodes + relativeEdges)
        if let base { output.append("Base: `\(base)`") }

        let outgoing = Dictionary(grouping: edges, by: \.from)
        let connectedPaths = Set(edges.flatMap { [$0.from, $0.to] })
        for node in root.nodes {
            let source = codeStructureCompactPath(node.path, root: root.root, base: base)
            if let nodeEdges = outgoing[node.path], !nodeEdges.isEmpty {
                let role = node.seed == true ? " (seed)" : ""
                output.append("- `\(source)`\(role) → uses:")
                for edge in nodeEdges {
                    let target = codeStructureCompactPath(edge.to, root: root.root, base: base)
                    let symbols = edge.symbols.isEmpty ? "" : " — \(edge.symbols.joined(separator: ", "))"
                    let ambiguous = edge.ambiguous == true ? " (ambiguous)" : ""
                    output.append("  - `\(target)`\(symbols)\(ambiguous)")
                }
            } else if !connectedPaths.contains(node.path) {
                let role = node.seed == true ? " (seed)" : ""
                output.append("- `\(source)`\(role) — no relationships returned")
            }
        }
    }

    private static func appendCodeStructureSignatures(
        root: String?,
        files: [ToolResultDTOs.CodeStructureReplyDTO.FileDTO],
        to output: inout [String]
    ) {
        let relativePaths = files.map { file in
            root.map { codeStructureRelativePath(file.path, root: $0) } ?? file.path
        }
        let base = codeStructureSharedBase(paths: relativePaths)
        if let base { output.append("Base: `\(base)`") }
        for file in files {
            let relativePath = root.map { codeStructureRelativePath(file.path, root: $0) } ?? file.path
            let path = codeStructureStripBase(relativePath, base: base)
            let role: String = if file.role == "seed" {
                "seed"
            } else if !file.reachedBy.isEmpty {
                file.reachedBy.joined(separator: "/") + ", depth \(file.depth)"
            } else {
                "related, depth \(file.depth)"
            }
            output.append("#### `\(path)` — \(role) • \(file.tokens) tokens")
            output.append("```text\n\(codeStructureSignatureContent(file.content, path: file.path))\n```")
        }
    }

    private static func appendCodeStructureDiagnostics(
        dto: ToolResultDTOs.CodeStructureReplyDTO,
        visibleIssues: [ToolResultDTOs.CodeStructureReplyDTO.IssueDTO],
        to output: inout [String]
    ) {
        let multipleRoots = dto.roots.count > 1
        let hasUsefulResult = dto.summary.nodes > 0 || dto.summary.files > 0
        for root in dto.roots {
            let label = multipleRoots ? "`\(root.root)` " : ""
            if hasUsefulResult {
                for seed in root.seeds where seed.state != .covered {
                    let path = codeStructureRelativePath(seed.path, root: root.root)
                    output.append("- \(label)Seed `\(path)` returned nothing — excluded or unsupported type")
                }
            }
            if let truncated = root.truncated {
                output.append("- \(label)Truncated: \(truncated.droppedNodes) files dropped")
            }
        }

        for issue in visibleIssues {
            var detail = "- \(codeStructureSentenceFragment(issue.message))"
            if let issuePath = issue.path {
                let root = dto.roots.first(where: { codeStructurePath(issuePath, belongsTo: $0.root) })?.root
                let path = root.map { codeStructureRelativePath(issuePath, root: $0) } ?? issuePath
                detail += " [`\(path)`]"
            }
            output.append(detail)
        }
    }

    private static func codeStructureIssueIsPresentedElsewhere(
        _ issue: ToolResultDTOs.CodeStructureReplyDTO.IssueDTO
    ) -> Bool {
        switch issue.code {
        case "codemaps_disabled", "empty_seeds", "git_root_unavailable", "graph_deadline",
             "graph_indexing", "graph_revalidation_failed", "graph_revoked", "graph_size_limit",
             "graph_unavailable", "path_not_found", "seed_excluded", "seed_fenced", "seed_not_indexed",
             "seed_pending", "signature_pending", "signature_publication_stale", "signature_size_limit",
             "signature_unavailable", "updates_pending", "watcher_gap_reconciling":
            true
        default:
            false
        }
    }

    private static func codeStructureSentenceFragment(_ message: String) -> String {
        message.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".;")))
    }

    private static func codeStructureRootDeclaration(
        _ root: String,
        scope: ToolResultDTOs.WorktreeScopeDTO?,
        bullet: Bool = true
    ) -> String {
        var declaration = "\(bullet ? "- Root " : "Root ")`\(root)` — paths below are root-relative"
        if let mapping = scope?.rootMappings.first(where: { $0.logicalRootName == root }) {
            var details = ["worktree `\(mapping.worktreeID)`"]
            if let branch = nonEmpty(mapping.branch) { details.append("branch `\(branch)`") }
            if let label = nonEmpty(mapping.label) { details.append("label `\(label)`") }
            declaration += "; session-bound \(details.joined(separator: ", "))"
        }
        return declaration
    }

    private static func codeStructurePath(_ path: String, belongsTo root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    private static func codeStructureRelativePath(_ path: String, root: String) -> String {
        guard codeStructurePath(path, belongsTo: root) else { return path }
        if path == root { return "." }
        return String(path.dropFirst(root.count + 1))
    }

    private static func codeStructureCompactPath(_ path: String, root: String, base: String?) -> String {
        codeStructureStripBase(codeStructureRelativePath(path, root: root), base: base)
    }

    private static func codeStructureStripBase(_ path: String, base: String?) -> String {
        guard let base, path.hasPrefix(base) else { return path }
        return String(path.dropFirst(base.count))
    }

    private static func codeStructureSharedBase(paths: [String]) -> String? {
        let unique = Array(Set(paths)).sorted()
        guard unique.count >= 2 else { return nil }
        let components = unique.map { $0.split(separator: "/").map(String.init) }
        guard let first = components.first else { return nil }
        var prefix = Array(first.dropLast())
        guard !prefix.isEmpty else { return nil }
        for pathComponents in components.dropFirst() {
            let directory = pathComponents.dropLast()
            prefix = Array(zip(prefix, directory).prefix(while: { $0.0 == $0.1 }).map(\.0))
            if prefix.isEmpty { return nil }
        }
        let base = prefix.joined(separator: "/") + "/"
        let compacted = unique.map { codeStructureStripBase($0, base: base) }
        guard Set(compacted).count == unique.count else { return nil }
        let savedCharacters = base.count * unique.count - base.count - 9
        return savedCharacters >= 40 ? base : nil
    }

    private static func codeStructureSignatureContent(_ content: String, path: String) -> String {
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first.map(String.init) == "File: \(path)" else { return content }
        return lines.dropFirst().joined(separator: "\n")
    }

    // (Removed) formatTokenStats – token stats are part of workspace_context

    static func formatListModels(value: Value) -> [MCP.Tool.Content] {
        if let dto = value.decode(ToolResultDTOs.ListModelsReply.self) {
            var out: [String] = []
            out.append("## Models \(statusIcon(success: !dto.models.isEmpty))")
            out.append("- **Count**: \(dto.models.count)")
            if !dto.models.isEmpty {
                out.append("")
                for m in dto.models {
                    let modesText: String
                    if let sm = m.supportedModes {
                        var modes: [String] = []
                        if sm.chat { modes.append("chat") }
                        if sm.plan { modes.append("plan") }
                        if sm.review { modes.append("review") }
                        modesText = modes.isEmpty ? "unknown" : modes.joined(separator: ", ")
                    } else {
                        modesText = "unknown"
                    }
                    let descText = (m.description?.isEmpty == false) ? " — \(m.description!)" : ""
                    out.append("- `\(m.id)`: \(m.name) — modes: \(modesText)\(descText)")
                }
            }
            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }
        // Fallbacks: legacy plain list string or array
        if let s = value.stringValue {
            return [.text(text: "## Models \(statusIcon(success: !s.isEmpty))\n\(s)", annotations: nil, _meta: nil)]
        }
        if case let .array(arr) = value {
            let entries: [(id: String, name: String, desc: String?)] = arr.compactMap { v in
                if let o = v.objectValue {
                    let id = o["id"]?.stringValue ?? ""
                    let name = o["name"]?.stringValue ?? ""
                    let desc = o["description"]?.stringValue
                    if id.isEmpty, name.isEmpty { return nil }
                    return (id, name, desc)
                }
                return nil
            }
            if !entries.isEmpty {
                let text = models(entries)
                return [.text(text: text, annotations: nil, _meta: nil)]
            }
        }
        return formatGeneric(value: value)
    }

    static func tokenAccountingSummaryText(_ accounting: ToolResultDTOs.TokenAccountingDTO) -> String {
        var text = "\(accounting.status) from \(accounting.source)"
        if accounting.refreshPending {
            text += "; refresh pending"
        }
        if let incomplete = accounting.incompleteComponents, !incomplete.isEmpty {
            text += "; incomplete: \(incomplete.joined(separator: ", "))"
        }
        return text
    }

    static func selectionTokenTotalIsPending(
        totalTokens: Int?,
        fileCount: Int,
        accounting: ToolResultDTOs.TokenAccountingDTO?
    ) -> Bool {
        guard fileCount > 0 || accounting?.incompleteComponents?.contains("files") == true else { return false }
        guard totalTokens.map({ $0 == 0 }) ?? true else { return false }
        guard let accounting else { return false }
        if accounting.status == "incomplete" { return true }
        if accounting.incompleteComponents?.isEmpty == false { return true }
        let pendingSources: Set = [
            "active_tab_published",
            "bound_tab_cached_state",
            "bound_tab_cache"
        ]
        return accounting.refreshPending && pendingSources.contains(accounting.source)
    }

    /// Formats a SelectionReply to a string for embedding in other responses
    static func formatSelectionReplyToString(_ dto: ToolResultDTOs.SelectionReply) -> String {
        var out: [String] = []
        let fileCount = dto.files?.count ?? 0
        let rangeLookup = selectionRangeLookup(from: dto.fileSlices)
        out.reserveCapacity(12 + fileCount * 3)

        if let summary = dto.summary {
            let totalCount = summary.fullCount + summary.sliceCount + summary.codemapCount
            let countBreakdown = selectionCountBreakdownText(summary)
            if totalCount > 0 {
                if countBreakdown.isEmpty {
                    out.append("- Files: \(totalCount) total")
                } else {
                    out.append("- Files: \(totalCount) total (\(countBreakdown))")
                }
            }
            let totalTokens = dto.totalTokens ?? (summary.fullTokens + summary.sliceTokens + summary.codemapTokens)
            if selectionTokenTotalIsPending(
                totalTokens: totalTokens,
                fileCount: fileCount,
                accounting: dto.tokenAccounting
            ) {
                out.append("- Total tokens: pending (Auto view)")
            } else {
                out.append("- Total tokens: \(totalTokens) (Auto view)")
            }
            let tokenBreakdown = selectionTokenBreakdownText(summary)
            if !tokenBreakdown.isEmpty {
                out.append("- Token breakdown: \(tokenBreakdown)")
            }
        } else {
            if let files = dto.files {
                out.append("- Files: \(files.count)")
            }
            if let total = dto.totalTokens {
                if selectionTokenTotalIsPending(
                    totalTokens: total,
                    fileCount: fileCount,
                    accounting: dto.tokenAccounting
                ) {
                    out.append("- Total tokens: pending (Auto view)")
                } else {
                    out.append("- Total tokens: \(total) (Auto view)")
                }
            }
        }

        if let accounting = dto.tokenAccounting {
            out.append("- Token accounting: \(tokenAccountingSummaryText(accounting))")
        }

        // Copy preset effect (only if it differs from auto)
        if let copyMode = dto.userCopyCodeMapUsage, copyMode != "auto", let files = dto.files {
            // Count files that would be included in copy preset (not hidden)
            let copyFileCount = files.count(where: { file in
                if let cp = file.copyPreset, cp.renderMode == "hidden" {
                    return false
                }
                return true
            })

            if let copyTokens = dto.userCopyTokens {
                let delta = copyTokens - (dto.totalTokens ?? 0)
                let deltaText = delta < 0 ? "down ~\(formatTokenCount(-delta))" : "up ~\(formatTokenCount(delta))"
                out.append("- Copy preset: \(copyMode) • \(copyFileCount) files • ~\(formatTokenCount(copyTokens)) tokens (\(deltaText))")
            } else {
                out.append("- Copy preset: \(copyMode) • \(copyFileCount) files")
            }
        }

        if let files = dto.files, !files.isEmpty {
            out.append("")
            out.append("### Files")
            out.append(contentsOf: selectionFolderGroupedLines(files: files, rangeLookup: rangeLookup))
        } else if let slices = dto.fileSlices, !slices.isEmpty {
            out.append("")
            out.append("### Selection Slices")
            out.append(contentsOf: selectionSlicesLines(slices: slices))
        }

        return out.joined(separator: "\n")
    }

    static func formatManageSelection(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        if let dto = value.decode(ToolResultDTOs.SelectionReply.self) {
            var out: [String] = []
            let fileCount = dto.files?.count ?? 0
            let blockCount = dto.blocks?.count ?? 0
            out.reserveCapacity(20 + fileCount * 4 + blockCount)

            // Compute totals
            let fileTokens = dto.totalTokens ?? 0
            let autoTotal = dto.tokenStats?.total ?? fileTokens
            let copyPresetTokens = dto.userCopyTokens ?? fileTokens
            let otherTokens = autoTotal - fileTokens // prompt + tree + meta + git
            let actualTotal = copyPresetTokens + otherTokens
            let copyMode = dto.userCopyCodeMapUsage ?? "auto"
            let isNonAutoMode = copyMode != "auto"

            let totalPending = selectionTokenTotalIsPending(
                totalTokens: actualTotal,
                fileCount: fileCount,
                accounting: dto.tokenAccounting
            )
            let autoFileTokensPending = selectionTokenTotalIsPending(
                totalTokens: fileTokens,
                fileCount: fileCount,
                accounting: dto.tokenAccounting
            )

            // Header
            out.append("## Selection \(statusIcon(success: true))")
            if totalPending {
                out.append("**Token accounting pending**")
            } else {
                out.append("**\(formatTokenCount(actualTotal)) total tokens**")
            }
            if let accounting = dto.tokenAccounting {
                out.append("Token accounting: \(tokenAccountingSummaryText(accounting))")
            }

            if let ts = dto.tokenStats {
                out.append("")

                // Count visible vs hidden files
                let visibleFiles = dto.files?.count(where: { file in
                    if let cp = file.copyPreset, cp.renderMode == "hidden" { return false }
                    return true
                }) ?? fileCount
                let hiddenFiles = fileCount - visibleFiles

                // Files section - show what's actually in the prompt
                if isNonAutoMode {
                    // Show actual file tokens based on user's mode
                    var fileDesc = "\(visibleFiles) file\(visibleFiles == 1 ? "" : "s")"
                    if hiddenFiles > 0 {
                        fileDesc += ", \(hiddenFiles) hidden"
                    }
                    if selectionTokenTotalIsPending(
                        totalTokens: copyPresetTokens,
                        fileCount: visibleFiles,
                        accounting: dto.tokenAccounting
                    ) {
                        out.append("Files: pending (\(fileDesc))")
                    } else {
                        out.append("Files: \(formatTokenCount(copyPresetTokens)) (\(fileDesc))")
                    }

                    // Show auto view as reference for MCP tools
                    let hasFilesBreakdown = (ts.filesContent != nil && ts.filesContent! > 0) || (ts.codemaps != nil && ts.codemaps! > 0)
                    if hasFilesBreakdown {
                        var parts: [String] = []
                        if let fc = ts.filesContent, fc > 0 { parts.append("\(formatTokenCount(fc)) full") }
                        if let cm = ts.codemaps, cm > 0 { parts.append("\(formatTokenCount(cm)) codemaps") }
                        out.append("  (auto view: \(formatTokenCount(ts.files)) = \(parts.joined(separator: " + ")))")
                    }
                } else {
                    // Auto mode - show breakdown directly
                    let hasFilesBreakdown = (ts.filesContent != nil && ts.filesContent! > 0) || (ts.codemaps != nil && ts.codemaps! > 0)
                    if autoFileTokensPending {
                        out.append("Files: pending (\(fileCount) file\(fileCount == 1 ? "" : "s"))")
                    } else if hasFilesBreakdown {
                        var parts: [String] = []
                        if let fc = ts.filesContent, fc > 0 { parts.append("\(formatTokenCount(fc)) full") }
                        if let cm = ts.codemaps, cm > 0 { parts.append("\(formatTokenCount(cm)) codemaps") }
                        out.append("Files: \(formatTokenCount(ts.files)) (\(parts.joined(separator: " + ")))")
                    } else if ts.files > 0 {
                        out.append("Files: \(formatTokenCount(ts.files))")
                    }
                }

                // Other components (compact single line)
                var otherParts: [String] = []
                if let prompt = ts.prompt, prompt > 0 { otherParts.append("prompt \(formatTokenCount(prompt))") }
                if let fileTree = ts.fileTree, fileTree > 0 { otherParts.append("tree \(formatTokenCount(fileTree))") }
                if let meta = ts.meta, meta > 0 { otherParts.append("stored \(formatTokenCount(meta))") }
                if let git = ts.git, git > 0 { otherParts.append("git \(formatTokenCount(git))") }
                if !otherParts.isEmpty {
                    out.append("Other: \(otherParts.joined(separator: ", "))")
                }

                // Mode explanation (only for non-auto modes)
                if isNonAutoMode {
                    out.append("")
                    switch copyMode {
                    case "selected":
                        out.append("_Mode: \(copyMode) — files with codemaps render as codemaps; codemap-only files hidden_")
                    case "complete":
                        out.append("_Mode: \(copyMode) — all files with codemaps render as codemaps_")
                    case "none":
                        out.append("_Mode: \(copyMode) — full file content only, no codemaps_")
                    default:
                        out.append("_Mode: \(copyMode)_")
                    }
                }
            }

            // Invalid paths
            if let invalid = dto.invalidPaths, !invalid.isEmpty {
                out.append("")
                for p in invalid {
                    out.append("Invalid: \(p)")
                }
            }

            let rangeLookup = selectionRangeLookup(from: dto.fileSlices)

            // Folder-grouped file listing
            if let files = dto.files, !files.isEmpty {
                out.append("")
                out.append(contentsOf: selectionFolderGroupedLines(files: files, rangeLookup: rangeLookup))
            } else if let slices = dto.fileSlices, !slices.isEmpty {
                out.append("")
                out.append("### Selection Slices")
                out.append(contentsOf: selectionSlicesLines(slices: slices))
            }

            // Code maps summary (if present)
            if let cs = dto.codeStructure, cs.fileCount > 0 || hasSelectedCodeStructureDiagnostics(cs) {
                out.append("")
                out.append("Code Maps: \(cs.fileCount) files")
                out.append(contentsOf: selectedCodeStructureDiagnosticLines(cs, bulletIndent: "  "))
            }

            // File content blocks (if requested)
            if let blocks = dto.blocks, !blocks.isEmpty {
                out.append("")
                out.append("---")
                out.append(blocks.joined(separator: "\n\n"))
            }

            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }
        // Fallbacks unchanged…
        if case let .object(obj) = value {
            var out: [String] = []
            out.append("## Selection")
            if let status = obj["status"]?.stringValue { out.append("Status: \(status)") }
            if let total = obj["total_tokens"]?.intValue ?? Int(obj["totalTokens"]?.stringValue ?? "") {
                out.append("Total tokens: \(total)")
            }
            if let filesArr = obj["files"]?.arrayValue {
                out.append("Files: \(filesArr.count)")
                out.append("")
                for v in filesArr {
                    if let o = v.objectValue {
                        let p = o["path"]?.stringValue ?? ""
                        let t = o["tokens"]?.intValue ?? 0
                        if !p.isEmpty { out.append("  \(p) \u{2014} \(t) tokens") }
                    } else if let p = v.stringValue {
                        out.append("  \(p)")
                    }
                }
            }
            if let invalidArr = obj["invalid_paths"]?.arrayValue, !invalidArr.isEmpty {
                out.append("")
                for v in invalidArr {
                    if let p = v.stringValue { out.append("Invalid: \(p)") }
                }
            }
            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }
        if let s = value.stringValue {
            return [.text(text: "## Selection\n\(s)", annotations: nil, _meta: nil)]
        }
        return formatGeneric(value: value)
    }

    private static func hasSelectedCodeStructureDiagnostics(_ codeStructure: ToolResultDTOs.SelectedCodeStructureDTO) -> Bool {
        codeStructure.pendingPaths?.isEmpty == false
            || codeStructure.unmappedPaths?.isEmpty == false
            || (codeStructure.omittedCount ?? 0) > 0
            || (codeStructure.omittedTotal ?? 0) > 0
            || (codeStructure.tokenBudgetOmittedCount ?? 0) > 0
            || codeStructure.tokenBudgetHit == true
    }

    static func selectedCodeStructureDiagnosticLines(
        _ codeStructure: ToolResultDTOs.SelectedCodeStructureDTO,
        summaryPrefix: String = "",
        summarySuffix: String = "",
        bulletIndent: String
    ) -> [String] {
        var lines: [String] = []
        if let pendingPaths = codeStructure.pendingPaths, !pendingPaths.isEmpty {
            lines.append("\(summaryPrefix)Pending codemaps\(summarySuffix): \(pendingPaths.count)")
            for path in pendingPaths {
                lines.append("\(bulletIndent)- `\(path)`")
            }
        }
        if let unmappedPaths = codeStructure.unmappedPaths, !unmappedPaths.isEmpty {
            lines.append("\(summaryPrefix)Unmapped codemap paths\(summarySuffix): \(unmappedPaths.count)")
            for path in unmappedPaths {
                lines.append("\(bulletIndent)- `\(path)`")
            }
        }
        let omittedCount = codeStructure.omittedTotal ?? codeStructure.omittedCount
        if let omittedCount, omittedCount > 0 {
            lines.append("\(summaryPrefix)Codemaps omitted\(summarySuffix): \(omittedCount)")
        }
        if let tokenBudgetOmittedCount = codeStructure.tokenBudgetOmittedCount, tokenBudgetOmittedCount > 0 {
            lines.append("\(summaryPrefix)Token budget omitted\(summarySuffix): \(tokenBudgetOmittedCount)")
        }
        if codeStructure.tokenBudgetHit == true {
            lines.append("\(summaryPrefix)Token budget hit\(summarySuffix)")
        }
        return lines
    }

    /// Formats token count with thousands separator (fast path avoids NumberFormatter allocation)
    static func formatTokenCount(_ count: Int) -> String {
        if #available(macOS 12.0, iOS 15.0, *) {
            count.formatted(.number.grouping(.automatic))
        } else {
            legacyTokenFormatter.string(from: NSNumber(value: count)) ?? "\(count)"
        }
    }

    private static let legacyTokenFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        return f
    }()

    /// Returns explanation text for copy preset mode
    static func copyPresetExplanation(mode: String) -> String {
        switch mode.lowercased() {
        case "selected":
            "Selected mode copies codemaps when available to reduce tokens."
        case "complete":
            "Complete mode includes ALL workspace files with codemaps (not shown above)."
        case "none":
            "None mode uses full file content (no codemaps)."
        default:
            ""
        }
    }

    /// Formats file render description (full, lines X-Y, or origin for codemaps)
    static func fileRenderDescription(
        info: ToolResultDTOs.SelectedFileInfo,
        fallbackRanges: [ToolResultDTOs.LineRangeDTO]? = nil
    ) -> String {
        let effectiveRanges = info.ranges ?? fallbackRanges
        switch info.renderMode {
        case "full":
            if let effectiveRanges, !effectiveRanges.isEmpty {
                let formatted = formatRanges(effectiveRanges)
                return "lines \(formatted)"
            }
            return "full"
        case "slice":
            if let effectiveRanges, !effectiveRanges.isEmpty {
                let formatted = formatRanges(effectiveRanges)
                return "lines \(formatted)"
            }
            return "slice"
        case "codemap":
            // For codemaps, just show origin since section header says "Codemaps"
            if let origin = info.codemapOrigin {
                switch origin {
                case "auto":
                    return "auto"
                case "manual":
                    return "manual"
                case "selected_mode":
                    return "selected"
                default:
                    return origin
                }
            }
            return ""
        default:
            return info.renderMode
        }
    }
}
