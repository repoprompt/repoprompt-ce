import Darwin
import Foundation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPCore
import RepoPromptProcess

extension ACPAgentSessionController {
    // MARK: - Helpers

    /// A later parameter or mode mutation can invalidate an earlier successful
    /// selection. Admit the complete effective request using only live session
    /// authority, immediately before dispatching the prompt.
    func validatePromptModelParameterSelections(_ request: ACPRunRequest) throws {
        guard provider.supportsParameterizedModelPicker,
              !request.modelParameterSelections.isEmpty
        else { return }
        guard sessionModelSnapshotHasLiveAuthority,
              let models = discoveredSessionModels,
              let currentModel = models.currentModelRaw,
              let parameterSet = models.modelParameterSets.first(where: {
                  host.canonicalParameterModelRaw(
                      $0.baseModelRaw,
                      providerID: provider.providerID
                  ) == host.canonicalParameterModelRaw(
                      currentModel,
                      providerID: provider.providerID
                  )
              })
        else {
            throw ControllerError.requestFailed("Model parameters are unavailable before prompt submission.")
        }
        if let requestedModel = normalizedModelString(request.modelString),
           host.canonicalParameterModelRaw(
               requestedModel,
               providerID: provider.providerID
           ) != host.canonicalParameterModelRaw(
               currentModel,
               providerID: provider.providerID
           )
        {
            throw ControllerError.requestFailed("Model changed before prompt submission. Retry the requested configuration.")
        }
        for selection in host.normalizedModelParameterSelections(request.modelParameterSelections) {
            guard host.parameterIdentityMatches(
                selection,
                providerID: provider.providerID,
                baseModelRaw: currentModel,
                kind: selection.kind
            ),
                let definition = parameterSet.definition(kind: selection.kind),
                let choice = definition.choice(matching: selection.valueRaw),
                definition.currentValueRaw == choice.rawValue
            else {
                throw ControllerError.requestFailed(
                    "\(selection.kind.rawValue.capitalized) selection is no longer current before prompt submission. Retry the requested configuration."
                )
            }
        }
    }

    func effectivePromptRunRequest(override: ACPRunRequest?) -> ACPRunRequest {
        let request = override ?? runRequest
        let resume = request.resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let resume,
              !resume.isEmpty,
              resume == fallbackResumeSessionIDForPromptClearing
        else {
            return request
        }
        return ACPRunRequest(
            agentKind: request.agentKind,
            modelString: request.modelString,
            workspacePath: request.workspacePath,
            resumeSessionID: nil,
            attachments: request.attachments,
            taskLabelKind: request.taskLabelKind,
            sessionModeID: request.sessionModeID,
            autoApproveAllToolPermissions: request.autoApproveAllToolPermissions,
            launchPermissionMode: request.launchPermissionMode,
            modelParameterSelections: request.modelParameterSelections
        )
    }

    func shouldFallbackToNewSessionAfterLoadFailure(_ error: Error, existingSessionID _: String) -> Bool {
        guard case let ControllerError.requestFailed(message, code) = error else { return false }
        let lowercased = message.lowercased()
        let looksLikeMissingSession = lowercased.contains("session")
            && lowercased.contains("not found")
        let looksLikeInvalidParams = code == -32602
            || lowercased.contains("invalid params")
        if looksLikeMissingSession, looksLikeInvalidParams {
            return true
        }

        return false
    }

    func logLaunchContract(command resolvedCommand: String, workingDirectory: String) {
        log("ACP launch command=\(resolvedCommand) args=\(safeLaunchArgumentsDescription()) cwd=\(workingDirectory)")
    }

    func recordRunLaunchContract(
        event: String,
        resolvedCommand: String,
        workingDirectory: String,
        pid: pid_t?,
        error: Error?
    ) async {
        #if DEBUG
            guard let runID = expectedMCPRunID else { return }
            var fields: [String: String] = [
                "provider_id": boundedRunDiagnosticField(provider.providerID.rawValue),
                "mcp_client_name": boundedRunDiagnosticField(mcpClientNameHint ?? "nil"),
                "configured_command": boundedRunDiagnosticField(displayRunDiagnosticPath(launchConfiguration.command)),
                "resolved_executable": boundedRunDiagnosticField(displayRunDiagnosticPath(resolvedCommand)),
                "canonical_executable": boundedRunDiagnosticField(displayRunDiagnosticPath(URL(fileURLWithPath: resolvedCommand).resolvingSymlinksInPath().standardizedFileURL.path)),
                "final_args": boundedRunDiagnosticField(safeLaunchArgumentsDescription()),
                "working_directory": boundedRunDiagnosticField(displayRunDiagnosticPath(workingDirectory)),
                "injected_mcp_command": boundedRunDiagnosticField(injectedMCPCommandDescription())
            ]
            if let pid {
                fields["acp_pid"] = String(pid)
            }
            if let error {
                fields["error_kind"] = host.diagnosticErrorKind(error)
                fields["error_type"] = boundedRunDiagnosticField(String(reflecting: type(of: error)))
                fields["error_code"] = String((error as NSError).code)
            }
            await host.recordRunRoutingEvent(
                runID: runID,
                event: event,
                fields: fields
            )
        #endif
    }

    func logSessionMCPInjection() {
        guard !sessionConfiguration.mcpServers.isEmpty else {
            log("ACP session mcpServers empty")
            return
        }
        for server in sessionConfiguration.mcpServers {
            log("ACP session mcpServer name=\(server.name) command=\(server.command) argsCount=\(server.args.count) envCount=\(server.env.count)")
        }
    }

    func safeLaunchArgumentsDescription() -> String {
        safeArgumentsDescription(launchConfiguration.arguments)
    }

    func safeArgumentsDescription(_ arguments: [String]) -> String {
        boundedRunDiagnosticField(Self.redactedLaunchArguments(arguments).joined(separator: " "))
    }

    static func redactedLaunchArguments(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var redactNext = false
        for argument in arguments {
            if redactNext {
                result.append("<redacted>")
                redactNext = false
                continue
            }
            let lowercased = argument.lowercased()
            if lowercased.contains("authorization:")
                || lowercased.contains("proxy-authorization:")
                || lowercased.hasPrefix("bearer ")
            {
                result.append("<redacted>")
                continue
            }
            if let equals = argument.firstIndex(of: "="), shouldRedactLaunchArgumentName(String(argument[..<equals])) {
                result.append("\(argument[..<equals])=<redacted>")
                continue
            }
            if argument.hasPrefix("-"), shouldRedactLaunchArgumentName(argument) {
                result.append(argument)
                redactNext = true
                continue
            }
            result.append(redactedLaunchJSONArgument(argument) ?? argument)
        }
        return result
    }

    static func redactedLaunchJSONArgument(_ argument: String) -> String? {
        let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else { return nil }
        guard let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data),
              let sanitizedData = try? JSONSerialization.data(
                  withJSONObject: sanitizedLaunchJSONValue(json),
                  options: [.sortedKeys]
              )
        else {
            return nil
        }
        return String(data: sanitizedData, encoding: .utf8)
    }

    static func sanitizedLaunchJSONValue(_ value: Any) -> Any {
        if let object = value as? [String: Any] {
            return object.reduce(into: [String: Any]()) { result, entry in
                result[entry.key] = shouldRedactLaunchJSONFieldName(entry.key)
                    ? "<redacted>"
                    : sanitizedLaunchJSONValue(entry.value)
            }
        }
        if let array = value as? [Any] {
            return array.map(sanitizedLaunchJSONValue)
        }
        return value
    }

    func injectedMCPCommandDescription() -> String {
        var commands = sessionConfiguration.mcpServers.map { server in
            let args = safeArgumentsDescription(server.args)
            return args.isEmpty ? "\(server.name):\(server.command)" : "\(server.name):\(server.command) \(args)"
        }
        if let configContent = launchConfiguration.environment["OPENCODE_CONFIG_CONTENT"],
           let data = configContent.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let servers = root["mcp"] as? [String: Any]
        {
            for key in servers.keys.sorted() where key.caseInsensitiveCompare(RepoPromptMCPServerConfiguration.defaultServerName) == .orderedSame {
                guard let server = servers[key] as? [String: Any],
                      server["enabled"] as? Bool != false,
                      let command = server["command"] as? [String],
                      let executable = command.first
                else { continue }
                let args = safeArgumentsDescription(Array(command.dropFirst()))
                commands.append(args.isEmpty ? "\(key):\(executable)" : "\(key):\(executable) \(args)")
            }
        }
        return boundedRunDiagnosticField(commands.isEmpty ? "none" : commands.joined(separator: " | "))
    }

    func boundedRunDiagnosticField(_ value: String) -> String {
        Self.truncatedDiagnosticPreview(value, limit: 480)
    }

    static func shouldRedactLaunchArgumentName(_ argument: String) -> Bool {
        let lowercased = argument.lowercased()
        return [
            "api-key", "api_key", "apikey", "auth", "bearer", "content", "cookie", "credential",
            "env", "header", "input", "instruction", "message", "password", "prompt", "query", "secret", "token"
        ].contains { lowercased.contains($0) }
            || lowercased == "--key"
            || lowercased.hasSuffix("-key")
            || lowercased.hasSuffix("_key")
    }

    static func shouldRedactLaunchJSONFieldName(_ fieldName: String) -> Bool {
        let lowercased = fieldName.lowercased()
        return lowercased.contains("token")
            || lowercased.contains("password")
            || lowercased.contains("secret")
            || lowercased.contains("credential")
            || lowercased.hasSuffix("key")
    }

    func displayRunDiagnosticPath(_ value: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        guard value == home || value.hasPrefix(home + "/") else { return value }
        return "~" + String(value.dropFirst(home.count))
    }

    func resolvedEnvironment() async -> [String: String] {
        let result = await ProcessEnvironmentBuilder.build(
            ProcessEnvironmentRequest(
                purpose: .acpAgent(providerID: provider.providerID.rawValue),
                overrides: launchConfiguration.environment,
                enableDebugLogging: launchConfiguration.enableDebugLogging
            )
        )
        let filtered = await host.filterEnvironment(
            result.environment,
            launchConfiguration: launchConfiguration,
            kind: runRequest.agentKind
        )
        return host.mergingCurrentCarrier(into: filtered)
    }

    func beginOpeningSessionConfiguration() {
        clearAdvertisedCommands()
        discoveredSessionModels = nil
        sessionModelConfigOptionID = nil
        antigravityAdvertisedModels = []
        sessionModelDirectSelectionSupported = false
        sessionModelSnapshotHasLiveAuthority = false
        sessionModelFailureReason = nil
        sessionModeSnapshot = nil
        sessionModeFailureReason = nil
        lastAppliedConfigurationSequence = 0
        bufferedConfigOptionUpdates.removeAll()
    }

    func applyOpenedSessionConfiguration(
        from response: [String: Any],
        sessionID: String,
        inboundSequence: UInt64
    ) {
        applyInitialSessionConfiguration(from: response, inboundSequence: inboundSequence)
        let updates = bufferedConfigOptionUpdates
            .filter { $0.sessionID == sessionID && $0.inboundSequence > inboundSequence }
            .sorted { $0.inboundSequence < $1.inboundSequence }
        bufferedConfigOptionUpdates.removeAll()
        for update in updates {
            applyConfigOptionUpdate(update.update, inboundSequence: update.inboundSequence)
        }
    }

    func applyInitialSessionConfiguration(from response: [String: Any], inboundSequence: UInt64) {
        switch parseModernModeSnapshot(from: response) {
        case let .valid(snapshot):
            sessionModeFailureReason = nil
            sessionModeSnapshot = snapshot
            if response["modes"] != nil {
                diagnose(.info("ACP session also advertised legacy modes; ignoring them because configOptions is the only supported mode authority."))
            }
        case .absent:
            sessionModeSnapshot = nil
            sessionModeFailureReason = nil
            if response["modes"] != nil {
                diagnose(.info("Ignoring legacy ACP modes metadata because mode selection requires a modern configOptions selector."))
            }
        case let .malformed(reason):
            sessionModeSnapshot = nil
            sessionModeFailureReason = reason
            diagnose(.info("ACP session advertised a malformed modern mode config option: \(reason)"))
        }
        applyDiscoveredSessionModels(from: response, inboundSequence: inboundSequence)
        lastAppliedConfigurationSequence = inboundSequence
    }

    func parseModernModeSnapshot(from response: [String: Any]) -> ParsedModernModeSnapshot {
        guard let rawConfigOptions = response["configOptions"] else { return .absent }
        guard let configOptions = rawConfigOptions as? [[String: Any]] else {
            return .malformed("configOptions is not an array")
        }
        return parseModernModeSnapshot(fromConfigOptions: configOptions)
    }

    func parseModernModeSnapshot(fromConfigOptions configOptions: [[String: Any]]) -> ParsedModernModeSnapshot {
        switch parseSelectConfigOption(category: "mode", from: configOptions) {
        case .absent:
            return .absent
        case let .malformed(reason):
            return .malformed(reason)
        case let .valid(option):
            let values = deduplicatedExactValues(option.choices.compactMap { normalizedConfigValue($0["value"] as? String) })
            guard !values.isEmpty else {
                return .malformed("mode selector '\(option.id)' has no usable values")
            }
            guard let currentValue = canonicalAdvertisedValue(option.currentValue, in: values) else {
                return .malformed("mode selector '\(option.id)' currentValue is not one of its advertised values")
            }
            return .valid(SessionModeSnapshot(
                configID: option.id,
                currentValue: currentValue,
                availableValues: values
            ))
        }
    }

    func parseSelectConfigOption(
        category: String,
        from configOptions: [[String: Any]]
    ) -> ParsedSelectConfigOptionResult {
        let normalizedCategory = category.lowercased()
        let recognizedSemanticIDs: Set = ["mode", "model"]
        let conflicting = configOptions.contains { option in
            guard let optionID = normalizedConfigValue(option["id"] as? String)?.lowercased(),
                  let optionCategory = normalizedConfigValue(option["category"] as? String)?.lowercased(),
                  recognizedSemanticIDs.contains(optionID),
                  recognizedSemanticIDs.contains(optionCategory),
                  optionID != optionCategory
            else {
                return false
            }
            return optionID == normalizedCategory || optionCategory == normalizedCategory
        }
        guard !conflicting else {
            return .malformed("\(category) config option has conflicting id/category semantics")
        }

        let candidates = configOptions.filter { option in
            let optionCategory = normalizedConfigValue(option["category"] as? String)?.lowercased()
            if optionCategory == normalizedCategory {
                return true
            }
            guard optionCategory == nil else { return false }
            return normalizedConfigValue(option["id"] as? String)?.lowercased() == normalizedCategory
        }
        guard !candidates.isEmpty else { return .absent }
        guard candidates.count == 1, let candidate = candidates.first else {
            return .malformed("multiple \(category) config options were advertised")
        }
        guard normalizedConfigValue(candidate["type"] as? String)?.lowercased() == "select" else {
            return .malformed("\(category) config option is not a select option")
        }
        guard let id = normalizedConfigValue(candidate["id"] as? String) else {
            return .malformed("\(category) config option is missing id")
        }
        guard let currentValue = normalizedConfigValue(candidate["currentValue"] as? String) else {
            return .malformed("\(category) config option '\(id)' is missing currentValue")
        }
        guard let choices = flattenedConfigOptionChoices(from: candidate["options"]), !choices.isEmpty else {
            return .malformed("\(category) config option '\(id)' has malformed or empty options")
        }
        return .valid(ParsedSelectConfigOption(id: id, currentValue: currentValue, choices: choices))
    }

    func flattenedConfigOptionChoices(from rawValue: Any?) -> [[String: Any]]? {
        guard let dictionaries = rawValue as? [[String: Any]] else { return nil }
        var choices: [[String: Any]] = []
        for dictionary in dictionaries {
            if normalizedConfigValue(dictionary["value"] as? String) != nil {
                choices.append(dictionary)
                continue
            }
            guard let nested = flattenedConfigOptionChoices(from: dictionary["options"]), !nested.isEmpty else {
                return nil
            }
            choices.append(contentsOf: nested)
        }
        return choices
    }

    func normalizedConfigValue(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    func deduplicatedExactValues(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    func canonicalAdvertisedValue(_ requestedValue: String, in availableValues: [String]) -> String? {
        if let exact = availableValues.first(where: { $0 == requestedValue }) {
            return exact
        }
        let matches = availableValues.filter { $0.caseInsensitiveCompare(requestedValue) == .orderedSame }
        return matches.count == 1 ? matches[0] : nil
    }

    func canonicalSessionModelValue(_ requestedValue: String) throws -> String {
        let availableValues = discoveredSessionModels?.options.map(\.rawValue) ?? []
        guard !availableValues.isEmpty else {
            throw ControllerError.protocolViolation("modern model selector has no advertised values")
        }
        if let exact = availableValues.first(where: { $0 == requestedValue }) {
            return exact
        }
        let matches = availableValues.filter { $0.caseInsensitiveCompare(requestedValue) == .orderedSame }
        if matches.count == 1, let canonical = matches.first {
            return canonical
        }
        if matches.count > 1 {
            throw ControllerError.requestFailed("ACP runtime advertises case-colliding models for '\(requestedValue)'. Use an exact value.")
        }
        throw ControllerError.requestFailed("ACP runtime does not advertise model '\(requestedValue)'.")
    }

    func canonicalSessionModeValue(
        _ requestedValue: String,
        in snapshot: SessionModeSnapshot
    ) throws -> String {
        if let exact = snapshot.availableValues.first(where: { $0 == requestedValue }) {
            return exact
        }
        let matches = snapshot.availableValues.filter { $0.caseInsensitiveCompare(requestedValue) == .orderedSame }
        if matches.count == 1, let canonical = matches.first {
            return canonical
        }
        if matches.count > 1 {
            throw ControllerError.requestFailed("ACP runtime advertises case-colliding session modes for '\(requestedValue)'. Use an exact value. Available modes: \(advertisedSessionModeDescription(snapshot)).")
        }
        throw ControllerError.requestFailed("ACP runtime does not advertise session mode '\(requestedValue)'. Available modes: \(advertisedSessionModeDescription(snapshot)).")
    }

    func advertisedSessionModeDescription(_ snapshot: SessionModeSnapshot) -> String {
        snapshot.availableValues.isEmpty ? "none" : snapshot.availableValues.joined(separator: ", ")
    }

    #if DEBUG
        package func debugSuspendNextConfigurationMutationPostcheck() {
            debugShouldSuspendNextConfigurationMutationPostcheck = true
        }

        package func debugIsConfigurationMutationPostcheckSuspended() -> Bool {
            debugConfigurationMutationPostcheckIsSuspended
        }

        package func debugResumeConfigurationMutationPostcheck() {
            debugShouldSuspendNextConfigurationMutationPostcheck = false
            debugConfigurationMutationPostcheckIsSuspended = false
            let waiters = debugConfigurationMutationPostcheckResumeWaiters
            debugConfigurationMutationPostcheckResumeWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        func debugSuspendConfigurationMutationPostcheckIfNeeded() async {
            guard debugShouldSuspendNextConfigurationMutationPostcheck else { return }
            debugShouldSuspendNextConfigurationMutationPostcheck = false
            debugConfigurationMutationPostcheckIsSuspended = true
            await withCheckedContinuation { continuation in
                debugConfigurationMutationPostcheckResumeWaiters.append(continuation)
            }
            debugConfigurationMutationPostcheckIsSuspended = false
        }
    #endif

    func applyVerifiedConfigOptionsMutationResponse(
        _ response: RequestResponse,
        requiredModeValue: String?,
        requiredModelValue: String?,
        requiredParameter: (configID: String, valueRaw: String)? = nil
    ) async throws {
        guard let configOptions = response.result["configOptions"] as? [[String: Any]] else {
            throw ControllerError.protocolViolation("session/set_config_option response missing complete configOptions snapshot")
        }
        let parsedMode = parseModernModeSnapshot(fromConfigOptions: configOptions)
        if requiredModeValue != nil || sessionModeSnapshot != nil {
            guard case let .valid(modeSnapshot) = parsedMode else {
                throw ControllerError.protocolViolation("session/set_config_option response missing a valid modern mode selector")
            }
            if let requiredModeValue, modeSnapshot.currentValue != requiredModeValue {
                throw ControllerError.protocolViolation("session/set_config_option response did not confirm requested mode '\(requiredModeValue)'")
            }
        } else if case let .malformed(reason) = parsedMode {
            throw ControllerError.protocolViolation("session/set_config_option response contained malformed mode metadata: \(reason)")
        }

        let parsedModel = parseModernModelSnapshot(fromConfigOptions: configOptions)
        switch parsedModel {
        case let .valid(_, models):
            if let requiredModelValue, models.currentModelRaw != requiredModelValue {
                throw ControllerError.protocolViolation("session/set_config_option response did not confirm requested model '\(requiredModelValue)'")
            }
            if let requiredParameter {
                let definitions = models.modelParameterSets.flatMap(\.parameters)
                guard let definition = definitions.first(where: { $0.configID == requiredParameter.configID }),
                      definition.currentValueRaw == requiredParameter.valueRaw
                else {
                    throw ControllerError.protocolViolation(
                        "session/set_config_option response did not confirm parameter '\(requiredParameter.configID)' value '\(requiredParameter.valueRaw)'"
                    )
                }
            }
        case .absent:
            if requiredModelValue != nil || sessionModelConfigOptionID != nil {
                throw ControllerError.protocolViolation("session/set_config_option response missing model selector")
            }
        case let .malformed(reason):
            throw ControllerError.protocolViolation("session/set_config_option response contained malformed model metadata: \(reason)")
        }

        if response.inboundSequence >= lastAppliedConfigurationSequence {
            applyConfigOptionsSnapshot(
                configOptions,
                parsedMode: parsedMode,
                inboundSequence: response.inboundSequence
            )
        }
        #if DEBUG
            await debugSuspendConfigurationMutationPostcheckIfNeeded()
        #endif
        if let requiredModeValue,
           sessionModeSnapshot?.currentValue != requiredModeValue
        {
            throw ControllerError.protocolViolation("newer ACP configuration state no longer confirms requested mode '\(requiredModeValue)'")
        }
        if let requiredModelValue,
           discoveredSessionModels?.currentModelRaw != requiredModelValue
        {
            throw ControllerError.protocolViolation("newer ACP configuration state no longer confirms requested model '\(requiredModelValue)'")
        }
        if let requiredParameter {
            let definitions = discoveredSessionModels?.modelParameterSets.flatMap(\.parameters) ?? []
            guard let definition = definitions.first(where: { $0.configID == requiredParameter.configID }),
                  definition.currentValueRaw == requiredParameter.valueRaw
            else {
                throw ControllerError.protocolViolation(
                    "newer ACP configuration state no longer confirms parameter '\(requiredParameter.configID)' value '\(requiredParameter.valueRaw)'"
                )
            }
        }
    }

    func handleConfigOptionUpdateNotification(
        paramsSessionID: String?,
        update: [String: Any],
        inboundSequence: UInt64
    ) {
        guard let notificationSessionID = normalizedConfigValue(paramsSessionID) else {
            diagnose(.info("Ignoring config_option_update without a sessionId."))
            return
        }
        guard let currentSessionID = sessionID else {
            guard state == .openingSession else {
                diagnose(.info("Ignoring config_option_update for unopened session \(notificationSessionID)."))
                return
            }
            bufferedConfigOptionUpdates.append(BufferedConfigOptionUpdate(
                sessionID: notificationSessionID,
                update: update,
                inboundSequence: inboundSequence
            ))
            if bufferedConfigOptionUpdates.count > 16 {
                bufferedConfigOptionUpdates.removeFirst(bufferedConfigOptionUpdates.count - 16)
            }
            diagnose(.info("Buffered config_option_update until session \(notificationSessionID) is established."))
            return
        }
        guard currentSessionID == notificationSessionID else {
            diagnose(.info("Ignoring config_option_update for non-current session \(notificationSessionID)."))
            return
        }
        applyConfigOptionUpdate(update, inboundSequence: inboundSequence)
    }

    func applyConfigOptionUpdate(_ update: [String: Any], inboundSequence: UInt64) {
        guard let configOptions = update["configOptions"] as? [[String: Any]] else {
            diagnose(.info("Ignoring config_option_update without a complete configOptions snapshot."))
            return
        }
        guard inboundSequence >= lastAppliedConfigurationSequence else {
            diagnose(.info("Ignoring stale config_option_update snapshot."))
            return
        }
        let parsedMode = parseModernModeSnapshot(fromConfigOptions: configOptions)
        applyConfigOptionsSnapshot(
            configOptions,
            parsedMode: parsedMode,
            inboundSequence: inboundSequence
        )
        diagnose(.info("Processed authoritative config_option_update snapshot."))
    }

    func applyConfigOptionsSnapshot(
        _ configOptions: [[String: Any]],
        parsedMode: ParsedModernModeSnapshot,
        inboundSequence: UInt64
    ) {
        guard inboundSequence >= lastAppliedConfigurationSequence else { return }
        switch parsedMode {
        case let .valid(snapshot):
            sessionModeSnapshot = snapshot
            sessionModeFailureReason = nil
        case .absent:
            sessionModeSnapshot = nil
            sessionModeFailureReason = nil
        case let .malformed(reason):
            sessionModeSnapshot = nil
            sessionModeFailureReason = reason
            diagnose(.info("Invalidated session mode authority after malformed modern snapshot: \(reason)"))
        }
        let response: [String: Any] = ["configOptions": configOptions]
        applyDiscoveredSessionModels(from: response, inboundSequence: inboundSequence)
        lastAppliedConfigurationSequence = inboundSequence
    }

    func applyDiscoveredSessionModels(from response: [String: Any], inboundSequence: UInt64) {
        if provider.providerID == .antigravity,
           let advertised = response["models"] as? [String: Any],
           let options = advertised["availableModels"] as? [[String: Any]]
        {
            antigravityAdvertisedModels = mergeModelOptions(options.compactMap(parseDiscoveredConfigModelOption))
        }
        // A config-only report may update current direct effort authority, but it never
        // replaces the live direct catalog or the provider-owned advertisement/wire mapping.
        if let directProvider = provider as? ACPDirectSessionModelProvider,
           response["models"] == nil,
           sessionModelDirectSelectionSupported,
           sessionModelSnapshotHasLiveAuthority
        {
            guard let models = discoveredSessionModels,
                  let configOptions = response["configOptions"] as? [[String: Any]],
                  let sessionID,
                  let report = directProvider.parseDirectSessionEffortReport(
                      from: configOptions, sessionID: sessionID, options: models.options
                  )
            else { return }
            var updated = ACPDiscoveredSessionModels(
                options: models.options,
                currentModelRaw: report.baseModelRaw,
                currentEffortRaw: report.effortRaw,
                modelParameterSets: models.modelParameterSets,
                hasModelParameterMetadata: models.hasModelParameterMetadata
            )
            updated.currentEffortInboundSequence = inboundSequence
            discoveredSessionModels = updated
            publishDiscoveredSessionModelsIfGloballyAuthoritative(updated)
            return
        }

        let parsed: ACPDiscoveredSessionModels?
        // ponytail: grok CLI >= 1.0.17 sends `configOptions` next to its legacy `models` block;
        // only the direct provider parser carries Grok's effort wire values, so let it win and
        // keep the provider on the direct path when no live snapshot has been established yet.
        let useDirectParser = provider is ACPDirectSessionModelProvider
            && (response["models"] != nil || sessionModelDirectSelectionSupported)
        switch useDirectParser ? .absent : parseModernModelSnapshot(from: response) {
        case let .valid(configID, models):
            sessionModelConfigOptionID = configID
            sessionModelDirectSelectionSupported = false
            sessionModelFailureReason = nil
            parsed = models
            if response["models"] != nil {
                diagnose(.info("ACP session advertised both configOptions and legacy models; using authoritative configOptions model selector."))
            }
        case .absent:
            sessionModelConfigOptionID = nil
            sessionModelFailureReason = nil
            if let directProvider = provider as? ACPDirectSessionModelProvider {
                switch directProvider.parseDirectSessionModelSnapshot(from: response) {
                case let .valid(models):
                    sessionModelDirectSelectionSupported = true
                    parsed = models
                case .absent:
                    // Conforming providers guarantee the direct selection RPC; explicit
                    // models validate against this snapshot or the warmed registry.
                    sessionModelDirectSelectionSupported = true
                    parsed = nil
                case let .malformed(reason):
                    sessionModelDirectSelectionSupported = false
                    sessionModelFailureReason = reason
                    parsed = nil
                    diagnose(.info("ACP session advertised malformed provider model metadata: \(reason)"))
                }
            } else {
                sessionModelDirectSelectionSupported = false
                parsed = nil
                if response["models"] != nil {
                    diagnose(.info("Ignoring legacy ACP models metadata because model discovery and selection require configOptions."))
                }
            }
        case let .malformed(reason):
            sessionModelConfigOptionID = nil
            sessionModelDirectSelectionSupported = false
            sessionModelFailureReason = reason
            parsed = nil
            diagnose(.info("ACP session advertised a malformed modern model config option; legacy fallback is disabled: \(reason)"))
        }

        discoveredSessionModels = parsed
        sessionModelSnapshotHasLiveAuthority = parsed != nil
        guard let parsed else { return }
        publishDiscoveredSessionModelsIfGloballyAuthoritative(parsed)
    }

    func publishDiscoveredSessionModelsIfGloballyAuthoritative(_ models: ACPDiscoveredSessionModels) {
        guard !provider.supportsParameterizedModelPicker else { return }
        host.publishDiscoveredModels(models, for: provider.providerID)
    }

    func parseModernModelSnapshot(from response: [String: Any]) -> ParsedModernModelSnapshot {
        guard let rawConfigOptions = response["configOptions"] else { return .absent }
        guard let configOptions = rawConfigOptions as? [[String: Any]] else {
            return .malformed("configOptions is not an array")
        }
        return parseModernModelSnapshot(fromConfigOptions: configOptions)
    }

    func parseModernModelSnapshot(
        fromConfigOptions configOptions: [[String: Any]]
    ) -> ParsedModernModelSnapshot {
        switch parseSelectConfigOption(category: "model", from: configOptions) {
        case .absent:
            return .absent
        case let .malformed(reason):
            return .malformed(reason)
        case let .valid(option):
            let options = mergeModelOptions(option.choices.compactMap(parseDiscoveredConfigModelOption))
            let availableValues = options.map(\.rawValue)
            guard !availableValues.isEmpty else {
                return .malformed("model selector '\(option.id)' has no usable values")
            }
            guard let currentModelRaw = canonicalAdvertisedValue(option.currentValue, in: availableValues) else {
                return .malformed("model selector '\(option.id)' currentValue is not one of its advertised values")
            }
            if provider.providerID == .antigravity, !antigravityAdvertisedModels.isEmpty {
                return .valid(
                    configID: option.id,
                    models: antigravityModelSnapshot(baseModel: currentModelRaw, configOptions: configOptions)
                )
            }
            return .valid(
                configID: option.id,
                models: ACPDiscoveredSessionModels(
                    options: options,
                    currentModelRaw: currentModelRaw,
                    modelParameterSets: parseModelParameterSets(
                        from: configOptions,
                        baseModelRaw: currentModelRaw
                    )
                )
            )
        }
    }

    func antigravityModelSnapshot(
        baseModel: String,
        configOptions: [[String: Any]]
    ) -> ACPDiscoveredSessionModels {
        // agy advertises compound IDs in models.availableModels and accepts them on the
        // model selector, but acknowledges selection as separate model and thought_level values.
        let effortOption = configOptions.first { $0["id"] as? String == "thought_level" }
        let effort = normalizedConfigValue(effortOption?["currentValue"] as? String)
        let compoundModel = effort.map { "\(baseModel)-\($0)" }
        let advertisedIDs = antigravityAdvertisedModels.map(\.rawValue)
        let selectedModel = compoundModel.flatMap { canonicalAdvertisedValue($0, in: advertisedIDs) }
            ?? canonicalAdvertisedValue(baseModel, in: advertisedIDs)
        return ACPDiscoveredSessionModels(
            options: antigravityAdvertisedModels,
            currentModelRaw: selectedModel
        )
    }

    func parseModelParameterSets(
        from configOptions: [[String: Any]],
        baseModelRaw: String
    ) -> [ACPModelParameterSet] {
        guard provider.supportsParameterizedModelPicker else { return [] }
        var definitionsByKind: [ACPModelParameterKind: [ACPModelParameterDefinition]] = [:]
        for rawOption in configOptions {
            let category = normalizedConfigValue(rawOption["category"] as? String)
            if category?.caseInsensitiveCompare("model") == .orderedSame
                || category?.caseInsensitiveCompare("mode") == .orderedSame
            {
                continue
            }
            guard normalizedConfigValue(rawOption["type"] as? String)?.lowercased() == "select",
                  let exactID = exactNonEmptyConfigString(rawOption["id"] as? String),
                  let exactCurrentValue = exactNonEmptyConfigString(rawOption["currentValue"] as? String),
                  let rawChoices = flattenedConfigOptionChoices(from: rawOption["options"]),
                  !rawChoices.isEmpty
            else { continue }
            let choices = rawChoices.compactMap { rawChoice -> ACPModelParameterChoice? in
                guard let rawValue = exactNonEmptyConfigString(rawChoice["value"] as? String) else { return nil }
                let displayName = normalizedConfigValue(
                    (rawChoice["name"] as? String) ?? (rawChoice["displayName"] as? String)
                ) ?? rawValue
                return .init(
                    rawValue: rawValue,
                    displayName: displayName,
                    description: normalizedConfigValue(rawChoice["description"] as? String)
                )
            }
            guard !choices.isEmpty else { continue }
            let displayName = normalizedConfigValue(
                (rawOption["name"] as? String) ?? (rawOption["displayName"] as? String)
            ) ?? exactID
            let classification = ACPModelParameterClassificationInput(
                configID: exactID,
                category: category,
                displayName: displayName,
                choices: choices
            )
            guard let kind = provider.modelParameterKind(for: classification) else { continue }
            let prototype = ACPModelParameterDefinition(
                kind: kind,
                configID: exactID,
                displayName: displayName,
                choices: choices,
                currentValueRaw: exactCurrentValue
            )
            guard let canonicalCurrent = prototype.choice(matching: exactCurrentValue) else { continue }
            definitionsByKind[kind, default: []].append(.init(
                kind: kind,
                configID: exactID,
                displayName: displayName,
                choices: choices,
                currentValueRaw: canonicalCurrent.rawValue
            ))
        }

        let definitions = ACPModelParameterKind.allCases.compactMap { kind -> ACPModelParameterDefinition? in
            let candidates = definitionsByKind[kind] ?? []
            guard candidates.count == 1 else {
                if candidates.count > 1 {
                    diagnose(.info("Ignoring conflicting Cursor \(kind.rawValue) selectors: \(candidates.map(\.configID).joined(separator: ", "))"))
                }
                return nil
            }
            return candidates[0]
        }
        return definitions.isEmpty ? [] : [.init(baseModelRaw: baseModelRaw, parameters: definitions)]
    }

    func exactNonEmptyConfigString(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    func mergeModelOptions(_ rawOptions: [AgentModelOption]) -> [AgentModelOption] {
        var options: [AgentModelOption] = []
        var seenModelIDs = Set<String>()
        for option in rawOptions {
            guard seenModelIDs.insert(option.rawValue).inserted else { continue }
            options.append(option)
        }
        return options
    }

    func parseDiscoveredConfigModelOption(from rawOption: [String: Any]) -> AgentModelOption? {
        guard let rawValue = normalizedACPModelString(
            (rawOption["value"] as? String) ?? (rawOption["modelId"] as? String) ?? (rawOption["id"] as? String)
        ) else {
            return nil
        }
        let displayName = normalizedACPModelString(
            (rawOption["name"] as? String) ?? (rawOption["displayName"] as? String)
        ) ?? rawValue
        return AgentModelOption(
            rawValue: rawValue,
            displayName: displayName,
            description: normalizedACPModelString(rawOption["description"] as? String),
            isPlaceholderDefault: false,
            isProviderDefault: rawOption["isDefault"] as? Bool ?? false
        )
    }

    func sessionModelConfigValue(forSelectedModel selectedModel: String) -> String? {
        guard provider.providerID == .cursor else { return selectedModel }
        let normalizedSelection = normalizedCursorModelAlias(selectedModel)
        guard !normalizedSelection.isEmpty else { return selectedModel }
        let snapshot = discoveredSessionModels ?? host.resolvedModelSnapshot(for: .cursor)

        if normalizedSelection == host.cursorAutoModelRaw {
            guard let snapshot else { return nil }
            if snapshot.contains(rawModel: selectedModel) {
                return selectedModel
            }
            return snapshot.options.first(where: { isCursorAutoConfigOption($0) })?.rawValue
        }

        guard let snapshot else { return selectedModel }
        if snapshot.contains(rawModel: selectedModel) {
            return selectedModel
        }

        if let displayMatch = snapshot.options.first(where: { option in
            normalizedCursorModelAlias(option.displayName) == normalizedSelection
        }) {
            return displayMatch.rawValue
        }
        if let baseMatch = snapshot.options.first(where: { option in
            normalizedCursorModelAlias(option.rawValue) == normalizedSelection
        }) {
            return baseMatch.rawValue
        }
        return selectedModel
    }

    func isCursorAutoConfigOption(_ option: AgentModelOption) -> Bool {
        normalizedCursorModelAlias(option.rawValue) == host.cursorAutoModelRaw
            || normalizedCursorModelAlias(option.displayName) == host.cursorAutoModelRaw
    }

    func normalizedCursorModelAlias(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let bracketIndex = trimmed.firstIndex(of: "[") else {
            return trimmed.replacingOccurrences(of: " ", with: "-")
        }
        return String(trimmed[..<bracketIndex]).replacingOccurrences(of: " ", with: "-")
    }

    static func responseErrorMessage(from error: [String: Any]) -> String {
        let message = trimmedNonEmptyString(error["message"])
        let data = error["data"]
        let detail = responseErrorDetail(from: data)
        let base = message ?? "Unknown ACP error"
        guard let detail, !detail.isEmpty, detail != base else { return base }
        return "\(base): \(detail)"
    }

    static func responseErrorDetail(from data: Any?) -> String? {
        guard let data else { return nil }
        if let text = trimmedNonEmptyString(data) {
            return text
        }
        if let dictionary = data as? [String: Any] {
            for path in [["message"], ["error", "message"], ["details"], ["cause", "message"]] {
                if let text = nestedTrimmedString(in: dictionary, path: path) {
                    return text
                }
            }
            return compactJSONPreview(data)
        }
        if let array = data as? [Any] {
            return compactJSONPreview(array)
        }
        return nil
    }

    static func nestedTrimmedString(in dictionary: [String: Any], path: [String]) -> String? {
        var value: Any? = dictionary
        for key in path {
            guard let nested = value as? [String: Any] else { return nil }
            value = nested[key]
        }
        return trimmedNonEmptyString(value)
    }

    static func trimmedNonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func compactJSONPreview(_ value: Any, limit: Int = 2000) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8),
              !string.isEmpty
        else {
            return nil
        }
        guard string.count > limit else { return string }
        return String(string.prefix(limit)) + "…"
    }

    static func responseErrorCode(from error: [String: Any]) -> Int? {
        switch error["code"] {
        case let code as Int:
            code
        case let code as Int64:
            Int(code)
        case let code as NSNumber:
            code.intValue
        case let code as String:
            Int(code.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            nil
        }
    }
}
