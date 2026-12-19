import Darwin
import Foundation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptProcess

extension ACPAgentSessionController {
    package func messageStopResult(
        from response: [String: Any],
        sessionID: String,
        stopReason: String?
    ) -> RepoPromptDomainRuntime.AIStreamResult {
        // Grok Build carries usage under `_meta.usage` with the same field names; top-level
        // `usage` remains the preferred ACP-standard location.
        let usage = (response["usage"] as? [String: Any])
            ?? ((response["_meta"] as? [String: Any])?["usage"] as? [String: Any])
        let inputTokens = ACPRuntimeEventParsing.tokenCount(usage?["inputTokens"])
        let outputTokens = ACPRuntimeEventParsing.tokenCount(usage?["outputTokens"])
        let cachedReadTokens = ACPRuntimeEventParsing.tokenCount(usage?["cachedReadTokens"])
        let cachedWriteTokens = ACPRuntimeEventParsing.tokenCount(usage?["cachedWriteTokens"])
        let contextUsedTokens: Int?
        let modelContextWindow: Int?
        if provider.providerID == .grokBuild {
            let meta = response["_meta"] as? [String: Any]
            // Grok's totalTokens tracks current conversation state, including a reseed
            // after compaction. inputTokens can still describe the pre-compaction call.
            // Only older responses without totalTokens may use last-call input instead;
            // zero/invalid current-state claims must not resurrect that stale prompt.
            let contextCount = meta?["totalTokens"] ?? meta?["inputTokens"]
            if let number = contextCount as? NSNumber,
               CFGetTypeID(number) != CFBooleanGetTypeID(),
               let count = number as? Int, count > 0
            {
                contextUsedTokens = count
            } else {
                contextUsedTokens = nil
            }
            // Grok reports an API routing slug here, which may differ from the catalog
            // key (including per-effort routing). Prefer a direct match, then THIS
            // session's confirmed catalog selection, never a global/default guess.
            let modelOption = discoveredSessionModels?.option(matching: meta?["modelId"] as? String)
                ?? discoveredSessionModels?.option(matching: discoveredSessionModels?.currentModelRaw)
            // Zero explicitly withdraws an unresolved capacity. Nil would make no new
            // window claim and let the estimator retain a different model's old bound.
            modelContextWindow = modelOption?.contextWindowTokens ?? 0
        } else {
            modelContextWindow = nil
            // A partial or overflowing breakdown cannot establish a new context estimate.
            let (read, readOverflow) = (inputTokens ?? 0).addingReportingOverflow(cachedReadTokens ?? 0)
            let (total, writeOverflow) = read.addingReportingOverflow(cachedWriteTokens ?? 0)
            let malformed = (usage?["inputTokens"] != nil && inputTokens == nil)
                || (usage?["cachedReadTokens"] != nil && cachedReadTokens == nil)
                || (usage?["cachedWriteTokens"] != nil && cachedWriteTokens == nil)
            let hasBreakdown = inputTokens != nil || cachedReadTokens != nil || cachedWriteTokens != nil
            contextUsedTokens = hasBreakdown && !malformed && !readOverflow && !writeOverflow ? total : nil
        }
        let providerSessionID = providerSessionIdentity.loadSessionID ?? sessionID
        return AIStreamResult(
            type: "message_stop",
            text: nil,
            promptTokens: inputTokens,
            completionTokens: outputTokens,
            providerSessionID: providerSessionID,
            stopReason: stopReason,
            modelContextWindow: modelContextWindow,
            contextUsedTokens: contextUsedTokens
        )
    }

    func normalizedACPModelString(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    func normalizedModelString(_ value: String?) -> String? {
        let trimmed = value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let trimmed, !trimmed.isEmpty, trimmed != "default" else {
            return nil
        }
        return trimmed
    }

    func effectiveModelString() -> String? {
        normalizedModelString(discoveredSessionModels?.preferredModelRaw ?? runRequest.modelString)
    }

    func normalizedWorkspacePath(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    func parseJSONRPCID(_ rawValue: Any?) -> JSONRPCID? {
        switch rawValue {
        case let value as String:
            return .string(value)
        case let value as Int:
            return .int(value)
        case let value as NSNumber:
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                return nil
            }
            let doubleValue = value.doubleValue
            if floor(doubleValue) == doubleValue {
                return .int(value.intValue)
            }
            return .double(doubleValue)
        case let value as Double:
            return .double(value)
        default:
            return nil
        }
    }

    func candidateStorageKeys(for id: JSONRPCID) -> [String] {
        var keys = [id.storageKey]
        switch id {
        case let .string(value):
            if let intValue = Int(value) {
                keys.append(JSONRPCID.int(intValue).storageKey)
                keys.append(JSONRPCID.double(Double(intValue)).storageKey)
            }
            if let doubleValue = Double(value) {
                keys.append(JSONRPCID.double(doubleValue).storageKey)
                if floor(doubleValue) == doubleValue {
                    keys.append(JSONRPCID.int(Int(doubleValue)).storageKey)
                }
            }
        case let .int(value):
            keys.append(JSONRPCID.string(String(value)).storageKey)
            keys.append(JSONRPCID.double(Double(value)).storageKey)
        case let .double(value):
            keys.append(JSONRPCID.string(String(value)).storageKey)
            if floor(value) == value {
                keys.append(JSONRPCID.int(Int(value)).storageKey)
                keys.append(JSONRPCID.string(String(Int(value))).storageKey)
            }
        }
        var seen = Set<String>()
        return keys.filter { seen.insert($0).inserted }
    }

    static func authMethodIDs(from authMethods: [[String: Any]]) -> [String] {
        authMethods.compactMap { dictionary -> String? in
            let rawID = (dictionary["id"] as? String) ?? (dictionary["methodId"] as? String)
            let authMethodID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines)
            return authMethodID?.isEmpty == false ? authMethodID : nil
        }
    }

    func cleanupLaunchArtifacts() async {
        await provider.cleanupLaunchArtifacts(for: launchConfiguration)
    }

    func approvalKind(for toolKind: String?) -> AgentApprovalKind {
        switch toolKind {
        case "edit", "delete", "move":
            .fileChange
        default:
            .commandExecution
        }
    }

    static let invisibleOptionLabelScalars = CharacterSet.whitespacesAndNewlines
        .union(.controlCharacters)

    /// The line shown for one advertised option: the agent's wording when it gives any,
    /// otherwise its identifier. Both are agent-authored, so both go through the same
    /// sanitiser -- routing only the name through it left the identifier able to
    /// reintroduce the newline this is meant to prevent.
    static func optionLabel(name: String?, optionID: String) -> String {
        displayableOptionLabel(name ?? "")
            ?? displayableOptionLabel(optionID)
            ?? ""
    }

    /// Collapse an agent-authored option string onto one display line, or `nil` when it
    /// carries nothing visible.
    ///
    /// Both the name and the option ID come from the agent, and the caller joins labels
    /// with a newline, so a value containing one would present a single option as two.
    /// Emptiness is tested by looking for a visible scalar rather than by trimming the
    /// invisible ones away: a trailing format character can be load-bearing, and trimming
    /// them truncates emoji tag sequences such as the subdivision flags.
    static func displayableOptionLabel(_ raw: String) -> String? {
        let collapsed = raw
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.unicodeScalars.contains(where: { !invisibleOptionLabelScalars.contains($0) })
        else { return nil }
        return collapsed
    }

    func approvalDetails(
        toolTitle: String?,
        toolKind: String?,
        rawInputJSON: String?,
        options: [PermissionOption]
    ) -> [AgentApprovalDetail] {
        var details: [AgentApprovalDetail] = []
        if let toolTitle, !toolTitle.isEmpty {
            details.append(AgentApprovalDetail(label: "Tool", value: toolTitle))
        }
        if let toolKind, !toolKind.isEmpty {
            details.append(AgentApprovalDetail(label: "Kind", value: toolKind))
        }
        if let rawInputJSON, !rawInputJSON.isEmpty {
            details.append(AgentApprovalDetail(label: "Input", value: rawInputJSON, isCode: true))
        }
        // Grok's raw option list does not match the scoped approval actions RPCE offers.
        guard provider.providerID != .grokBuild else { return details }
        let optionLabels = options.map {
            Self.optionLabel(name: $0.name, optionID: $0.optionID)
        }
        if !optionLabels.isEmpty {
            details.append(
                AgentApprovalDetail(
                    label: "Options",
                    value: optionLabels.joined(separator: "\n"),
                    isCode: false
                )
            )
        }
        return details
    }

    func optionID(for options: [PermissionOption], preferredKinds: [String]) -> String {
        for kind in preferredKinds {
            guard let normalizedKind = normalizedPermissionOptionValue(kind) else { continue }
            if let option = options.first(where: { normalizedPermissionOptionValue($0.kind) == normalizedKind }) {
                return option.optionID
            }
        }
        return options.first?.optionID ?? ""
    }

    func optionID(for options: [PermissionOption], preferences: [PermissionOptionPreference]) -> String? {
        for preference in preferences {
            switch preference {
            case let .optionID(preferredOptionID):
                guard let normalizedOptionID = normalizedPermissionOptionValue(preferredOptionID) else { continue }
                if let option = options.first(where: { normalizedPermissionOptionValue($0.optionID) == normalizedOptionID }) {
                    return option.optionID
                }
            case let .kind(preferredKind):
                guard let normalizedKind = normalizedPermissionOptionValue(preferredKind) else { continue }
                if let option = options.first(where: { normalizedPermissionOptionValue($0.kind) == normalizedKind }) {
                    return option.optionID
                }
            }
        }
        return nil
    }

    func normalizedPermissionOptionValue(_ value: String?) -> String? {
        let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let normalized, !normalized.isEmpty else { return nil }
        return normalized
    }

    func sendPermissionSelectionResponse(id: JSONRPCID, optionID: String) throws {
        try sendJSONLine([
            "jsonrpc": "2.0",
            "id": id.jsonValue,
            "result": [
                "outcome": [
                    "outcome": "selected",
                    "optionId": optionID
                ]
            ]
        ])
    }

    /// The option an `.accept`-family decision submits, or nil when the agent offered no
    /// selectable allow option. The denylist-filtered fallback must stay allow-kind:
    /// without it, a Devin prompt whose only allow-typed entry is a denylisted
    /// `switch_*`/`plan_*` would collapse to submitting its `reject_once` (or an empty ID)
    /// for an accept decision — answering the opposite of what was decided.
    func preferredAllowOptionID(for options: [PermissionOption], sessionScoped: Bool) -> String? {
        if provider.providerID == .antigravity { return oneTimeAllowOptionID(for: options) }
        let filteredOptions = safePermissionOptionsForAutoSelection(options)
        // Devin is exact-ID only: broadening options (mode switches, persistent/global or
        // server-wide grants) are unreachable here, which is why the denylist needs no
        // `switch_*`/`plan_*`/`_always` pattern rules. Routing Devin through the
        // kind-preference fallback below would silently loosen this — don't.
        if provider.providerID == .devin {
            if sessionScoped, let option = filteredOptions.first(where: { $0.optionID == "allow_session" }) {
                return option.optionID
            }
            return filteredOptions.first(where: { $0.optionID == "allow_once" })?.optionID
        }
        if provider.providerID == .grokBuild {
            // Grok's only genuine session grant is the exact edit option. All other
            // approvals must be genuinely one-time, including ID and kind fallbacks.
            let scopedOptions = filteredOptions.filter { option in
                (
                    sessionScoped
                        && normalizedPermissionOptionValue(option.optionID) == "allow-edits-session"
                        && normalizedPermissionOptionValue(option.kind) == "allow_always"
                )
                    || host.permissionOneTimeAllow(
                        options: [(optionID: option.optionID, kind: option.kind)], providerID: .grokBuild
                    ) != nil
            }
            return optionID(for: scopedOptions, preferences: grokBuildAllowOptionPreferences(sessionScoped: sessionScoped))
        }
        // Generic provider IDs cannot turn an explicitly persistent kind into one-time consent.
        let scopedOptions = sessionScoped ? filteredOptions : filteredOptions.filter {
            normalizedPermissionOptionValue($0.kind) != "allow_always"
        }
        if let preferred = optionID(for: scopedOptions, preferences: genericAllowOptionPreferences(sessionScoped: sessionScoped)) {
            return preferred
        }
        return optionID(
            for: scopedOptions,
            preferences: sessionScoped ? [.kind("allow_always"), .kind("allow_once")] : [.kind("allow_once")]
        )
    }

    func grokBuildAllowOptionPreferences(sessionScoped: Bool) -> [PermissionOptionPreference] {
        let oneTime: [PermissionOptionPreference] = [
            .optionID("allow-once"),
            .optionID("once"),
            .optionID("allow_once"),
            .kind("allow_once")
        ]
        return sessionScoped ? [.optionID("allow-edits-session")] + oneTime : oneTime
    }

    func preferredRejectOptionID(for options: [PermissionOption]) -> String? {
        if provider.providerID == .antigravity {
            return host.permissionOneTimeReject(options: options.map { (optionID: $0.optionID, kind: $0.kind) })
        }
        return optionID(for: options, preferences: [
            .optionID("reject-once"),
            .optionID("reject_once"),
            .optionID("reject"),
            .kind("reject_once"),
            .kind("reject"),
            .optionID("reject_always"),
            .optionID("reject-always"),
            .kind("reject_always"),
            .optionID("deny_once"),
            .optionID("deny-once"),
            .optionID("deny"),
            .kind("deny_once"),
            .kind("deny"),
            .optionID("cancel"),
            .kind("cancel")
        ])
    }

    func oneTimeAllowOptionID(for options: [PermissionOption]) -> String? {
        host.permissionOneTimeAllow(
            options: options.map { (optionID: $0.optionID, kind: $0.kind) }, providerID: provider.providerID
        )
    }

    func fullAccessAutoApprovalOptionID(for options: [PermissionOption]) -> String? {
        guard autoApproveAllToolPermissions else { return nil }
        switch provider.providerID {
        case .cursor:
            // Full access auto-approves each request once; it must not persist a grant.
            return oneTimeAllowOptionID(for: options)
        case .antigravity:
            // Revocation reaches the committed permission before the actor processes its mode update.
            guard let optionID = oneTimeAllowOptionID(for: options), antigravityFullAccessIsCurrent else { return nil }
            return optionID
        case .openCode, .grokBuild, .devin:
            // Grok full access is provider-native (`grok agent --always-approve stdio`) and
            // Devin's is a launch-time `--permission-mode`; the controller never
            // auto-selects permission options for either.
            return nil
        }
    }

    func genericAllowOptionPreferences(sessionScoped: Bool) -> [PermissionOptionPreference] {
        if sessionScoped {
            return [
                .optionID("always"),
                .optionID("allow_always"),
                .kind("allow_always"),
                .optionID("once"),
                .optionID("allow_once"),
                .kind("allow_once")
            ]
        }
        return [
            .optionID("once"),
            .optionID("allow_once"),
            .kind("allow_once")
        ]
    }

    /// Options that must never be picked by an automatic or fallback selection path.
    /// Grok's `enable-always-approve` is typed AllowOnce for backward compatibility, so a
    /// bare kind match would select it — it is excluded by explicit ID before any matching.
    func safePermissionOptionsForAutoSelection(_ options: [PermissionOption]) -> [PermissionOption] {
        options.filter { option in
            host.permissionIsAutoSelectable(optionID: option.optionID, providerID: provider.providerID)
        }
    }

    func serializeJSON(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let string = value as? String {
            return string
        }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted]),
              let string = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return string
    }

    func terminalState(for stopReason: String?) -> AgentSessionRunState {
        switch stopReason?.lowercased() {
        case "end_turn", "max_tokens", "max_turn_requests":
            .completed
        case "cancelled":
            .cancelled
        case "refusal":
            .failed
        default:
            .completed
        }
    }

    func displayText(for error: Error) -> String {
        if let providerError = error as? AIProviderError {
            switch providerError {
            case .missingOllamaURL:
                return "Missing Ollama URL."
            case .missingAzureConfiguration:
                return "Missing Azure OpenAI configuration."
            case .missingAPIKey:
                return "Missing API key."
            case .missingURL:
                return "Missing provider URL."
            case .providerNotConfigured:
                return "Provider is not configured."
            case .invalidModel:
                return "Invalid model."
            case .invalidSystemPrompt:
                return "Invalid system prompt."
            case .messageCreationFailed:
                return "Failed to create provider message."
            case let .invalidResponse(detail), let .invalidConfiguration(detail):
                return detail
            case let .apiError(source), let .unknown(source):
                return source.map(displayText) ?? String(describing: providerError)
            }
        }
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty
        {
            return description
        }
        let nsError = error as NSError
        if nsError.domain != NSCocoaErrorDomain || nsError.code != 0 {
            let description = nsError.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !description.isEmpty, description != "The operation couldn’t be completed." {
                return description
            }
        }
        return String(describing: error)
    }

    func terminalErrorText(for stopReason: String?) -> String? {
        switch stopReason?.lowercased() {
        case "refusal":
            "\(host.displayName(for: runRequest.agentKind)) ACP refused to continue this turn."
        default:
            nil
        }
    }

    func emit(_ event: NormalizedAgentRuntimeEvent) {
        _ = eventsContinuation?.yield(event)
    }

    func emitTerminal(
        state: AgentSessionRunState,
        errorText: String?,
        promptTurnID: UUID? = nil
    ) {
        if let promptTurnID,
           var held = heldSteeringReplacement,
           held.token.predecessorPromptTurnID == promptTurnID,
           state != .failed
        {
            held.heldTerminal = (state, errorText)
            heldSteeringReplacement = held
            recentDevinToolCalls.removeAll()
            recentDevinToolCallIDs.removeAll()
            return
        }
        heldSteeringReplacement = nil
        guard !didEmitTerminal else { return }
        didEmitTerminal = true
        recentDevinToolCalls.removeAll()
        recentDevinToolCallIDs.removeAll()
        emit(.terminal(state: state, errorText: errorText))
    }

    func finishEventsIfNeeded() {
        guard !eventStreamFinished else { return }
        eventStreamFinished = true
        eventsContinuation?.finish()
        eventsContinuation = nil
    }

    func resetEventsStreamForNextTurn() {
        eventsContinuation?.finish()
        eventsContinuation = nil
        let stream = Self.makeEventsStream()
        eventsStream = stream.stream
        eventsContinuation = stream.continuation
    }

    static func makeEventsStream() -> (
        stream: AsyncStream<NormalizedAgentRuntimeEvent>,
        continuation: AsyncStream<NormalizedAgentRuntimeEvent>.Continuation
    ) {
        var capturedContinuation: AsyncStream<NormalizedAgentRuntimeEvent>.Continuation?
        let stream = AsyncStream<NormalizedAgentRuntimeEvent> { continuation in
            capturedContinuation = continuation
        }
        guard let capturedContinuation else {
            fatalError("ACPAgentSessionController failed to create event stream continuation")
        }
        return (stream, capturedContinuation)
    }

    func log(_ message: String) {
        diagnose(.info(message))
        guard launchConfiguration.enableDebugLogging else { return }
        print("\(logPrefix) \(message)")
    }

    #if DEBUG
        static func resolveRawACPCaptureURL(for providerID: ACPProviderID) -> URL? {
            let env = ProcessInfo.processInfo.environment
            let providerSpecificKey: String? = switch providerID {
            case .cursor:
                "RP_CURSOR_RAW_CAPTURE_PATH"
            case .openCode:
                "RP_OPENCODE_ACP_RAW_CAPTURE_PATH"
            case .grokBuild:
                "RP_GROK_BUILD_ACP_RAW_CAPTURE_PATH"
            case .antigravity:
                "RP_ANTIGRAVITY_ACP_RAW_CAPTURE_PATH"
            case .devin:
                "RP_DEVIN_ACP_RAW_CAPTURE_PATH"
            }
            let customPath = providerSpecificKey.flatMap { key in
                env[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            } ?? env["RP_ACP_RAW_CAPTURE_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let customPath, !customPath.isEmpty else { return nil }
            return URL(fileURLWithPath: customPath)
        }
    #endif

    func resetActivePromptTrace() {
        #if DEBUG
            activePromptSessionUpdateCounts = [:]
            activePromptNormalizedStreamCount = 0
        #endif
        activePromptOpenCodeStderrError = nil
        activePromptNormalizedContentCount = 0
        activePromptNormalizedReasoningCount = 0
    }

    #if DEBUG
        static func captureLaunchConfigurationIfEnabled(
            rawACPCaptureURL: URL?,
            providerID: ACPProviderID,
            launchConfiguration: ACPLaunchConfiguration
        ) {
            guard let rawACPCaptureURL else { return }
            writeRawACPEvent(
                to: rawACPCaptureURL,
                kind: "launch.configuration",
                payload: launchConfigurationTracePayload(launchConfiguration),
                providerID: providerID,
                controllerState: State.idle.rawValue,
                hasActivePromptTurn: false,
                suppressSessionLoadReplayUpdates: false,
                sessionID: nil
            )
        }

        package static func debugLaunchConfigurationTracePayloadForTesting(
            _ launchConfiguration: ACPLaunchConfiguration
        ) -> [String: Any] {
            launchConfigurationTracePayload(launchConfiguration)
        }

        package static func debugSanitizedRawCapturePayloadForTesting(_ payload: [String: Any]) -> [String: Any] {
            sanitizeRawCaptureDictionary(payload)
        }

        package static func debugWriteRawACPEventForTesting(to url: URL, payload: [String: Any]) {
            writeRawACPEvent(
                to: url,
                kind: "test",
                payload: payload,
                providerID: .cursor,
                controllerState: State.idle.rawValue,
                hasActivePromptTurn: false,
                suppressSessionLoadReplayUpdates: false,
                sessionID: nil
            )
        }

        static func launchConfigurationTracePayload(_ launchConfiguration: ACPLaunchConfiguration) -> [String: Any] {
            var payload: [String: Any] = [
                "command": launchConfiguration.command,
                "arguments": redactedLaunchArguments(launchConfiguration.arguments),
                "workingDirectory": launchConfiguration.workingDirectory ?? "",
                "additionalPathHints": launchConfiguration.additionalPathHints,
                "enableDebugLogging": launchConfiguration.enableDebugLogging,
                "environmentKeys": Array(launchConfiguration.environment.keys).sorted()
            ]
            if let configContent = launchConfiguration.environment["OPENCODE_CONFIG_CONTENT"] {
                payload["opencodeConfigContentLength"] = configContent.count
                if let data = configContent.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    payload["opencodeConfigKeys"] = Array(parsed.keys).sorted()
                    if let servers = parsed["mcp"] as? [String: Any] {
                        payload["opencodeMCPServerNames"] = Array(servers.keys).sorted()
                    }
                } else {
                    payload["opencodeConfigContentParseError"] = true
                }
            }
            return payload
        }
    #endif

    func openCodeEmptyPromptDiagnosticMessage(from response: [String: Any], stopReason: String?) -> String? {
        guard provider.providerID == .openCode,
              isSuccessfulEmptyPromptStopReason(stopReason),
              activePromptNormalizedContentCount == 0,
              activePromptNormalizedReasoningCount == 0,
              openCodePromptUsageIndicatesNoModelTokens(response)
        else {
            return nil
        }

        let usage = response["usage"] as? [String: Any]
        let inputTokens = ACPRuntimeEventParsing.tokenCount(usage?["inputTokens"]) ?? 0
        let outputTokens = ACPRuntimeEventParsing.tokenCount(usage?["outputTokens"]) ?? 0
        let totalTokens = ACPRuntimeEventParsing.tokenCount(usage?["totalTokens"]) ?? 0
        let stopDescription = stopReason?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? stopReason! : "unknown"
        let stderrDescription = activePromptOpenCodeStderrError.map {
            " OpenCode stderr reported: \($0)."
        } ?? ""
        #if DEBUG
            let updateCounts = activePromptSessionUpdateCounts
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: ", ")
            let updateDescription = updateCounts.isEmpty ? "none" : updateCounts
            return "OpenCode ACP completed with stopReason=\(stopDescription) but emitted no assistant content or reasoning chunks. Prompt usage was input=\(inputTokens), output=\(outputTokens), total=\(totalTokens); raw session updates during the prompt: \(updateDescription).\(stderrDescription) RepoPrompt did not receive model text to render."
        #else
            return "OpenCode ACP completed with stopReason=\(stopDescription) but emitted no assistant content or reasoning chunks. Prompt usage was input=\(inputTokens), output=\(outputTokens), total=\(totalTokens).\(stderrDescription) RepoPrompt did not receive model text to render."
        #endif
    }

    func isSuccessfulEmptyPromptStopReason(_ stopReason: String?) -> Bool {
        guard let normalized = stopReason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty
        else {
            return true
        }
        return ["end_turn", "stop", "completed", "complete"].contains(normalized)
    }

    func openCodePromptUsageIndicatesNoModelTokens(_ response: [String: Any]) -> Bool {
        guard let usage = response["usage"] as? [String: Any] else { return false }
        let inputTokens = ACPRuntimeEventParsing.tokenCount(usage["inputTokens"])
        let outputTokens = ACPRuntimeEventParsing.tokenCount(usage["outputTokens"])
        let totalTokens = ACPRuntimeEventParsing.tokenCount(usage["totalTokens"])
        if let totalTokens {
            return totalTokens == 0
        }
        if inputTokens != nil || outputTokens != nil {
            return (inputTokens ?? 0) == 0 && (outputTokens ?? 0) == 0
        }
        return false
    }

    func recordActivePromptTraceUpdate(
        sourceUpdate: [String: Any],
        normalizedEvents: [NormalizedAgentRuntimeEvent]
    ) {
        guard activePromptTurnID != nil else { return }
        #if DEBUG
            let sourceSessionUpdate = (sourceUpdate["sessionUpdate"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = sourceSessionUpdate?.isEmpty == false ? sourceSessionUpdate! : "<missing>"
            activePromptSessionUpdateCounts[key, default: 0] += 1
        #endif
        for event in normalizedEvents {
            guard case let .stream(result) = event else { continue }
            #if DEBUG
                activePromptNormalizedStreamCount += 1
            #endif
            switch result.type {
            case "content":
                activePromptNormalizedContentCount += 1
            case "reasoning":
                activePromptNormalizedReasoningCount += 1
            default:
                break
            }
        }
    }

    func recordActivePromptStderrLine(_ line: String) {
        guard activePromptTurnID != nil,
              provider.providerID == .openCode
        else {
            return
        }

        let lowercased = line.lowercased()
        guard lowercased.contains("level=error")
            || lowercased.contains("stream error")
            || lowercased.contains("ai_apicallerror")
        else {
            return
        }

        activePromptOpenCodeStderrError = Self.truncatedDiagnosticPreview(
            Self.openCodeProviderErrorSummary(from: line),
            limit: 360
        )
    }

    static func openCodeProviderErrorSummary(from stderrLine: String) -> String {
        for key in ["error.error", "error"] {
            if let value = shellStyleKeyValue(key, in: stderrLine) {
                return cleanOpenCodeProviderError(value)
            }
        }
        return truncatedDiagnosticPreview(stderrLine, limit: 360)
    }

    static func cleanOpenCodeProviderError(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "AI_APICallError:",
            "APICallError:"
        ]
        for prefix in prefixes where trimmed.hasPrefix(prefix) {
            return trimmed.dropFirst(prefix.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    static func shellStyleKeyValue(_ key: String, in line: String) -> String? {
        guard let keyRange = line.range(of: "\(key)=") else { return nil }
        var index = keyRange.upperBound
        guard index < line.endIndex else { return nil }
        if line[index] == "\"" {
            line.formIndex(after: &index)
            var value = ""
            var escaped = false
            while index < line.endIndex {
                let character = line[index]
                line.formIndex(after: &index)
                if escaped {
                    value.append(character)
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    return value
                } else {
                    value.append(character)
                }
            }
            return value.isEmpty ? nil : value
        }

        let end = line[index...].firstIndex(where: { $0 == " " || $0 == "\t" }) ?? line.endIndex
        let value = line[index ..< end].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    #if DEBUG
        func promptTraceCountersPayload() -> [String: Any] {
            [
                "sessionUpdateCounts": activePromptSessionUpdateCounts,
                "normalizedStreamCount": activePromptNormalizedStreamCount,
                "normalizedContentCount": activePromptNormalizedContentCount,
                "normalizedReasoningCount": activePromptNormalizedReasoningCount
            ]
        }

        func promptTraceSummary(for promptBlocks: [[String: Any]]) -> [String: Any] {
            let blockSummaries = promptBlocks.enumerated().map { index, block in
                promptBlockTraceSummary(index: index, block: block)
            }
            let totalTextLength = promptBlocks.reduce(0) { total, block in
                total + ((block["text"] as? String)?.count ?? 0)
            }
            return [
                "blockCount": promptBlocks.count,
                "totalTextLength": totalTextLength,
                "blocks": blockSummaries
            ]
        }

        func promptBlockTraceSummary(index: Int, block: [String: Any]) -> [String: Any] {
            var summary: [String: Any] = [
                "index": index,
                "keys": Array(block.keys).sorted()
            ]
            if let type = block["type"] as? String {
                summary["type"] = type
            }
            if let text = block["text"] as? String {
                summary["textLength"] = text.count
                summary["textHeadPreview"] = Self.normalizedACPPreview(text)
                summary["textTailPreview"] = Self.normalizedACPTailPreview(text)
            }
            if let uri = block["uri"] as? String {
                summary["uri"] = uri
            }
            if let mimeType = block["mimeType"] as? String {
                summary["mimeType"] = mimeType
            }
            if let data = block["data"] as? String {
                summary["dataLength"] = data.count
            }
            return summary
        }

        func capturePromptTraceEvent(kind: String, payload: [String: Any]) {
            captureRawACPEvent(kind: kind, payload: payload)
        }

        var isRawACPCaptureEnabled: Bool {
            rawACPCaptureURL != nil
        }

        func captureNormalizedACPEvents(
            _ events: [NormalizedAgentRuntimeEvent],
            sessionID: String,
            sourceUpdate: [String: Any]
        ) {
            guard isRawACPCaptureEnabled else { return }
            var payload: [String: Any] = [
                "sessionId": sessionID,
                "normalizedEventCount": events.count,
                "events": events.map(normalizedACPEventSummary)
            ]
            if let sourceSessionUpdate = sourceUpdate["sessionUpdate"] as? String {
                payload["sourceSessionUpdate"] = sourceSessionUpdate
            }
            captureRawACPEvent(kind: "session.update.normalized", payload: payload)
        }

        func normalizedACPEventSummary(_ event: NormalizedAgentRuntimeEvent) -> [String: Any] {
            switch event {
            case let .stream(result):
                var summary: [String: Any] = [
                    "kind": "stream",
                    "type": result.type,
                    "textLength": result.text?.count ?? 0,
                    "reasoningLength": result.reasoning?.count ?? 0,
                    "hasToolArgsJSON": result.toolArgsJSON != nil,
                    "hasToolResultJSON": result.toolResultJSON != nil
                ]
                if let textPreview = Self.normalizedACPPreview(result.text) {
                    summary["textPreview"] = textPreview
                }
                if let reasoningPreview = Self.normalizedACPPreview(result.reasoning) {
                    summary["reasoningPreview"] = reasoningPreview
                }
                if let toolName = result.toolName {
                    summary["toolName"] = toolName
                }
                if let toolInvocationID = result.toolInvocationID {
                    summary["toolInvocationID"] = toolInvocationID.uuidString
                }
                if let toolArgsJSONLength = result.toolArgsJSON?.count {
                    summary["toolArgsJSONLength"] = toolArgsJSONLength
                }
                if let toolResultJSONLength = result.toolResultJSON?.count {
                    summary["toolResultJSONLength"] = toolResultJSONLength
                }
                if let toolIsError = result.toolIsError {
                    summary["toolIsError"] = toolIsError
                }
                if let providerSessionID = result.providerSessionID {
                    summary["providerSessionID"] = providerSessionID
                }
                if let stopReason = result.stopReason {
                    summary["stopReason"] = stopReason
                }
                if let contextUsedTokens = result.contextUsedTokens {
                    summary["contextUsedTokens"] = contextUsedTokens
                }
                if let modelContextWindow = result.modelContextWindow {
                    summary["modelContextWindow"] = modelContextWindow
                }
                if let promptTokens = result.promptTokens {
                    summary["promptTokens"] = promptTokens
                }
                if let completionTokens = result.completionTokens {
                    summary["completionTokens"] = completionTokens
                }
                if let cost = result.cost {
                    summary["cost"] = cost
                }
                if let contentMessageID = result.contentMessageID {
                    summary["contentMessageID"] = contentMessageID
                }
                return summary
            case let .approvalRequested(request):
                return [
                    "kind": "approvalRequested",
                    "requestID": request.requestID.displayValue,
                    "method": request.method,
                    "approvalKind": String(describing: request.kind)
                ]
            case let .approvalCancelled(requestID):
                return [
                    "kind": "approvalCancelled",
                    "requestID": requestID.displayValue
                ]
            case let .terminal(state, errorText):
                var summary: [String: Any] = [
                    "kind": "terminal",
                    "state": state.rawValue
                ]
                if let errorTextPreview = Self.normalizedACPPreview(errorText) {
                    summary["errorTextPreview"] = errorTextPreview
                }
                return summary
            }
        }

        static func normalizedACPPreview(_ text: String?, limit: Int = 200) -> String? {
            guard let text, !text.isEmpty else { return nil }
            if text.count <= limit {
                return text
            }
            return String(text.prefix(limit))
        }

        static func normalizedACPTailPreview(_ text: String?, limit: Int = 200) -> String? {
            guard let text, !text.isEmpty else { return nil }
            if text.count <= limit {
                return text
            }
            return String(text.suffix(limit))
        }

        func captureRawACPEvent(kind: String, payload: [String: Any]) {
            guard let url = rawACPCaptureURL else { return }
            Self.writeRawACPEvent(
                to: url,
                kind: kind,
                payload: payload,
                providerID: provider.providerID,
                controllerState: state.rawValue,
                hasActivePromptTurn: activePromptTurnID != nil,
                suppressSessionLoadReplayUpdates: suppressSessionLoadReplayUpdates,
                sessionID: sessionID
            )
        }

        static let rawACPCaptureWriteLock = NSLock()

        static func writeRawACPEvent(
            to url: URL,
            kind: String,
            payload: [String: Any],
            providerID: ACPProviderID,
            controllerState: String,
            hasActivePromptTurn: Bool,
            suppressSessionLoadReplayUpdates: Bool,
            sessionID: String?
        ) {
            var record: [String: Any] = [
                "capturedAt": ISO8601DateFormatter().string(from: Date()),
                "kind": kind,
                "payload": sanitizeRawCaptureDictionary(payload),
                "providerID": providerID.rawValue,
                "controllerState": controllerState,
                "hasActivePromptTurn": hasActivePromptTurn,
                "suppressSessionLoadReplayUpdates": suppressSessionLoadReplayUpdates
            ]
            if let sessionID, !sessionID.isEmpty {
                record["controllerSessionID"] = sessionID
            }
            guard JSONSerialization.isValidJSONObject(record),
                  var data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            else {
                return
            }
            data.append(0x0A)

            let parent = url.deletingLastPathComponent()
            _ = try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: nil)

            rawACPCaptureWriteLock.lock()
            defer { rawACPCaptureWriteLock.unlock() }
            let descriptor = Darwin.open(
                url.path,
                O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW,
                mode_t(0o600)
            )
            guard descriptor >= 0 else { return }
            defer { _ = Darwin.close(descriptor) }
            guard fchmod(descriptor, mode_t(0o600)) == 0 else { return }
            try? FDWriteSupport.writeAll(data, to: descriptor)
        }

        static func sanitizeRawCaptureDictionary(_ dictionary: [String: Any]) -> [String: Any] {
            Dictionary(uniqueKeysWithValues: dictionary.map { key, value in
                (key, sanitizeRawCaptureValue(value, key: key))
            })
        }

        static func sanitizeRawCaptureValue(_ value: Any, key: String?) -> Any {
            if let key, isSensitiveRawCaptureKey(key) {
                return "<redacted>"
            }
            if let dictionary = value as? [String: Any] {
                return sanitizeRawCaptureDictionary(dictionary)
            }
            if let array = value as? [Any] {
                return array.map { sanitizeRawCaptureValue($0, key: nil) }
            }
            if let string = value as? String, looksSensitiveRawCaptureString(string) {
                return "<redacted>"
            }
            return value
        }

        static func isSensitiveRawCaptureKey(_ key: String) -> Bool {
            let normalized = key.lowercased().filter(\.isLetter)
            return [
                "argument", "authorization", "command", "content", "cookie", "credential",
                "cwd", "data", "diagnostic", "environment", "error", "key", "output",
                "password", "path", "prompt", "rawinput", "reasoning", "response", "result",
                "secret", "text", "token", "uri", "value", "workingdirectory"
            ].contains { normalized.contains($0) }
        }

        static func looksSensitiveRawCaptureString(_ value: String) -> Bool {
            let normalized = value.lowercased()
            return normalized.contains("bearer ")
                || normalized.contains("api_key=")
                || normalized.contains("apikey=")
                || normalized.contains("access_token=")
                || normalized.contains("password=")
                || normalized.contains("secret=")
        }
    #endif

    func diagnose(_ event: DiagnosticEvent) {
        diagnosticSink?(event)
    }

    #if DEBUG
        /// Test seam for the composed option line, covering the name-then-identifier
        /// fallback rather than the sanitiser alone.
        package static func test_optionLabel(name: String?, optionID: String) -> String {
            optionLabel(name: name, optionID: optionID)
        }

        /// Test seam for approval-card option labelling: collapses an agent-authored
        /// option string onto one line, or returns nil when nothing visible remains.
        package static func test_displayableOptionLabel(_ raw: String) -> String? {
            displayableOptionLabel(raw)
        }
    #endif
}
