import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptWorkspaceContext

package extension Value {
    /// Decode this Value into a Decodable type by going through JSON.
    func decode<T: Decodable>(_ type: T.Type) -> T? {
        do {
            let data = try JSONEncoder().encode(self)
            let decoder = JSONDecoder()
            // CodingKeys are explicitly set to snake_case in our DTOs; default strategy is fine.
            return try decoder.decode(T.self, from: data)
        } catch {
            return nil
        }
    }
}

package enum ToolOutputFormatter {
    package static let defaultOracleModelID: @Sendable (String, String?) -> String = {
        AIModel.readableModelID(selectedID: $0, executionID: $1)
    }

    package static func statusIcon(success: Bool?, warning: Bool = false) -> String {
        if let success {
            return success ? "✅" : (warning ? "⚠️" : "❌")
        }
        return warning ? "⚠️" : "✅"
    }

    package static func bracketedModeList(chat: Bool, plan: Bool, review: Bool) -> String {
        var items: [String] = []
        if chat { items.append("Chat") }
        if plan { items.append("Plan") }
        if review { items.append("Review") }
        return "[\(items.joined(separator: ", "))]"
    }

    package enum WorktreeScopeOperation {
        case codeStructure
        case fileTree
        case search
        case readFile
        case workspaceContext
    }

    package static func worktreeScopeLines(
        _ scope: ToolResultDTOs.WorktreeScopeDTO?,
        operation: WorktreeScopeOperation
    ) -> [String] {
        guard let scope, !scope.rootMappings.isEmpty else { return [] }
        let scopeDescription = switch operation {
        case .codeStructure:
            "codemap scans use that bound checkout"
        case .fileTree:
            "filesystem reads use that bound checkout"
        case .search:
            "filesystem searches use that bound checkout"
        case .readFile:
            "filesystem reads use that bound checkout"
        case .workspaceContext:
            "filesystem-derived sections use that bound checkout"
        }

        var lines: [String] = []
        lines.append("- **Scope**: session-bound worktree. Displayed paths use logical/canonical roots; \(scopeDescription).")
        lines.append("- **Root remapping**:")
        for mapping in scope.rootMappings {
            var details = ["worktree `\(mapping.worktreeID)`"]
            if let worktreeName = nonEmpty(mapping.worktreeName) {
                details.append("name `\(worktreeName)`")
            }
            if let branch = nonEmpty(mapping.branch) {
                details.append("branch `\(branch)`")
            }
            if let label = nonEmpty(mapping.label) {
                details.append("label `\(label)`")
            }
            lines.append("  - `\(mapping.logicalRootName)` → session-bound worktree (\(details.joined(separator: ", ")))")
        }
        return lines
    }

    package static func nonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Search

    package static func searchResults(dto: ToolResultDTOs.SearchResultDTO) -> String {
        if let error = dto.errorMessage, !error.isEmpty {
            return searchErrorResults(dto: dto, error: error)
        }
        var lines: [String] = []
        lines.reserveCapacity(16 + dto.perFileCounts.count + dto.pathMatchLines.count + dto.contentMatchGroups.count * 6)
        let hasMatches = (dto.totalMatches > 0) || (dto.pathMatches > 0)
        lines.append("## Search Results \(statusIcon(success: hasMatches))")
        if dto.matchedFiles != nil || dto.searchedFiles != nil {
            let matchingFiles = dto.matchedFiles ?? dto.totalFiles
            var summary = "- **Total matches**: \(dto.totalMatches) across \(matchingFiles) matching file\(matchingFiles == 1 ? "" : "s")"
            if let searchedFiles = dto.searchedFiles {
                summary += " (searched \(searchedFiles) file\(searchedFiles == 1 ? "" : "s"))"
            }
            lines.append(summary)
        } else {
            lines.append("- **Total matches**: \(dto.totalMatches) across \(dto.totalFiles) file\(dto.totalFiles == 1 ? "" : "s")")
        }
        lines.append("- **Content matches**: \(dto.contentMatches) • **Path matches**: \(dto.pathMatches)")
        lines.append("- **Status**: \(dto.limitHit ? "Partial (limit reached)" : "Complete (limit not reached)")")
        if let warning = dto.warning, !warning.isEmpty {
            lines.append("- **Warning**: \(warning)")
        }
        lines.append(contentsOf: worktreeScopeLines(dto.worktreeScope, operation: .search))

        let perFileTotals = dto.perFileTotals ?? dto.perFileCounts
        if !perFileTotals.isEmpty {
            let sortedTotals = perFileTotals.sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.path < rhs.path
            }

            func basename(_ path: String) -> String {
                path.split(separator: "/").last.map(String.init) ?? path
            }

            var nameCounts: [String: Int] = [:]
            nameCounts.reserveCapacity(sortedTotals.count)
            for entry in sortedTotals {
                let name = basename(entry.path)
                nameCounts[name, default: 0] += 1
            }
            let duplicateNames = Set(nameCounts.compactMap { name, count in
                count > 1 ? name : nil
            })
            let topCount = min(3, sortedTotals.count)
            let topEntries = sortedTotals.prefix(topCount)
            let display = topEntries.map { entry -> String in
                let name = basename(entry.path)
                let shown = duplicateNames.contains(name) ? entry.path : name
                return "\(shown) (\(entry.count))"
            }
            let extra = sortedTotals.count - topCount
            var line = "- **Top files**: \(display.joined(separator: ", "))"
            if extra > 0 {
                line += " (+\(extra) more)"
            }
            lines.append(line)
        }

        if dto.sizeLimitHit == true {
            var omittedParts: [String] = []
            if let content = dto.omittedContentMatches, content > 0 {
                omittedParts.append("\(content) content")
            }
            if let path = dto.omittedPathMatches, path > 0 {
                omittedParts.append("\(path) path")
            }
            let detail = omittedParts.isEmpty ? "" : " (" + omittedParts.joined(separator: ", ") + ")"
            if let total = dto.omittedTotal, total > 0 {
                lines.append("- **Omitted**: \(total) results trimmed by response size cap\(detail)")
            } else {
                lines.append("- **Omitted**: Results trimmed by response size cap\(detail)")
            }
        }

        lines.append(contentsOf: searchMatchesTree(dto: dto))

        // Show suggestion if present (e.g., when path filter yields no results)
        if let suggestion = dto.suggestion, !suggestion.isEmpty {
            lines.append("")
            lines.append("### Suggestion")
            lines.append(suggestion)
        }

        return lines.joined(separator: "\n")
    }

    package static func searchErrorResults(dto: ToolResultDTOs.SearchResultDTO, error: String) -> String {
        var lines: [String] = []
        let isBackpressure = dto.errorCode == "search_backpressure" && dto.retryable == true
        let isWorktreeUnavailable = dto.errorCode == "worktree_scope_unavailable" && dto.retryable == true
        let isFreshnessTimeout = dto.errorCode == "workspace_freshness_timeout" && dto.retryable == true
        let readinessStatus: String? = switch dto.errorCode {
        case "workspace_readiness_unavailable":
            "Workspace readiness unavailable"
        case "workspace_readiness_timeout":
            "Workspace readiness timed out"
        case "workspace_readiness_superseded":
            "Workspace changed during search"
        default:
            nil
        }
        let isReadinessFailure = readinessStatus != nil && dto.retryable == true
        lines.append((isBackpressure || isWorktreeUnavailable || isFreshnessTimeout || isReadinessFailure) ? "## Search Results ⚠️" : "## Search Results ❌")
        if isBackpressure {
            lines.append("- **Status**: Temporarily busy")
        } else if isWorktreeUnavailable {
            lines.append("- **Status**: Worktree unavailable")
        } else if isFreshnessTimeout {
            lines.append("- **Status**: Workspace freshness timed out")
        } else if isReadinessFailure, let readinessStatus {
            lines.append("- **Status**: \(readinessStatus)")
        }
        lines.append("- **Error**: \(error)")
        if let errorCode = dto.errorCode, !errorCode.isEmpty {
            lines.append("- **Code**: \(errorCode)")
        }
        if dto.retryable == true {
            lines.append("- **Retryable**: yes")
        }
        if let retryAfterMilliseconds = dto.retryAfterMilliseconds {
            lines.append("- **Retry after**: \(retryAfterMilliseconds) ms")
        }
        if let warning = dto.warning, !warning.isEmpty {
            lines.append("- **Warning**: \(warning)")
        }
        lines.append(contentsOf: worktreeScopeLines(dto.worktreeScope, operation: .search))
        if let suggestion = dto.suggestion, !suggestion.isEmpty {
            lines.append("- **Suggestion**: \(suggestion)")
        }
        return lines.joined(separator: "\n")
    }

    package struct SearchTreeEntry {
        package let path: String
        package let hasPathMatch: Bool
        package let totalContentMatches: Int
        package let includedContentMatches: Int
        package let omittedContentMatches: Int
        package let contentGroup: ToolResultDTOs.SearchResultDTO.ContentMatchGroup?
    }

    private static func searchMatchesTree(dto: ToolResultDTOs.SearchResultDTO) -> [String] {
        let pathMatchSet = Set(dto.pathMatchLines)

        var includedLookup: [String: Int] = [:]
        includedLookup.reserveCapacity(dto.perFileCounts.count)
        for entry in dto.perFileCounts {
            includedLookup[entry.path, default: 0] += entry.count
        }

        let totals = dto.perFileTotals ?? []
        var totalsLookup: [String: Int] = [:]
        totalsLookup.reserveCapacity(totals.count)
        for entry in totals {
            totalsLookup[entry.path, default: 0] += entry.count
        }

        var groupsLookup: [String: ToolResultDTOs.SearchResultDTO.ContentMatchGroup] = [:]
        groupsLookup.reserveCapacity(dto.contentMatchGroups.count)
        for group in dto.contentMatchGroups {
            if let existing = groupsLookup[group.path] {
                var mergedLines = existing.lines
                mergedLines.append(contentsOf: group.lines)
                mergedLines.sort {
                    if $0.lineNumber != $1.lineNumber { return $0.lineNumber < $1.lineNumber }
                    return $0.lineText < $1.lineText
                }
                groupsLookup[group.path] = ToolResultDTOs.SearchResultDTO.ContentMatchGroup(path: group.path, lines: mergedLines)
            } else {
                groupsLookup[group.path] = group
            }
        }

        var contentPaths = Set<String>()
        for entry in dto.perFileCounts {
            contentPaths.insert(entry.path)
        }
        for group in dto.contentMatchGroups {
            contentPaths.insert(group.path)
        }

        let candidatePaths = contentPaths.union(pathMatchSet)
        var folderPrefixes = Set<String>()
        for path in candidatePaths {
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count > 1 else { continue }
            var current = ""
            for index in 0 ..< (parts.count - 1) {
                current = current.isEmpty ? parts[index] : "\(current)/\(parts[index])"
                folderPrefixes.insert(current)
            }
        }

        let folderMatchSet = pathMatchSet.intersection(folderPrefixes)
        let leafPathMatchSet = pathMatchSet.subtracting(folderMatchSet)
        let includedPaths = contentPaths.union(leafPathMatchSet)

        guard !includedPaths.isEmpty else { return [] }

        let entries: [SearchTreeEntry] = includedPaths.map { path in
            let group = groupsLookup[path]
            let included = includedLookup[path] ?? group?.lines.count ?? 0
            let total = totalsLookup[path] ?? included
            let omitted = max(0, total - included)
            return SearchTreeEntry(
                path: path,
                hasPathMatch: pathMatchSet.contains(path),
                totalContentMatches: total,
                includedContentMatches: included,
                omittedContentMatches: omitted,
                contentGroup: group
            )
        }

        let (commonPrefix, roots) = buildPathTree(items: entries, path: { $0.path })
        var lines: [String] = []
        lines.append("")
        lines.append("### Matches")
        if !commonPrefix.isEmpty {
            let suffix = folderMatchSet.contains(commonPrefix) ? " \u{2022} path match" : ""
            lines.append("\(commonPrefix)/\(suffix)")
        }
        lines.append(contentsOf: renderPathTree(
            nodes: roots,
            basePath: commonPrefix,
            compactUnaryFolders: true,
            folderSuffix: { fullPath in
                folderMatchSet.contains(fullPath) ? " \u{2022} path match" : nil
            },
            fileLine: { entry, name in
                if entry.totalContentMatches > 0 {
                    let label = entry.totalContentMatches == 1 ? "match" : "matches"
                    let showing = entry.omittedContentMatches > 0
                        ? "(showing first \(entry.includedContentMatches))"
                        : "(showing all)"
                    let suffix = entry.hasPathMatch ? " \u{2022} path match" : ""
                    return "\(name) \u{2014} \(entry.totalContentMatches) \(label) \(showing)\(suffix)"
                }
                return "\(name) \u{2014} path match"
            },
            fileChildren: { entry, childPrefix in
                guard let group = entry.contentGroup else { return [] }
                let snippetLines = matchSnippetLines(for: group, adjacency: 2)
                var output: [String] = []
                output.reserveCapacity(snippetLines.count + (entry.omittedContentMatches > 0 ? 1 : 0))
                let baseIndent = "    " + childPrefix
                for line in snippetLines {
                    if line.isEmpty {
                        output.append(baseIndent)
                    } else {
                        output.append(baseIndent + "    " + line)
                    }
                }
                if entry.omittedContentMatches > 0 {
                    output.append(baseIndent + "    [\(entry.omittedContentMatches) more matches in this file - use higher max_results to see all]")
                }
                return output
            }
        ))
        return lines
    }

    // MARK: - Prompt State

    package static func promptState(prompt: String, selectedPaths: [String], fileSlices: [ToolResultDTOs.FileSliceDTO]? = nil) -> String {
        var out: [String] = []
        out.reserveCapacity(8 + selectedPaths.count * 2)
        out.append("## Prompt State \(statusIcon(success: true))")
        out.append("- **Selected files**: \(selectedPaths.count)")
        let lines = prompt.isEmpty ? 0 : prompt.components(separatedBy: "\n").count
        out.append("- **Prompt lines**: \(lines)")
        if !prompt.isEmpty {
            out.append("")
            out.append("### Prompt")
            out.append("```text\n\(prompt)\n```")
        }
        if !selectedPaths.isEmpty {
            out.append("")
            out.append("### Selection")
            // Build lookup for slices
            let sliceLookup = selectionRangeLookup(from: fileSlices)
            for path in selectedPaths {
                if let ranges = sliceLookup[path], !ranges.isEmpty {
                    let formatted = formatRanges(ranges)
                    out.append("• `\(path)` — lines \(formatted)")
                } else {
                    out.append("• `\(path)`")
                }
            }
        }
        return out.joined(separator: "\n")
    }

    // MARK: - File Tree

    package static func fileTreeSummary(
        rootsCount: Int,
        usesLegend: Bool,
        tree: String,
        note: String?,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO? = nil,
        includeWorktreeScope: Bool = true
    ) -> String {
        var out: [String] = []
        let treeLines = tree.split(separator: "\n", omittingEmptySubsequences: false).count
        out.reserveCapacity(8 + treeLines)
        out.append("## File Tree \(statusIcon(success: true))")
        out.append("- **Roots**: \(rootsCount)")
        out.append("- **Selected markers**: \(usesLegend ? "yes" : "no")")
        out.append("- **Note**: '...' indicates truncated content")
        if let note, !note.isEmpty {
            out.append("- **Config**: \(note)")
        }
        if includeWorktreeScope {
            out.append(contentsOf: worktreeScopeLines(worktreeScope, operation: .fileTree))
        }
        if usesLegend {
            out.append("\n(* denotes selected files)\n(+ denotes code-map available)")
        }
        if !tree.isEmpty { out.append("\n" + tree) }
        return out.joined(separator: "\n")
    }

    // MARK: - Selected Code Structure

    package static func selectedCodeStructure(fileCount: Int, content: String) -> String {
        var out: [String] = []
        out.reserveCapacity(6 + (content.isEmpty ? 0 : content.split(separator: "\n").count + 4))
        out.append("## Selected Code Structure \(statusIcon(success: fileCount > 0))")
        out.append("- **Files**: \(fileCount)")
        if !content.isEmpty {
            out.append("")
            out.append("```text\n\(content)\n```")
        }
        return out.joined(separator: "\n")
    }

    // MARK: - Read File

    package static func readFile(
        path: String,
        first: Int,
        last: Int,
        total: Int,
        language: String,
        message: String?,
        content: String,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO? = nil
    ) -> String {
        var out: [String] = []
        out.append("## File Read \(statusIcon(success: true))")
        out.append("- **Path**: `\(path)`")
        out.append("- **Lines**: \(first)–\(last) of \(total)")
        if let m = message, !m.isEmpty { out.append("- **Note**: \(m)") }
        out.append(contentsOf: worktreeScopeLines(worktreeScope, operation: .readFile))
        out.append("")
        out.append("```\(language)\n\(content)\n```")
        return out.joined(separator: "\n")
    }

    // MARK: - Token Stats

    package static func tokenStats(
        total: Int,
        files: Int,
        filesContent: Int? = nil,
        codemaps: Int? = nil,
        prompt: Int? = nil,
        fileTree: Int? = nil,
        meta: Int? = nil,
        git: Int? = nil,
        other: Int? = nil
    ) -> String {
        var out: [String] = []
        out.append("## Token Statistics \(statusIcon(success: true))")
        out.append("- **Total tokens**: \(total)")
        // Show files and codemaps separately if either is present
        let hasBreakdown = (filesContent != nil && filesContent! > 0) || (codemaps != nil && codemaps! > 0)
        if hasBreakdown {
            if let filesContent, filesContent > 0 {
                out.append("- Files tokens: \(filesContent)")
            }
            if let codemaps, codemaps > 0 {
                out.append("- Codemaps tokens: \(codemaps)")
            }
        } else {
            out.append("- Files tokens: \(files)")
        }
        if let prompt, prompt > 0 {
            out.append("- Prompt tokens: \(prompt)")
        }
        if let fileTree, fileTree > 0 {
            out.append("- File tree tokens: \(fileTree)")
        }
        if let meta, meta > 0 {
            out.append("- Stored prompt tokens: \(meta)")
        }
        if let git, git > 0 {
            out.append("- Git tokens: \(git)")
        }
        if let other, other > 0 {
            out.append("- Other tokens: \(other)")
        }
        return out.joined(separator: "\n")
    }

    // MARK: - Apply Edits

    package static func applyEdits(editsRequested: Int?, editsApplied: Int?, linesChanged: Int?, chunks: Int?, diff: String?, status: String? = nil) -> String {
        let isNoChange = status?.lowercased() == "no_change"
        let applied = editsApplied ?? 0
        let requested = editsRequested ?? 0
        // Status icon rules:
        // - success: all requested edits applied
        // - warning: some applied, but not all (partial)
        // - failure: none applied
        let isSuccess: Bool = {
            if let editsRequested {
                return editsRequested > 0 ? (applied == requested) : (editsApplied ?? 0) > 0
            }
            if let editsApplied {
                return editsApplied > 0
            }
            return (linesChanged ?? 0) > 0 || (chunks ?? 0) > 0 || diff?.isEmpty == false
        }()
        let isWarning = editsRequested != nil && editsApplied != nil && requested > 0 && applied > 0 && applied < requested
        let isFailure = editsRequested != nil && editsApplied != nil && requested > 0 && applied == 0
        var out: [String] = []
        out.reserveCapacity(diff?.isEmpty == false ? 12 : 8)
        let icon = isNoChange ? "ℹ️" : statusIcon(success: isFailure ? false : (isWarning ? nil : isSuccess), warning: isWarning)
        out.append("## Apply Edits \(icon)")
        if isNoChange { out.append("- **Result**: No net change") }
        if let requested = editsRequested { out.append("- **Requested**: \(requested)") }
        if let applied = editsApplied { out.append("- **Applied**: \(applied)") }
        if let l = linesChanged { out.append("- **Lines changed**: \(l)") }
        if let c = chunks { out.append("- **Chunks**: \(c)") }
        if let d = diff, !d.isEmpty {
            out.append("")
            out.append("### Unified Diff")
            out.append("```diff\n\(d)\n```")
        }
        return out.joined(separator: "\n")
    }

    // MARK: - Chat Send

    package static func chatSend(chatId: String?, mode: String?, response: String?, diffs: [(path: String, patch: String)]) -> String {
        var out: [String] = []
        out.reserveCapacity(6 + diffs.count * 2)
        out.append("## Chat Send \(statusIcon(success: true))")
        if let id = chatId, let m = mode { out.append("- **Chat**: `\(id)` | **Mode**: \(m)") }
        if let resp = response, !resp.isEmpty {
            out.append("")
            out.append("### Response")
            out.append(resp)
        }
        if !diffs.isEmpty {
            out.append("")
            out.append("### Patches")
            out.append("**Note:** The diffs shown below have already been applied to the files on disk.")
            out.append("")
            for d in diffs {
                out.append("Patch for `\(d.path)`:")
                out.append("\n```diff\n\(d.patch)\n```")
            }
        }
        return out.joined(separator: "\n")
    }

    // MARK: - Ask Oracle

    package static func askOracle(chatId: String?, mode: String?, response: String?, diffs: [(path: String, patch: String)]) -> String {
        var out: [String] = []
        out.reserveCapacity(6 + diffs.count * 2)
        out.append("## Ask Oracle \(statusIcon(success: true))")
        if let id = chatId, let m = mode { out.append("- **Chat**: `\(id)` | **Mode**: \(m)") }
        if let resp = response, !resp.isEmpty {
            out.append("")
            out.append("### Response")
            out.append(resp)
        }
        if !diffs.isEmpty {
            out.append("")
            out.append("### Patches")
            out.append("**Note:** The diffs shown below have already been applied to the files on disk.")
            out.append("")
            for d in diffs {
                out.append("Patch for `\(d.path)`:")
                out.append("\n```diff\n\(d.patch)\n```")
            }
        }
        return out.joined(separator: "\n")
    }

    // MARK: - Selected Files Content

    package static func selectedFiles(count: Int, blocks: [String]) -> String {
        var out: [String] = []
        out.reserveCapacity(6 + blocks.count)
        out.append("## Selected Files \(statusIcon(success: count > 0))")
        out.append("- **Files**: \(count)")
        if !blocks.isEmpty { out.append("")
            out.append(blocks.joined(separator: "\n\n"))
        }
        return out.joined(separator: "\n")
    }

    // MARK: - Chat Log

    // MARK: - Models

    package static func models(_ entries: [(id: String, name: String, desc: String?)]) -> String {
        var out: [String] = []
        out.reserveCapacity(6 + entries.count)
        out.append("## Models \(statusIcon(success: !entries.isEmpty))")
        out.append("- **Count**: \(entries.count)")
        if !entries.isEmpty {
            out.append("")
            for e in entries {
                let d = (e.desc?.isEmpty == false) ? " — \(e.desc!)" : ""
                out.append("- `\(e.id)`: \(e.name)\(d)")
            }
        }
        return out.joined(separator: "\n")
    }

    // MARK: - Chats List

    package static func chatsList(_ entries: [(id: String, name: String, last: String, count: Int, files: Int, current: Bool)]) -> String {
        var out: [String] = []
        out.reserveCapacity(6 + entries.count)
        out.append("## Chats \(statusIcon(success: true))")
        out.append("- **Count**: \(entries.count)")
        if !entries.isEmpty {
            out.append("")
            for c in entries {
                let star = c.current ? " ⭐" : ""
                out.append("- `\(c.id)`: \(c.name) — messages=\(c.count), files=\(c.files), last=\(c.last)\(star)")
            }
        }
        return out.joined(separator: "\n")
    }

    // MARK: - Generic Object Summary

    package static func genericSummary(title: String = "Result", value: Value) -> String {
        var out: [String] = []
        out.append("## \(title) \(statusIcon(success: true))")
        switch value {
        case let .string(s):
            out.append(s)
        case let .array(arr):
            out.append("- **Items**: \(arr.count)")
        case let .object(obj):
            out.append("- **Fields**: \(obj.keys.count)")
            let scalarKeys = obj.keys.sorted().filter { key in
                if case .string = obj[key]! { return true }
                if case .int = obj[key]! { return true }
                if case .bool = obj[key]! { return true }
                return false
            }
            if !scalarKeys.isEmpty {
                out.append("")
                out.append("### Summary")
                for k in scalarKeys.prefix(12) {
                    out.append("- **\(k)**: \(obj[k]!.stringValue ?? String(describing: obj[k]!))")
                }
            }
        default:
            break
        }
        return out.joined(separator: "\n")
    }

    // MARK: - Errors

    package static func operationFailed(title: String? = nil, issue: String, troubleshooting: [String]? = nil) -> String {
        var out: [String] = []
        out.append("## \(title ?? "Operation Failed") ❌")
        out.append("")
        out.append("**Issue**: \(issue)")
        if let steps = troubleshooting, !steps.isEmpty {
            out.append("")
            out.append("**Troubleshooting Steps**:")
            for (i, s) in steps.enumerated() {
                out.append("\(i + 1). \(s)")
            }
        }
        return out.joined(separator: "\n")
    }
}

package enum AppSettingValueFormatter {
    package static func summaryForSubtitle(_ value: Any, maxChars: Int = 24) -> String {
        if let preview = decodeLongStringPreview(value) {
            return quotedPreview(preview.preview, length: preview.length, maxChars: maxChars, markdown: false)
        }

        switch value {
        case _ as NSNull:
            return "null"
        case let bool as Bool:
            return bool ? "true" : "false"
        case let number as NSNumber:
            return number.stringValue
        case let string as String:
            return quotedString(string, maxChars: maxChars, markdown: false)
        case let array as [Any]:
            return "[\(array.count) item\(array.count == 1 ? "" : "s")]"
        case let object as [String: Any]:
            return "{\(object.count) field\(object.count == 1 ? "" : "s")}"
        default:
            return String(describing: value)
        }
    }

    package static func summaryForMarkdown(_ value: Value, maxChars: Int = 80) -> String {
        if let preview = decodeLongStringPreview(value) {
            return quotedPreview(preview.preview, length: preview.length, maxChars: maxChars, markdown: true)
        }

        switch value {
        case .null:
            return "*null*"
        case let .bool(bool):
            return "`\(bool ? "true" : "false")`"
        case let .int(int):
            return "`\(int)`"
        case let .double(double):
            return "`\(double)`"
        case let .string(string):
            return quotedString(string, maxChars: maxChars, markdown: true)
        case let .array(array):
            return "`[\(array.count) item\(array.count == 1 ? "" : "s")]`"
        case let .object(object):
            return "`{\(object.count) field\(object.count == 1 ? "" : "s")}`"
        default:
            return "`\(String(describing: value))`"
        }
    }

    package static func sideEffectLabel(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        switch raw {
        case "applies_immediately":
            return "applies immediately to all windows"
        case "requires_window_reopen":
            return "takes effect the next time a window opens"
        case "requires_app_relaunch":
            return "takes effect after relaunching RepoPrompt"
        case "refreshes_tool_list":
            return "refreshes the MCP tool list"
        case "noop":
            return nil
        default:
            return raw
        }
    }

    private static func decodeLongStringPreview(_ value: Value) -> (preview: String, length: Int?)? {
        guard let object = value.objectValue,
              let preview = object["value_preview"]?.stringValue
        else { return nil }
        let length = object["value_length"]?.intValue
            ?? object["value_length"]?.stringValue.flatMap(Int.init)
        return (preview, length)
    }

    private static func decodeLongStringPreview(_ value: Any) -> (preview: String, length: Int?)? {
        guard let object = value as? [String: Any],
              let preview = object["value_preview"] as? String
        else { return nil }
        let length: Int? = if let int = object["value_length"] as? Int {
            int
        } else if let number = object["value_length"] as? NSNumber {
            number.intValue
        } else if let string = object["value_length"] as? String {
            Int(string)
        } else {
            nil
        }
        return (preview, length)
    }

    private static func quotedPreview(_ preview: String, length: Int?, maxChars: Int, markdown: Bool) -> String {
        let sanitized = sanitize(preview)
        let coreLimit = max(1, maxChars)
        let displayedCore: String
        let visibleCount: Int
        if sanitized.count > coreLimit {
            let prefixLength = max(1, coreLimit - 1)
            displayedCore = "\(sanitized.prefix(prefixLength))…"
            visibleCount = prefixLength
        } else {
            displayedCore = sanitized
            visibleCount = sanitized.count
        }
        let tail = if let length, length > visibleCount {
            " (…+\(length - visibleCount) chars)"
        } else {
            ""
        }
        let literal = "\"\(escapeQuoted(displayedCore))\""
        return markdown ? "\(markdownCodeSpan(literal))\(tail)" : "\(literal)\(tail)"
    }

    private static func quotedString(_ string: String, maxChars: Int, markdown: Bool) -> String {
        let sanitized = sanitize(string)
        let coreLimit = max(1, maxChars)
        let displayedCore: String
        let tail: String
        if sanitized.count > coreLimit {
            let prefixLength = max(1, coreLimit - 1)
            displayedCore = "\(sanitized.prefix(prefixLength))…"
            tail = " (…+\(sanitized.count - prefixLength) chars)"
        } else {
            displayedCore = sanitized
            tail = ""
        }
        let literal = "\"\(escapeQuoted(displayedCore))\""
        return markdown ? "\(markdownCodeSpan(literal))\(tail)" : "\(literal)\(tail)"
    }

    private static func sanitize(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    private static func escapeQuoted(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func markdownCodeSpan(_ content: String) -> String {
        var longestRun = 0
        var currentRun = 0
        for character in content {
            if character == "`" {
                currentRun += 1
                longestRun = max(longestRun, currentRun)
            } else {
                currentRun = 0
            }
        }
        let delimiter = String(repeating: "`", count: longestRun + 1)
        let needsPadding = content.first == "`" || content.last == "`"
        let padding = needsPadding ? " " : ""
        return "\(delimiter)\(padding)\(content)\(padding)\(delimiter)"
    }
}

package extension ToolOutputFormatter {
    /// Encode a `Value` as compact JSON (no markdown fences).
    static func rawJSONString(_ value: Value) -> String {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(value)
            return String(data: data, encoding: .utf8) ?? "{}"
        } catch {
            return "{}"
        }
    }

    private static func wantsRawJSON(args: [String: Value]) -> Bool {
        guard let v = args["_rawJSON"] else { return false }
        switch v {
        case let .bool(b): return b
        case let .int(i): return i != 0
        case let .double(d): return d != 0
        case let .string(s):
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return ["1", "true", "yes", "y", "on"].contains(t)
        default:
            return false
        }
    }

    // Run-ID note removed — routing is handled automatically by the MCP connection layer

    /// Central router: build content blocks for any tool based on name + result.
    static func buildContentBlocks(
        toolName: String,
        args: [String: Value],
        result: Value,
        emitResources: Bool,
        devinCatalog: () -> DevinModelCatalog?,
        codexCatalogRecords: () -> [CodexDynamicModelRecord],
        oracleModelID: (String, String?) -> String = defaultOracleModelID
    ) -> [MCP.Tool.Content] {
        // Explicit paged oracle_chat_log calls emit one compact JSON block in both modes.
        if toolName == "oracle_chat_log", args["page"] != nil {
            return [.text(text: OracleLogPage.encodeCompactJSON(result), annotations: nil, _meta: nil)]
        }

        // Raw JSON mode: bypass all markdown/text formatting.
        if wantsRawJSON(args: args) {
            return [.text(text: rawJSONString(result), annotations: nil, _meta: nil)]
        }

        let oracleActionTools: Set = ["ask_oracle", "oracle_send", "context_builder", "oracle_chat_log"]
        let extractedActions: [Value]?
        let presentationResult: Value
        if oracleActionTools.contains(toolName),
           case var .object(obj) = result,
           let actions = obj["actions"]?.arrayValue,
           !actions.isEmpty
        {
            obj.removeValue(forKey: "actions")
            extractedActions = actions
            presentationResult = .object(obj)
        } else {
            extractedActions = nil
            presentationResult = result
        }

        func prefixRecoveryActions(_ blocks: [MCP.Tool.Content]) -> [MCP.Tool.Content] {
            guard let extractedActions, !extractedActions.isEmpty else { return blocks }
            var lines = ["**Local recovery actions** (replay via `oracle_chat_log` if clipped):"]
            lines.reserveCapacity(extractedActions.count + 1)
            for action in extractedActions {
                lines.append(OracleLogPage.encodeCompactJSON(action))
            }
            let prefix = lines.joined(separator: "\n")
            var updated = blocks
            if let firstTextIndex = updated.firstIndex(where: {
                if case .text = $0 { return true }
                return false
            }), case let .text(text, annotations, meta) = updated[firstTextIndex] {
                updated[firstTextIndex] = .text(text: prefix + "\n\n" + text, annotations: annotations, _meta: meta)
                return updated
            }
            return [.text(text: prefix, annotations: nil, _meta: nil)] + updated
        }

        switch toolName {
        case "workspace_context":
            return formatPromptState(value: result)
        case "manage_selection":
            return formatManageSelection(args: args, value: result)
        case "prompt":
            return formatPrompt(value: result)
        case "chats":
            let action = args["action"]?.stringValue?.lowercased()
                ?? args["op"]?.stringValue?.lowercased()
                ?? "list"
            if action == "log" {
                return formatChatLog(value: result, emitResources: emitResources)
            } else {
                return formatChatList(value: result)
            }
        case "read_file":
            return formatReadFile(args: args, value: result)
        case "apply_edits":
            return formatApplyEdits(value: result, emitResources: emitResources)
        case "ask_oracle":
            return prefixRecoveryActions(formatAskOracle(args: args, value: presentationResult, emitResources: emitResources, oracleModelID: oracleModelID))
        case "oracle_send":
            return prefixRecoveryActions(formatChatSend(args: args, value: presentationResult, emitResources: emitResources, oracleModelID: oracleModelID))
        case "oracle_utils":
            let op = args["op"]?.stringValue?.lowercased() ?? "models"
            if op == "models" {
                return formatListModels(value: result)
            } else if op == "sessions" {
                return formatChatList(value: result)
            } else {
                if result.objectValue?["messages"]?.arrayValue != nil,
                   result.objectValue?["chat_id"]?.stringValue != nil,
                   result.objectValue?["action"] == nil
                {
                    return formatOracleChatLog(args: args, value: result, emitResources: emitResources, oracleModelID: oracleModelID)
                }
                return formatChatLog(value: result, emitResources: emitResources)
            }
        case "oracle_chat_log":
            return prefixRecoveryActions(formatOracleChatLog(args: args, value: presentationResult, emitResources: emitResources, oracleModelID: oracleModelID))
        case "file_search":
            return formatSearch(value: result)
        case "get_file_tree":
            return formatFileTree(value: result)
        case "get_code_structure":
            return formatCodeStructure(value: result)
        case "list_models":
            return formatListModels(value: result)
        case "file_actions":
            return formatFileAction(value: result)
        case "bind_context":
            return formatBindContext(args: args, value: result)
        case "manage_workspaces":
            return formatManageWorkspaces(args: args, value: result)
        case "git":
            return formatGit(args: args, value: result, emitResources: emitResources)
        case "manage_worktree":
            return formatManageWorktree(args: args, value: result)
        case "context_builder":
            return prefixRecoveryActions(formatDiscoverContext(value: presentationResult, oracleModelID: oracleModelID))
        case "app_settings":
            return formatAppSettings(args: args, value: result)
        case "agent_explore":
            return formatAgentExplore(args: args, value: result)
        case "agent_run":
            return formatAgentRun(args: args, value: result)
        case "agent_manage":
            return formatAgentManage(
                args: args,
                value: result,
                devinCatalog: devinCatalog,
                codexCatalogRecords: codexCatalogRecords
            )
        case "session_admin":
            return SessionAdminToolOutputFormatter.format(args: args, value: result)
        case "history":
            return formatHistory(args: args, value: result)
        default:
            return formatGeneric(value: result)
        }
    }

    // MARK: - History

    static func formatHistory(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        guard let object = value.objectValue else { return formatGeneric(value: value) }
        if let error = nonEmpty(object["error"]?.stringValue) {
            var lines = ["## History \(object["retryable"]?.boolValue == true ? "⚠️" : "❌")"]
            lines.append("- **Error**: \(error)")
            if object["retryable"]?.boolValue == true {
                lines.append("- **Retryable**: yes")
            }
            appendHistoryScanMetadata(object, to: &lines)
            if let suggestion = nonEmpty(object["suggestion"]?.stringValue) {
                lines.append("- **Next step**: \(suggestion)")
            }
            return [.text(text: lines.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }

        let op = args["op"]?.stringValue ?? "history"
        let incomplete = isHistoryScanIncomplete(object)
        let status = incomplete ? "⚠️" : statusIcon(success: true)
        let lowerBoundSuffix = incomplete ? " (lower bound)" : ""
        var lines: [String] = []
        switch op {
        case "list_sessions":
            let total = object["total_sessions"]?.intValue ?? 0
            let sessions = object["sessions"]?.arrayValue ?? []
            lines.append("## History Sessions \(status)")
            lines.append("- **Total sessions**: \(total)\(lowerBoundSuffix) • **Returned**: \(sessions.count)")
            if total == 0 { lines.append(incomplete ? "- **Status**: No matches in the scanned portion" : "- **Status**: No matching sessions found") }
            if object["truncated"]?.boolValue == true { lines.append("- **More sessions available**: increase `limit` to return more") }
            if total == 0, nonEmpty(args["touched_file"]?.stringValue) != nil {
                lines.append("- **Hint**: `touched_file` matches basenames, suffixes, repo-relative paths, and absolute/worktree paths.")
            }
            appendHistoryScanMetadata(object, to: &lines)
            for sessionValue in sessions {
                guard let session = sessionValue.objectValue else { continue }
                let name = nonEmpty(session["session_name"]?.stringValue) ?? "(untitled)"
                let workspace = nonEmpty(session["workspace_name"]?.stringValue) ?? "unknown workspace"
                let duration = session["active_duration_seconds"]?.intValue ?? 0
                let turns = session["turn_count"]?.intValue ?? 0
                let files = session["files_touched"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let filesTouchedCount = session["files_touched_count"]?.intValue ?? files.count
                var suffix = "\(duration)s, \(turns) turn\(turns == 1 ? "" : "s")"
                if !files.isEmpty {
                    suffix += ", files: \(files.prefix(3).joined(separator: ", "))"
                    let omittedFiles = max(0, filesTouchedCount - files.count)
                    if omittedFiles > 0 { suffix += " (+\(omittedFiles) more)" }
                }
                lines.append("- `\(session["session_id"]?.stringValue ?? "")` **\(name)** (\(workspace)) — \(suffix)")
            }
        case "search":
            let total = object["total_matches"]?.intValue ?? 0
            let results = object["results"]?.arrayValue ?? []
            lines.append("## History Search \(status)")
            lines.append("- **Total matches**: \(total)\(lowerBoundSuffix) • **Returned**: \(results.count)")
            if total == 0 { lines.append(incomplete ? "- **Status**: No matches in the scanned portion" : "- **Status**: No matching turns found") }
            if object["truncated"]?.boolValue == true { lines.append("- **More matches available**: increase `limit` to return more") }
            appendHistoryScanMetadata(object, to: &lines)
            for resultValue in results {
                guard let result = resultValue.objectValue else { continue }
                let sessionID = nonEmpty(result["session_id"]?.stringValue) ?? ""
                let session = nonEmpty(result["session_name"]?.stringValue) ?? "(untitled)"
                let source = nonEmpty(result["source"]?.stringValue) ?? "match"
                let snippet = nonEmpty(result["snippet"]?.stringValue) ?? ""
                var line = "- `\(sessionID)` **\(session)** turn \(result["turn_index"]?.intValue ?? 0) [\(source)]"
                if let role = nonEmpty(result["role"]?.stringValue) { line += " \(role)" }
                if let timestamp = nonEmpty(result["timestamp"]?.stringValue) { line += " @ \(timestamp)" }
                line += " — \(snippet)"
                if let turnRequestText = nonEmpty(result["turn_request_text"]?.stringValue) {
                    line += "\n  - request: \(turnRequestText)"
                }
                lines.append(line)
            }
        case "time":
            let totalSessions = object["total_sessions"]?.intValue ?? 0
            let totalDuration = object["total_active_duration_seconds"]?.intValue ?? 0
            let groups = object["groups"]?.arrayValue ?? []
            lines.append("## History Time \(status)")
            lines.append("- **Total sessions**: \(totalSessions)\(lowerBoundSuffix) • **Active duration**: \(totalDuration)s\(lowerBoundSuffix) • **Groups**: \(groups.count)")
            if totalSessions == 0 { lines.append(incomplete ? "- **Status**: No matches in the scanned portion" : "- **Status**: No matching sessions found") }
            if object["truncated"]?.boolValue == true { lines.append("- **More groups available**: increase `limit` to return more") }
            appendHistoryScanMetadata(object, to: &lines)
            for groupValue in groups {
                guard let group = groupValue.objectValue else { continue }
                let key = group["key"]?.stringValue ?? ""
                let sessions = group["sessions"]?.intValue ?? 0
                let duration = group["active_duration_seconds"]?.intValue ?? 0
                let turns = group["turn_count"]?.intValue ?? 0
                lines.append("- `\(key)` — \(duration)s, \(sessions) session\(sessions == 1 ? "" : "s"), \(turns) turn\(turns == 1 ? "" : "s")")
                let details = group["details"]?.arrayValue ?? []
                for detailValue in details.prefix(3) {
                    guard let detail = detailValue.objectValue else { continue }
                    let detailSessionID = nonEmpty(detail["session_id"]?.stringValue) ?? ""
                    let detailSession = nonEmpty(detail["session_name"]?.stringValue) ?? "(untitled)"
                    let detailDuration = detail["active_duration_seconds"]?.intValue ?? 0
                    let detailTurns = detail["turn_count"]?.intValue ?? 0
                    lines.append("  - `\(detailSessionID)` \(detailSession) — \(detailDuration)s, \(detailTurns) turn\(detailTurns == 1 ? "" : "s")")
                }
                if details.count > 3 {
                    lines.append("  - … +\(details.count - 3) more")
                }
            }
        case "get_session":
            let sessionID = nonEmpty(object["session_id"]?.stringValue) ?? ""
            let sessionName = nonEmpty(object["session_name"]?.stringValue) ?? "(untitled)"
            let workspaceName = nonEmpty(object["workspace_name"]?.stringValue) ?? "unknown workspace"
            let totalTurns = object["total_turns"]?.intValue ?? 0
            let start = object["returned_turn_start"]?.intValue ?? 0
            let end = object["returned_turn_end"]?.intValue ?? start
            let turns = object["turns"]?.arrayValue ?? []
            let targetTurn = args["around_turn"]?.intValue ?? args["turn_start"]?.intValue
            let maxChars = clampedHistoryFormatterMaxChars(args["max_chars"]?.intValue)
            lines.append("## History Session \(status)")
            lines.append("- `\(sessionID)` **\(sessionName)** (\(workspaceName))")
            lines.append("- **Turns**: \(start)–\(end) of \(totalTurns)")
            if let usage = object["token_usage_summary"]?.objectValue {
                let providerInput = usage["provider_input_tokens"]?.intValue ?? 0
                let providerOutput = usage["provider_output_tokens"]?.intValue ?? 0
                let codexTotal = usage["codex_total_tokens"]?.intValue
                if providerInput > 0 || providerOutput > 0 || codexTotal != nil {
                    var usageLine = "- **Provider tokens**: input \(providerInput), output \(providerOutput)"
                    if let codexTotal { usageLine += ", Codex cumulative \(codexTotal)" }
                    usageLine += " • attributed runs: \(usage["attributed_run_count"]?.intValue ?? 0)"
                    lines.append(usageLine)
                }
            }
            if let targetTurn { lines.append("- **Target turn**: \(targetTurn)") }
            if object["truncated"]?.boolValue == true { lines.append("- **Truncated**: yes") }
            appendHistoryScanMetadata(object, to: &lines)

            let orderedTurns = turns.sorted { lhs, rhs in
                let leftIndex = lhs.objectValue?["turn_index"]?.intValue ?? Int.max
                let rightIndex = rhs.objectValue?["turn_index"]?.intValue ?? Int.max
                if leftIndex == targetTurn { return true }
                if rightIndex == targetTurn { return false }
                return leftIndex < rightIndex
            }
            for turnValue in orderedTurns {
                guard let turn = turnValue.objectValue else { continue }
                let turnIndex = turn["turn_index"]?.intValue ?? 0
                let isTarget = targetTurn == turnIndex
                lines.append("")
                lines.append(isTarget ? "### Target Turn \(turnIndex)" : "### Context Turn \(turnIndex)")
                if let startedAt = nonEmpty(turn["started_at"]?.stringValue) {
                    lines.append("- **Started**: \(startedAt)")
                }
                if let request = nonEmpty(turn["request_text"]?.stringValue) {
                    lines.append("- **Request**: \(request)")
                }
                if let toolSummary = nonEmpty(turn["tool_call_summary"]?.stringValue) {
                    lines.append("- **Tools**: \(toolSummary)")
                }
                let runIDs = turn["run_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
                if !runIDs.isEmpty {
                    lines.append("- **Run IDs**: \(runIDs.joined(separator: ", "))")
                }
                let tokenUsage = turn["token_usage"]?.arrayValue ?? []
                for usageValue in tokenUsage {
                    guard let usage = usageValue.objectValue else { continue }
                    let input = usage["input_tokens"]?.intValue ?? 0
                    let output = usage["output_tokens"]?.intValue ?? 0
                    let run = nonEmpty(usage["run_id"]?.stringValue) ?? "unattributed"
                    lines.append("- **Token usage** (`\(run)`): input \(input), output \(output)")
                }
                let entries = turn["entries"]?.arrayValue ?? []
                for entryValue in entries {
                    guard let entry = entryValue.objectValue else { continue }
                    let role = nonEmpty(entry["role"]?.stringValue) ?? "entry"
                    let text = nonEmpty(entry["text"]?.stringValue) ?? ""
                    var prefix = "  - **\(role)**"
                    if let timestamp = nonEmpty(entry["timestamp"]?.stringValue) {
                        prefix += " @ \(timestamp)"
                    }
                    let suffix = entry["truncated"]?.boolValue == true ? " …" : ""
                    lines.append("\(prefix): \(text)\(suffix)")
                }
                if turn["truncated"]?.boolValue == true {
                    lines.append("  - … turn truncated; retry: `history get_session session_id=\(sessionID) around_turn=\(turnIndex) context_turns=0 max_chars=\(maxChars)`")
                }
                if let omitted = turn["entries_omitted"]?.intValue, omitted > 0 {
                    lines.append("  - … +\(omitted) omitted entr\(omitted == 1 ? "y" : "ies")")
                }
            }
        default:
            return formatGeneric(value: value)
        }
        if object["scan_truncated"]?.boolValue == true {
            let advice = op == "get_session"
                ? "Retry the same `get_session` request; the lookup/result was not authoritative."
                : "Retry with a narrower `workspace`, `session_id`, or date scope where supported."
            lines.append("- **Next step**: \(advice)")
        }
        var formatted = lines.joined(separator: "\n")
        if op == "get_session" {
            let maxChars = clampedHistoryFormatterMaxChars(args["max_chars"]?.intValue)
            if formatted.count > maxChars {
                let hint = "\n\n… output clipped to max_chars=\(maxChars); retry `get_session` with `context_turns: 0` or a larger `max_chars`."
                let contentBudget = max(1, maxChars - hint.count)
                formatted = String(formatted.prefix(contentBudget)) + hint
            }
        }
        return [.text(text: formatted, annotations: nil, _meta: nil)]
    }

    private static func clampedHistoryFormatterMaxChars(_ value: Int?) -> Int {
        guard let value else { return 6000 }
        return max(1, min(value, 20000))
    }

    private static func isHistoryScanIncomplete(_ object: [String: Value]) -> Bool {
        object["scan_complete"]?.boolValue == false
            || object["scan_truncated"]?.boolValue == true
            || object["totals_are_lower_bounds"]?.boolValue == true
            || object["skipped_workspaces"]?.arrayValue?.isEmpty == false
    }

    private static func appendHistoryScanMetadata(_ object: [String: Value], to lines: inout [String]) {
        if isHistoryScanIncomplete(object) {
            lines.append("- **Scan completeness**: Incomplete; totals are lower bounds. No matches does not establish that the workspace or matching set is empty.")
        }
        if let scanned = object["sessions_scanned"]?.intValue { lines.append("- **Sessions scanned**: \(scanned)\(object["scan_truncated"]?.boolValue == true ? " (scan truncated)" : "")") }
        let scanDiagnostics = object["scan_diagnostics"]?.arrayValue?.compactMap { value -> String? in
            guard let diagnostic = value.objectValue,
                  let kind = diagnostic["kind"]?.stringValue,
                  let consumed = diagnostic["consumed"]?.intValue,
                  let limit = diagnostic["limit"]?.intValue,
                  let unit = diagnostic["unit"]?.stringValue
            else { return nil }
            if kind == "diagnostic_count" {
                return "+\(consumed) additional diagnostic groups omitted"
            }
            let phase = diagnostic["phase"]?.stringValue.map { " during \($0)" } ?? ""
            let retry = diagnostic["retryable"]?.boolValue == true ? "; retryable" : ""
            let count = diagnostic["count"]?.intValue ?? 1
            let repeated = count > 1 ? " ×\(count)" : ""
            return "\(kind): \(consumed)/\(limit) \(unit)\(phase)\(retry)\(repeated)"
        } ?? []
        if !scanDiagnostics.isEmpty {
            lines.append("- **Scan budget**: \(scanDiagnostics.joined(separator: "; "))")
        }
        let skipped = object["skipped_workspaces"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if !skipped.isEmpty {
            lines.append(historySkippedWorkspacesSummary(skipped))
        }
    }

    private static func historySkippedWorkspacesSummary(_ skipped: [String]) -> String {
        if skipped.allSatisfy({ $0.localizedCaseInsensitiveContains("stale index schema") }) {
            let compact = skipped.map { item in
                item.replacingOccurrences(of: "stale index schema ", with: "")
            }.joined(separator: "; ")
            return "- **Skipped stale session indexes**: \(compact)"
        }
        let label = "Skipped workspaces"
        return "- **\(label)**: \(skipped.joined(separator: "; "))"
    }
}
