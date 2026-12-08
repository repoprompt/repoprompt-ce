import Foundation
import OSLog
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext

extension CodexNativeSessionController {
    static func usesRawCanonicalLiveEventFamily(typeRaw: String) -> Bool {
        typeRaw.contains("mcptoolcall")
            || typeRaw.contains("mcp_tool_call")
    }

    func isLikelyToolItem(_ candidate: [String: Any]) -> Bool {
        let typeRaw = normalizedTypeString(from: candidate)
        let typeHints = ["tool", "function", "shell", "search", "exec", "command", "mcp"]
        if typeHints.contains(where: { typeRaw.contains($0) }) {
            return true
        }
        if let _ = stringValue(from: candidate, keys: ["name", "toolName", "tool_name", "functionName", "function_name"]) {
            return true
        }
        return false
    }

    func isRepoPromptToolCandidate(_ candidate: [String: Any], toolName: String) -> Bool {
        let repoPromptServer = MCPIntegrationHelper.repoPromptMCPServerName.lowercased()
        let mcpPrefix = "mcp__\(repoPromptServer)__"
        if MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix(toolName) {
            return true
        }

        let identifyingKeys = [
            "name", "toolName", "tool_name", "functionName", "function_name", "callName", "call_name",
            "server", "serverName", "server_name", "mcpServer", "mcp_server", "mcpServerName", "mcp_server_name",
            "toolNamespace", "tool_namespace", "provider", "namespace", "origin"
        ]
        for key in identifyingKeys {
            guard let value = candidate[key] as? String else { continue }
            let lowered = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lowered.isEmpty { continue }
            if lowered.hasPrefix(mcpPrefix) {
                return true
            }
            if key == "server" || key == "serverName" || key == "server_name"
                || key == "mcpServer" || key == "mcp_server" || key == "mcpServerName" || key == "mcp_server_name"
                || key == "toolNamespace" || key == "tool_namespace" || key == "provider" || key == "namespace" || key == "origin"
            {
                if MCPIntegrationHelper.isRepoPromptServerIdentifier(lowered) {
                    return true
                }
            }
        }
        return false
    }

    /// Server identity attested by the provider payload. Populated aliases must agree:
    /// a conflicting payload yields multiple names and fails closed downstream.
    func attestedMCPServerNames(in candidate: [String: Any]) -> Set<String> {
        var names = Set<String>()
        for key in [
            "server", "serverName", "server_name", "mcpServer", "mcp_server", "mcpServerName", "mcp_server_name"
        ] {
            guard let value = stringValue(from: candidate, keys: [key])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !value.isEmpty
            else { continue }
            names.insert(value.lowercased().replacingOccurrences(of: "_", with: "-"))
        }
        return names
    }

    func normalizedToolName(from candidate: [String: Any]) -> String? {
        let explicitName = stringValue(from: candidate, keys: [
            "name", "toolName", "tool_name", "functionName", "function_name", "callName", "call_name"
        ])
        let typeRaw = normalizedTypeString(from: candidate)
        let raw = (explicitName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        let lowered = raw.lowercased()

        // The provider-attested server outranks generic action aliases, so companion
        // calls keep provenance even when the action name resembles a shell or web tool.
        let attestedServers = attestedMCPServerNames(in: candidate)
        if !raw.isEmpty, attestedServers == [Self.computerUseMCPServerName] {
            // Already-qualified names carry their own provenance.
            if lowered.hasPrefix("mcp__") { return raw }
            return "mcp__\(MCPIntegrationHelper.computerUseMCPServerName)__\(raw)"
        }
        // Anything short of an exact companion attestation — foreign, conflicting, or
        // absent — carrying a companion-looking name must never group: strip the
        // claimed prefix and fail closed.
        if let stripped = MCPIntegrationHelper.computerUseCompanionToolName(raw) {
            return stripped
        }

        if lowered == "local_shell"
            || lowered == "shell"
            || lowered == "unified_exec"
            || lowered == "exec_command"
            || lowered == "run_shell_command"
        {
            return "bash"
        }
        if let webCanonical = AgentWebToolCanonicalNames.canonicalToolCardName(lowered) {
            return webCanonical
        }
        if !raw.isEmpty {
            if isRepoPromptToolCandidate(candidate, toolName: raw) {
                let normalized = MCPIntegrationHelper.normalizedRepoPromptToolName(raw)
                return "mcp__\(MCPIntegrationHelper.repoPromptMCPServerName)__\(normalized)"
            }
            return raw
        }

        if typeRaw.contains("shell") || typeRaw.contains("exec") || typeRaw.contains("command") {
            return "bash"
        }
        if typeRaw.contains("filechange") || typeRaw.contains("file_change") {
            return "apply_patch"
        }
        if typeRaw.contains("search") {
            return "search"
        }
        return nil
    }

    func toolArgsJSON(from candidate: [String: Any], toolName: String? = nil) -> String? {
        for key in ["arguments", "args", "input", "parameters", "params"] {
            if let value = candidate[key], let json = jsonString(from: value), !json.isEmpty {
                return json
            }
        }
        if toolName == "search", var payload = compactWebActionScalars(from: candidate) {
            if payload["query"] == nil, let query = searchQueryValue(from: candidate) {
                payload["query"] = query
            }
            return jsonString(from: payload)
        }
        if toolName == "search", let query = searchQueryValue(from: candidate) {
            return jsonString(from: ["query": query])
        }
        if toolName == "web_read", let payload = compactWebActionScalars(from: candidate) {
            return jsonString(from: payload)
        }
        if let command = stringValue(from: candidate, keys: ["command", "cmd"]), !command.isEmpty {
            var payload: [String: Any] = ["command": command]
            if let processID = stringValue(from: candidate, keys: ["processId", "process_id"]),
               !processID.isEmpty
            {
                payload["processId"] = processID
            }
            if let cwd = stringValue(from: candidate, keys: ["cwd"]), !cwd.isEmpty {
                payload["cwd"] = cwd
            }
            return jsonString(from: payload)
        }
        if let query = stringValue(from: candidate, keys: ["query", "q", "searchQuery", "search_query"]), !query.isEmpty {
            return jsonString(from: ["query": query])
        }
        return nil
    }

    func toolResultJSON(from candidate: [String: Any], toolName: String? = nil) -> String? {
        if toolName == "search", let searchJSON = webSearchToolResultJSON(from: candidate) {
            return searchJSON
        }
        if toolName == "web_read", let readJSON = webReadToolResultJSON(from: candidate) {
            return readJSON
        }
        for key in AgentWebToolPayloadKeys.resultWrapperKeys {
            if let value = candidate[key], let json = jsonString(from: value), !json.isEmpty {
                return json
            }
        }
        if let text = stringValue(from: candidate, keys: ["text", "message"]), !text.isEmpty {
            return text
        }
        if let error = candidate["error"], let json = jsonString(from: error), !json.isEmpty {
            return json
        }
        return nil
    }

    func webReadToolResultJSON(from candidate: [String: Any]) -> String? {
        var object: [String: Any] = [:]
        copyWebActionScalars(from: candidate, into: &object)
        copyWebReadResultFieldsIncludingWrappers(from: candidate, into: &object)
        let hasResultWrapper = AgentWebToolPayloadKeys.resultWrapperKeys.contains { candidate[$0] != nil }
        return object.isEmpty && !hasResultWrapper ? nil : jsonString(from: object)
    }

    func webSearchToolResultJSON(from candidate: [String: Any]) -> String? {
        var object: [String: Any] = [:]
        copySearchMetadata(from: candidate, into: &object)
        if isSearchWebReadOrFindPayload(object) {
            copyWebReadResultFieldsIncludingWrappers(from: candidate, into: &object)
            return jsonString(from: object)
        }

        for key in AgentWebToolPayloadKeys.resultWrapperKeys {
            guard let value = candidate[key] else { continue }
            if let array = value as? [Any] {
                if !array.isEmpty { object[searchArrayKey(forWrapper: key)] = array }
                copySearchPayloadFields(from: candidate, into: &object)
                normalizeSearchContentArrays(in: &object)
                return jsonString(from: object)
            }
            if let wrapped = value as? [String: Any] {
                var merged = wrapped
                copySearchMetadata(from: candidate, into: &merged)
                copySearchPayloadFields(from: candidate, into: &merged)
                normalizeSearchContentArrays(in: &merged)
                return jsonString(from: merged)
            }
            if let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                object[searchTextKey(forWrapper: key)] = text
                copySearchPayloadFields(from: candidate, into: &object)
                return jsonString(from: object)
            }
            if let json = jsonString(from: value), !json.isEmpty {
                object[searchTextKey(forWrapper: key)] = json
                copySearchPayloadFields(from: candidate, into: &object)
                return jsonString(from: object)
            }
        }

        copySearchPayloadFields(from: candidate, into: &object)
        normalizeSearchContentArrays(in: &object)
        return object.isEmpty ? nil : jsonString(from: object)
    }

    func copySearchMetadata(from candidate: [String: Any], into object: inout [String: Any]) {
        copyWebActionScalars(from: candidate, into: &object)
        for key in ["status", "isError", "is_error"] {
            if object[key] == nil, let value = candidate[key] {
                object[key] = value
            }
        }
        for key in AgentWebToolPayloadKeys.queryKeys {
            guard object[key] == nil,
                  let value = candidate[key] as? String,
                  let query = compactWebQueryText(value)
            else { continue }
            object[key] = query
        }
        if object["query"] == nil,
           let query = searchQueryValue(from: candidate)
        {
            object["query"] = query
        }
        if object["error"] == nil, let error = candidate["error"] {
            object["error"] = error
        }
    }

    func copyWebReadResultFields(from candidate: [String: Any], into object: inout [String: Any]) {
        for key in AgentWebToolPayloadKeys.readResultMetadataKeys {
            guard object[key] == nil,
                  let value = candidate[key],
                  let compactValue = compactWebReadResultValue(value)
            else { continue }
            object[key] = compactValue
        }
        if object["error"] == nil,
           let error = candidate["error"],
           let compactError = compactWebReadErrorValue(error)
        {
            object["error"] = compactError
        }
        if object["errorMessage"] == nil,
           let errorMessage = candidate["errorMessage"] ?? candidate["error_message"],
           let compactErrorMessage = compactWebReadResultValue(errorMessage)
        {
            object["errorMessage"] = compactErrorMessage
        }
        if object["match_count"] == nil, object["matchCount"] == nil,
           let matches = candidate["matches"] as? [Any], !matches.isEmpty
        {
            object["match_count"] = matches.count
        }
    }

    func copyWebReadResultFieldsIncludingWrappers(
        from candidate: [String: Any],
        into object: inout [String: Any]
    ) {
        copyWebReadResultFields(from: candidate, into: &object)
        for key in AgentWebToolPayloadKeys.resultWrapperKeys {
            guard let wrapped = candidate[key] as? [String: Any] else { continue }
            copyWebActionScalars(from: wrapped, into: &object)
            copyWebReadResultFields(from: wrapped, into: &object)
            copyWebReadFailureMessage(from: wrapped, into: &object)
        }
        copyWebReadFailureMessage(from: candidate, into: &object)
    }

    func copyWebReadFailureMessage(from candidate: [String: Any], into object: inout [String: Any]) {
        guard webReadResultIndicatesFailure(candidate), object["errorMessage"] == nil else { return }
        for key in ["errorMessage", "error_message", "result", "output", "response", "message", "text"] {
            guard let value = candidate[key],
                  !(value is [String: Any]),
                  let compactErrorMessage = compactWebReadResultValue(value)
            else { continue }
            object["errorMessage"] = compactErrorMessage
            return
        }
    }

    func webReadResultIndicatesFailure(_ candidate: [String: Any]) -> Bool {
        if boolValue(from: candidate, keys: ["isError", "is_error"]) == true { return true }
        if let status = stringValue(from: candidate, keys: ["status"])?.lowercased(),
           ["error", "failed", "failure"].contains(status)
        {
            return true
        }
        return hasNonEmptyErrorSignal(in: candidate)
    }

    func compactWebReadResultValue(_ value: Any) -> Any? {
        if let text = value as? String { return compactWebText(text) }
        if value is NSNumber { return value }
        return nil
    }

    func compactWebReadErrorValue(_ value: Any) -> Any? {
        if let compact = compactWebReadResultValue(value) { return compact }
        guard let error = value as? [String: Any] else { return nil }
        var compactError: [String: Any] = [:]
        for key in ["message", "type", "code", "param", "status"] {
            guard let value = error[key], let compact = compactWebReadResultValue(value) else { continue }
            compactError[key] = compact
        }
        return compactError.isEmpty ? nil : compactError
    }

    func isSearchWebReadOrFindPayload(_ object: [String: Any]) -> Bool {
        let rawAction = stringValue(from: object, keys: AgentWebToolPayloadKeys.operationKeys)
        let action = AgentWebToolCanonicalNames.canonicalWebActionType(rawAction) ?? rawAction?.lowercased()
        if ["open", "open_page", "read", "fetch", "find", "find_in_page"].contains(action ?? "") { return true }
        let hasTarget = stringValue(from: object, keys: AgentWebToolPayloadKeys.urlTargetKeys + AgentWebToolPayloadKeys.refTargetKeys) != nil
        let hasFind = stringValue(from: object, keys: AgentWebToolPayloadKeys.findKeys) != nil
        return hasTarget && hasFind
    }

    func compactWebActionScalars(from candidate: [String: Any]) -> [String: Any]? {
        var object: [String: Any] = [:]
        copyWebActionScalars(from: candidate, into: &object)
        return object.isEmpty ? nil : object
    }

    func copyWebActionScalars(from candidate: [String: Any], into object: inout [String: Any]) {
        for key in AgentWebToolPayloadKeys.compactScalarKeys {
            guard object[key] == nil, let value = candidate[key], isCompactWebActionScalar(value) else { continue }
            object[key] = value
        }

        var containers = [candidate]
        for key in AgentWebToolPayloadKeys.wrapperKeys {
            if let nested = candidate[key] as? [String: Any] {
                containers.append(nested)
            }
        }
        for container in containers {
            guard let action = container["action"] as? [String: Any],
                  let actionType = stringValue(from: action, keys: AgentWebToolPayloadKeys.actionTypeKeys),
                  let canonicalActionType = AgentWebToolCanonicalNames.canonicalWebActionType(actionType)
            else { continue }
            if object["action"] == nil {
                object["action"] = canonicalActionType
            }
            for key in AgentWebToolPayloadKeys.compactScalarKeys {
                guard key != "action",
                      object[key] == nil,
                      let value = action[key],
                      isCompactWebActionScalar(value)
                else { continue }
                object[key] = value
            }
            copyCompactWebSearchQueries(from: action, into: &object)
        }
    }

    func copyCompactWebSearchQueries(from candidate: [String: Any], into object: inout [String: Any]) {
        guard object["queries"] == nil else { return }
        for key in AgentWebToolPayloadKeys.queryListKeys {
            guard let queries = candidate[key] as? [String] else { continue }
            let compactQueries = queries.prefix(10).compactMap(compactWebText)
            if !compactQueries.isEmpty {
                object["queries"] = compactQueries
                return
            }
        }
    }

    func isCompactWebActionScalar(_ value: Any) -> Bool {
        if let text = value as? String {
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= 500
        }
        if value is NSNumber { return true }
        return false
    }

    func searchQueryValue(from candidate: [String: Any]) -> String? {
        if let query = stringValue(from: candidate, keys: AgentWebToolPayloadKeys.queryKeys),
           let compactQuery = compactWebQueryText(query)
        {
            return compactQuery
        }
        for key in AgentWebToolPayloadKeys.queryListKeys {
            guard let queries = candidate[key] as? [String] else { continue }
            let compactQueries = queries.compactMap(compactWebQueryText)
            guard let first = compactQueries.first else { continue }
            return compactWebQueryText(compactQueries.count > 1 ? "\(first) ..." : first)
        }
        for key in ["action", "search", "request", "parameters", "params"] {
            guard let nested = candidate[key] as? [String: Any] else { continue }
            if let query = searchQueryValue(from: nested) {
                return query
            }
        }
        return nil
    }

    func compactWebQueryText(_ raw: String) -> String? {
        compactWebText(raw)
    }

    func compactWebText(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count <= 500 ? trimmed : String(trimmed.prefix(499)) + "…"
    }

    func copySearchPayloadFields(from candidate: [String: Any], into object: inout [String: Any]) {
        copyWebActionScalars(from: candidate, into: &object)
        for key in ["results", "items", "web_results", "webResults", "search_results", "searchResults", "sources", "citations", "result_count", "resultCount", "total_results", "totalResults", "count", "source_count", "sourceCount", "total_sources", "totalSources", "citation_count", "citationCount", "total_citations", "totalCitations", "summary", "answer", "snippet", "text", "message", "error", "errors", "error_message", "errorMessage"] {
            guard object[key] == nil, let value = candidate[key] else { continue }
            object[key] = value
        }
    }

    func normalizeSearchContentArrays(in object: inout [String: Any]) {
        if object["results"] == nil, let content = object["content"] as? [Any], !content.isEmpty {
            object["results"] = content
            object.removeValue(forKey: "content")
        }
        if object["results"] == nil, let result = object["result"] as? [Any], !result.isEmpty {
            object["results"] = result
            object.removeValue(forKey: "result")
        }
    }

    func searchArrayKey(forWrapper key: String) -> String {
        switch key {
        case "content", "result", "output", "response":
            "results"
        default:
            "results"
        }
    }

    func searchTextKey(forWrapper key: String) -> String {
        switch key {
        case "response":
            "answer"
        case "output", "content", "result":
            "text"
        default:
            "text"
        }
    }

    func toolIsError(from candidate: [String: Any]) -> Bool? {
        let typeRaw = normalizedTypeString(from: candidate)
        let debugToolName = normalizedToolName(from: candidate) ?? "unknown"
        let debugStatus = stringValue(from: candidate, keys: ["status"])?.lowercased() ?? "nil"
        let exitCode =
            intValue(candidate["exitCode"])
                ?? intValue(candidate["exit_code"])
                ?? intValue(candidate["code"])

        // Command wrappers can report -1 even when output is usable. Treat this as unknown.
        if let exitCode, exitCode < 0, typeRaw.contains("command") {
            Self.logCodexDebug("[CodexNativeController] toolIsError tool=\(debugToolName) decision=nil reason=negative-exit-code-command-wrapper exitCode=\(exitCode) status=\(debugStatus)")
            return nil
        }
        if let exitCode {
            if exitCode == 0 {
                Self.logCodexDebug("[CodexNativeController] toolIsError tool=\(debugToolName) decision=false reason=exitCode-zero status=\(debugStatus)")
                return false
            }
            if exitCode > 0 {
                Self.logCodexDebug("[CodexNativeController] toolIsError tool=\(debugToolName) decision=true reason=positive-exit-code exitCode=\(exitCode) status=\(debugStatus)")
                return true
            }
        }

        if let isError = boolValue(from: candidate, keys: ["isError", "is_error"]) {
            Self.logCodexDebug("[CodexNativeController] toolIsError tool=\(debugToolName) decision=\(isError) reason=explicit-isError status=\(debugStatus)")
            return isError
        }
        if let status = stringValue(from: candidate, keys: ["status"])?.lowercased() {
            if status == "error" || status == "failed" || status == "failure" {
                Self.logCodexDebug("[CodexNativeController] toolIsError tool=\(debugToolName) decision=true reason=status-failed status=\(status)")
                return true
            }
            if status == "ok" || status == "success" || status == "completed" {
                Self.logCodexDebug("[CodexNativeController] toolIsError tool=\(debugToolName) decision=false reason=status-success status=\(status)")
                return false
            }
        }
        if hasNonEmptyErrorSignal(in: candidate) {
            Self.logCodexDebug("[CodexNativeController] toolIsError tool=\(debugToolName) decision=true reason=error-payload status=\(debugStatus)")
            return true
        }
        if typeRaw.contains("command") || debugToolName == "bash" || debugToolName == "exec_command" {
            Self.logCodexDebug("[CodexNativeController] toolIsError tool=\(debugToolName) decision=nil reason=insufficient-signals status=\(debugStatus)")
        }
        return nil
    }

    func hasNonEmptyErrorSignal(in candidate: [String: Any]) -> Bool {
        for key in ["error", "errors", "error_message", "errorMessage"] {
            guard let value = candidate[key] else { continue }
            if hasNonEmptyErrorValue(value) { return true }
        }
        return false
    }

    func hasNonEmptyErrorValue(_ value: Any) -> Bool {
        if let text = value as? String {
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let array = value as? [Any] {
            return array.contains { hasNonEmptyErrorValue($0) }
        }
        if let object = value as? [String: Any] {
            if object.isEmpty { return false }
            for key in ["message", "detail", "description", "code", "error", "error_message", "errorMessage"] {
                guard let nested = object[key] else { continue }
                if hasNonEmptyErrorValue(nested) { return true }
            }
            return object.values.contains { value in
                if value is [String: Any] || value is [Any] {
                    return hasNonEmptyErrorValue(value)
                }
                return false
            }
        }
        return false
    }

    func stringValue(from candidate: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = candidate[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    func rawStringValue(from candidate: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = candidate[key] as? String {
                return value
            }
        }
        return nil
    }

    func boolValue(from candidate: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let value = candidate[key] as? Bool {
                return value
            }
        }
        return nil
    }

    func jsonString(from value: Any) -> String? {
        if let value = value as? String {
            return value
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted]),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return nil
    }

    func toolDedupKey(
        itemID: String?,
        toolName: String,
        argsJSON: String?,
        resultJSON: String?
    ) -> String {
        if let itemID = itemID?.trimmingCharacters(in: .whitespacesAndNewlines), !itemID.isEmpty {
            return itemID
        }
        let argsPart = argsJSON ?? ""
        let resultPart = resultJSON ?? ""
        return "\(toolName)|\(argsPart)|\(resultPart)"
    }

    func markToolEventEmitted(key: String) -> Bool {
        if emittedToolEventDedupKeys.contains(key) {
            return false
        }
        emittedToolEventDedupKeys.insert(key)
        return true
    }

    static let commandExecutionMirrorStateTTL: TimeInterval = 30 * 60
    static let maxCommandExecutionMirrorEntries = 512

    func shouldAcceptCommandExecutionEvent(
        itemID: String?,
        family: CommandExecutionEventFamily,
        now: Date = Date()
    ) -> Bool {
        guard let trimmedItemID = itemID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmedItemID.isEmpty
        else {
            return true
        }
        pruneCommandExecutionMirrorState(now: now)
        if let existing = commandExecutionMirrorStateByItemID[trimmedItemID] {
            guard existing.family == family else {
                return false
            }
        }
        commandExecutionMirrorStateByItemID[trimmedItemID] = .init(
            family: family,
            lastSeenAt: now
        )
        return true
    }

    func pruneCommandExecutionMirrorState(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.commandExecutionMirrorStateTTL)
        commandExecutionMirrorStateByItemID = commandExecutionMirrorStateByItemID.filter {
            $0.value.lastSeenAt >= cutoff
        }
        let overflow = commandExecutionMirrorStateByItemID.count - Self.maxCommandExecutionMirrorEntries
        guard overflow > 0 else { return }
        let oldestKeys = commandExecutionMirrorStateByItemID
            .sorted { lhs, rhs in
                lhs.value.lastSeenAt < rhs.value.lastSeenAt
            }
            .prefix(overflow)
            .map(\.key)
        for key in oldestKeys {
            commandExecutionMirrorStateByItemID.removeValue(forKey: key)
        }
    }

    func commandExecutionItemID(from params: [String: Any]) -> String? {
        for candidate in toolItemCandidates(from: params) {
            if let itemID = stringValue(from: candidate, keys: [
                "itemId", "item_id", "callId", "call_id", "id", "invocationId", "invocation_id"
            ]), !itemID.isEmpty {
                return itemID
            }
        }
        return nil
    }

    static func addServiceTier(_ serviceTier: String?, to params: inout [String: Any]) {
        guard let serviceTier = serviceTier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !serviceTier.isEmpty else { return }
        params["serviceTier"] = serviceTier
    }

    static func appServerTurnSandboxPolicyPayload(
        mode: CodexAgentToolPreferences.SandboxMode,
        executionDirectory: String?
    ) -> [String: Any] {
        switch mode {
        case .readOnly:
            return ["type": "readOnly"]
        case .dangerFullAccess:
            return ["type": "dangerFullAccess"]
        case .workspaceWrite:
            var payload: [String: Any] = [
                "type": "workspaceWrite",
                "networkAccess": true
            ]
            if let executionDirectory = executionDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
               !executionDirectory.isEmpty
            {
                payload["writableRoots"] = [executionDirectory]
            }
            return payload
        }
    }

    static func defaultAppServerToolPolicy(
        shellToolEnabled: Bool,
        webSearchRequestEnabled: Bool,
        modelReasoningSummary: CodexOverrides.ReasoningSummary? = .auto
    ) -> CodexOverrides.ToolPolicy {
        CodexOverrides.ToolPolicy(
            toolOutputTokenLimit: MCPIntegrationHelper.desiredCodexToolOutputTokenLimit,
            shellToolEnabled: shellToolEnabled,
            webSearchRequestEnabled: webSearchRequestEnabled,
            multiAgentEnabled: false,
            modelReasoningSummary: modelReasoningSummary
        )
    }

    /// Inspect the app-server's effective configuration before installing the companion.
    /// This also catches trusted project/managed layers, not just the owned home's file.
    static func reservedComputerUseServerNames(_ response: [String: Any]) throws -> [String] {
        guard let config = response["config"] as? [String: Any] else { throw CodexAppServerClient.ClientError.invalidResponse }
        guard let rawServers = config["mcp_servers"] else { return [] }
        guard let servers = rawServers as? [String: Any] else { throw CodexAppServerClient.ClientError.invalidResponse }
        return servers.keys.filter { $0.caseInsensitiveCompare(computerUseMCPServerName) == .orderedSame }.sorted()
    }

    static func validateComputerUseConfiguration(_ response: [String: Any]) throws {
        guard try reservedComputerUseServerNames(response).isEmpty else {
            throw CodexAppServerClient.ClientError.executableUnavailable(CodexComputerUseWorkflow.collisionMessage)
        }
    }

    /// Preserve the ordinary static overlay without discovering or rewriting companion entries.
    /// For armed scopes, the actual thread boundary remains authoritative even when an
    /// injected/default override provider evaluated readiness differently.
    static func computerUseRuntimeConfigOverrides(
        _ proposed: [String: Any],
        computerUseEnabled: Bool,
        acceptedClientPath: String?,
        effectiveServerNames: [String]
    ) throws -> [String: Any] {
        guard computerUseEnabled else { return proposed }
        let prefixes = ["mcp_servers.computer-use", "mcp_servers.\"computer-use\""]
        var overrides = proposed.filter { key, _ in
            let lower = key.lowercased()
            return !prefixes.contains { lower == $0 || lower.hasPrefix("\($0).") }
        }
        if var servers = overrides["mcp_servers"] as? [String: Any] {
            servers = servers.filter { $0.key.caseInsensitiveCompare(computerUseMCPServerName) != .orderedSame }
            overrides["mcp_servers"] = servers
        }
        overrides["features.computer_use"] = computerUseEnabled
        if computerUseEnabled {
            guard effectiveServerNames.isEmpty else {
                throw CodexAppServerClient.ClientError.executableUnavailable(CodexComputerUseWorkflow.collisionMessage)
            }
            guard let acceptedClientPath else {
                throw CodexAppServerClient.ClientError.executableUnavailable(CodexComputerUseWorkflow.unavailableMessage)
            }
            overrides["mcp_servers.computer-use"] = ["command": acceptedClientPath, "args": ["mcp"], "enabled": true] as [String: Any]
            overrides["approval_policy"] = "on-request"
            overrides["approvals_reviewer"] = "user"
        } else {
            for name in effectiveServerNames {
                let component = MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: name)
                overrides["mcp_servers.\(component).enabled"] = false
            }
        }
        return overrides
    }

    static func hasReservedComputerUseEntry(_ entries: [MCPIntegrationHelper.CodexServerEntry]) -> Bool {
        entries.contains { $0.normalizedName.caseInsensitiveCompare(computerUseMCPServerName) == .orderedSame }
    }

    /// Locate only the installed companion executable; never import a personal Codex home.
    static func computerUseClientPath(fileManager: FileManager = .default) -> String? {
        let applications = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
        let suffix = "Contents/Resources/cua_node/lib/node_modules/@oai/sky/Codex Computer Use.app/Contents/SharedSupport/SkyComputerUseClient.app/Contents/MacOS/SkyComputerUseClient"
        for directory in applications {
            for appName in ["ChatGPT.app", "Codex.app"] {
                let path = directory.appendingPathComponent(appName, isDirectory: true)
                    .appendingPathComponent(suffix).path
                if fileManager.isExecutableFile(atPath: path) { return path }
            }
        }
        return nil
    }

    static func defaultAppServerConfigOverrides(
        shellToolEnabled: Bool? = nil,
        suppressThirdPartyMCPServers: Bool = false,
        capabilities: CodexCapabilitySettings = .disabled,
        goalSupportEnabled: Bool = false,
        reasoningSummariesEnabled: Bool? = nil,
        memoriesEnabled: Bool = false,
        computerUseEnabled: Bool = false,
        computerUseClientPath: String? = computerUseClientPath(),
        serverEntries: [MCPIntegrationHelper.CodexServerEntry] = MCPIntegrationHelper.codexMCPServerEntries(),
        contextWindowSelection: CodexContextWindowPreferences.Selection = .codexDefault,
        permissionSnapshot: CodexAgentToolPreferences.Snapshot? = nil
    ) -> [String: Any] {
        let readyComputerUse = computerUseEnabled && computerUseClientPath != nil && !hasReservedComputerUseEntry(serverEntries)
        let permissions = permissionSnapshot ?? CodexAgentToolPreferences.snapshot(for: serverEntries)
        let modelReasoningSummary = reasoningSummariesEnabled.map {
            $0 ? CodexOverrides.ReasoningSummary.auto : .none
        }
        let toolPolicy = defaultAppServerToolPolicy(
            shellToolEnabled: shellToolEnabled ?? permissions.bashToolEnabled,
            webSearchRequestEnabled: permissions.searchToolEnabled,
            modelReasoningSummary: modelReasoningSummary
        )
        var overrides = CodexOverrides.appServerConfigMap(
            toolPolicy: toolPolicy,
            featurePolicy: .resolved(
                goalsEnabled: goalSupportEnabled,
                memoriesEnabled: memoriesEnabled,
                computerUseEnabled: readyComputerUse,
                capabilities: computerUseEnabled ? .computerUse : capabilities
            )
        )
        for (key, value) in CodexContextWindowPreferences.overrides(contextWindowSelection) {
            overrides[key] = value
        }
        let mcpOverrides = appServerMCPServerOverrides(
            serverEntries: serverEntries,
            enabledMCPServerNames: permissions.enabledMCPServerNames,
            suppressThirdPartyMCPServers: suppressThirdPartyMCPServers,
            computerUseEnabled: readyComputerUse,
            computerUseClientPath: computerUseClientPath
        )
        for (key, value) in mcpOverrides {
            overrides[key] = value
        }
        if readyComputerUse {
            overrides["approval_policy"] = "on-request"
            overrides["approvals_reviewer"] = "user"
        }
        overrides["features.code_mode.direct_only_tool_namespaces"] = ["mcp__RepoPromptCE"]
        return overrides
    }

    static func appServerMCPServerOverrides(
        serverEntries: [MCPIntegrationHelper.CodexServerEntry],
        enabledMCPServerNames: Set<String>,
        suppressThirdPartyMCPServers: Bool,
        computerUseEnabled: Bool,
        computerUseClientPath: String? = computerUseClientPath()
    ) -> [String: Any] {
        var effectiveEnabledNames = suppressThirdPartyMCPServers
            ? Set([MCPIntegrationHelper.repoPromptMCPServerName])
            : enabledMCPServerNames
        // A saved enabled entry never grants computer use to an ordinary turn.
        effectiveEnabledNames = effectiveEnabledNames.filter {
            $0.caseInsensitiveCompare(Self.computerUseMCPServerName) != .orderedSame
        }
        var overrides = CodexOverrides.appServerMCPServerMap(
            entries: serverEntries,
            policy: .enableSelected(
                enabledNormalizedNames: effectiveEnabledNames,
                repoPromptNormalizedName: MCPIntegrationHelper.repoPromptMCPServerName,
                exceptBroken: []
            )
        )
        // Optional servers can be omitted from the first turn while discovery is pending.
        // Require only RepoPrompt for these app-owned threads; leave global/third-party policy alone.
        let repoPromptKey = MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: MCPIntegrationHelper.repoPromptMCPServerName)
        overrides["mcp_servers.\(repoPromptKey).required"] = true
        let companionKey = "mcp_servers.\(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: computerUseMCPServerName))"
        if computerUseEnabled, let computerUseClientPath, !hasReservedComputerUseEntry(serverEntries) {
            // Codex recursively merges config layers. Only introduce a full definition when
            // the reserved name is absent; never overlay a saved transport or approval policy.
            overrides[companionKey] = [
                "command": computerUseClientPath,
                "args": ["mcp"],
                "enabled": true
            ] as [String: Any]
            overrides.removeValue(forKey: "\(companionKey).enabled")
        }
        // Existing entries were disabled above. Do not synthesize an enabled=false-only
        // entry: Codex validates transport even for disabled servers.
        return overrides
    }
}
