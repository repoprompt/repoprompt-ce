import Foundation
import RepoPromptAIContracts

private struct GrokBuildAdvertisedEffortEntry {
    let idRaw: String?
    let valueRaw: String?
    let reasoningEffort: CodexReasoningEffort?
    let isDefault: Bool
}

private struct GrokBuildAdvertisedEffortState {
    let entries: [GrokBuildAdvertisedEffortEntry]
    let wireValueByEffort: [CodexReasoningEffort: String]
}

// MARK: - ACPDirectSessionModelProvider

extension GrokBuildACPAgentProvider: ACPDirectSessionModelProvider {
    /// Parses Grok's top-level `models` (`SessionModelState`) from a `session/new` or
    /// `session/load` response. Verified against grok 1.0.4: the response carries
    /// `{sessionId, models: {currentModelId, availableModels: [{modelId, name, description?,
    /// _meta?}]}, _meta}` and no modern `configOptions`.
    package func parseDirectSessionModelSnapshot(
        from sessionResponse: [String: Any]
    ) -> ACPProviderModelSnapshotResult {
        func nonEmpty(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty
            else { return nil }
            return trimmed
        }

        let sessionID = nonEmpty(sessionResponse["sessionId"] as? String)
        guard let modelsValue = sessionResponse["models"] else {
            directEffortWireState.markUnavailable(sessionID: sessionID)
            return .absent
        }
        guard let models = modelsValue as? [String: Any] else {
            directEffortWireState.markUnavailable(sessionID: sessionID)
            return .malformed(reason: "Grok `models` metadata is not an object.")
        }
        guard let available = models["availableModels"] as? [[String: Any]] else {
            directEffortWireState.markUnavailable(sessionID: sessionID)
            return .malformed(reason: "Grok `models.availableModels` is missing or not an array.")
        }

        var options: [AgentModelOption] = []
        var variants: [AgentModelOption] = []
        var seen = Set<String>()
        var effortStateByModelRaw: [String: GrokBuildAdvertisedEffortState] = [:]
        var wireValuesByModelRaw: [String: [CodexReasoningEffort: String]] = [:]
        var effortsByIDByModelRaw: [String: [String: CodexReasoningEffort]] = [:]
        for entry in available {
            guard let rawID = nonEmpty(entry["modelId"] as? String) else { continue }
            guard seen.insert(rawID).inserted else { continue }
            let displayName = nonEmpty(entry["name"] as? String) ?? rawID
            let description = nonEmpty(entry["description"] as? String)

            let meta = entry["_meta"] as? [String: Any]
            let contextWindowTokens: Int? = {
                guard let number = meta?["totalContextTokens"] as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let tokens = number as? Int, tokens > 0
                else { return nil }
                return tokens
            }()
            let supportsEffort = (meta?["supportsReasoningEffort"] as? Bool) == true
            let effortEntries = supportsEffort ? (meta?["reasoningEfforts"] as? [[String: Any]] ?? []) : []
            let advertisedEfforts = effortEntries.map { effortEntry in
                let valueRaw = nonEmpty(effortEntry["value"] as? String)
                return GrokBuildAdvertisedEffortEntry(
                    idRaw: nonEmpty(effortEntry["id"] as? String),
                    valueRaw: valueRaw,
                    reasoningEffort: CodexReasoningEffort.parse(valueRaw),
                    isDefault: (effortEntry["default"] as? Bool) == true
                )
            }

            // A semantic effort is selectable only when every advertised spelling collapses
            // to one exact wire value. Aliases such as `maximum` remain intact; competing
            // spellings (`max` and `maximum`) are ambiguous and therefore unavailable.
            var wireValuesByEffort: [CodexReasoningEffort: Set<String>] = [:]
            for advertised in advertisedEfforts {
                guard let effort = advertised.reasoningEffort,
                      let valueRaw = advertised.valueRaw
                else { continue }
                wireValuesByEffort[effort, default: []].insert(valueRaw)
            }
            let selectableEfforts: [(effort: CodexReasoningEffort, wireValueRaw: String)] =
                CodexReasoningEffort.displayOrder.compactMap { effort in
                    guard let values = wireValuesByEffort[effort],
                          values.count == 1,
                          let wireValueRaw = values.first
                    else { return nil }
                    return (effort, wireValueRaw)
                }
            let wireValueByEffort = Dictionary(
                uniqueKeysWithValues: selectableEfforts.map { ($0.effort, $0.wireValueRaw) }
            )
            effortStateByModelRaw[rawID.lowercased()] = GrokBuildAdvertisedEffortState(
                entries: advertisedEfforts,
                wireValueByEffort: wireValueByEffort
            )
            wireValuesByModelRaw[rawID.lowercased()] = wireValueByEffort
            var entriesByID: [String: [GrokBuildAdvertisedEffortEntry]] = [:]
            for entry in advertisedEfforts {
                guard let id = entry.idRaw else { continue }
                entriesByID[id.lowercased(), default: []].append(entry)
            }
            effortsByIDByModelRaw[rawID.lowercased()] = entriesByID.compactMapValues { entries in
                guard entries.allSatisfy({ entry in
                    guard let effort = entry.reasoningEffort else { return false }
                    return wireValueByEffort[effort] != nil
                }) else { return nil }
                let efforts = Set(entries.compactMap(\.reasoningEffort))
                return efforts.count == 1 ? efforts.first : nil
            }

            let declaredDefault = supportsEffort
                ? CodexReasoningEffort.parse(meta?["reasoningEffort"] as? String)
                : nil
            // Count every list-default entry before parsing/filtering. Any unknown,
            // incomplete, or competing default keeps the fallback non-authoritative.
            let listDefault: CodexReasoningEffort? = {
                let defaults = advertisedEfforts.filter(\.isDefault)
                guard !defaults.isEmpty,
                      defaults.allSatisfy({ $0.reasoningEffort != nil })
                else { return nil }
                let distinct = Set(defaults.compactMap(\.reasoningEffort))
                guard distinct.count == 1,
                      let effort = distinct.first,
                      wireValueByEffort[effort] != nil
                else { return nil }
                return effort
            }()
            let defaultEffort = [declaredDefault, listDefault]
                .compactMap(\.self)
                .first(where: { wireValueByEffort[$0] != nil })
            let supportedEfforts = selectableEfforts.map(\.effort)

            options.append(
                AgentModelOption(
                    rawValue: rawID,
                    displayName: displayName,
                    description: description,
                    isPlaceholderDefault: false,
                    isProviderDefault: false,
                    supportedReasoningEfforts: supportedEfforts,
                    defaultReasoningEffort: defaultEffort,
                    contextWindowTokens: contextWindowTokens
                )
            )

            for selection in selectableEfforts {
                let compound = "\(rawID)-\(selection.effort.rawValue)"
                let collidesWithBase = available.contains {
                    guard let otherID = nonEmpty($0["modelId"] as? String) else { return false }
                    return otherID.caseInsensitiveCompare(compound) == .orderedSame
                }
                if collidesWithBase {
                    continue
                }
                variants.append(
                    AgentModelOption(
                        rawValue: compound,
                        displayName: "\(displayName) \(selection.effort.displayName)",
                        description: description,
                        isPlaceholderDefault: false,
                        isProviderDefault: false,
                        effortVariant: AgentModelEffortVariant(
                            baseModelRaw: rawID,
                            reasoningEffort: selection.effort
                        ),
                        contextWindowTokens: contextWindowTokens
                    )
                )
            }
        }
        let currentRaw: String? = if let current = nonEmpty(models["currentModelId"] as? String) {
            options.first(where: { $0.rawValue.caseInsensitiveCompare(current) == .orderedSame })?.rawValue
        } else {
            nil
        }
        options.append(contentsOf: variants)
        guard !options.isEmpty else {
            directEffortWireState.markUnavailable(sessionID: sessionID)
            return .malformed(reason: "Grok `models.availableModels` contains no usable models.")
        }

        let sessionConfig = (sessionResponse["_meta"] as? [String: Any])?["x.ai/sessionConfig"] as? [String: Any]
        let sessionOptions = sessionConfig?["options"] as? [[String: Any]] ?? []
        let selectedModeEntries = sessionOptions.filter {
            ($0["category"] as? String) == "mode" && ($0["selected"] as? Bool) == true
        }
        let currentEffortRaw: String? = {
            guard selectedModeEntries.count == 1,
                  let selectedID = nonEmpty(selectedModeEntries[0]["id"] as? String),
                  let currentRaw,
                  let state = effortStateByModelRaw[currentRaw.lowercased()]
            else { return nil }
            let matches = state.entries.filter { entry in
                let idMatches = entry.idRaw.map {
                    $0.caseInsensitiveCompare(selectedID) == .orderedSame
                } ?? false
                let valueMatches = entry.valueRaw.map {
                    $0.caseInsensitiveCompare(selectedID) == .orderedSame
                } ?? false
                return idMatches || valueMatches
            }
            guard !matches.isEmpty,
                  matches.allSatisfy({ entry in
                      guard let effort = entry.reasoningEffort else { return false }
                      return state.wireValueByEffort[effort] != nil
                  })
            else { return nil }
            let distinctEfforts = Set(matches.compactMap(\.reasoningEffort))
            guard distinctEfforts.count == 1 else { return nil }
            return distinctEfforts.first?.rawValue
        }()

        directEffortWireState.replace(
            sessionID: sessionID,
            valuesByModelRaw: wireValuesByModelRaw,
            effortsByIDByModelRaw: effortsByIDByModelRaw
        )
        return .valid(ACPDiscoveredSessionModels(
            options: options,
            currentModelRaw: currentRaw,
            currentEffortRaw: currentEffortRaw
        ))
    }

    package func parseDirectSessionEffortReport(
        from configOptions: [[String: Any]],
        sessionID: String,
        options: [AgentModelOption]
    ) -> ACPDirectSessionEffortReport? {
        let effortOptions = configOptions.filter {
            $0["id"] as? String == "reasoning_effort" && $0["category"] as? String == "thought_level"
        }
        guard !effortOptions.isEmpty,
              let reportedModel = configOptions.first(where: { $0["id"] as? String == "model" })?["currentValue"] as? String,
              let base = options.first(where: {
                  $0.effortVariant == nil && $0.rawValue.caseInsensitiveCompare(
                      reportedModel.trimmingCharacters(in: .whitespacesAndNewlines)
                  ) == .orderedSame
              })
        else { return nil }
        // Resolve against the base named in this report, not the controller's prior model.
        // An applicable unknown/ambiguous ID clears effort; absence leaves it untouched.
        let effort = effortOptions.count == 1 ? directEffortWireState.reportedEffort(
            sessionID: sessionID,
            baseModelRaw: base.rawValue,
            idRaw: effortOptions[0]["currentValue"] as? String
        ) : nil
        return ACPDirectSessionEffortReport(baseModelRaw: base.rawValue, effortRaw: effort?.rawValue)
    }

    package func makeDirectModelSelectionRequest(
        sessionID: String,
        baseModelRaw: String,
        reasoningEffortRaw: String?
    ) -> ACPDirectModelSelectionRequest {
        var params: [String: Any] = ["sessionId": sessionID, "modelId": baseModelRaw]
        var expectedConfirmationModelRaw = baseModelRaw
        if let trimmed = reasoningEffortRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty,
           let effort = CodexReasoningEffort.parse(trimmed)
        {
            switch directEffortWireState.lookup(
                sessionID: sessionID,
                baseModelRaw: baseModelRaw,
                effort: effort
            ) {
            case let .exact(wireValueRaw):
                params["_meta"] = ["reasoningEffort": wireValueRaw]
            case .uninitialized:
                // Direct request-shape callers that have not parsed a session snapshot retain
                // the exact supplied value. Runtime selections always install live state first.
                params["_meta"] = ["reasoningEffort": trimmed]
            case .unavailable:
                // The request builder cannot throw. Make any base-only acknowledgement fail
                // closed so the controller invalidates authority and never proceeds as though
                // an ambiguous/missing effort value was applied.
                expectedConfirmationModelRaw = "\u{0}grok-effort-wire-value-unavailable"
            }
        }
        return ACPDirectModelSelectionRequest(
            method: "session/set_model",
            params: params,
            expectedConfirmationModelRaw: expectedConfirmationModelRaw
        )
    }

    /// Grok has shipped two `session/set_model` acknowledgement shapes:
    /// - grok 1.0.x: `_meta.model` = `{"Ok": id}` | `{"Err": …}`, confirming only the base.
    /// - unified grok agent-host 2.0.x (verified against 2.0.13 and 2.0.21):
    ///   `_meta.modelState` = `{currentModelId, availableModels: [{modelId, _meta:
    ///   {reasoningEffort?}}], _meta}`, where the current model's entry echoes the applied
    ///   effort wire value. Rejections arrive as JSON-RPC errors instead of an `Err` variant.
    /// Anything else, including both shapes at once (even when one is malformed), is ambiguous.
    /// grok 2.0.21 sends the acknowledgement before its `model_changed` and
    /// `config_option_update` notifications, so the echo is the only pre-postcheck confirmation.
    package func parseDirectModelSelectionAcknowledgement(
        _ result: [String: Any],
        for request: ACPDirectModelSelectionRequest
    ) -> ACPDirectModelSelectionAcknowledgement {
        func trimmed(_ value: Any?) -> String? {
            (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func isExpectedModel(_ value: Any?) -> Bool {
            trimmed(value)?.caseInsensitiveCompare(request.expectedConfirmationModelRaw) == .orderedSame
        }

        let meta = result["_meta"] as? [String: Any]
        let unexpected = ACPDirectModelSelectionAcknowledgement.ambiguous(
            description: "missing or ambiguous session/set_model acknowledgement"
        )
        // Decide mixed shapes by key presence: a malformed (e.g. null) sibling must not be
        // mistaken for an absent one and let the other shape confirm authority.
        if meta?.keys.contains("model") == true, meta?.keys.contains("modelState") == true {
            return unexpected
        }
        let legacyOutcome = meta?["model"] as? [String: Any]
        let modelState = meta?["modelState"] as? [String: Any]

        switch (legacyOutcome, modelState) {
        case let (legacyOutcome?, nil):
            let hasOk = legacyOutcome.keys.contains("Ok")
            let hasErr = legacyOutcome.keys.contains("Err")
            if hasErr, !hasOk {
                guard let reason = trimmed(legacyOutcome["Err"]), !reason.isEmpty else { return unexpected }
                return .rejected(reason: reason)
            }
            guard !hasErr, hasOk, isExpectedModel(legacyOutcome["Ok"]) else {
                return unexpected
            }
            return .confirmed(effortConfirmed: false)
        case let (nil, modelState?):
            guard isExpectedModel(modelState["currentModelId"]),
                  let models = modelState["availableModels"] as? [[String: Any]]
            else { return unexpected }
            // Check all matches. A duplicate must never let the order of the list
            // decide which effort was applied.
            let current = models.filter { isExpectedModel($0["modelId"]) }
            guard current.count <= 1 else { return unexpected }
            guard let requestedEffort = (request.params["_meta"] as? [String: Any])?["reasoningEffort"] as? String else {
                return .confirmed(effortConfirmed: false)
            }
            guard let entry = current.first else { return unexpected }
            // An omitted effort confirms the base alone. A malformed echo is
            // evidence of an unclear selection, even when the base matches.
            guard let rawMetadata = entry["_meta"] else { return .confirmed(effortConfirmed: false) }
            guard let metadata = rawMetadata as? [String: Any] else { return unexpected }
            guard let echo = metadata["reasoningEffort"] else { return .confirmed(effortConfirmed: false) }
            guard let reportedEffort = echo as? String, !reportedEffort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return unexpected
            }
            guard reportedEffort == requestedEffort else {
                // Grok has silently kept a previous effort for unknown values before; a
                // different echoed effort means the request was not applied as sent.
                return .ambiguous(
                    description: "session/set_model reported reasoning effort '\(reportedEffort)' instead of '\(requestedEffort)'"
                )
            }
            return .confirmed(effortConfirmed: true)
        default:
            return unexpected
        }
    }

    /// Unified grok agent-host 2.0.x answers an unknown model with JSON-RPC
    /// `-32602 Invalid params` (data "Cannot use this model: …") before applying anything.
    /// Other `-32602` responses (e.g. "unknown session id") are not proven to leave the model
    /// untouched, so only the verified refusal marker preserves authority.
    package func directModelSelectionRejection(forResponseError error: [String: Any]) -> ACPDirectModelSelectionRejection? {
        let prefix = "Cannot use this model:"
        guard let code = error["code"] as? Int, code == -32602,
              error["message"] as? String == "Invalid params",
              let detail = error["data"] as? String,
              detail.hasPrefix(prefix),
              !detail.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return ACPDirectModelSelectionRejection(reason: detail, code: code)
    }
}
