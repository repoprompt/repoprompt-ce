import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptWorkspaceContext

package extension ToolOutputFormatter {
    static func formatSearch(value: Value) -> [MCP.Tool.Content] {
        if let dto = value.decode(ToolResultDTOs.SearchResultDTO.self) {
            if let error = dto.errorMessage, !error.isEmpty {
                return [.text(text: searchErrorResults(dto: dto, error: error), annotations: nil, _meta: nil)]
            }
            let text = searchResults(dto: dto)
            return [.text(text: text, annotations: nil, _meta: nil)]
        }
        if let s = value.stringValue {
            // Legacy plain text
            return [.text(text: "## Search Results \(statusIcon(success: !s.isEmpty))\n\(s)", annotations: nil, _meta: nil)]
        }
        return formatGeneric(value: value)
    }

    static func matchSnippetLines(for group: ToolResultDTOs.SearchResultDTO.ContentMatchGroup, adjacency: Int = 2) -> [String] {
        struct LineInfo {
            package let text: String
            package let isMatch: Bool
        }
        struct Segment {
            package var start: Int
            package var end: Int
            package var lines: [Int: LineInfo]
        }

        var segments: [Segment] = []
        var matchFrequency: [Int: Int] = [:]

        for match in group.lines {
            var lineEntries: [Int: LineInfo] = [:]
            var minLine = match.lineNumber
            var maxLine = match.lineNumber

            if let before = match.contextBefore {
                for ctx in before {
                    lineEntries[ctx.lineNumber] = LineInfo(text: ctx.lineText, isMatch: false)
                    minLine = min(minLine, ctx.lineNumber)
                    maxLine = max(maxLine, ctx.lineNumber)
                }
            }

            lineEntries[match.lineNumber] = LineInfo(text: match.lineText, isMatch: true)
            matchFrequency[match.lineNumber, default: 0] += 1
            minLine = min(minLine, match.lineNumber)
            maxLine = max(maxLine, match.lineNumber)

            if let after = match.contextAfter {
                for ctx in after {
                    lineEntries[ctx.lineNumber] = LineInfo(text: ctx.lineText, isMatch: false)
                    minLine = min(minLine, ctx.lineNumber)
                    maxLine = max(maxLine, ctx.lineNumber)
                }
            }

            segments.append(Segment(start: minLine, end: maxLine, lines: lineEntries))
        }

        segments.sort { $0.start < $1.start }
        var merged: [Segment] = []
        for seg in segments {
            if var last = merged.popLast() {
                if seg.start <= last.end + adjacency {
                    last.start = min(last.start, seg.start)
                    last.end = max(last.end, seg.end)
                    for (lineNumber, info) in seg.lines {
                        if let existing = last.lines[lineNumber] {
                            last.lines[lineNumber] = LineInfo(text: existing.text, isMatch: existing.isMatch || info.isMatch)
                        } else {
                            last.lines[lineNumber] = info
                        }
                    }
                    merged.append(last)
                } else {
                    merged.append(last)
                    merged.append(seg)
                }
            } else {
                merged.append(seg)
            }
        }

        var block: [String] = []
        for (index, segment) in merged.enumerated() {
            if index > 0 { block.append("") }
            let ordered = segment.lines.keys.sorted()
            var previousLine: Int?
            for lineNumber in ordered {
                if let previousLine, lineNumber > previousLine + 1 {
                    block.append(renderSnippetGapLine())
                }
                guard let info = segment.lines[lineNumber] else { continue }
                if info.isMatch {
                    let occurrences = max(1, matchFrequency[lineNumber] ?? 1)
                    block.append(renderSnippetLine(number: lineNumber, text: info.text, marker: "▶ ", occurrences: occurrences))
                } else {
                    block.append(renderSnippetLine(number: lineNumber, text: info.text, marker: "  "))
                }
                previousLine = lineNumber
            }
        }
        return block
    }

    private static func renderSnippetLine(number: Int, text: String, marker: String, occurrences: Int = 1) -> String {
        let locale = Locale(identifier: "en_US_POSIX")
        let paddedNumber = String(format: "%5d", locale: locale, number)
        let clipped = truncateSnippetLine(text)
        let suffix = occurrences > 1 ? " ×\(occurrences)" : ""
        return "\(paddedNumber) │ \(marker)\(clipped)\(suffix)"
    }

    private static func renderSnippetGapLine() -> String {
        let pad = String(repeating: " ", count: 5)
        return "\(pad) │   ⋮"
    }

    static func truncateSnippetLine(_ text: String, limit: Int = 160) -> String {
        guard text.count > limit else { return text }
        let endIndex = text.index(text.startIndex, offsetBy: limit - 1)
        let prefix = String(text[text.startIndex ..< endIndex])
        return prefix + "…"
    }

    /// Fallback: present Value as a single fenced JSON block.
    static func formatGeneric(value: Value) -> [MCP.Tool.Content] {
        let json = prettyJSON(value)
        return [.text(text: "```json\n\(json)\n```", annotations: nil, _meta: nil)]
    }

    static func formatAgentRun(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        formatAgentControlRun(
            args: args,
            value: value,
            title: "Agent run",
            operationFallback: "run",
            multiPollTitle: "Agent run · Poll (multiple)",
            supportsRespondGuidance: true
        )
    }

    static func formatAgentExplore(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        formatAgentControlRun(
            args: args,
            value: value,
            title: "Agent explore",
            operationFallback: "explore",
            multiPollTitle: "Agent explore · Poll (multiple)",
            multiStartTitle: "Agent explore · Start (multiple)",
            supportsRespondGuidance: false
        )
    }

    private static func formatAgentControlRun(
        args: [String: Value],
        value: Value,
        title: String,
        operationFallback: String,
        multiPollTitle: String,
        multiStartTitle: String? = nil,
        supportsRespondGuidance: Bool
    ) -> [MCP.Tool.Content] {
        guard let object = value.objectValue else {
            return formatGeneric(value: value)
        }
        // Multi-start collection response
        if let multiStartTitle,
           let startMeta = object["start"]?.objectValue,
           startMeta["mode"]?.stringValue == "many"
        {
            return formatMultiStart(object: object, startMeta: startMeta, title: multiStartTitle)
        }
        // Multi-poll collection response
        if let pollMeta = object["poll"]?.objectValue, pollMeta["mode"]?.stringValue == "many" {
            return formatMultiPoll(object: object, pollMeta: pollMeta, title: multiPollTitle)
        }
        let op = prettifiedAgentControlOperation(args["op"]?.stringValue, fallback: operationFallback)
        let session = object["session"]?.objectValue
        let agent = object["agent"]?.objectValue
        let interaction = object["interaction"]?.objectValue
        let meta = object["_meta"]?.objectValue
        let sessionID = object["session_id"]?.stringValue ?? session?["id"]?.stringValue
        let runID = object["run_id"]?.stringValue
        let status = prettifiedAgentStatus(object["status"]?.stringValue)
        let statusText = object["status_text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionName = session?["name"]?.stringValue
        let agentName = agent?["name"]?.stringValue ?? agent?["id"]?.stringValue
        let model = agent?["model"]?.stringValue
        let reasoning = agent?["reasoning_effort"]?.stringValue
        let assistantText = object["assistant_text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isTerminal: Bool = {
            guard let raw = object["status"]?.stringValue else { return false }
            return ["completed", "failed", "cancelled", "expired"].contains(raw)
        }()
        let interactionKind = prettifiedAgentStatus(interaction?["kind"]?.stringValue)
        let interactionPrompt = interaction?["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let delivery = humanizedAgentDelivery(meta?["delivery"]?.stringValue)
        let failureReason = object["failure_reason"]?.stringValue
        let workflowName = object["workflow_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let workflowID = object["workflow_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let worktrees = agentRunWorktreeObjects(from: object)

        var lines = ["**\(title) · \(op)**"]
        if let status {
            lines.append("- Status: **\(status)**")
        }
        if let failureReason, !failureReason.isEmpty {
            lines.append("- Failure reason: `\(failureReason)`")
        }
        if let workflowName, !workflowName.isEmpty {
            if let workflowID, !workflowID.isEmpty, workflowID != workflowName {
                lines.append("- Workflow: `\(workflowName)` (`\(workflowID)`)")
            } else {
                lines.append("- Workflow: `\(workflowName)`")
            }
        } else if let workflowID, !workflowID.isEmpty {
            lines.append("- Workflow: `\(workflowID)`")
        }
        if let statusText, !statusText.isEmpty {
            lines.append("- Note: \(statusText)")
        }
        if let sessionName, !sessionName.isEmpty {
            lines.append("- Session: `\(sessionName)`")
        }
        if let sessionID, !sessionID.isEmpty {
            lines.append("- Session ID: `\(sessionID)`")
        }
        if let runID, !runID.isEmpty {
            lines.append("- Run ID: `\(runID)`")
        }
        lines.append(contentsOf: formattedAgentRunWorktreeLines(worktrees))
        if worktrees.isEmpty, object["worktree_binding_state"]?.stringValue == "unbound" {
            lines.append("- Worktree: **unbound** (reads the logical root checkout)")
        }
        if let bindingWarning = object["worktree_binding_warning"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bindingWarning.isEmpty
        {
            lines.append("- ⚠️ Worktree binding: \(bindingWarning)")
        }
        // Wait metadata
        let waitMeta = object["wait"]?.objectValue
        let steeringMessage = waitMeta?["steering_message"]?.stringValue
        if let waitMeta, waitMeta["mode"]?.stringValue == "any" {
            let waitResult = waitMeta["result"]?.stringValue ?? ""
            let waitedCount = waitMeta["waited_count"]?.intValue
            let winnerSessionID = waitMeta["winner_session_id"]?.stringValue
            let pendingIDs = waitMeta["pending_session_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let countText = waitedCount.map(String.init) ?? "multiple"
            lines.append("- Wait: first-of-\(countText) sessions")
            switch waitResult {
            case "snapshot_ready":
                lines.append("- Result: **winner ready**")
            case "timed_out":
                lines.append("- Result: **timed out** (no session reached interesting state)")
            case "expired":
                lines.append("- Result: **session expired**")
            default:
                lines.append("- Result: `\(waitResult)`")
            }
            if let winnerSessionID, !winnerSessionID.isEmpty {
                lines.append("- Winner: `\(winnerSessionID)`")
            }
            if !pendingIDs.isEmpty {
                lines.append("- Pending: \(pendingIDs.map { "`\($0)`" }.joined(separator: ", "))")
            }
        }
        if let steeringMessage, !steeringMessage.isEmpty {
            lines.append("\n**Steering message**\n\n\(steeringMessage)")
        }
        if let agentName, !agentName.isEmpty {
            var agentLine = "- Agent: **\(agentName)**"
            if let model, !model.isEmpty {
                agentLine += " · `\(model)`"
            }
            if let reasoning, !reasoning.isEmpty {
                agentLine += " · reasoning `\(reasoning)`"
            }
            lines.append(agentLine)
            if let parameters = agent?["model_parameters"]?.arrayValue,
               !parameters.isEmpty
            {
                let selected = parameters.compactMap { parameter -> String? in
                    guard let selection = parameter.objectValue,
                          let configID = selection["config_id"]?.stringValue,
                          let value = selection["value"]?.stringValue
                    else { return nil }
                    return "`\(configID)=\(value)`"
                }
                if !selected.isEmpty {
                    lines.append("- Model parameters: \(selected.joined(separator: ", "))")
                }
            }
        }
        if let interactionKind, !interactionKind.isEmpty {
            lines.append("- Interaction: **\(interactionKind)**")
        }
        let interactionID = object["interaction_id"]?.stringValue ?? interaction?["id"]?.stringValue
        let isApproval = interaction?["kind"]?.stringValue == "approval"
        if let interactionID, !interactionID.isEmpty {
            lines.append("- Interaction ID: `\(interactionID)`")
        }
        if let delivery {
            lines.append("- Delivery: \(delivery)")
        }
        if object["status"]?.stringValue == "waiting_for_input",
           let interactionID, !interactionID.isEmpty,
           let sessionID, !sessionID.isEmpty
        {
            lines.append("")
            if supportsRespondGuidance, isApproval, let interaction {
                if let nested = interaction["id"]?.stringValue, !nested.utf8.elementsEqual(interactionID.utf8) {
                    lines.append("The pending approval has changed. Refresh the run before responding.")
                } else if let nested = session?["id"]?.stringValue, !nested.utf8.elementsEqual(sessionID.utf8) {
                    lines.append("The session has changed. Refresh the run before responding.")
                } else {
                    lines.append(contentsOf: formattedAgentRunApprovalRequestLines(
                        interaction, sessionID: sessionID, interactionID: interactionID
                    ))
                }
            } else if supportsRespondGuidance {
                let kindRaw = interaction?["kind"]?.stringValue ?? ""
                lines.append("### How to respond")
                lines.append("Use `agent_run` with `op=respond`, `session_id=\"\(sessionID)\"`, and `interaction_id=\"\(interactionID)\"`.")
                switch kindRaw {
                case "instruction":
                    lines.append("- Provide `response=\"<your instruction text>\"`")
                    lines.append("- **Important**: Use `respond`, not `steer`, while status is `waiting_for_input`.")
                case "question":
                    let options = interaction?["options"]?.arrayValue ?? []
                    if !options.isEmpty {
                        let labels = options.compactMap { $0.objectValue?["label"]?.stringValue }
                        lines.append("- Allowed choices: \(labels.map { "`\($0)`" }.joined(separator: ", "))")
                    }
                    lines.append("- Provide `response=\"<answer>\"` or `response=\"skip\"` to skip.")
                case "user_input":
                    let fields = interaction?["fields"]?.arrayValue ?? []
                    if fields.count == 1 {
                        lines.append("- Provide `response=\"<value>\"` as a shorthand for a single field.")
                    } else if !fields.isEmpty {
                        lines.append("- Provide `answers` object keyed by field id:")
                        for field in fields {
                            guard let f = field.objectValue, let fid = f["id"]?.stringValue else { continue }
                            let prompt = f["prompt"]?.stringValue ?? ""
                            lines.append("  - `\(fid)`: \(prompt)")
                        }
                    }
                default:
                    lines.append("- Provide `response=\"<your response>\"`")
                }
            } else {
                lines.append("### Waiting for input")
                lines.append("agent_explore does not support respond. Cancel this explore run or start a new explore run with clearer instructions.")
            }
        }
        if !isApproval, let interactionPrompt, !interactionPrompt.isEmpty {
            lines.append("\n**Prompt**\n\n\(interactionPrompt)")
        }
        if let assistantText, !assistantText.isEmpty {
            let heading = isTerminal ? "Output" : "Preview"
            lines.append("\n**\(heading)**\n\n\(assistantText)")
            if object["assistant_text_truncated"]?.boolValue == true {
                let total = object["assistant_text_characters"]?.intValue.map { " of \($0) characters" } ?? ""
                lines.append("\n_assistant_text truncated\(total); use `agent_manage get_log` for the full transcript._")
            }
        }
        return [.text(text: lines.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    /// Render the pending request before its response instructions. The runtime's
    /// decision list is authoritative, including when a provider offers fewer actions.
    private static func formattedAgentRunApprovalRequestLines(
        _ interaction: [String: Value],
        sessionID: String,
        interactionID: String
    ) -> [String] {
        let title = interaction["title"]?.stringValue ?? ""
        var lines = ["**Approval request**"]
        if !title.isEmpty {
            if isPlainApprovalText(title) { lines[0] = "**Approval request: \(title)**" }
            else { lines.append("- Tool:\n" + approvalBlock(title)) }
        }

        // A command may also appear as raw ACP input, and the same working
        // directory can be marked as code by the provider but not the host.
        var seen = Set<[Data]>()
        func append(label: String, value: String, code: Bool) {
            guard !value.isEmpty else { return }
            let key = label == "Input" ? "Command" : label
            guard seen.insert([Data(key.utf8), Data(value.utf8)]).inserted else { return }
            if !isPlainApprovalText(label) {
                lines.append("- Detail:\n" + approvalBlock(label + "\n" + value))
            } else if code || !isPlainApprovalText(value) {
                lines.append("- \(label):\n" + approvalBlock(value))
            } else {
                lines.append("- \(label): \(value)")
            }
        }
        for detail in interaction["details"]?.arrayValue ?? [] {
            guard let item = detail.objectValue, let label = item["label"]?.stringValue,
                  label != "Options", let value = item["value"]?.stringValue else { continue }
            append(label: label, value: value, code: item["is_code"]?.boolValue == true)
        }
        if let prompt = interaction["prompt"]?.stringValue {
            append(label: "Reason", value: prompt, code: false)
        }

        let decisions = ["accept", "accept_for_session", "accept_with_amendment", "decline", "cancel"]
        let options = interaction["options"]?.arrayValue ?? []
        let labels = options.compactMap { $0.objectValue?["label"]?.stringValue }
        // Older snapshots carried only the interaction ID and kind.
        let legacy = interaction["details"] == nil && options.isEmpty
        let allowed = legacy ? decisions : decisions.filter(labels.contains)
        lines.append("\n### How to respond")
        guard !allowed.isEmpty else {
            lines.append("No response values were advertised. Refresh the run before responding.")
            return lines
        }
        if allowed.contains("accept") {
            lines.append("- Copyable response: `agent_run op=respond session_id=\"\(sessionID)\" interaction_id=\"\(interactionID)\" response=\"accept\"`")
        } else {
            lines.append("Use `agent_run` with `op=respond`, `session_id=\"\(sessionID)\"`, and `interaction_id=\"\(interactionID)\"`.")
        }
        lines.append("- Allowed response values: \(allowed.map { "`\($0)`" }.joined(separator: ", "))")
        if allowed.contains("accept_with_amendment") {
            lines.append("- For `response=\"accept_with_amendment\"`, also provide `amendment=\"<text>\"`.")
        }
        return lines
    }

    private static func isPlainApprovalText(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || " .,-()/".unicodeScalars.contains($0)
        }
    }

    /// Keep Markdown, terminal controls and invisible direction changes literal.
    private static func approvalBlock(_ value: String) -> String {
        var visible = ""
        for scalar in value.unicodeScalars {
            if scalar != "\n", scalar != "\t",
               CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)
            {
                visible += "\\u{\(String(scalar.value, radix: 16))}"
            } else {
                visible.unicodeScalars.append(scalar)
            }
        }
        let fence = String(repeating: "`", count: AttachmentInlineText.fenceLength(for: visible))
        return "\(fence)\n\(visible)\n\(fence)"
    }

    private static func agentRunWorktreeObjects(from object: [String: Value]) -> [[String: Value]] {
        if let bindings = object["worktree_bindings"]?.arrayValue {
            let objects = bindings.compactMap(\.objectValue)
            if !objects.isEmpty { return objects }
        }
        if let worktree = object["worktree"]?.objectValue {
            return [worktree]
        }
        return []
    }

    private static func formattedAgentRunWorktreeLines(_ worktrees: [[String: Value]]) -> [String] {
        guard !worktrees.isEmpty else { return [] }
        if worktrees.count == 1, let line = formattedAgentRunWorktreeLine(worktrees[0], includeLogicalRoot: false) {
            return [line]
        }
        return worktrees.compactMap { formattedAgentRunWorktreeLine($0, includeLogicalRoot: true) }
    }

    private static func formattedAgentRunWorktreeLine(_ worktree: [String: Value], includeLogicalRoot: Bool) -> String? {
        let label = worktree["visual_label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = worktree["worktree_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = worktree["branch"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let worktreeID = worktree["worktree_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = worktree["worktree_root_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let color = worktree["visual_color_hex"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let logicalRoot = worktree["logical_root_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? worktree["logical_root_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let unavailable = worktree["unavailable"]?.boolValue == true
        let title = [label, name, branch, worktreeID].compactMap { value in
            value?.isEmpty == false ? value : nil
        }.first ?? "bound worktree"
        var components = ["- Worktree: **\(title)**"]
        if includeLogicalRoot, let logicalRoot, !logicalRoot.isEmpty {
            components.append("root `\(logicalRoot)`")
        }
        if let branch, !branch.isEmpty, branch != title {
            components.append("branch `\(branch)`")
        }
        if let worktreeID, !worktreeID.isEmpty {
            components.append("`\(worktreeID)`")
        }
        if let color, !color.isEmpty {
            components.append(color)
        }
        if let path, !path.isEmpty {
            components.append("path `\(path)`")
        }
        if unavailable {
            components.append("⚠️ unavailable")
        }
        return components.joined(separator: " · ")
    }

    private static func formatMultiStart(object: [String: Value], startMeta: [String: Value], title: String) -> [MCP.Tool.Content] {
        var lines = ["**\(title)**"]
        let startedCount = startMeta["started_count"]?.intValue ?? object["session_ids"]?.arrayValue?.count ?? 0
        let result = startMeta["result"]?.stringValue ?? ""
        let runningIDs = startMeta["running_session_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let terminalIDs = startMeta["terminal_session_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let interestingIDs = startMeta["interesting_session_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        lines.append("- Sessions started: \(startedCount)")
        if !result.isEmpty {
            lines.append("- Result: **\(prettifiedAgentStatus(result) ?? result)**")
        }
        lines.append("- Running: \(runningIDs.count)")
        if !terminalIDs.isEmpty {
            lines.append("- Terminal: \(terminalIDs.count)")
        }
        if !interestingIDs.isEmpty {
            lines.append("- Interesting: \(interestingIDs.count)")
        }
        let snapshots = object["snapshots"]?.arrayValue ?? []
        for snap in snapshots {
            guard let snapObj = snap.objectValue else { continue }
            let sid = snapObj["session_id"]?.stringValue ?? "?"
            let status = prettifiedAgentStatus(snapObj["status"]?.stringValue) ?? "unknown"
            let name = snapObj["session"]?.objectValue?["name"]?.stringValue
            var line = "- `\(sid)` — **\(status)**"
            if let name, !name.isEmpty {
                line += " (\(name))"
            }
            lines.append(line)
        }
        return [.text(text: lines.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func formatMultiPoll(object: [String: Value], pollMeta: [String: Value], title: String) -> [MCP.Tool.Content] {
        var lines = ["**\(title)**"]
        let polledCount = pollMeta["polled_count"]?.intValue ?? 0
        let interestingIDs = pollMeta["interesting_session_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let runningIDs = pollMeta["running_session_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let terminalIDs = pollMeta["terminal_session_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        lines.append("- Sessions polled: \(polledCount)")
        if !interestingIDs.isEmpty {
            lines.append("- Interesting: \(interestingIDs.count)")
        }
        if !runningIDs.isEmpty {
            lines.append("- Running: \(runningIDs.count)")
        }
        if !terminalIDs.isEmpty {
            lines.append("- Terminal: \(terminalIDs.count)")
        }
        let snapshots = object["snapshots"]?.arrayValue ?? []
        for snap in snapshots {
            guard let snapObj = snap.objectValue else { continue }
            let sid = snapObj["session_id"]?.stringValue ?? "?"
            let status = prettifiedAgentStatus(snapObj["status"]?.stringValue) ?? "unknown"
            let name = snapObj["session"]?.objectValue?["name"]?.stringValue
            var line = "- `\(sid)` — **\(status)**"
            if let name, !name.isEmpty {
                line += " (\(name))"
            }
            lines.append(line)
        }
        return [.text(text: lines.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func agentListGroupingEffort(
        modelID: String,
        reasoningEffort: String?,
        codexCatalogRecords: () -> [CodexDynamicModelRecord]
    ) -> String? {
        if let normalizedEffort = normalizedAgentListReasoningEffort(reasoningEffort) {
            return normalizedEffort
        }
        return CodexModelSpecifier(raw: modelID, catalogRecords: codexCatalogRecords).reasoningEffort?.rawValue
    }

    private static func normalizedAgentListReasoningEffort(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return CodexReasoningEffort.parse(trimmed)?.rawValue ?? trimmed.lowercased()
    }

    private static func agentListFamilyBase(modelID: String, groupingEffort: String?) -> String {
        guard let groupingEffort,
              let stripped = stripAgentListEffortSuffix(from: modelID, groupingEffort: groupingEffort)
        else {
            return modelID
        }
        return stripped
    }

    private static func stripAgentListEffortSuffix(from value: String, groupingEffort: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()
        for suffix in agentListEffortIDMarkers(for: groupingEffort) where lowered.hasSuffix(suffix) {
            let stripped = String(trimmed.dropLast(suffix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return stripped.isEmpty ? nil : stripped
        }
        return nil
    }

    private static func agentListEffortIDMarkers(for groupingEffort: String) -> [String] {
        let normalized = groupingEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return [] }
        var markers = ["-\(normalized)"]
        let hyphenated = normalized
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        if hyphenated != normalized {
            markers.append("-\(hyphenated)")
        }
        switch CodexReasoningEffort.parse(normalized) {
        case .some(.xhigh):
            markers.append("-x-high")
        case .some(.max):
            markers.append("-maximum")
        case .some(.medium):
            markers.append("-med")
        default:
            break
        }
        return Array(Set(markers))
    }

    private static func agentListFamilyDisplayName(
        _ modelName: String,
        modelID: String,
        groupingEffort: String
    ) -> String {
        let fallback = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? fallback : trimmed
        guard !candidate.isEmpty else { return modelName }
        let lowered = candidate.lowercased()
        for suffix in agentListEffortDisplayMarkers(for: groupingEffort) where lowered.hasSuffix(suffix) {
            let stripped = String(candidate.dropLast(suffix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return stripped.isEmpty ? candidate : stripped
        }
        return candidate
    }

    private static func agentListEffortDisplayMarkers(for groupingEffort: String) -> [String] {
        let normalized = groupingEffort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }
        let readableFallback = normalized
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        var labels = [normalized, readableFallback]
        if let parsed = CodexReasoningEffort.parse(normalized) {
            labels.append(parsed.displayName)
            if parsed == .xhigh {
                labels.append("X-High")
            }
        }
        return Array(Set(labels.map { " \($0.lowercased())" }))
    }

    static func formatAgentManage(
        args: [String: Value],
        value: Value,
        devinCatalog: () -> DevinModelCatalog?,
        codexCatalogRecords: () -> [CodexDynamicModelRecord]
    ) -> [MCP.Tool.Content] {
        guard let object = value.objectValue else {
            return formatGeneric(value: value)
        }
        let rawOp = args["op"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if rawOp == "cleanup_subagents" {
            return formatGeneric(value: value)
        }
        if rawOp == "extract_handoff" || rawOp == "handoff" {
            let outputPath = object["output_path"]?.stringValue
            let handoffXML = object["handoff_xml"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if outputPath == nil, let handoffXML, !handoffXML.isEmpty {
                return [.text(text: handoffXML, annotations: nil, _meta: nil)]
            }

            var handoffLines = ["**Agent manage · Extract Handoff**"]
            if let name = object["name"]?.stringValue, !name.isEmpty {
                handoffLines.append("- Name: `\(name)`")
            }
            if let sessionID = object["session_id"]?.stringValue, !sessionID.isEmpty {
                handoffLines.append("- Session: `\(sessionID)`")
            }
            if let source = object["source"]?.stringValue, !source.isEmpty {
                handoffLines.append("- Source: \(prettifiedAgentStatus(source) ?? source)")
            }
            if let status = object["file_contents_status"]?.stringValue, !status.isEmpty {
                handoffLines.append("- File contents: \(prettifiedAgentStatus(status) ?? status)")
            }
            if let outputPath, !outputPath.isEmpty {
                let bytes = object["bytes_written"]?.intValue ?? object["bytes"]?.intValue
                let suffix = bytes.map { " (\($0) bytes)" } ?? ""
                handoffLines.append("- Wrote: `\(outputPath)`\(suffix)")
            } else if let bytes = object["bytes"]?.intValue {
                handoffLines.append("- Bytes: \(bytes)")
            }
            if let handoffXML, !handoffXML.isEmpty {
                handoffLines.append("\n**Handoff XML**\n\n```xml\n\(handoffXML)\n```")
            }
            return [.text(text: handoffLines.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }

        let op = prettifiedAgentControlOperation(args["op"]?.stringValue, fallback: "manage")
        var lines = ["**Agent manage · \(op)**"]

        if let name = object["name"]?.stringValue, !name.isEmpty {
            lines.append("- Name: `\(name)`")
        }
        if let sessionID = object["session_id"]?.stringValue, !sessionID.isEmpty {
            lines.append("- Session: `\(sessionID)`")
        }
        if rawOp == "set_session_pin", let pinned = object["pinned"]?.boolValue {
            lines.append("- Pinned: **\(pinned ? "yes" : "no")**")
            if let changed = object["changed"]?.boolValue {
                lines.append("- Changed: \(changed ? "yes" : "no")")
            }
        }
        if rawOp == "reorder_pinned_sessions", let ids = object["session_ids"]?.arrayValue {
            lines.append("- Pinned order: \(ids.compactMap(\.stringValue).joined(separator: ", "))")
        }
        if let workflowName = object["workflow_name"]?.stringValue, !workflowName.isEmpty {
            lines.append("- Workflow: `\(workflowName)`")
        }
        if let agentObject = object["agent"]?.objectValue {
            let agentName = agentObject["name"]?.stringValue ?? agentObject["id"]?.stringValue
            if let agentName, !agentName.isEmpty {
                var agentLine = "- Agent: **\(agentName)**"
                if let model = agentObject["model"]?.stringValue, !model.isEmpty {
                    agentLine += " · `\(model)`"
                }
                lines.append(agentLine)
                if let parameters = agentObject["model_parameters"]?.arrayValue,
                   !parameters.isEmpty
                {
                    let selected = parameters.compactMap { parameter -> String? in
                        guard let object = parameter.objectValue,
                              let configID = object["config_id"]?.stringValue,
                              let value = object["value"]?.stringValue
                        else { return nil }
                        return "`\(configID)=\(value)`"
                    }
                    if !selected.isEmpty {
                        lines.append("- Model parameters: \(selected.joined(separator: ", "))")
                    }
                }
            }
        } else if let agent = object["agent"]?.stringValue, !agent.isEmpty {
            lines.append("- Agent: **\(agent)**")
        }
        let agentsArray = object["agents"]?.arrayValue
        let taskLabels = object["task_labels"]?.arrayValue
        if agentsArray != nil || (taskLabels?.isEmpty == false) {
            // Render resolved task labels if available, otherwise fall back to static list.
            // `task_labels` is the authoritative role-label surface; per-agent models below
            // are explicit compound `model_id` targets only.
            if let taskLabels, !taskLabels.isEmpty {
                lines.append("**Role labels** — authoritative `model_id` shortcuts:")
                for labelEntry in taskLabels {
                    guard let obj = labelEntry.objectValue,
                          let label = obj["label"]?.stringValue,
                          let name = obj["name"]?.stringValue else { continue }
                    lines.append("`\(label)` — \(name)")
                }
            } else if agentsArray != nil {
                lines.append("**Role labels** — pass as `model_id`:")
                lines.append("`explore` · `engineer` · `pair` · `design`")
            }
            lines.append("")
        }
        if let agents = agentsArray {
            for entry in agents {
                guard let agent = entry.objectValue else { continue }
                let name = agent["name"]?.stringValue ?? "Unknown"
                let available = agent["available"]?.boolValue == true

                lines.append("**\(name)**\(available ? "" : " *(unavailable)*")")
                guard let models = agent["models"]?.arrayValue, !models.isEmpty else { continue }

                // Group models by base ID (strip effort suffix) to collapse Codex families.
                // Per-agent model entries are explicit compound `model_id` targets only;
                // role routing is surfaced via top-level `task_labels` above.
                var families: [(base: String, name: String, efforts: [String])] = []
                var seen: Set<String> = []

                for model in models {
                    guard let m = model.objectValue else { continue }
                    let modelID = m["model_id"]?.stringValue ?? ""
                    let modelName = m["name"]?.stringValue ?? ""
                    let effort = m["reasoning_effort"]?.stringValue

                    // Extract base: everything after "agentRaw:" minus an explicit or supported effort suffix.
                    let afterColon = modelID.contains(":") ? String(modelID[modelID.index(after: modelID.firstIndex(of: ":")!)...]) : modelID
                    let agentPrefix = modelID.contains(":") ? String(modelID[...modelID.firstIndex(of: ":")!]) : ""
                    // Devin effort IDs are grouped by their catalog family, not by suffix parsing.
                    let devinEntry = agentPrefix == "devin:" ? devinCatalog()?.entry(matching: afterColon) : nil
                    let groupingEffort = devinEntry.map { $0.thinking?.choiceRaw }
                        ?? agentListGroupingEffort(
                            modelID: afterColon,
                            reasoningEffort: effort,
                            codexCatalogRecords: codexCatalogRecords
                        )
                    let base = devinEntry.map { $0.thinking == nil ? afterColon : $0.familyID }
                        ?? agentListFamilyBase(modelID: afterColon, groupingEffort: groupingEffort)
                    let familyKey = agentPrefix + base

                    if let groupingEffort, seen.contains(familyKey) {
                        // Add effort to existing family
                        if let idx = families.firstIndex(where: { familyKey == "\(agentPrefix)\($0.base)" }),
                           !families[idx].efforts.contains(groupingEffort)
                        {
                            families[idx].efforts.append(groupingEffort)
                        }
                    } else if let groupingEffort, !seen.contains(familyKey) {
                        // New family with efforts
                        seen.insert(familyKey)
                        let baseName = devinEntry?.familyDisplayName ?? agentListFamilyDisplayName(
                            modelName,
                            modelID: afterColon,
                            groupingEffort: groupingEffort
                        )
                        families.append((base: base, name: baseName, efforts: [groupingEffort]))
                    } else {
                        // Simple model (no effort variants)
                        families.append((base: base, name: modelName, efforts: []))
                    }
                }

                let agentPrefix: String = {
                    guard let first = models.first?.objectValue?["model_id"]?.stringValue,
                          let colonIdx = first.firstIndex(of: ":") else { return "" }
                    return String(first[...colonIdx])
                }()

                for family in families {
                    if family.efforts.isEmpty {
                        if family.base == "default" { continue }
                        lines.append("  `\(agentPrefix)\(family.base)` — \(family.name)")
                    } else {
                        let effortList = family.efforts.joined(separator: "|")
                        lines.append("  `\(agentPrefix)\(family.base)-{\(effortList)}` — \(family.name)")
                    }
                }
                for model in models {
                    guard let modelObject = model.objectValue,
                          let modelID = modelObject["model_id"]?.stringValue,
                          let parameters = modelObject["model_parameters"]?.arrayValue,
                          !parameters.isEmpty
                    else { continue }
                    lines.append("  Parameters for `\(modelID)`:")
                    for parameter in parameters {
                        guard let parameterObject = parameter.objectValue,
                              let configID = parameterObject["config_id"]?.stringValue,
                              let parameterName = parameterObject["name"]?.stringValue,
                              let choices = parameterObject["choices"]?.arrayValue
                        else { continue }
                        let choiceValues = choices.compactMap {
                            $0.objectValue?["value"]?.stringValue
                        }.joined(separator: "|")
                        let current = parameterObject["current_value"]?.stringValue
                        let currentSuffix = current.map { " (current: `\($0)`)" } ?? ""
                        lines.append("    `\(configID)` — \(parameterName): `{\(choiceValues)}`\(currentSuffix)")
                    }
                }
            }
        }
        if let sessions = object["sessions"]?.arrayValue {
            if let scope = object["scope"]?.stringValue {
                lines.append("- Scope: `\(scope)` (not a workspace inventory)")
            }
            if let note = object["note"]?.stringValue {
                lines.append("- Note: \(note)")
            }
            if object["scope"]?.stringValue == "spawned_by_caller" {
                let matching = object["matching_child_count"]?.intValue ?? sessions.count
                lines.append("- Matching child sessions: **\(matching)** · returned **\(sessions.count)**; workspace inventory not requested")
                if let workspaceID = object["workspace_id"]?.stringValue {
                    lines.append("- Current workspace: `\(workspaceID)`")
                }
            } else if object["scope"]?.stringValue == "unresolved_caller" {
                lines.append("- Session discovery unavailable; no workspace count was determined")
            } else {
                lines.append("- Sessions: **\(sessions.count)**")
            }
            for entry in sessions {
                guard let session = entry.objectValue else { continue }
                let name = session["name"]?.stringValue ?? "Unnamed"
                let state = session["state"]?.stringValue ?? ""
                let agentObject = session["agent"]?.objectValue
                let agent = agentObject?["name"]?.stringValue ?? agentObject?["id"]?.stringValue ?? session["agent"]?.stringValue ?? ""
                var parts: [String] = [name]
                if let sessionID = session["session_id"]?.stringValue, !sessionID.isEmpty {
                    parts.append("`\(sessionID)`")
                }
                if !state.isEmpty { parts.append(state) }
                if !agent.isEmpty { parts.append(agent) }
                if rawOp == "list_pinned_sessions", let order = session["pinned_order"]?.intValue {
                    parts.append("manual rank \(order)")
                }
                if let parameters = agentObject?["model_parameters"]?.arrayValue {
                    let selected = parameters.compactMap { parameter -> String? in
                        guard let object = parameter.objectValue,
                              let configID = object["config_id"]?.stringValue,
                              let value = object["value"]?.stringValue
                        else { return nil }
                        return "\(configID)=\(value)"
                    }
                    if !selected.isEmpty { parts.append(selected.joined(separator: ",")) }
                }
                lines.append("  - \(parts.joined(separator: " · "))")
            }
        }
        if let workflows = object["workflows"]?.arrayValue {
            lines.append("- Workflows: **\(workflows.count)**")
            for entry in workflows {
                guard let workflow = entry.objectValue else { continue }
                let name = workflow["name"]?.stringValue ?? workflow["id"]?.stringValue ?? "Unnamed"
                lines.append("  - \(name)")
            }
        }
        if let deletedCount = object["deleted_count"]?.intValue {
            let skippedCount = object["skipped_count"]?.intValue ?? 0
            lines.append("- Deleted: **\(deletedCount)** sessions")
            if skippedCount > 0 {
                lines.append("- Skipped: **\(skippedCount)** sessions")
            }
            if let result = object["result"]?.stringValue { lines.append("- Result: `\(result)`") }
            // Every item is listed, so a caller can see what was deleted, not only what failed.
            for (key, label) in [("deleted_sessions", "deleted"), ("skipped_sessions", "skipped"), ("unprocessed_sessions", "unprocessed")] {
                for entry in object[key]?.arrayValue ?? [] {
                    guard let item = entry.objectValue else { continue }
                    let id = item["session_id"]?.stringValue ?? "unknown"
                    let name = item["name"]?.stringValue.map { " (\($0))" } ?? ""
                    guard let code = item["code"]?.stringValue ?? item["reason"]?.stringValue else {
                        lines.append("  - `\(id)`\(name) — \(label)")
                        continue
                    }
                    let detail = item["detail"]?.stringValue ?? item["message"]?.stringValue ?? ""
                    let next = item["next_step"]?.stringValue ?? "Inspect the session in the app."
                    lines.append("  - `\(id)`\(name) — \(label) `\(code)`: \(detail) Next: \(next)")
                }
            }
        }
        if let returned = object["returned_turn_count"]?.intValue,
           let total = object["total_turns"]?.intValue
        {
            lines.append("- Turns: **\(returned)/\(total)**")
            if let transcriptXML = object["transcript_xml"]?.stringValue,
               !transcriptXML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                lines.append("\n**Transcript**\n\n```xml\n\(transcriptXML)\n```")
            }
        }
        if lines.count == 1 {
            return formatGeneric(value: value)
        }
        return [.text(text: lines.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func humanizedAgentDelivery(_ raw: String?) -> String? {
        switch raw {
        case "started_run":
            "Started a new run."
        case "delivered_waiting_continuation":
            "Delivered immediately into the pending prompt."
        case "queued_follow_up":
            "Queued as the next turn once the active run reaches a safe handoff point."
        case "dispatched_codex_turn":
            "Delivered to the active Codex run."
        case "queued_claude_interrupt":
            "Queued for Claude and requested an interrupt at the next decision point."
        case "queued_acp_interrupt":
            "Queued for ACP and will cancel the active prompt before sending steering."
        case let raw? where !raw.isEmpty:
            prettifiedAgentStatus(raw)
        default:
            nil
        }
    }

    private static func prettifiedAgentStatus(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw
            .replacingOccurrences(of: "_", with: " ")
            .split(separator: " ")
            .map { word in
                guard let first = word.first else { return "" }
                return String(first).uppercased() + word.dropFirst().lowercased()
            }
            .joined(separator: " ")
    }

    private static func prettifiedAgentControlOperation(_ raw: String?, fallback: String) -> String {
        prettifiedAgentStatus(raw) ?? fallback.capitalized
    }

    /// Map file extension to code fence language tags.
    static func languageTag(forPath path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "m": return "objectivec"
        case "mm": return "objectivecpp"
        case "h", "hpp", "hh": return "cpp"
        case "c": return "c"
        case "cc", "cpp", "cxx": return "cpp"
        case "js", "mjs", "cjs": return "javascript"
        case "ts": return "typescript"
        case "tsx": return "tsx"
        case "jsx": return "jsx"
        case "py": return "python"
        case "rb": return "ruby"
        case "java": return "java"
        case "kt", "kts": return "kotlin"
        case "rs": return "rust"
        case "go": return "go"
        case "php": return "php"
        case "sh", "bash", "zsh": return "bash"
        case "yml", "yaml": return "yaml"
        case "json": return "json"
        case "toml": return "toml"
        case "md", "markdown": return "markdown"
        case "sql": return "sql"
        case "html", "htm": return "html"
        case "css": return "css"
        case "scss", "sass": return "scss"
        case "xml": return "xml"
        default: return ""
        }
    }

    /// Pretty-print Value as JSON for generic fallback display.
    static func prettyJSON(_ value: Value) -> String {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(value)
            return String(data: data, encoding: .utf8) ?? "{}"
        } catch {
            return "{}"
        }
    }

    static func parseDiffArray(_ arr: [Value]) -> [(path: String, patch: String)] {
        var diffs: [(String, String)] = []
        for v in arr {
            if let obj = v.objectValue {
                let path = obj["path"]?.stringValue ?? obj["file"]?.stringValue ?? ""
                let patch = obj["patch"]?.stringValue
                    ?? obj["diff"]?.stringValue
                    ?? obj["diff_text"]?.stringValue
                    ?? ""
                if !path.isEmpty, !patch.isEmpty {
                    diffs.append((path, patch))
                }
            }
        }
        return diffs
    }

    // MARK: - Helpers (root grouping)

    static func rootName(for path: String) -> String {
        let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.first.map(String.init) ?? "(unknown)"
    }

    private static func groupInfosByRoot(_ infos: [ToolResultDTOs.SelectedFileInfo]) -> [(root: String, items: [ToolResultDTOs.SelectedFileInfo])] {
        var buckets: [String: [ToolResultDTOs.SelectedFileInfo]] = [:]
        for info in infos {
            let root = rootName(for: info.path)
            buckets[root, default: []].append(info)
        }
        for (key, values) in buckets {
            buckets[key] = values.sorted { lhs, rhs in
                lhs.path < rhs.path
            }
        }
        return buckets.keys.sorted().map { ($0, buckets[$0] ?? []) }
    }

    private static let selectionSectionOrder: [(key: String, title: String)] = [
        ("full", "Full Files"),
        ("slice", "Slice Files"),
        ("codemap", "Codemap Files"),
        ("other", "Other Files")
    ]

    static func selectionRangeLookup(from slices: [ToolResultDTOs.FileSliceDTO]?) -> [String: [ToolResultDTOs.LineRangeDTO]] {
        guard let slices else { return [:] }
        var map: [String: [ToolResultDTOs.LineRangeDTO]] = [:]
        for slice in slices {
            map[slice.path] = slice.ranges
        }
        return map
    }

    static func selectionCountBreakdownText(_ summary: ToolResultDTOs.SelectionSummary) -> String {
        var parts: [String] = []
        if summary.fullCount > 0 { parts.append("\(summary.fullCount) full") }
        if summary.sliceCount > 0 { parts.append("\(summary.sliceCount) slice") }
        if summary.codemapCount > 0 { parts.append("\(summary.codemapCount) codemap") }
        return parts.joined(separator: ", ")
    }

    static func selectionTokenBreakdownText(_ summary: ToolResultDTOs.SelectionSummary) -> String {
        var parts: [String] = []
        if summary.fullTokens > 0 { parts.append("full \(summary.fullTokens)") }
        if summary.sliceTokens > 0 { parts.append("slice \(summary.sliceTokens)") }
        if summary.codemapTokens > 0 { parts.append("codemap \(summary.codemapTokens)") }
        return parts.joined(separator: ", ")
    }

    private static func sectionFilesByRenderMode(_ files: [ToolResultDTOs.SelectedFileInfo]) -> [String: [ToolResultDTOs.SelectedFileInfo]] {
        Dictionary(grouping: files) { info in
            switch info.renderMode {
            case "full": "full"
            case "slice": "slice"
            case "codemap": "codemap"
            default: "other"
            }
        }
    }

    /// Returns a concise origin suffix for codemap files, empty for non-codemaps
    private static func codemapOriginSuffix(for info: ToolResultDTOs.SelectedFileInfo) -> String {
        guard info.renderMode == "codemap" else { return "" }
        if let origin = info.codemapOrigin {
            switch origin {
            case "auto":
                return " (auto)"
            case "manual":
                return " (manual)"
            case "selected_mode":
                return " (selected)"
            default:
                return " (\(origin))"
            }
        }
        // Fallback to isAuto if codemapOrigin not set
        return info.isAuto ? " (auto)" : ""
    }

    static func formatRanges(_ ranges: [ToolResultDTOs.LineRangeDTO]) -> String {
        ranges.map { range in
            let rangeStr = range.startLine == range.endLine ? "\(range.startLine)" : "\(range.startLine)-\(range.endLine)"
            if let desc = range.description, !desc.isEmpty {
                return "\(rangeStr) (\(desc))"
            }
            return rangeStr
        }
        .joined(separator: ", ")
    }

    /// Style for selection file listing output
    enum SelectionListStyle {
        /// Path, line ranges, tokens, codemap origin (for power users / manage_selection)
        case detailed
        /// Path + line ranges only, minimal codemap labels (for workspace_context, embedded summaries)
        case compact
    }

    /// Formats a simple list of FileSliceDTO entries (for fallback scenarios when only slices exist)
    static func selectionSlicesLines(slices: [ToolResultDTOs.FileSliceDTO]) -> [String] {
        var lines: [String] = []
        for slice in slices {
            let formatted = formatRanges(slice.ranges)
            lines.append("• `\(slice.path)` — lines \(formatted)")
        }
        return lines
    }

    static func selectionSectionLines(
        files: [ToolResultDTOs.SelectedFileInfo],
        rangeLookup: [String: [ToolResultDTOs.LineRangeDTO]],
        showRootHeaders: Bool,
        style: SelectionListStyle = .detailed
    ) -> [String] {
        var lines: [String] = []
        let sectioned = sectionFilesByRenderMode(files)
        for (key, title) in selectionSectionOrder {
            guard let infos = sectioned[key], !infos.isEmpty else { continue }
            lines.append("")
            lines.append("#### \(title)")
            let groupedInfos = groupInfosByRoot(infos)
            for (root, entries) in groupedInfos {
                if showRootHeaders {
                    lines.append("##### Root: \(root)")
                }
                for info in entries {
                    let displayPath = showRootHeaders ? stripRootPrefix(info.path, root: root) : info.path
                    let ranges = info.ranges ?? rangeLookup[info.path]

                    switch style {
                    case .detailed:
                        // Emphasize ranges but keep tokens for manage_selection
                        var parts: [String] = []
                        if let ranges, !ranges.isEmpty {
                            let formatted = formatRanges(ranges)
                            parts.append("lines \(formatted)")
                        }
                        parts.append("\(info.tokens) tokens")
                        let originSuffix = codemapOriginSuffix(for: info)
                        if !originSuffix.isEmpty {
                            parts.append(originSuffix.trimmingCharacters(in: .whitespaces))
                        }
                        let details = parts.joined(separator: " — ")
                        lines.append("• `\(displayPath)` — \(details)")

                    case .compact:
                        if let ranges, !ranges.isEmpty {
                            let formatted = formatRanges(ranges)
                            lines.append("• `\(displayPath)` — lines \(formatted)")
                        } else if info.renderMode == "codemap" {
                            let originSuffix = codemapOriginSuffix(for: info)
                            let codemapLabel = originSuffix.isEmpty ? "codemap" : "codemap\(originSuffix)"
                            lines.append("• `\(displayPath)` — \(codemapLabel)")
                        } else {
                            // Full file, no slice info; keep it very short
                            lines.append("• `\(displayPath)`")
                        }
                    }
                }
            }
        }
        return lines
    }

    private static func stripRootPrefix(_ full: String, root: String) -> String {
        if full.hasPrefix(root + "/") {
            return String(full.dropFirst(root.count + 1))
        }
        return full
    }
}
