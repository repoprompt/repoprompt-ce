import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptWorkspaceContext

package extension ToolOutputFormatter {
    // MARK: - Tree-based Selection Rendering

    /// Node in a generic path tree (folder or item leaf)
    enum PathTreeNode<Item> {
        case folder(name: String, children: [PathTreeNode<Item>])
        case file(item: Item, name: String)
    }

    /// Builds a nested tree structure from flat path items
    static func buildPathTree<Item>(
        items: [Item],
        path: (Item) -> String,
        forcedPrefix: String? = nil
    ) -> (commonPrefix: String, roots: [PathTreeNode<Item>]) {
        guard !items.isEmpty else { return ("", []) }

        // Find common prefix path. `split(separator:)` drops the empty leading
        // component for absolute paths, so track absoluteness separately and
        // restore the leading slash when rendering the shared prefix.
        let rawPaths = items.map { path($0) }
        let allAbsolute = rawPaths.allSatisfy { $0.hasPrefix("/") }
        let pathComponents = rawPaths.map { $0.split(separator: "/").map(String.init) }
        var commonPrefix: [String] = []
        if let first = pathComponents.first {
            for (i, component) in first.enumerated() {
                if pathComponents.allSatisfy({ $0.count > i && $0[i] == component }) {
                    commonPrefix.append(component)
                } else {
                    break
                }
            }
        }
        // If the prefix is the full path (single file), drop the filename component
        if items.count == 1, !commonPrefix.isEmpty {
            commonPrefix.removeLast()
        }
        let prefixPath: String
        if let forcedPrefix {
            prefixPath = forcedPrefix
        } else {
            let displayPrefixComponents = pathTreeDisplayRootComponents(
                fromCommonPrefix: commonPrefix,
                allAbsolute: allAbsolute
            )
            let joinedPrefix = displayPrefixComponents.joined(separator: "/")
            prefixPath = if allAbsolute {
                joinedPrefix.isEmpty ? "/" : "/\(joinedPrefix)"
            } else {
                joinedPrefix
            }
        }

        /// Recursively build tree nodes from files relative to prefix
        func buildNodes(from items: [Item], prefix: String) -> [PathTreeNode<Item>] {
            var folders: [String: [Item]] = [:]
            var directItems: [Item] = []

            for item in items {
                // Get path relative to prefix
                let fullPath = path(item)
                let relativePath: String
                if prefix.isEmpty {
                    relativePath = fullPath
                } else if prefix == "/", fullPath.hasPrefix("/") {
                    relativePath = String(fullPath.dropFirst())
                } else if fullPath.hasPrefix(prefix + "/") {
                    relativePath = String(fullPath.dropFirst(prefix.count + 1))
                } else {
                    // File doesn't match prefix - treat as direct file
                    directItems.append(item)
                    continue
                }

                let parts = relativePath.split(separator: "/").map(String.init)
                if parts.count == 1 {
                    directItems.append(item)
                } else if parts.count > 1, let firstFolder = parts.first {
                    folders[firstFolder, default: []].append(item)
                } else if parts.isEmpty {
                    // Empty relative path - shouldn't happen but handle gracefully
                    directItems.append(item)
                }
            }

            var nodes: [PathTreeNode<Item>] = []

            // Add folders first (sorted)
            for folderName in folders.keys.sorted() {
                let folderItems = folders[folderName]!
                let newPrefix: String = if prefix.isEmpty {
                    folderName
                } else if prefix == "/" {
                    "/\(folderName)"
                } else {
                    "\(prefix)/\(folderName)"
                }
                let children = buildNodes(from: folderItems, prefix: newPrefix)
                nodes.append(.folder(name: folderName, children: children))
            }

            // Add files (sorted)
            for item in directItems.sorted(by: { path($0) < path($1) }) {
                let itemPath = path(item)
                let fileName = itemPath.split(separator: "/").last.map(String.init) ?? itemPath
                nodes.append(.file(item: item, name: fileName))
            }

            return nodes
        }

        let roots = buildNodes(from: items, prefix: prefixPath)
        return (prefixPath, roots)
    }

    /// Chooses the inferred root/header line for generic path trees when no exact root metadata exists.
    private static func pathTreeDisplayRootComponents(
        fromCommonPrefix commonPrefix: [String],
        allAbsolute: Bool
    ) -> [String] {
        guard !commonPrefix.isEmpty else { return [] }
        guard allAbsolute else {
            return commonPrefix.count > 1 ? [commonPrefix[0]] : commonPrefix
        }
        return commonPrefix
    }

    /// Renders a path tree with proper connectors
    static func renderPathTree<Item>(
        nodes: [PathTreeNode<Item>],
        basePath: String = "",
        relativePath: String = "",
        prefix: String = "",
        compactUnaryFolders: Bool = false,
        folderSuffix: ((String) -> String?)? = nil,
        fileLine: (Item, String) -> String,
        fileChildren: ((Item, String) -> [String])? = nil
    ) -> [String] {
        var lines: [String] = []

        func fullPath(for relative: String) -> String {
            guard !basePath.isEmpty else { return relative }
            guard basePath != "/" else { return "/\(relative)" }
            return "\(basePath)/\(relative)"
        }

        func compactedNode(_ node: PathTreeNode<Item>) -> (node: PathTreeNode<Item>, relativePath: String) {
            guard case let .folder(name, children) = node else { return (node, relativePath) }

            var currentRelative = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
            guard compactUnaryFolders else { return (node, currentRelative) }

            var displayParts = [name]
            var currentChildren = children
            guard (folderSuffix?(fullPath(for: currentRelative)) ?? "").isEmpty else {
                return (node, currentRelative)
            }

            while currentChildren.count == 1 {
                switch currentChildren[0] {
                case let .folder(childName, grandchildren):
                    let childRelative = "\(currentRelative)/\(childName)"
                    if !(folderSuffix?(fullPath(for: childRelative)) ?? "").isEmpty {
                        return (.folder(name: displayParts.joined(separator: "/"), children: currentChildren), currentRelative)
                    }
                    displayParts.append(childName)
                    currentRelative = childRelative
                    currentChildren = grandchildren

                case let .file(item, fileName):
                    displayParts.append(fileName)
                    return (.file(item: item, name: displayParts.joined(separator: "/")), "\(currentRelative)/\(fileName)")
                }
            }

            return (.folder(name: displayParts.joined(separator: "/"), children: currentChildren), currentRelative)
        }

        for (index, originalNode) in nodes.enumerated() {
            let isLast = index == nodes.count - 1
            let connector = isLast ? "└── " : "├── "
            let childPrefix = prefix + (isLast ? "    " : "│   ")
            let (node, nodeRelativePath) = compactedNode(originalNode)

            switch node {
            case let .folder(name, children):
                let suffix = folderSuffix?(fullPath(for: nodeRelativePath)) ?? ""
                lines.append("\(prefix)\(connector)\(name)/\(suffix)")
                lines.append(contentsOf: renderPathTree(
                    nodes: children,
                    basePath: basePath,
                    relativePath: nodeRelativePath,
                    prefix: childPrefix,
                    compactUnaryFolders: compactUnaryFolders,
                    folderSuffix: folderSuffix,
                    fileLine: fileLine,
                    fileChildren: fileChildren
                ))
            case let .file(item, name):
                lines.append("\(prefix)\(connector)\(fileLine(item, name))")
                if let fileChildren {
                    lines.append(contentsOf: fileChildren(item, childPrefix))
                }
            }
        }

        return lines
    }

    private struct SelectionRootGroup {
        let rootPath: String
        let files: [ToolResultDTOs.SelectedFileInfo]
    }

    /// Builds a nested tree structure from selection file paths
    private static func buildSelectionTree(files: [ToolResultDTOs.SelectedFileInfo]) -> (commonPrefix: String, roots: [PathTreeNode<ToolResultDTOs.SelectedFileInfo>]) {
        buildPathTree(items: files, path: { $0.path })
    }

    private static func normalizedRootPath(_ path: String) -> String {
        var normalized = (path as NSString).standardizingPath
        while normalized.count > 1, normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private static func normalizedPathWithinRoot(_ path: String) -> String {
        var normalized = path
        while normalized.hasPrefix("/") {
            normalized.removeFirst()
        }
        return normalized
    }

    private static func selectionRootGroups(from files: [ToolResultDTOs.SelectedFileInfo]) -> [SelectionRootGroup]? {
        var grouped: [String: [ToolResultDTOs.SelectedFileInfo]] = [:]
        grouped.reserveCapacity(files.count)

        for file in files {
            guard let rawRoot = file.rootPath, !rawRoot.isEmpty,
                  let rawPathWithinRoot = file.pathWithinRoot, !rawPathWithinRoot.isEmpty
            else {
                return nil
            }
            let rootPath = normalizedRootPath(rawRoot)
            guard rootPath.hasPrefix("/") else { return nil }
            grouped[rootPath, default: []].append(file)
        }

        return grouped.keys.sorted().map { rootPath in
            SelectionRootGroup(rootPath: rootPath, files: grouped[rootPath] ?? [])
        }
    }

    /// Renders the selection tree with proper tree connectors
    private static func renderSelectionTree(
        nodes: [PathTreeNode<ToolResultDTOs.SelectedFileInfo>],
        prefix: String = "",
        rangeLookup: [String: [ToolResultDTOs.LineRangeDTO]] = [:]
    ) -> [String] {
        renderPathTree(nodes: nodes, prefix: prefix, fileLine: { info, name in
            let renderDesc = fileRenderDescription(info: info, fallbackRanges: rangeLookup[info.path])
            var line = "\(name) \u{2014} \(formatTokenCount(info.tokens)) tokens (\(renderDesc))"

            // Add inline copy preset if different
            if let copyPreset = info.copyPreset {
                if copyPreset.renderMode == "hidden" {
                    line += " \u{2192} copy: hidden"
                } else {
                    let copyDesc = copyPreset.renderMode == "codemap" ? "codemap" : copyPreset.renderMode
                    line += " \u{2192} copy: \(formatTokenCount(copyPreset.tokens)) (\(copyDesc))"
                }
            }
            return line
        })
    }

    private static func selectionMarkdownTreeLines(
        files: [ToolResultDTOs.SelectedFileInfo],
        rangeLookup: [String: [ToolResultDTOs.LineRangeDTO]]
    ) -> [String] {
        if let rootGroups = selectionRootGroups(from: files) {
            var lines: [String] = []
            for group in rootGroups {
                lines.append("\(group.rootPath)/")
                let (_, roots) = buildPathTree(
                    items: group.files,
                    path: { normalizedPathWithinRoot($0.pathWithinRoot ?? $0.path) },
                    forcedPrefix: ""
                )
                lines.append(contentsOf: renderSelectionTree(nodes: roots, rangeLookup: rangeLookup))
            }
            return lines
        }

        let (prefix, roots) = buildSelectionTree(files: files)
        var lines: [String] = []
        if !prefix.isEmpty {
            lines.append(prefix == "/" ? "/" : "\(prefix)/")
        }
        lines.append(contentsOf: renderSelectionTree(nodes: roots, rangeLookup: rangeLookup))
        return lines
    }

    /// Builds folder-grouped file listing lines with tree structure, split into Selected Files and Codemaps sections
    static func selectionFolderGroupedLines(
        files: [ToolResultDTOs.SelectedFileInfo],
        rangeLookup: [String: [ToolResultDTOs.LineRangeDTO]] = [:]
    ) -> [String] {
        guard !files.isEmpty else { return [] }

        // For very large selections, avoid building a deep tree (expensive with lots of codemaps).
        // Fall back to the simpler sectioned list.
        let maxTreeFiles = 300
        if files.count > maxTreeFiles {
            let showRootHeaders = Set(files.map { rootName(for: $0.path) }).count > 1
            return selectionSectionLines(
                files: files,
                rangeLookup: rangeLookup,
                showRootHeaders: showRootHeaders,
                style: .compact
            )
        }

        // Partition in one pass (avoids two full filters)
        var selectedFiles: [ToolResultDTOs.SelectedFileInfo] = []
        var codemapFiles: [ToolResultDTOs.SelectedFileInfo] = []
        selectedFiles.reserveCapacity(files.count)
        codemapFiles.reserveCapacity(min(files.count, 64))
        for f in files {
            switch f.renderMode {
            case "full", "slice":
                selectedFiles.append(f)
            case "codemap":
                codemapFiles.append(f)
            default:
                // Keep "other" with selected to avoid hiding information
                selectedFiles.append(f)
            }
        }

        var lines: [String] = []

        // Selected Files section
        if !selectedFiles.isEmpty {
            lines.append("### Selected Files")
            lines.append(contentsOf: selectionMarkdownTreeLines(files: selectedFiles, rangeLookup: rangeLookup))
        }

        // Codemaps section
        if !codemapFiles.isEmpty {
            if !selectedFiles.isEmpty {
                lines.append("") // Blank line between sections
            }
            lines.append("### Codemaps")
            lines.append(contentsOf: selectionMarkdownTreeLines(files: codemapFiles, rangeLookup: rangeLookup))
        }

        return lines
    }

    static func formatManageWorkspaces(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        let action = args["action"]?.stringValue?.lowercased() ?? ""

        // Try to decode using the ManageWorkspacesResponse structure
        if case let .object(obj) = value {
            let responseAction = obj["action"]?.stringValue?.lowercased() ?? action

            switch responseAction {
            case "list":
                // Format workspace list
                if let workspacesArr = obj["workspaces"]?.arrayValue {
                    var out: [String] = []
                    out.append("## Workspaces \(statusIcon(success: !workspacesArr.isEmpty))")
                    out.append("- **Count**: \(workspacesArr.count)")
                    if !workspacesArr.isEmpty {
                        out.append("")
                        for ws in workspacesArr {
                            guard let o = ws.objectValue else { continue }
                            let id = o["id"]?.stringValue ?? ""
                            let name = o["name"]?.stringValue ?? ""
                            let rootCount = o["root_count"]?.intValue ?? 0
                            let repoPaths = o["repo_paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
                            let showingWindows = o["showing_window_ids"]?.arrayValue?.compactMap(\.intValue) ?? []
                            let isHidden = o["is_hidden"]?.boolValue ?? false
                            let hiddenText = isHidden ? " • hidden" : ""
                            let windowsText = showingWindows.isEmpty ? "" : " • showing in windows: \(showingWindows.map(String.init).joined(separator: ", "))"
                            out.append("- `\(id)` • \(name) — \(rootCount) root\(rootCount == 1 ? "" : "s")\(hiddenText)\(windowsText)")
                            // Show first 3 root paths as preview (full absolute paths)
                            for path in repoPaths.prefix(3) {
                                out.append("  └ `\(path)`")
                            }
                            if rootCount > 3 {
                                out.append("  └ ... and \(rootCount - 3) more")
                            }
                        }
                    }
                    out.append("")
                    if !(args["include_hidden"]?.boolValue ?? false) {
                        out.append("_Hidden workspaces are omitted by default. Use `workspace list --include-hidden` or `include_hidden=true` to show recoverable hidden workspaces._")
                    }
                    out.append("_Workspace inventory only. Use `bind_context` `op=list` for per-window tabs, context_ids, and current binding._")
                    return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
                }

            case "switch":
                var out: [String] = []
                // Check if this was an open_in_new_window request
                let openedNewWindow = args["open_in_new_window"]?.boolValue ?? false
                // Get window_id from response (new window case) or args (explicit target)
                let responseWindowID = obj["window_id"]?.intValue
                let argsWindowID = args["window_id"]?.intValue

                if openedNewWindow, let newWindowID = responseWindowID {
                    out.append("## Workspace Opened in New Window ✅")
                    if let wsName = args["workspace"]?.stringValue {
                        out.append("- **Workspace**: \(wsName)")
                    }
                    out.append("- **New Window ID**: `\(newWindowID)`")
                    out.append("")
                    out.append("### Connection Binding")
                    out.append("Your connection has been automatically bound to the new window (ID: \(newWindowID)).")
                    out.append("All subsequent tool calls will target this window.")
                    out.append("")
                    out.append("### Next Steps")
                    out.append("- Use `bind_context` with `op=list` to see compose tabs and context_id values.")
                    out.append("- Use `-w \(newWindowID)` when invoking CLI commands to target this window.")
                } else {
                    out.append("## Workspace Switch ✅")
                    if let wsName = args["workspace"]?.stringValue {
                        out.append("- **Workspace**: \(wsName)")
                    }
                    if let windowID = argsWindowID {
                        out.append("- **Window**: \(windowID)")
                    }
                    out.append("")
                    out.append("### Next Steps")
                    out.append("- Your tools now operate in the switched workspace context.")
                    out.append("- Use `bind_context` with `op=list` to see compose tabs and context_id values.")
                }
                return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]

            case "create":
                var out: [String] = []
                let openedNewWindow = args["open_in_new_window"]?.boolValue ?? false
                let switchToCreated = args["switch_to_created"]?.boolValue ?? true
                let responseWindowID = obj["window_id"]?.intValue
                let argsWindowID = args["window_id"]?.intValue

                if openedNewWindow, let newWindowID = responseWindowID {
                    out.append("## Workspace Created in New Window ✅")
                    if let name = args["name"]?.stringValue {
                        out.append("- **Name**: \(name)")
                    }
                    out.append("- **New Window ID**: `\(newWindowID)`")
                    out.append("")
                    out.append("### Connection Binding")
                    out.append("Your connection has been automatically bound to the new window (ID: \(newWindowID)).")
                    out.append("All subsequent tool calls will target this window.")
                } else {
                    out.append("## Workspace Created ✅")
                    if let name = args["name"]?.stringValue {
                        out.append("- **Name**: \(name)")
                    }
                    if let windowID = argsWindowID {
                        out.append("- **Window**: \(windowID)")
                    }
                    if switchToCreated {
                        out.append("- **Switched**: active workspace is now the new workspace")
                    }
                }
                return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]

            case "hide", "unhide":
                let isHide = responseAction == "hide"
                var out: [String] = []
                out.append(isHide ? "## Workspace Hidden ✅" : "## Workspace Unhidden ✅")
                if let wsName = args["workspace"]?.stringValue {
                    out.append("- **Workspace**: \(wsName)")
                }
                if isHide {
                    out.append("- **Recoverability**: workspace data was not deleted; use `workspace list --include-hidden` and `workspace unhide <workspace>` to recover it.")
                }
                return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]

            case "delete":
                var out: [String] = []
                out.append("## Workspace Deleted ✅")
                if let wsName = args["workspace"]?.stringValue {
                    out.append("- **Workspace**: \(wsName)")
                }
                if let closedID = obj["closed_window_id"]?.intValue {
                    out.append("- **Closed Window**: `\(closedID)`")
                }
                return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]

            case "add_folder":
                var out: [String] = []
                out.append("## Folder Added ✅")
                if let path = args["folder_path"]?.stringValue {
                    out.append("- **Folder**: `\(path)`")
                }
                if let wsName = args["workspace"]?.stringValue {
                    out.append("- **Workspace**: \(wsName)")
                }
                return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]

            case "remove_folder":
                var out: [String] = []
                out.append("## Folder Removed ✅")
                if let path = args["folder_path"]?.stringValue {
                    out.append("- **Folder**: `\(path)`")
                }
                if let wsName = args["workspace"]?.stringValue {
                    out.append("- **Workspace**: \(wsName)")
                }
                return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]

            case "create_tab", "close_tab":
                guard let tabsArr = obj["tabs"]?.arrayValue,
                      let first = tabsArr.first?.objectValue
                else {
                    return formatGeneric(value: value)
                }
                let heading = responseAction == "create_tab" ? "## Tab Created ✅" : "## Tab Closed ✅"
                var out: [String] = [heading]
                if let name = first["name"]?.stringValue, !name.isEmpty {
                    out.append("- **Context**: \(name)")
                }
                if let id = first["id"]?.stringValue, !id.isEmpty {
                    out.append("- **ID**: `\(id)`")
                }
                if let contextID = first["context_id"]?.stringValue ?? first["contextID"]?.stringValue, !contextID.isEmpty {
                    out.append("- **Context ID**: `\(contextID)`")
                }
                if let workspaceName = first["workspace_name"]?.stringValue ?? first["workspaceName"]?.stringValue, !workspaceName.isEmpty {
                    out.append("- **Workspace**: \(workspaceName)")
                }
                if let windowID = first["window_id"]?.intValue ?? first["windowID"]?.intValue {
                    out.append("- **Window**: \(windowID)")
                }
                if responseAction == "create_tab" {
                    out.append("- **Bound to connection**: \((args["bind"]?.boolValue ?? true) ? "yes" : "no")")
                    out.append("- **Focused in UI**: \((args["focus"]?.boolValue ?? false) ? "yes" : "no")")
                }
                return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]

            default:
                break
            }
        }

        // Fallback to generic
        return formatGeneric(value: value)
    }

    static func formatDiscoverContext(
        value: Value, oracleModelID: (String, String?) -> String = defaultOracleModelID
    ) -> [MCP.Tool.Content] {
        if case let .object(obj) = value {
            var out: [String] = []
            if let statusStr = obj["status"]?.stringValue {
                let statusLower = statusStr.lowercased()
                if statusLower != "completed" {
                    let icon = statusLower == "cancelled" ? "⚠️" : statusIcon(success: false)
                    out.append("## Discover Context \(icon)")
                    out.append("- Status: \(statusStr)")
                }
            }
            if let prompt = obj["prompt"]?.stringValue, !prompt.isEmpty {
                if !out.isEmpty {
                    out.append("")
                }
                out.append("## Final Prompt")
                out.append(prompt)
            }
            if let selection = obj["selection"]?.stringValue, !selection.isEmpty {
                if !out.isEmpty {
                    out.append("")
                }
                out.append("## Selection")
                out.append(selection)
            }

            var blocks: [MCP.Tool.Content] = out.isEmpty ? [] : [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]

            // If plan/question was generated, format it using oracle_send formatter
            if let planObj = obj["plan"], case .object = planObj {
                // Use response_type to determine the heading
                let responseType = obj["response_type"]?.stringValue
                let heading = switch responseType {
                case "question":
                    "## Generated Answer"
                case "plan":
                    "## Generated Plan"
                default:
                    "## Generated Response"
                }
                let separator = blocks.isEmpty ? "" : "\n\n---\n\n"
                if let groupBlock = formatOracleGroup(value: planObj, heading: heading, oracleModelID: oracleModelID) {
                    blocks.append(.text(text: separator + groupBlock, annotations: nil, _meta: nil))
                } else {
                    blocks.append(.text(text: "\(separator)\(heading)\n", annotations: nil, _meta: nil))
                    let planBlocks = formatChatSend(args: [:], value: planObj, emitResources: false, oracleModelID: oracleModelID)
                    blocks.append(contentsOf: planBlocks)
                }
            }

            // If review was generated, format it using oracle_send formatter
            if let reviewObj = obj["review"], case .object = reviewObj {
                let separator = blocks.isEmpty ? "" : "\n\n---\n\n"
                if let groupBlock = formatOracleGroup(value: reviewObj, heading: "## Code Review", oracleModelID: oracleModelID) {
                    blocks.append(.text(text: separator + groupBlock, annotations: nil, _meta: nil))
                } else {
                    blocks.append(.text(text: "\(separator)## Code Review\n", annotations: nil, _meta: nil))
                    let reviewBlocks = formatChatSend(args: [:], value: reviewObj, emitResources: false, oracleModelID: oracleModelID)
                    blocks.append(contentsOf: reviewBlocks)
                }
            }

            // Follow-up hint
            if let hint = obj["follow_up_hint"]?.stringValue {
                let prefix = blocks.isEmpty ? "" : "\n\n"
                blocks.append(.text(text: "\(prefix)> 💡 \(hint)", annotations: nil, _meta: nil))
            }

            if let exportPath = obj["oracle_export_path"]?.stringValue,
               let handoffBlock = oracleExportBlock(
                   path: exportPath,
                   instruction: obj["oracle_export_instruction"]?.stringValue ?? AgentOracleExport.instruction(path: exportPath)
               )
            {
                let prefix = blocks.isEmpty ? "" : "\n\n"
                blocks.append(.text(text: "\(prefix)\(handoffBlock)", annotations: nil, _meta: nil))
            }

            return blocks
        }
        return formatGeneric(value: value)
    }

    static func formatOracleGroup(
        value: Value,
        heading: String, oracleModelID: (String, String?) -> String
    ) -> String? {
        guard let dto = value.decode(ToolResultDTOs.ChatSendDTO.self),
              let count = dto.oracleCount,
              let results = dto.oracleResults,
              count == results.count,
              count > 1
        else { return nil }

        let ordered = results.sorted { $0.laneIndex < $1.laneIndex }
        guard ordered.enumerated().allSatisfy({ offset, lane in
            lane.laneIndex == offset && lane.role == (offset == 0 ? "primary" : "additional")
        }) else { return nil }

        var lines = [heading]
        if let status = dto.status {
            lines.append("- Oracle group status: \(status)")
        }
        if let groupID = dto.oracleGroupID {
            lines.append("- Oracle group: `\(groupID)`")
        }
        let backgroundTurnID = value.objectValue?["oracle_turn_id"]?.stringValue
        if backgroundTurnID != nil, let object = value.objectValue {
            let keys = ["oracle_group_id", "oracle_turn_id", "chat_id", "mode", "backend", "context_id", "agent_session_id", "agent_run_id"]
            lines.append(rawJSONString(.object(object.filter { keys.contains($0.key) })))
        }
        let payload = OracleLaneMarkdownPayload(lanes: ordered.map { lane in
            let status: OracleLaneMarkdownPayload.Status = switch OracleLaneResultStatus(rawValue: lane.status) {
            case .completed: .completed
            case .failed: .failed
            case .cancelled: .cancelled
            case nil: .unavailable
            }
            return OracleLaneMarkdownPayload.Lane(
                laneIndex: lane.laneIndex,
                chatID: lane.chatID,
                providerID: lane.executionProfile?.providerID ?? lane.providerID,
                modelID: oracleModelID(lane.modelID, lane.executionProfile?.modelID),
                effectiveReasoningEffort: lane.executionProfile?.effectiveReasoningEffort,
                status: status,
                response: lane.response,
                partialResponse: lane.error?.partialResponse,
                errorCode: lane.error?.code,
                errorMessage: lane.error?.message
            )
        })
        if let preamble = OracleGroupDeliveryContract.preamble(lanes: payload.lanes.map { lane in
            OracleGroupDeliveryContract.Lane(
                laneIndex: lane.laneIndex,
                modelID: lane.modelID,
                chatID: lane.chatID,
                status: lane.status.rawValue,
                response: lane.response,
                partialResponse: lane.partialResponse
            )
        }, reconciliationGuidance: dto.oracleReconciliationGuidance, backgroundTurnID: backgroundTurnID) {
            lines.append("")
            lines.append(preamble)
        }
        let laneMarkdown = OracleLaneMarkdownFormatter.format(payload)
        if !laneMarkdown.isEmpty {
            lines.append("")
            lines.append(laneMarkdown)
        }
        if let warnings = dto.warnings {
            for warning in warnings {
                lines.append("")
                lines.append("Warning [\(warning.code)]: \(warning.message)")
            }
        }
        if let endMarker = OracleGroupDeliveryContract.endMarker(laneCount: ordered.count) {
            lines.append("")
            lines.append(endMarker)
        }
        // MCP clients may concatenate adjacent text blocks with no separator;
        // end with a line break so the end marker stays on its own line.
        return lines.joined(separator: "\n") + "\n"
    }

    static func formatFileAction(value: Value) -> [MCP.Tool.Content] {
        if let dto = value.decode(ToolResultDTOs.FileActionReply.self) {
            var out: [String] = []
            let ok = dto.status.lowercased() == "ok"
            out.append("## File Action \(statusIcon(success: ok))")
            out.append("- Action: \(dto.action)")
            out.append("- Path: `\(dto.path)`")
            if let np = dto.newPath { out.append("- New path: `\(np)`") }
            if dto.action.lowercased() == "delete", ok { out.append("- Result: Moved to macOS Trash") }
            if let warning = dto.warning, !warning.isEmpty { out.append("- Warning: \(warning)") }
            if let operationID = dto.operationID { out.append("- Operation ID: `\(operationID)`") }
            if let mutationState = dto.mutationState { out.append("- Mutation: \(mutationState)") }
            if let freshness = dto.freshness { out.append("- Freshness: \(freshness)") }
            if let message = dto.errorMessage, !message.isEmpty { out.append("- Error: \(message)") }
            if let code = dto.errorCode, !code.isEmpty { out.append("- **Code**: \(code)") }
            if dto.retryable == true { out.append("- Retryable: yes") }
            if let retryAfter = dto.retryAfterMilliseconds { out.append("- Retry after: \(retryAfter) ms") }
            if let suggestion = dto.suggestion, !suggestion.isEmpty { out.append("- Suggestion: \(suggestion)") }
            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }
        if case let .object(obj) = value {
            var out: [String] = []
            out.append("## File Action \(statusIcon(success: true))")
            let action = obj["action"]?.stringValue
            if let a = action { out.append("- Action: \(a)") }
            if let p = obj["path"]?.stringValue { out.append("- Path: `\(p)`") }
            if let np = obj["new_path"]?.stringValue { out.append("- New path: `\(np)`") }
            if action?.lowercased() == "delete" { out.append("- Result: Moved to macOS Trash") }
            if let st = obj["status"]?.stringValue { out.append("- Status: \(st)") }
            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }
        if let s = value.stringValue {
            return [.text(text: "## File Action \(statusIcon(success: !s.isEmpty))\n\(s)", annotations: nil, _meta: nil)]
        }
        return formatGeneric(value: value)
    }
}
