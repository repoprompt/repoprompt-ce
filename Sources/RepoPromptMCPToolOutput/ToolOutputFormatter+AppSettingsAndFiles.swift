import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptWorkspaceContext

package extension ToolOutputFormatter {
    // MARK: - App Settings

    static func formatAppSettings(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        guard let object = value.objectValue else {
            return formatGeneric(value: value)
        }

        let op = normalizedAppSettingsOp(object["op"]?.stringValue)
            ?? normalizedAppSettingsOp(args["op"]?.stringValue)
        let status = object["status"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isFailure = object["isError"]?.boolValue == true
            || status.map { ["error", "failed", "failure"].contains($0) } == true
            || trimmedAppSettingsString(object["error"]?.stringValue) != nil
        if isFailure {
            return [.text(text: formatAppSettingsFailure(args: args, object: object, op: op), annotations: nil, _meta: nil)]
        }

        guard let op, ["list", "get", "set", "options"].contains(op) else {
            return formatGeneric(value: value)
        }

        switch op {
        case "list":
            return [.text(text: formatAppSettingsList(args: args, object: object), annotations: nil, _meta: nil)]
        case "get":
            return [.text(text: formatAppSettingsGet(object: object), annotations: nil, _meta: nil)]
        case "set":
            return [.text(text: formatAppSettingsSet(args: args, object: object), annotations: nil, _meta: nil)]
        case "options":
            return [.text(text: formatAppSettingsOptions(args: args, object: object), annotations: nil, _meta: nil)]
        default:
            return formatGeneric(value: value)
        }
    }

    private static func formatAppSettingsList(args: [String: Value], object: [String: Value]) -> String {
        let settings = object["settings"]?.arrayValue?.compactMap(\.objectValue) ?? []
        let renderedCount = settings.count
        let declaredCount = object["count"]?.intValue ?? renderedCount
        let requestedGroup = trimmedAppSettingsString(args["group"]?.stringValue)
        let groups = object["groups"]?.arrayValue?.compactMap { trimmedAppSettingsString($0.stringValue) } ?? []
        let detailed = appSettingsDetailedFlag(args: args, object: object)

        var lines: [String] = []
        lines.append("## App Settings ✅")
        if let requestedGroup {
            lines.append("- **Scope**: group `\(requestedGroup)` • \(declaredCount) setting\(declaredCount == 1 ? "" : "s")")
        } else {
            lines.append("- **Scope**: all groups • \(declaredCount) setting\(declaredCount == 1 ? "" : "s")")
        }
        if !groups.isEmpty {
            lines.append("- **Groups**: \(groups.joined(separator: ", "))")
        }

        guard !settings.isEmpty else {
            return lines.joined(separator: "\n")
        }

        let grouped = Dictionary(grouping: settings) { setting in
            trimmedAppSettingsString(setting["group"]?.stringValue) ?? "other"
        }
        var groupOrder = groups.filter { grouped[$0] != nil }
        let missingGroups = grouped.keys.filter { !groupOrder.contains($0) }.sorted()
        groupOrder.append(contentsOf: missingGroups)

        let maxGroups = 6
        let maxSettingsPerGroup = 12
        let maxSettingsTotal = 40
        let visibleGroups = Array(groupOrder.prefix(maxGroups))
        let foldedGroups = Array(groupOrder.dropFirst(maxGroups))
        var renderedSettings = 0
        var aliasesDetected = false
        var groupOmissionLines = 0
        var groupOmittedTotal = 0

        func appendGroup(_ title: String, settings groupSettings: [[String: Value]], folded: Bool = false) {
            guard renderedSettings < maxSettingsTotal, !groupSettings.isEmpty else { return }
            lines.append("")
            lines.append("### \(folded ? "Other" : title)")
            let sortedSettings = groupSettings.sorted { lhs, rhs in
                (lhs["key"]?.stringValue ?? "") < (rhs["key"]?.stringValue ?? "")
            }
            let allowedInGroup = min(maxSettingsPerGroup, maxSettingsTotal - renderedSettings)
            let visibleSettings = sortedSettings.prefix(allowedInGroup)
            for setting in visibleSettings {
                if detailed {
                    if setting["allowed_aliases"] != nil { aliasesDetected = true }
                    lines.append(appSettingsCatalogLine(setting))
                    if let currentLine = appSettingsCurrentValueLine(setting) {
                        lines.append(currentLine)
                    }
                    if let format = trimmedAppSettingsString(setting["value_format"]?.stringValue) {
                        lines.append("  - *format: \(truncateAppSettings(format, limit: 120))*")
                    }
                } else {
                    lines.append(appSettingsCompactCatalogLine(setting))
                }
                renderedSettings += 1
            }
            let omittedInGroup = max(0, sortedSettings.count - visibleSettings.count)
            if omittedInGroup > 0, renderedSettings < maxSettingsTotal {
                lines.append("- …and \(omittedInGroup) more settings in `\(title)`.")
                groupOmissionLines += 1
                groupOmittedTotal += omittedInGroup
            }
        }

        for group in visibleGroups {
            appendGroup(group, settings: grouped[group] ?? [])
        }
        if renderedSettings < maxSettingsTotal, !foldedGroups.isEmpty {
            let foldedSettings = foldedGroups.flatMap { grouped[$0] ?? [] }
            appendGroup("Other", settings: foldedSettings, folded: true)
        }

        let omittedTotal = max(0, max(declaredCount, renderedCount) - renderedSettings)
        if omittedTotal > 0, !(groupOmissionLines == 1 && groupOmittedTotal == omittedTotal) {
            let hint = requestedGroup == nil ? "call with group=… to narrow" : "call with a narrower group or key to inspect details"
            lines.append("")
            lines.append("…and \(omittedTotal) more settings (\(hint)).")
        }
        if detailed, aliasesDetected || settings.contains(where: { $0["allowed_aliases"] != nil }) {
            lines.append("")
            lines.append("Aliases accepted for enum writes.")
        }
        return lines.joined(separator: "\n")
    }

    private static func appSettingsCompactCatalogLine(_ setting: [String: Value]) -> String {
        let key = trimmedAppSettingsString(setting["key"]?.stringValue) ?? "(unknown)"
        let type = appSettingsDisplayType(setting["type"]?.stringValue)
        var line = "- `\(key)` (\(type))"
        if let value = appSettingsCurrentValue(setting) {
            line += " = \(AppSettingValueFormatter.summaryForMarkdown(value, maxChars: 80))"
        }
        return line
    }

    private static func appSettingsCatalogLine(_ setting: [String: Value]) -> String {
        let key = trimmedAppSettingsString(setting["key"]?.stringValue) ?? "(unknown)"
        let type = appSettingsDisplayType(setting["type"]?.stringValue)
        let label = trimmedAppSettingsString(setting["label"]?.stringValue)
        let allowed = setting["allowed_values"]?.arrayValue?.compactMap { trimmedAppSettingsString($0.stringValue) } ?? []
        let typeSuffix = allowed.isEmpty ? type : "\(type), enum"
        var line = "- `\(key)`"
        if let label {
            line += " — **\(label)**"
        }
        line += " (\(typeSuffix))"
        if !allowed.isEmpty {
            line += " — \(appSettingsAllowedValuesSummary(allowed))"
        } else if let description = appSettingsUsefulDescription(setting["description"]?.stringValue, key: key) {
            line += " — \(description)"
        }
        if setting["options_available"]?.boolValue == true {
            line += " Options: call `app_settings op=options key=\(key)`."
        }
        return line
    }

    private static func appSettingsCurrentValue(_ setting: [String: Value]) -> Value? {
        if let explicitValue = setting["value"] {
            return explicitValue
        }
        if setting["value_preview"] != nil {
            var previewObject: [String: Value] = [:]
            if let preview = setting["value_preview"] { previewObject["value_preview"] = preview }
            if let length = setting["value_length"] { previewObject["value_length"] = length }
            return .object(previewObject)
        }
        return nil
    }

    private static func appSettingsCurrentValueLine(_ setting: [String: Value]) -> String? {
        guard let value = appSettingsCurrentValue(setting) else {
            if let sideEffect = AppSettingValueFormatter.sideEffectLabel(setting["side_effect"]?.stringValue) {
                return "  - side-effect: \(sideEffect)"
            }
            return nil
        }
        var line = "  - current: \(AppSettingValueFormatter.summaryForMarkdown(value, maxChars: 80))"
        if let sideEffect = AppSettingValueFormatter.sideEffectLabel(setting["side_effect"]?.stringValue) {
            line += " • side-effect: \(sideEffect)"
        }
        return line
    }

    private static func formatAppSettingsGet(object: [String: Value]) -> String {
        let values = object["values"]?.objectValue ?? [:]
        let sortedKeys = values.keys.sorted()
        let count = object["count"]?.intValue ?? sortedKeys.count
        var lines: [String] = []
        lines.append("## App Settings ✅")
        lines.append("- **Operation**: `get` • \(count) value\(count == 1 ? "" : "s")")

        guard !sortedKeys.isEmpty else {
            return lines.joined(separator: "\n")
        }

        lines.append("")
        if sortedKeys.count <= 20 {
            lines.append("| Key | Value |")
            lines.append("| --- | --- |")
            for key in sortedKeys {
                let summary = AppSettingValueFormatter.summaryForMarkdown(values[key] ?? .null, maxChars: 80)
                lines.append("| `\(key)` | \(escapeMarkdownTableCell(summary)) |")
            }
        } else {
            let maxValues = 40
            let visibleKeys = Array(sortedKeys.prefix(maxValues))
            let groupedKeys = Dictionary(grouping: visibleKeys) { key in
                key.split(separator: ".", maxSplits: 1).first.map(String.init) ?? "other"
            }
            for group in groupedKeys.keys.sorted() {
                lines.append("### \(group)")
                for key in (groupedKeys[group] ?? []).sorted() {
                    let summary = AppSettingValueFormatter.summaryForMarkdown(values[key] ?? .null, maxChars: 80)
                    lines.append("- `\(key)`: \(summary)")
                }
                lines.append("")
            }
            if lines.last == "" { lines.removeLast() }
            let omitted = max(0, sortedKeys.count - visibleKeys.count)
            if omitted > 0 {
                lines.append("")
                lines.append("…and \(omitted) more values (call with key=… for a single setting).")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func formatAppSettingsSet(args: [String: Value], object: [String: Value]) -> String {
        let key = trimmedAppSettingsString(object["key"]?.stringValue)
            ?? trimmedAppSettingsString(args["key"]?.stringValue)
        let changed = object["changed"]?.boolValue
        let applied = object["applied"]?.boolValue
        let warning = changed == true && applied == false
        var lines: [String] = []
        lines.append("## App Settings \(warning ? "⚠️" : "✅")")
        if let key {
            lines.append("- **Operation**: `set` • `\(key)`")
        } else {
            lines.append("- **Operation**: `set`")
        }

        if let changed {
            if changed {
                lines.append("- **Changed**: yes")
                if let oldValue = object["old_value"], let newValue = object["new_value"] {
                    lines.append("- **Old → New**: \(AppSettingValueFormatter.summaryForMarkdown(oldValue, maxChars: 80)) → \(AppSettingValueFormatter.summaryForMarkdown(newValue, maxChars: 80))")
                } else if let requestedValue = args["value"] {
                    lines.append("- **New**: \(AppSettingValueFormatter.summaryForMarkdown(requestedValue, maxChars: 80))")
                }
            } else {
                lines.append("- **Changed**: no (value unchanged)")
                if let current = object["new_value"] ?? object["old_value"] ?? args["value"] {
                    lines.append("- **Current**: \(AppSettingValueFormatter.summaryForMarkdown(current, maxChars: 80))")
                }
            }
        } else if let requestedValue = args["value"] {
            lines.append("- **Requested value**: \(AppSettingValueFormatter.summaryForMarkdown(requestedValue, maxChars: 80))")
        }

        if let sideEffect = AppSettingValueFormatter.sideEffectLabel(object["side_effect"]?.stringValue) {
            lines.append("- **Side effect**: \(sideEffect)")
        }
        if changed == true, applied == false {
            lines.append("")
            lines.append("### Warning")
            lines.append("**Warning**: change reported as unapplied.")
        }
        return lines.joined(separator: "\n")
    }

    private static func formatAppSettingsOptions(args: [String: Value], object: [String: Value]) -> String {
        let key = trimmedAppSettingsString(object["key"]?.stringValue)
            ?? trimmedAppSettingsString(args["key"]?.stringValue)
        let source = trimmedAppSettingsString(object["source"]?.stringValue)
        let options = object["options"]?.arrayValue?.compactMap(\.objectValue) ?? []
        let count = object["count"]?.intValue ?? options.count
        let totalCount = object["total_count"]?.intValue ?? count
        let truncated = object["truncated"]?.boolValue == true
        let nullable = object["nullable"]?.boolValue == true
        let hasClearValue = object["clear_value"] != nil
        let exhaustive = object["exhaustive"]?.boolValue
        let filters = object["filters"]?.objectValue ?? [:]
        let notes = object["notes"]?.arrayValue?.compactMap { trimmedAppSettingsString($0.stringValue) } ?? []
        let generatedAt = trimmedAppSettingsString(object["generated_at"]?.stringValue)

        var lines: [String] = []
        lines.append("## App Settings Options ✅")
        if let key {
            lines.append("- **Key**: `\(key)`")
        }
        if let source {
            lines.append("- **Source**: `\(source)`")
        }
        if truncated || totalCount != count {
            lines.append("- **Options**: \(count) of \(totalCount) shown")
        } else {
            lines.append("- **Options**: \(count)")
        }
        if nullable || hasClearValue {
            lines.append("- **Nullable**: yes — clear with `value=null`")
        }
        if exhaustive == false {
            lines.append("- **Exhaustive**: no (custom raw identifiers may still be accepted)")
        }
        if !filters.isEmpty {
            let sortedFilterKeys = filters.keys.sorted()
            let summarized = sortedFilterKeys.compactMap { filterKey -> String? in
                guard let filterValue = filters[filterKey] else { return nil }
                let summary: String = if let string = filterValue.stringValue {
                    "`\(string)`"
                } else {
                    AppSettingValueFormatter.summaryForMarkdown(filterValue, maxChars: 40)
                }
                return "\(filterKey)=\(summary)"
            }
            if !summarized.isEmpty {
                lines.append("- **Filters**: \(summarized.joined(separator: ", "))")
            }
        }
        if let generatedAt {
            lines.append("- **Generated at**: \(generatedAt)")
        }

        let maxRows = 40
        if !options.isEmpty {
            let visibleOptions = Array(options.prefix(maxRows))
            lines.append("")
            lines.append("| Value | Label | Group | Default |")
            lines.append("| --- | --- | --- | --- |")
            for candidate in visibleOptions {
                let valueCell = AppSettingValueFormatter.summaryForMarkdown(candidate["value"] ?? .null, maxChars: 80)
                let labelCell = trimmedAppSettingsString(candidate["label"]?.stringValue) ?? ""
                let groupCell = trimmedAppSettingsString(candidate["group_label"]?.stringValue)
                    ?? trimmedAppSettingsString(candidate["group"]?.stringValue)
                    ?? ""
                let defaultCell = candidate["is_default"]?.boolValue == true ? "yes" : ""
                lines.append("| \(escapeMarkdownTableCell(valueCell)) | \(escapeMarkdownTableCell(labelCell)) | \(escapeMarkdownTableCell(groupCell)) | \(defaultCell) |")
            }
            let omitted = max(0, options.count - visibleOptions.count)
            if omitted > 0 {
                lines.append("")
                lines.append("…and \(omitted) more options in this response. Re-run with `agent=...` or a lower `limit` to narrow.")
            }

            // Detect detailed envelopes heuristically: any visible candidate carrying at least
            // one of description/tags/context_window_tokens/reasoning_effort means the service
            // emitted richer fields and we should surface them below the compact table.
            let detailedCandidates = visibleOptions.filter { appSettingsOptionCarriesDetailedFields($0) }
            if !detailedCandidates.isEmpty {
                lines.append("")
                lines.append("### Details")
                for candidate in detailedCandidates {
                    lines.append("")
                    lines.append(contentsOf: appSettingsOptionDetailBlock(candidate))
                }
            }
        }

        if truncated {
            lines.append("")
            lines.append("Result truncated by limit. Increase `limit` up to 200 or filter by `agent`.")
        }

        if !notes.isEmpty {
            lines.append("")
            lines.append("### Notes")
            for note in notes {
                lines.append("- \(note)")
            }
        }

        return lines.joined(separator: "\n")
    }

    /// Returns true if an options candidate object carries any of the richer
    /// fields the service emits for `detailed=true` option responses. Used to
    /// switch `formatAppSettingsOptions` into the richer per-candidate layout
    /// without depending on request arguments alone.
    private static func appSettingsOptionCarriesDetailedFields(_ candidate: [String: Value]) -> Bool {
        if trimmedAppSettingsString(candidate["description"]?.stringValue) != nil { return true }
        if trimmedAppSettingsString(candidate["reasoning_effort"]?.stringValue) != nil { return true }
        if candidate["context_window_tokens"]?.intValue != nil { return true }
        if let tags = candidate["tags"]?.arrayValue, !tags.isEmpty { return true }
        return false
    }

    /// Render a per-candidate detail block (header + bullet list) surfacing the
    /// richer fields from `op=options detailed=true`. Assumes the caller has
    /// already verified at least one detail field is present.
    private static func appSettingsOptionDetailBlock(_ candidate: [String: Value]) -> [String] {
        let label = trimmedAppSettingsString(candidate["label"]?.stringValue)
        let valueSummary: String? = {
            guard let value = candidate["value"] else { return nil }
            return AppSettingValueFormatter.summaryForMarkdown(value, maxChars: 80)
        }()
        let header = switch (label, valueSummary) {
        case let (label?, valueSummary?):
            "#### \(label) — \(valueSummary)"
        case let (label?, nil):
            "#### \(label)"
        case let (nil, valueSummary?):
            "#### \(valueSummary)"
        case (nil, nil):
            "#### Option"
        }

        var bullets: [String] = []
        if let description = trimmedAppSettingsString(candidate["description"]?.stringValue) {
            bullets.append("- **Description**: \(description)")
        }
        if let effort = trimmedAppSettingsString(candidate["reasoning_effort"]?.stringValue) {
            bullets.append("- **Reasoning effort**: `\(effort)`")
        }
        if let tokens = candidate["context_window_tokens"]?.intValue {
            bullets.append("- **Context window**: \(formatAppSettingsTokenCount(tokens)) tokens")
        }
        if let tagsArray = candidate["tags"]?.arrayValue {
            let tagStrings = tagsArray.compactMap { trimmedAppSettingsString($0.stringValue) }
            let joined = tagStrings.isEmpty ? "—" : tagStrings.joined(separator: ", ")
            bullets.append("- **Tags**: \(joined)")
        }

        return [header] + bullets
    }

    /// Locale-independent thousands-separated formatter for token counts
    /// (e.g., 128000 → "128,000"). Keeps output stable for tests that assert on
    /// the rendered number.
    private static func formatAppSettingsTokenCount(_ tokens: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: NSNumber(value: tokens)) ?? "\(tokens)"
    }

    private static func formatAppSettingsFailure(args: [String: Value], object: [String: Value], op: String?) -> String {
        let effectiveOp = op ?? normalizedAppSettingsOp(args["op"]?.stringValue)
        let key = trimmedAppSettingsString(object["key"]?.stringValue)
            ?? trimmedAppSettingsString(args["key"]?.stringValue)
        let rawIssue = trimmedAppSettingsString(object["error"]?.stringValue)
            ?? trimmedAppSettingsString(object["message"]?.stringValue)
            ?? appSettingsContentText(object)
            ?? "Request failed."
        let issue: String = if let key {
            "Key: `\(key)` — \(rawIssue)"
        } else {
            rawIssue
        }
        return operationFailed(
            title: "App Settings Failed",
            issue: issue,
            troubleshooting: appSettingsTroubleshooting(op: effectiveOp)
        )
    }

    private static func appSettingsTroubleshooting(op: String?) -> [String] {
        switch op {
        case "set":
            [
                "Re-run with a supported value from the allowlist.",
                "For JSON payloads, quote string values and use `null` for optional models."
            ]
        case "get":
            [
                "Re-run `app_settings op=list` to confirm supported keys."
            ]
        case "list":
            [
                "Re-run `app_settings op=list` without filters to inspect the catalog."
            ]
        case "options":
            [
                "Run `app_settings op=list group=models` to confirm `options_available` for the key.",
                "Pass exactly one `key` and optional `agent`/`limit`/`detailed` filters.",
                "Use `app_settings op=set key=... value=<option.value>`; pass `value=null` to clear optional model settings."
            ]
        default:
            [
                "Re-run `app_settings op=list` to inspect supported groups, keys, and values."
            ]
        }
    }

    private static func appSettingsContentText(_ object: [String: Value]) -> String? {
        guard let content = object["content"]?.arrayValue else { return nil }
        let parts = content.compactMap { block -> String? in
            guard let blockObject = block.objectValue else { return nil }
            if let type = blockObject["type"]?.stringValue, type.lowercased() != "text" {
                return nil
            }
            return trimmedAppSettingsString(blockObject["text"]?.stringValue)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func appSettingsAllowedValuesSummary(_ values: [String]) -> String {
        let visible = values.prefix(6).joined(separator: ", ")
        let omitted = values.count - min(values.count, 6)
        return omitted > 0 ? "\(visible), … (+\(omitted) more)" : visible
    }

    private static func appSettingsDisplayType(_ raw: String?) -> String {
        switch trimmedAppSettingsString(raw)?.lowercased() {
        case "boolean", "bool":
            "bool"
        case "string|null", "optionalstring":
            "string|null"
        case let type?:
            type
        case nil:
            "value"
        }
    }

    private static func appSettingsUsefulDescription(_ raw: String?, key: String) -> String? {
        guard let description = trimmedAppSettingsString(raw) else { return nil }
        let compactDescription = truncateAppSettings(description, limit: 120)
        let keyTerms = key.split(separator: ".").last.map { String($0).replacingOccurrences(of: "_", with: " ").lowercased() } ?? key.lowercased()
        let normalizedDescription = description.lowercased()
        if normalizedDescription == keyTerms || normalizedDescription == "\(keyTerms)." {
            return nil
        }
        return compactDescription
    }

    private static func appSettingsDetailedFlag(args: [String: Value], object: [String: Value]) -> Bool {
        if let detailed = args["detailed"]?.boolValue {
            return detailed
        }
        if let detailed = object["detailed"]?.boolValue {
            return detailed
        }
        return true
    }

    private static func normalizedAppSettingsOp(_ raw: String?) -> String? {
        guard let raw = trimmedAppSettingsString(raw)?.lowercased(), !raw.isEmpty else { return nil }
        return raw
    }

    private static func trimmedAppSettingsString(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func truncateAppSettings(_ string: String, limit: Int) -> String {
        guard string.count > limit else { return string }
        return "\(string.prefix(max(0, limit - 1)))…"
    }

    private static func escapeMarkdownTableCell(_ string: String) -> String {
        string.replacingOccurrences(of: "|", with: "\\|")
    }

    struct BindContextBindingDTO: Decodable {
        package let bindingKind: String
        package let windowID: Int?
        package let contextID: String?
        package let workspaceName: String?
        package let tabName: String?
        package let repoPaths: [String]?
        package let explicit: Bool?
        package let runScoped: Bool?

        package enum CodingKeys: String, CodingKey {
            case bindingKind = "binding_kind"
            case windowID = "window_id"
            case contextID = "context_id"
            case workspaceName = "workspace_name"
            case tabName = "tab_name"
            case repoPaths = "repo_paths"
            case explicit
            case runScoped = "run_scoped"
        }
    }

    struct BindContextTabDTO: Decodable {
        package let contextID: String
        package let name: String
        package let isActive: Bool
        package let isBound: Bool
        package let repoPaths: [String]?

        package enum CodingKeys: String, CodingKey {
            case contextID = "context_id"
            case name
            case isActive = "is_active"
            case isBound = "is_bound"
            case repoPaths = "repo_paths"
        }
    }

    struct BindContextWindowDTO: Decodable {
        package let windowID: Int
        package let isCurrentWindow: Bool
        package let workspace: WorkspaceDTO?
        package let activeContextID: String?
        package let tabs: [BindContextTabDTO]

        package struct WorkspaceDTO: Decodable {
            package let id: String?
            package let name: String
        }

        package enum CodingKeys: String, CodingKey {
            case windowID = "window_id"
            case isCurrentWindow = "is_current_window"
            case workspace
            case activeContextID = "active_context_id"
            case tabs
        }
    }

    private struct BindContextResponseDTO: Decodable {
        let windows: [BindContextWindowDTO]?
        let binding: BindContextBindingDTO
        let error: String?
        let changed: Bool?
        let previousBinding: BindContextBindingDTO?
        let matchedBy: String?
        let createdTab: Bool?
        let createdWorkspace: Bool?
        let normalizedWorkingDirs: [String]?
        let note: String?

        enum CodingKeys: String, CodingKey {
            case windows
            case binding, error
            case changed
            case previousBinding = "previous_binding"
            case matchedBy = "matched_by"
            case createdTab = "created_tab"
            case createdWorkspace = "created_workspace"
            case normalizedWorkingDirs = "normalized_working_dirs"
            case note
        }
    }

    private static func bindingSummaryLine(_ binding: BindContextBindingDTO) -> String {
        switch binding.bindingKind {
        case "tab_context":
            let tab = binding.tabName ?? binding.contextID ?? "(unknown tab)"
            let window = binding.windowID.map { "window \($0)" } ?? "unknown window"
            let workspace = binding.workspaceName.map { " • workspace \($0)" } ?? ""
            let flags: [String] = [binding.explicit == true ? "explicit" : nil, binding.runScoped == true ? "run-scoped" : nil].compactMap(\.self)
            let flagSuffix = flags.isEmpty ? "" : " • " + flags.joined(separator: ", ")
            return "Tab context \(tab) in \(window)\(workspace)\(flagSuffix)"
        default:
            return "Unbound"
        }
    }

    static func formatBindContext(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        guard let dto = value.decode(BindContextResponseDTO.self) else {
            return formatGeneric(value: value)
        }
        let op = args["op"]?.stringValue?.lowercased() ?? "status"
        var out: [String] = []
        let success = dto.error == nil && (dto.binding.bindingKind != "unbound" || op == "list" || op == "status")
        out.append("## Tab Context Binding \(statusIcon(success: success))")
        if let error = dto.error { out.append(error) }
        out.append("- **Binding**: \(bindingSummaryLine(dto.binding))")

        if let changed = dto.changed {
            out.append("- **Changed**: \(changed ? "yes" : "no")")
        }
        if let matchedBy = dto.matchedBy, !matchedBy.isEmpty {
            out.append("- **Matched by**: \(matchedBy)")
        }
        if let createdTab = dto.createdTab {
            out.append("- **Created tab**: \(createdTab ? "yes" : "no")")
        }
        if let createdWorkspace = dto.createdWorkspace {
            out.append("- **Created workspace**: \(createdWorkspace ? "yes" : "no")")
        }
        if let dirs = dto.normalizedWorkingDirs, !dirs.isEmpty {
            out.append("- **Normalized working_dirs**: \(dirs.map { "`\($0)`" }.joined(separator: ", "))")
        }
        if let note = dto.note, !note.isEmpty {
            out.append("- **Note**: \(note)")
        }
        if let previous = dto.previousBinding {
            out.append("- **Previous binding**: \(bindingSummaryLine(previous))")
        }

        if let windows = dto.windows {
            let isFiltered = args["window_id"] != nil
            out.append("")
            out.append("### Windows")
            out.append("- **Count**: \(windows.count)\(isFiltered ? " (filtered by window_id)" : "")")
            if !windows.isEmpty {
                out.append("")
            }

            // For unfiltered multi-window lists, use compact format to reduce token usage
            let useCompactFormat = !isFiltered && windows.count > 1
            for window in windows {
                var title = "- Window `\(window.windowID)`"
                if window.isCurrentWindow { title += " [current]" }
                if let workspaceName = window.workspace?.name, !workspaceName.isEmpty {
                    title += " • workspace: \(workspaceName)"
                }
                let tabCount = window.tabs.count
                if useCompactFormat {
                    title += " • \(tabCount) tab\(tabCount == 1 ? "" : "s")"
                }
                out.append(title)

                if useCompactFormat {
                    // Compact: show repo paths, active tab, and bound tabs
                    if let repoPath = window.tabs.first?.repoPaths?.first, !repoPath.isEmpty {
                        out.append("  repo: `\(repoPath)`")
                    }
                    if let activeContextID = window.activeContextID, !activeContextID.isEmpty {
                        let activeTab = window.tabs.first(where: { $0.isActive })
                        let activeName = activeTab?.name ?? "active"
                        out.append("  • active: \(activeName) — context_id: `\(activeContextID)`")
                    }
                    let boundTabs = window.tabs.filter { $0.isBound && !$0.isActive }
                    for tab in boundTabs {
                        out.append("  • bound: \(tab.name) — context_id: `\(tab.contextID)`")
                    }
                } else {
                    // Detailed: show all tabs (single window or explicit filter)
                    if let activeContextID = window.activeContextID, !activeContextID.isEmpty {
                        out.append("  • active_context_id: `\(activeContextID)`")
                    }
                    if window.tabs.isEmpty {
                        out.append("  • 0 tabs")
                        continue
                    }
                    for tab in window.tabs {
                        var flags: [String] = []
                        if tab.isActive { flags.append("active") }
                        if tab.isBound { flags.append("bound") }
                        let flagSuffix = flags.isEmpty ? "" : " [\(flags.joined(separator: ", "))]"
                        out.append("  • \(tab.name)\(flagSuffix) — context_id: `\(tab.contextID)`")
                        if let repoPath = tab.repoPaths?.first, !repoPath.isEmpty {
                            out.append("    repo: `\(repoPath)`")
                        }
                    }
                }
            }
        }

        if op == "list" {
            out.append("")
            out.append("### Next Steps")
            out.append("- Use `bind_context` with `op=bind` and a `context_id` to bind a specific tab context.")
            out.append("- Or use `bind_context` with `op=bind` and a `window_id` to capture and bind that window's current tab context.")
            if let windows = dto.windows, windows.count > 1 {
                out.append("- Use `window_id` filter on `op=list` to see all tabs in a specific window.")
            }
        }

        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    static func formatReadFile(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        let path = args["path"]?.stringValue ?? "(unknown)"
        let lang = languageTag(forPath: path)
        // Failure markers take precedence over both decoded and projected content.
        if case let .object(obj) = value,
           let failureText = readFileFailureText(from: obj, requestedPath: path)
        {
            return [.text(text: failureText, annotations: nil, _meta: nil)]
        }
        // Preferred DTO decoding
        if let dto = value.decode(ToolResultDTOs.ReadFileReply.self) {
            return formatDecodedReadFileReply(dto, requestedPath: path, language: lang)
        }
        // Fallback: value is an object with expected keys but decode failed
        if case let .object(obj) = value {
            if let projected = projectedReadFileReply(from: obj, requestedPath: path) {
                return formatDecodedReadFileReply(projected, requestedPath: path, language: lang)
            }
            return [.text(text: readFileUnreadableResult(
                path: obj["display_path"]?.stringValue ?? path,
                message: obj["error"]?.stringValue
                    ?? obj["message"]?.stringValue
                    ?? "The read_file result had missing file content or invalid line metadata.",
                worktreeScope: obj["worktree_scope"].flatMap { $0.decode(ToolResultDTOs.WorktreeScopeDTO.self) }
            ), annotations: nil, _meta: nil)]
        }
        // Fallback: legacy string response (assume whole content)
        if let s = value.stringValue {
            let lines = s.isEmpty ? 0 : s.components(separatedBy: "\n").count
            let text = readFile(
                path: path,
                first: lines == 0 ? 0 : 1,
                last: lines,
                total: lines,
                language: lang,
                message: "Legacy format (no slice metadata)",
                content: s
            )
            return [.text(text: text, annotations: nil, _meta: nil)]
        }
        // Final fallback: present JSON
        return formatGeneric(value: value)
    }

    private static func formatDecodedReadFileReply(
        _ dto: ToolResultDTOs.ReadFileReply,
        requestedPath: String,
        language: String
    ) -> [MCP.Tool.Content] {
        let displayPath = dto.displayPath ?? requestedPath
        guard validReadFileRange(dto) else {
            return [.text(text: readFileUnreadableResult(
                path: displayPath,
                message: "The read_file result had invalid line metadata.",
                worktreeScope: dto.worktreeScope
            ), annotations: nil, _meta: nil)]
        }
        let text = readFile(
            path: displayPath,
            first: dto.firstLine,
            last: dto.lastLine,
            total: dto.totalLines,
            language: language,
            message: dto.message,
            content: dto.content,
            worktreeScope: dto.worktreeScope
        )
        return [.text(text: text, annotations: nil, _meta: nil)]
    }

    /// Rebuilds a reply when JSON decode into `ReadFileReply` fails, for example because
    /// line fields arrived as whole JSON numbers stored as `.double`.
    ///
    /// Content-only legacy objects may infer a range. Supplied line metadata must be
    /// complete and integral; malformed metadata must not be replaced with success.
    private static func projectedReadFileReply(
        from obj: [String: Value],
        requestedPath: String
    ) -> ToolResultDTOs.ReadFileReply? {
        guard let content = obj["content"]?.stringValue else { return nil }
        let hasLineMetadata = ["first_line", "last_line", "total_lines"].contains { obj[$0] != nil }
        let first: Int
        let last: Int
        let total: Int
        if hasLineMetadata {
            guard let parsedFirst = wholeNumberInt(obj["first_line"]),
                  let parsedLast = wholeNumberInt(obj["last_line"]),
                  let parsedTotal = wholeNumberInt(obj["total_lines"])
            else { return nil }
            first = parsedFirst
            last = parsedLast
            total = parsedTotal
        } else {
            guard !content.isEmpty else { return nil }
            first = 1
            total = content.components(separatedBy: "\n").count
            last = total
        }
        return ToolResultDTOs.ReadFileReply(
            content: content,
            totalLines: total,
            firstLine: first,
            lastLine: last,
            message: obj["message"]?.stringValue,
            displayPath: obj["display_path"]?.stringValue ?? requestedPath,
            worktreeScope: obj["worktree_scope"].flatMap { $0.decode(ToolResultDTOs.WorktreeScopeDTO.self) },
            errorMessage: obj["error"]?.stringValue,
            errorCode: obj["error_code"]?.stringValue,
            retryable: obj["retryable"]?.boolValue,
            retryAfterMilliseconds: wholeNumberInt(obj["retry_after_ms"])
        )
    }

    private static func validReadFileRange(_ dto: ToolResultDTOs.ReadFileReply) -> Bool {
        guard dto.totalLines >= 0, dto.firstLine >= 0, dto.lastLine >= 0 else { return false }
        if dto.totalLines == 0 {
            return dto.content.isEmpty && dto.firstLine == 0 && dto.lastLine == 0
        }
        guard dto.firstLine > 0, dto.lastLine <= dto.totalLines else { return false }
        if dto.lastLine >= dto.firstLine { return true }
        // The provider supports limit=0 and start_line beyond EOF without an error.
        return dto.content.isEmpty && dto.lastLine == min(dto.firstLine - 1, dto.totalLines)
    }

    private static func readFileFailureText(
        from obj: [String: Value],
        requestedPath: String
    ) -> String? {
        let hasError = ["error", "error_code"].contains { key in
            guard let value = obj[key] else { return false }
            if case .null = value { return false }
            return true
        }
        guard hasError || obj["retryable"]?.boolValue == true else { return nil }
        let path = obj["display_path"]?.stringValue ?? requestedPath
        let message = obj["error"]?.stringValue ?? obj["message"]?.stringValue ?? "The read_file request failed."
        let errorCode = obj["error_code"]?.stringValue
        let scope = obj["worktree_scope"].flatMap { $0.decode(ToolResultDTOs.WorktreeScopeDTO.self) }
        if obj["retryable"]?.boolValue == true, let errorCode, !errorCode.isEmpty {
            return readFileRetryableFailure(
                path: path,
                error: message,
                errorCode: errorCode,
                retryAfterMilliseconds: wholeNumberInt(obj["retry_after_ms"]),
                worktreeScope: scope
            )
        }
        return readFileUnreadableResult(
            path: path,
            message: message,
            worktreeScope: scope,
            errorCode: errorCode,
            retryable: obj["retryable"]?.boolValue
        )
    }

    /// Parses line counts from MCP `Value` ints, digit strings, or whole doubles.
    /// Fractional doubles are rejected so a corrupt `1.5` cannot become a line number.
    private static func wholeNumberInt(_ value: Value?) -> Int? {
        guard let value else { return nil }
        switch value {
        case let .int(int):
            return int
        case let .string(string):
            return Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        case let .double(double):
            guard double.isFinite else { return nil }
            return Int(exactly: double)
        default:
            return nil
        }
    }

    private static func readFileRetryableFailure(
        path: String,
        error: String,
        errorCode: String,
        retryAfterMilliseconds: Int?,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO?
    ) -> String {
        let status = switch errorCode {
        case "workspace_freshness_timeout":
            "Workspace freshness timed out"
        default:
            "Retryable read failure"
        }
        var out: [String] = []
        out.append("## File Read ⚠️")
        out.append("- **Path**: `\(path)`")
        out.append("- **Status**: \(status)")
        out.append("- **Code**: \(errorCode)")
        out.append("- **Retryable**: yes")
        if let retryAfterMilliseconds {
            out.append("- **Retry after**: \(retryAfterMilliseconds) ms")
        }
        out.append("- **Message**: \(error)")
        out.append(contentsOf: worktreeScopeLines(worktreeScope, operation: .readFile))
        return out.joined(separator: "\n")
    }

    private static func readFileUnreadableResult(
        path: String,
        message: String,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO?,
        errorCode: String? = nil,
        retryable: Bool? = nil
    ) -> String {
        var out: [String] = []
        out.append("## File Read \(statusIcon(success: false))")
        out.append("- **Path**: `\(path)`")
        out.append("- **Status**: Unreadable tool result")
        if let errorCode { out.append("- **Code**: \(errorCode)") }
        if let retryable { out.append("- **Retryable**: \(retryable ? "yes" : "no")") }
        out.append("- **Message**: \(message)")
        out.append(contentsOf: worktreeScopeLines(worktreeScope, operation: .readFile))
        return out.joined(separator: "\n")
    }

    static func formatChatLog(value: Value, emitResources: Bool) -> [MCP.Tool.Content] {
        guard case let .object(obj) = value, let arr = obj["messages"]?.arrayValue else {
            return formatGeneric(value: value)
        }
        let chatID = obj["chat_id"]?.stringValue
        let scope = obj["scope"]?.stringValue
        let contextID = obj["context_id"]?.stringValue ?? obj["tab_id"]?.stringValue
        var entries: [(role: String, text: String, diffs: [(path: String, patch: String)])] = []
        for v in arr {
            guard let o = v.objectValue else { continue }
            let role = o["role"]?.stringValue
            let text = o["text"]?.stringValue ?? ""
            let diffs = o["diffs"].map { parseDiffArray($0.arrayValue ?? []) } ?? []
            entries.append((role ?? "message", text, diffs))
        }
        // Build human-readable log with text + optional diffs
        var out: [String] = []
        out.append("## Chat Log \(statusIcon(success: true))")
        if let chatID, !chatID.isEmpty { out.append("- **Chat**: `\(chatID)`") }
        if let scope, !scope.isEmpty { out.append("- **Scope**: \(scope)") }
        if let contextID, !contextID.isEmpty { out.append("- **Context**: `\(contextID)`") }
        for (i, e) in entries.enumerated() {
            out.append("")
            out.append("### Message #\(i + 1) — \(e.role)")
            if !e.text.isEmpty {
                out.append("\n```text\n\(e.text)\n```")
            }
            if !e.diffs.isEmpty {
                out.append("")
                out.append("#### Diffs")
                for d in e.diffs {
                    out.append("Patch for `\(d.path)`:\n\n```diff\n\(d.patch)\n```")
                }
            }
        }
        var blocks: [MCP.Tool.Content] = [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        if emitResources {
            for (i, e) in entries.enumerated() where !e.diffs.isEmpty {
                var combined = "Message #\(i + 1) patches:\n"
                for d in e.diffs {
                    combined += "\n--- \(d.path) ---\n```diff\n\(d.patch)\n```"
                }
                blocks.append(.text(text: combined, annotations: nil, _meta: nil))
            }
        }
        return blocks
    }

    static func formatOracleChatLog(
        args: [String: Value], value: Value, emitResources: Bool,
        oracleModelID: (String, String?) -> String = defaultOracleModelID
    ) -> [MCP.Tool.Content] {
        if value.objectValue?["oracle_turn_id"] != nil,
           let group = formatOracleGroup(value: value, heading: "## Oracle Chat Log \(statusIcon(success: true))", oracleModelID: oracleModelID)
        {
            return [.text(text: group, annotations: nil, _meta: nil)]
        }
        _ = emitResources
        guard case let .object(obj) = value, let arr = obj["messages"]?.arrayValue else {
            return formatGeneric(value: value)
        }

        let chatID = obj["chat_id"]?.stringValue
        let includeUser = args["include_user"]?.boolValue ?? false
        var entries: [(role: String, text: String)] = []
        for v in arr {
            guard let o = v.objectValue else { continue }
            let role = o["role"]?.stringValue ?? "message"
            let text = o["text"]?.stringValue ?? ""
            entries.append((role, text))
        }

        var out: [String] = []
        out.append("## Oracle Chat Log \(statusIcon(success: true))")
        if let chatID, !chatID.isEmpty {
            out.append("- **Chat**: `\(chatID)`")
        }
        out.append("- **Messages**: \(entries.count)")
        out.append("- **Includes user messages**: \(includeUser ? "yes" : "no")")

        for (index, entry) in entries.enumerated() {
            out.append("")
            out.append("### Message #\(index + 1) — \(entry.role)")
            if !entry.text.isEmpty {
                out.append("\n```text\n\(entry.text)\n```")
            }
        }

        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    static func formatChatList(value: Value) -> [MCP.Tool.Content] {
        // Expect { chats: [ { id, name, last_modified, message_count, selected_files, is_current, is_active_for_tab, context_id? }, ... ] }
        guard case let .object(obj) = value, let chatsArr = obj["chats"]?.arrayValue else {
            return formatGeneric(value: value)
        }
        var out: [String] = []
        out.reserveCapacity(8 + chatsArr.count * 2)
        out.append("## Chats \(statusIcon(success: true))")
        out.append("- **Count**: \(chatsArr.count)")
        if let scope = obj["scope"]?.stringValue, !scope.isEmpty {
            out.append("- **Scope**: \(scope)")
        }
        if let contextID = obj["context_id"]?.stringValue ?? obj["tab_id"]?.stringValue, !contextID.isEmpty {
            out.append("- **Context**: `\(contextID)`")
        }
        if !chatsArr.isEmpty {
            out.append("")
            out.append("### Sessions")
            for v in chatsArr {
                guard let o = v.objectValue else { continue }
                let id = o["id"]?.stringValue ?? ""
                let name = o["name"]?.stringValue ?? "(untitled)"
                let last = o["last_modified"]?.stringValue ?? ""
                let msgs = o["message_count"]?.intValue ?? 0
                let contextID = o["context_id"]?.stringValue ?? o["tab_id"]?.stringValue ?? ""
                let cur = o["is_current"]?.boolValue ?? false
                let activeForTab = o["is_active_for_tab"]?.boolValue ?? false
                let markers = [cur ? "⭐ current" : nil, activeForTab ? "📌 active-for-tab" : nil].compactMap(\.self).joined(separator: ", ")
                let files = o["selected_files"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let filesCount = files.count
                let preview = files.prefix(5)
                let extra = filesCount - preview.count
                let filesPreviewText: String = {
                    if filesCount == 0 { return "files=0" }
                    let list = preview.joined(separator: ", ")
                    return extra > 0 ? "files=\(filesCount): \(list) … (+\(extra) more)" : "files=\(filesCount): \(list)"
                }()
                let contextPreview: String = {
                    guard !contextID.isEmpty else { return "" }
                    let shortContext = contextID.count > 8 ? "\(contextID.prefix(8))…" : contextID
                    return " — context=\(shortContext)"
                }()
                let markerText = markers.isEmpty ? "" : " [\(markers)]"
                out.append("• [\(id)] \(name)\(markerText) — \(msgs) msgs — \(filesPreviewText)\(contextPreview) — \(last)")
            }
        }
        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    // (formatRequestPlan removed)

    static func formatApplyEdits(value: Value, emitResources: Bool) -> [MCP.Tool.Content] {
        let formatState = EditFlowPerf.begin(EditFlowPerf.Stage.ApplyEdits.format)
        defer { EditFlowPerf.end(EditFlowPerf.Stage.ApplyEdits.format, formatState) }

        let dto: ToolResultDTOs.EditSummary? = EditFlowPerf.measure(EditFlowPerf.Stage.ApplyEdits.formatDecode) {
            value.decode(ToolResultDTOs.EditSummary.self)
        }
        if let dto {
            var outBlocks: [String] = []
            outBlocks.reserveCapacity(dto.results?.isEmpty == false ? 4 : 2)
            // Summary
            let summary = EditFlowPerf.measure(
                EditFlowPerf.Stage.ApplyEdits.formatMarkdown,
                EditFlowPerf.Dimensions(fileBytes: dto.unifiedDiff?.utf8.count)
            ) {
                applyEdits(
                    editsRequested: dto.editsRequested,
                    editsApplied: dto.editsApplied,
                    linesChanged: dto.totalLinesChanged,
                    chunks: dto.totalChunks,
                    diff: dto.unifiedDiff,
                    status: dto.status
                )
            }
            outBlocks.append(summary)
            // Per-edit outcomes when provided (multi-edit and verbose single-edit)
            if let results = dto.results, !results.isEmpty {
                var lines: [String] = []
                lines.reserveCapacity(results.count + 2)
                lines.append("### Outcomes")
                for r in results {
                    let idx = r.index + 1
                    if let err = r.error, !err.isEmpty {
                        lines.append("- Edit \(idx): failed – \(err)")
                    } else {
                        let outcome = dto.status.lowercased() == "no_change" ? "matched (no net change)" : "success"
                        lines.append("- Edit \(idx): \(outcome)")
                    }
                }
                outBlocks.append(lines.joined(separator: "\n"))
            }
            // Optional context notes (e.g. fallback creation / overwrite)
            if (dto.fileCreated == true) || (dto.fileOverwritten == true) || (dto.note?.isEmpty == false) {
                var notes: [String] = []
                notes.reserveCapacity(4)
                notes.append("### Notes")
                if dto.fileCreated == true {
                    notes.append("- File was missing; created because `on_missing=create`.")
                }
                if dto.fileOverwritten == true {
                    notes.append("- Target file existed; content overwritten due to `if_exists=overwrite`.")
                }
                if let n = dto.note, !n.isEmpty {
                    notes.append("- \(n)")
                }
                outBlocks.append(notes.joined(separator: "\n"))
            }
            if dto.requiresUserApproval == true {
                var reviewLines: [String] = []
                reviewLines.reserveCapacity(4)
                reviewLines.append("### Review")
                if let status = dto.reviewStatus, !status.isEmpty {
                    reviewLines.append("- Outcome: \(status)")
                }
                if let reason = dto.rejectionReason, !reason.isEmpty {
                    reviewLines.append("- Reason: \(reason)")
                }
                reviewLines.append("- User approval was required.")
                outBlocks.append(reviewLines.joined(separator: "\n"))
            }
            if let operationID = dto.operationID {
                var acknowledgement = ["### Mutation acknowledgement"]
                acknowledgement.append("- Operation ID: `\(operationID)`")
                if let mutationState = dto.mutationState {
                    acknowledgement.append("- Mutation: \(mutationState)")
                }
                if let freshness = dto.freshness {
                    acknowledgement.append("- Freshness: \(freshness)")
                    if freshness == "pending" {
                        acknowledgement.append("- Reconcile with read_file or file_search; do not blindly replay this mutation.")
                    }
                }
                outBlocks.append(acknowledgement.joined(separator: "\n"))
            }
            if dto.status.lowercased() == "failed" || dto.errorMessage != nil || dto.errorCode != nil {
                var errorLines: [String] = []
                errorLines.append("### Error")
                if let message = dto.errorMessage, !message.isEmpty {
                    errorLines.append("- \(message)")
                }
                if let code = dto.errorCode, !code.isEmpty {
                    errorLines.append("- **Code**: \(code)")
                }
                if dto.retryable == true {
                    errorLines.append("- Retryable: yes")
                }
                if let retryAfter = dto.retryAfterMilliseconds {
                    errorLines.append("- Retry after: \(retryAfter) ms")
                }
                if let suggestion = dto.suggestion, !suggestion.isEmpty {
                    errorLines.append("- Suggestion: \(suggestion)")
                }
                if errorLines.count > 1 {
                    outBlocks.append(errorLines.joined(separator: "\n"))
                }
            }
            var blocks: [MCP.Tool.Content] = [.text(text: outBlocks.joined(separator: "\n\n"), annotations: nil, _meta: nil)]
            // Optionally emit an extra diff block as a separate text content (safe textual "resource")
            if emitResources, let diff = dto.unifiedDiff, !diff.isEmpty {
                let diffBlock = EditFlowPerf.measure(
                    EditFlowPerf.Stage.ApplyEdits.formatResource,
                    EditFlowPerf.Dimensions(fileBytes: diff.utf8.count)
                ) {
                    MCP.Tool.Content.text(text: "```diff\n\(diff)\n```", annotations: nil, _meta: nil)
                }
                blocks.append(diffBlock)
            }
            return blocks
        }
        // Fallback: object with "unified_diff" or legacy string
        if case let .object(obj) = value {
            let requested = obj["edits_requested"]?.intValue
            let applied = obj["edits_applied"]?.intValue
            let lines = obj["total_lines_changed"]?.intValue
                ?? Int(obj["total_lines_changed"]?.stringValue ?? "")
            let chunks = obj["total_chunks"]?.intValue
                ?? Int(obj["total_chunks"]?.stringValue ?? "")
            let diff = obj["unified_diff"]?.stringValue
            let reviewStatus = obj["review_status"]?.stringValue
            let rejectionReason = obj["rejection_reason"]?.stringValue
            let requiresUserApproval = obj["requires_user_approval"]?.boolValue
            var outBlocks: [String] = []
            outBlocks.reserveCapacity((obj["results"]?.arrayValue?.isEmpty == false) ? 3 : 2)
            let summary = EditFlowPerf.measure(
                EditFlowPerf.Stage.ApplyEdits.formatMarkdown,
                EditFlowPerf.Dimensions(fileBytes: diff?.utf8.count)
            ) {
                applyEdits(
                    editsRequested: requested,
                    editsApplied: applied,
                    linesChanged: lines,
                    chunks: chunks,
                    diff: diff,
                    status: obj["status"]?.stringValue
                )
            }
            outBlocks.append(summary)
            // Per-edit outcomes if present in fallback object
            if let arr = obj["results"]?.arrayValue {
                var lines: [String] = []
                lines.reserveCapacity(arr.count + 2)
                lines.append("### Outcomes")
                for v in arr {
                    guard let o = v.objectValue else { continue }
                    let idx = (o["index"]?.intValue ?? 0) + 1
                    let status = o["status"]?.stringValue ?? "failed"
                    let err = o["error"]?.stringValue ?? ""
                    if status.lowercased() == "failed" {
                        let msg = err.isEmpty ? "unknown error" : err
                        lines.append("- Edit \(idx): failed – \(msg)")
                    } else {
                        let outcome = obj["status"]?.stringValue?.lowercased() == "no_change" ? "matched (no net change)" : "success"
                        lines.append("- Edit \(idx): \(outcome)")
                    }
                }
                outBlocks.append(lines.joined(separator: "\n"))
            }
            if requiresUserApproval == true {
                var reviewLines: [String] = []
                reviewLines.reserveCapacity(4)
                reviewLines.append("### Review")
                if let reviewStatus, !reviewStatus.isEmpty {
                    reviewLines.append("- Outcome: \(reviewStatus)")
                }
                if let rejectionReason, !rejectionReason.isEmpty {
                    reviewLines.append("- Reason: \(rejectionReason)")
                }
                reviewLines.append("- User approval was required.")
                outBlocks.append(reviewLines.joined(separator: "\n"))
            }
            var blocks: [MCP.Tool.Content] = [.text(text: outBlocks.joined(separator: "\n\n"), annotations: nil, _meta: nil)]
            if emitResources, let d = diff, !d.isEmpty {
                let diffBlock = EditFlowPerf.measure(
                    EditFlowPerf.Stage.ApplyEdits.formatResource,
                    EditFlowPerf.Dimensions(fileBytes: d.utf8.count)
                ) {
                    MCP.Tool.Content.text(text: "```diff\n\(d)\n```", annotations: nil, _meta: nil)
                }
                blocks.append(diffBlock)
            }
            return blocks
        }
        if let s = value.stringValue {
            // Legacy: return as-is under Apply Edits heading
            let text = applyEdits(editsRequested: nil, editsApplied: nil, linesChanged: nil, chunks: nil, diff: s)
            return [.text(text: text, annotations: nil, _meta: nil)]
        }
        return formatGeneric(value: value)
    }

    static func formatFileTree(value: Value) -> [MCP.Tool.Content] {
        if let dto = value.decode(ToolResultDTOs.FileTreeDTO.self) {
            let text = fileTreeSummary(rootsCount: dto.rootsCount, usesLegend: dto.usesLegend, tree: dto.tree, note: dto.note, worktreeScope: dto.worktreeScope)
            return [.text(text: text, annotations: nil, _meta: nil)]
        }
        if let s = value.stringValue {
            // Legacy fallback: do not infer legends here; return raw tree text
            return [.text(text: s, annotations: nil, _meta: nil)]
        }
        return formatGeneric(value: value)
    }

    static func formatChatSend(
        args: [String: Value], value: Value, emitResources: Bool,
        oracleModelID: (String, String?) -> String = defaultOracleModelID
    ) -> [MCP.Tool.Content] {
        if value.objectValue?["code"]?.stringValue?.hasPrefix("oracle_background_") == true { return formatGeneric(value: value) }
        var shortId: String? = args["chat_id"]?.stringValue
        var mode = args["mode"]?.stringValue
        var response: String?
        var diffs: [(path: String, patch: String)] = []
        var errors: [String] = []
        var oracleExportPath: String?
        var oracleExportInstruction: String?

        switch value {
        case let .string(s):
            response = s
        case let .object(obj):
            // Prefer result object fields when present
            shortId = obj["chat_id"]?.stringValue ?? shortId
            mode = obj["mode"]?.stringValue ?? mode
            response = obj["response"]?.stringValue ?? obj["message"]?.stringValue ?? obj["text"]?.stringValue
            if let arr = obj["diffs"]?.arrayValue ?? obj["patches"]?.arrayValue {
                diffs = parseDiffArray(arr)
            }
            if let errArr = obj["errors"]?.arrayValue {
                errors = errArr.compactMap(\.stringValue)
            }
            oracleExportPath = obj["oracle_export_path"]?.stringValue
            oracleExportInstruction = obj["oracle_export_instruction"]?.stringValue
            // Nested result support
            if response == nil, let res = obj["result"] {
                if let s = res.stringValue { response = s }
                else if let arr = res.objectValue?["diffs"]?.arrayValue { diffs = parseDiffArray(arr) }
            }
        case let .array(arr):
            // Could be an array of patch objects
            diffs = parseDiffArray(arr)
        default:
            break
        }

        let text = formatOracleGroup(value: value, heading: "## Chat Send ✅", oracleModelID: oracleModelID)
            ?? chatSend(chatId: shortId, mode: mode, response: response, diffs: diffs)
        var blocks: [MCP.Tool.Content] = [.text(text: text, annotations: nil, _meta: nil)]
        if let handoffBlock = oracleExportBlock(path: oracleExportPath, instruction: oracleExportInstruction) {
            blocks.append(.text(text: handoffBlock, annotations: nil, _meta: nil))
        }
        // Append errors section if any
        if !errors.isEmpty {
            var lines: [String] = []
            lines.reserveCapacity(errors.count + 2)
            lines.append("")
            lines.append("### Errors")
            for e in errors {
                lines.append("- \(e)")
            }
            blocks.append(.text(text: lines.joined(separator: "\n"), annotations: nil, _meta: nil))
        }
        if emitResources, !diffs.isEmpty {
            // Add each diff as its own fenced block to aid client rendering
            for d in diffs {
                blocks.append(.text(text: "Patch for `\(d.path)`:\n```diff\n\(d.patch)\n```", annotations: nil, _meta: nil))
            }
        }
        return blocks
    }

    static func oracleExportBlock(path: String?, instruction: String?) -> String? {
        guard let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        // The formatter runs in the caller's context but does not know
        // which delegation tool that caller sees. Keep the wording
        // tool-agnostic and point back at the system prompt, which
        // branches on `taskLabelKind` to name the correct tool for this
        // caller. See AgentModePrompts.Fragments.agentRunExportGuidance
        // / agentExploreExportGuidance for the authoritative per-role
        // copy and docs/reviews/export-path-instructions-by-agent-type.md
        // for the design.
        var lines: [String] = []
        lines.append("### Oracle export")
        lines.append("- Path: `\(path)`")
        lines.append("- To share this with a delegated agent, include the path inside the `message` you send on your next delegation call; your system prompt names the specific delegation tool you should use. The child agent opens the file with `read_file`.")
        if let instruction, !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("")
            lines.append("```text")
            lines.append(instruction)
            lines.append("```")
        }
        return lines.joined(separator: "\n")
    }

    static func formatAskOracle(
        args: [String: Value], value: Value, emitResources: Bool,
        oracleModelID: (String, String?) -> String = defaultOracleModelID
    ) -> [MCP.Tool.Content] {
        if let object = value.objectValue, object["oracle_results"] == nil,
           object["oracle_turn_id"] != nil || object["code"]?.stringValue?.hasPrefix("oracle_background_") == true
        {
            return formatGeneric(value: value)
        }
        var shortId: String? = args["chat_id"]?.stringValue
        var mode = args["mode"]?.stringValue
        var response: String?
        var diffs: [(path: String, patch: String)] = []
        var errors: [String] = []
        var oracleExportPath: String?
        var oracleExportInstruction: String?

        switch value {
        case let .string(s):
            response = s
        case let .object(obj):
            shortId = obj["chat_id"]?.stringValue ?? shortId
            mode = obj["mode"]?.stringValue ?? mode
            response = obj["response"]?.stringValue ?? obj["message"]?.stringValue ?? obj["text"]?.stringValue
            if let arr = obj["diffs"]?.arrayValue ?? obj["patches"]?.arrayValue {
                diffs = parseDiffArray(arr)
            }
            if let errArr = obj["errors"]?.arrayValue {
                errors = errArr.compactMap(\.stringValue)
            }
            oracleExportPath = obj["oracle_export_path"]?.stringValue
            oracleExportInstruction = obj["oracle_export_instruction"]?.stringValue
            if response == nil, let res = obj["result"] {
                if let s = res.stringValue { response = s }
                else if let arr = res.objectValue?["diffs"]?.arrayValue { diffs = parseDiffArray(arr) }
            }
        case let .array(arr):
            diffs = parseDiffArray(arr)
        default:
            break
        }

        let text = formatOracleGroup(value: value, heading: "## Ask Oracle ✅", oracleModelID: oracleModelID)
            ?? askOracle(chatId: shortId, mode: mode, response: response, diffs: diffs)
        var blocks: [MCP.Tool.Content] = [.text(text: text, annotations: nil, _meta: nil)]
        if let handoffBlock = oracleExportBlock(path: oracleExportPath, instruction: oracleExportInstruction) {
            blocks.append(.text(text: handoffBlock, annotations: nil, _meta: nil))
        }
        if !errors.isEmpty {
            var lines: [String] = []
            lines.reserveCapacity(errors.count + 2)
            lines.append("")
            lines.append("### Errors")
            for e in errors {
                lines.append("- \(e)")
            }
            blocks.append(.text(text: lines.joined(separator: "\n"), annotations: nil, _meta: nil))
        }
        if emitResources, !diffs.isEmpty {
            for d in diffs {
                blocks.append(.text(text: "Patch for `\(d.path)`:\n```diff\n\(d.patch)\n```", annotations: nil, _meta: nil))
            }
        }
        return blocks
    }

    static func formatPromptState(value: Value) -> [MCP.Tool.Content] {
        // Forwarded prompt-tool envelope (e.g. workspace_context op=list_presets/export/select_preset)
        if value.decode(ToolResultDTOs.PromptToolEnvelope.self) != nil {
            return formatPrompt(value: value)
        }

        // New unified DTO
        if let ctx = value.decode(ToolResultDTOs.PromptContextDTO.self) {
            var out: [String] = []
            let selectionCount = ctx.selection?.files.count ?? 0
            let blockCount = ctx.fileBlocks?.count ?? 0
            out.reserveCapacity(20 + selectionCount * 3 + blockCount)
            out.append("## Prompt Context \(statusIcon(success: true))")

            // Copy preset info (active vs effective if overridden)
            if let preset = ctx.copyPreset {
                if preset.isOverridden {
                    out.append("- **Copy Preset**: \(preset.effective.name) (overriding \(preset.active.name))")
                } else {
                    out.append("- **Copy Preset**: \(preset.active.name)")
                }
            }
            out.append(contentsOf: worktreeScopeLines(ctx.worktreeScope, operation: .workspaceContext))

            // Token breakdown - organized by category
            if let ts = ctx.tokenStats {
                let totalPending = selectionTokenTotalIsPending(
                    totalTokens: ts.total,
                    fileCount: selectionCount,
                    accounting: ctx.tokenAccounting
                )
                let selectionPending = selectionTokenTotalIsPending(
                    totalTokens: ts.files,
                    fileCount: selectionCount,
                    accounting: ctx.tokenAccounting
                )
                if totalPending {
                    out.append("**Token accounting pending**")
                } else {
                    out.append("**\(formatTokenCount(ts.total)) total tokens**")
                }
                out.append("")

                // Selection section (files + codemaps)
                let hasFilesBreakdown = (ts.filesContent != nil && ts.filesContent! > 0) || (ts.codemaps != nil && ts.codemaps! > 0)
                if selectionPending {
                    out.append("- **Selection**: pending")
                } else if hasFilesBreakdown {
                    out.append("- **Selection**: \(formatTokenCount(ts.files))")
                    if let filesContent = ts.filesContent, filesContent > 0 {
                        out.append("  - Files: \(formatTokenCount(filesContent))")
                    }
                    if let codemaps = ts.codemaps, codemaps > 0 {
                        out.append("  - Codemaps: \(formatTokenCount(codemaps))")
                    }
                } else if ts.files > 0 {
                    out.append("- **Selection**: \(formatTokenCount(ts.files))")
                }

                // Other workspace components
                if let prompt = ts.prompt, prompt > 0 {
                    out.append("- Prompt: \(formatTokenCount(prompt))")
                }
                if let tree = ts.fileTree, tree > 0 {
                    out.append("- File tree: \(formatTokenCount(tree))")
                }
                if let meta = ts.meta, meta > 0 {
                    out.append("- Stored prompts: \(formatTokenCount(meta))")
                }
                if let git = ts.git, git > 0 {
                    out.append("- Git: \(formatTokenCount(git))")
                }
            }
            if let note = ctx.tokenStatsNote { out.append(note) }
            if let accounting = ctx.tokenAccounting {
                out.append("- Token accounting: \(tokenAccountingSummaryText(accounting))")
            }
            if let sel = ctx.selection {
                if let summary = sel.summary {
                    let totalCount = summary.fullCount + summary.sliceCount + summary.codemapCount
                    let countBreakdown = selectionCountBreakdownText(summary)
                    if totalCount > 0 {
                        if countBreakdown.isEmpty {
                            out.append("- **Selected files**: \(totalCount) total")
                        } else {
                            out.append("- **Selected files**: \(totalCount) total (\(countBreakdown))")
                        }
                    }
                    // Skip "Selected tokens" when tokenStats is present - it already shows "Files tokens" which is the same value
                    if ctx.tokenStats == nil {
                        out.append("- **Selected tokens**: \(sel.totalTokens)")
                    }
                    let tokenBreakdown = selectionTokenBreakdownText(summary)
                    if !tokenBreakdown.isEmpty {
                        out.append("- Token breakdown: \(tokenBreakdown)")
                    }
                } else {
                    // When no summary, show combined line only if tokenStats is absent
                    if ctx.tokenStats == nil {
                        out.append("- **Selected files**: \(sel.files.count) • **Selected tokens**: \(sel.totalTokens)")
                    } else {
                        out.append("- **Selected files**: \(sel.files.count)")
                    }
                }
            }

            // Prompt block
            if !ctx.prompt.isEmpty {
                out.append("")
                out.append("### Prompt")
                out.append("```text\n\(ctx.prompt)\n```")
            }

            // Selection - folder-grouped with copy preset divergence
            if let sel = ctx.selection, !sel.files.isEmpty {
                out.append("")
                out.append("### Selection")
                out.append("\(sel.files.count) files \u{2022} \(formatTokenCount(sel.totalTokens)) tokens (Auto view)")

                // Copy preset effect (only if it differs from auto)
                if let copyMode = sel.userCopyCodeMapUsage, copyMode != "auto" {
                    out.append("")
                    // Count files that would be included in copy preset (not hidden)
                    let copyFileCount = sel.files.count(where: { file in
                        if let cp = file.copyPreset, cp.renderMode == "hidden" {
                            return false
                        }
                        return true
                    })

                    if let copyTokens = sel.userCopyTokens {
                        let delta = copyTokens - sel.totalTokens
                        let deltaText = delta < 0 ? "down ~\(formatTokenCount(-delta))" : "up ~\(formatTokenCount(delta))"
                        out.append("Copy preset: \(copyMode) \u{2022} \(copyFileCount) files \u{2022} ~\(formatTokenCount(copyTokens)) tokens (\(deltaText))")
                    } else {
                        out.append("Copy preset: \(copyMode) \u{2022} \(copyFileCount) files")
                    }
                    out.append(copyPresetExplanation(mode: copyMode))
                }

                out.append("")
                out.append(contentsOf: selectionFolderGroupedLines(files: sel.files))
            } else if let slices = ctx.selection?.fileSlices, !slices.isEmpty {
                out.append("")
                out.append("### Selection Slices")
                out.append(contentsOf: selectionSlicesLines(slices: slices))
            }

            // Selected file tree (already ASCII)
            if let tree = ctx.fileTree, !tree.tree.isEmpty {
                out.append("")
                out.append("### Selected File Tree")
                out.append(tree.tree)
            }

            // Selected code structure (codemaps, default)
            if let cs = ctx.codeStructure {
                out.append("")
                out.append("### Code Maps")
                out.append("- **Files with codemap**: \(cs.fileCount)")
                out.append(contentsOf: selectedCodeStructureDiagnosticLines(
                    cs,
                    summaryPrefix: "- **",
                    summarySuffix: "**",
                    bulletIndent: "  "
                ))
                // Keep output efficient: only emit full codemap content for small selections
                let showContent = cs.fileCount <= 10 && !cs.content.isEmpty
                if showContent {
                    out.append("")
                    out.append("```text\n\(cs.content)\n```")
                } else if cs.fileCount > 10 {
                    out.append("")
                    out.append("_Codemap details omitted for large selections. Use `get_code_structure` for a full listing._")
                }
            }

            // Optional raw file content blocks
            if let blocks = ctx.fileBlocks, !blocks.isEmpty {
                out.append("")
                out.append("### Selected File Contents")
                out.append(blocks.joined(separator: "\n\n"))
            }

            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }

        // Legacy fallback
        if let dto = value.decode(ToolResultDTOs.PromptStateReply.self) {
            let text = promptState(prompt: dto.prompt, selectedPaths: dto.selectedPaths, fileSlices: dto.fileSlices)
            return [.text(text: text, annotations: nil, _meta: nil)]
        }
        if case let .object(obj) = value,
           obj["prompt"] != nil || obj["selected_paths"] != nil || obj["file_slices"] != nil
        {
            let prompt = obj["prompt"]?.stringValue ?? ""
            let paths = obj["selected_paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let text = promptState(prompt: prompt, selectedPaths: paths)
            return [.text(text: text, annotations: nil, _meta: nil)]
        }
        if let s = value.stringValue {
            return [.text(text: "## Prompt State \(statusIcon(success: true))\n\(s)", annotations: nil, _meta: nil)]
        }
        return formatGeneric(value: value)
    }
}
