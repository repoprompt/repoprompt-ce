import Darwin
import Foundation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPCore
import RepoPromptProcess

extension ACPAgentSessionController {
    enum PromptPayload {
        case message(AgentMessage)
        case providerCommand(String)
    }

    func submitPromptTurn(
        _ payload: PromptPayload,
        sessionID: String,
        overrideRunRequest: ACPRunRequest?,
        writeReceipt: PromptWriteReceipt? = nil,
        maximumTextBytes: Int? = nil,
        steeringActivePrompt: Bool = false,
        replacementToken: SteeringReplacementToken? = nil,
        acknowledgeBeforeTerminal: (@MainActor @Sendable () async -> Void)? = nil
    ) async throws {
        let promptTurnID = UUID()
        if provider.providerID == .antigravity {
            antigravityIdleStartTurnID = !steeringActivePrompt && state == .sessionOpen
                && activePromptTurnID == nil && antigravityOpenToolIDs.isEmpty && !antigravityToolInventoryUncertain
                ? promptTurnID : nil
        }
        if !steeringActivePrompt {
            activePromptRequestKey = nil
            suppressSessionLoadReplayUpdates = false
            recentDevinToolCalls.removeAll()
            recentDevinToolCallIDs.removeAll()
            activePromptTurnID = promptTurnID
            lastOpenCodePromptProgress = nil
            lastPromptFailurePreservedSession = false
            resetActivePromptTrace()
            state = .promptRunning
        }
        log("Submitting ACP prompt")
        diagnose(.phaseStarted("prompt"))
        let response: [String: Any]
        var refusedUnsupportedImages = false
        do {
            let promptRequest = effectivePromptRunRequest(override: overrideRunRequest)
            if case let .message(message) = payload,
               !promptImagesSupported,
               message.attachments.contains(where: { $0.kind == .image }) || promptRequest.attachments.contains(where: { $0.kind == .image })
            {
                refusedUnsupportedImages = true
                throw AIProviderError.invalidConfiguration(
                    detail: "The connected ACP provider did not advertise image input. Retry without images or use an image-capable provider."
                )
            }
            let promptBlocks: [[String: Any]] = switch payload {
            case let .message(message):
                try provider.buildPromptBlocks(for: message, request: promptRequest)
            case let .providerCommand(text):
                try ACPPromptContentBuilder.blocks(text: text, attachments: [])
            }
            try Task.checkCancellation()
            if let maximumTextBytes, Self.promptTextExceedsBudget(promptBlocks, maximumBytes: maximumTextBytes) {
                throw PromptTextBudgetExceeded()
            }
            #if DEBUG
                if isRawACPCaptureEnabled {
                    capturePromptTraceEvent(
                        kind: "session.prompt.start",
                        payload: [
                            "sessionId": sessionID,
                            "promptTurnID": promptTurnID.uuidString,
                            "modelString": promptRequest.modelString ?? "default",
                            "sessionModeID": promptRequest.sessionModeID ?? "",
                            "workspacePath": promptRequest.workspacePath ?? "",
                            "prompt": promptTraceSummary(for: promptBlocks)
                        ]
                    )
                }
            #endif
            // A provider command is admitted against the current request before the write above.
            if case .message = payload {
                try validatePromptModelParameterSelections(promptRequest)
            }
            if steeringActivePrompt { try Task.checkCancellation() }
            response = try await sendRequest(
                method: "session/prompt",
                params: [
                    "sessionId": sessionID,
                    "prompt": promptBlocks
                ],
                promptDispatch: PromptDispatch(
                    turnID: promptTurnID,
                    overlaps: steeringActivePrompt,
                    receipt: writeReceipt,
                    replacementToken: replacementToken
                )
            )
            #if DEBUG
                if isRawACPCaptureEnabled {
                    capturePromptTraceEvent(
                        kind: "session.prompt.response",
                        payload: [
                            "sessionId": sessionID,
                            "promptTurnID": promptTurnID.uuidString,
                            "response": response,
                            "observedSessionUpdates": promptTraceCountersPayload()
                        ]
                    )
                }
            #endif
        } catch {
            #if DEBUG
                if isRawACPCaptureEnabled {
                    capturePromptTraceEvent(
                        kind: "session.prompt.error",
                        payload: [
                            "sessionId": sessionID,
                            "promptTurnID": promptTurnID.uuidString,
                            "error": displayText(for: provider.normalizeError(error)),
                            "observedSessionUpdates": promptTraceCountersPayload()
                        ]
                    )
                }
            #endif
            let ownsPrompt = activePromptTurnID == promptTurnID
            let wasSuperseded = supersededPromptTurnID == promptTurnID
            settlePromptTurn(promptTurnID, result: .failure(error))
            if error is SupersededPromptFailure { throw error }
            if !ownsPrompt, steersWithoutCancellingPrompt {
                if !wasSuperseded { throw error }
                throw SupersededPromptFailure.unsettled(underlying: error)
            }
            retireSupersededPromptRequest(with: .unsettled(underlying: nil))
            // Latched when the response arrived; only the preserved branch below sets it again.
            lastPromptFailurePreservedSession = false
            // Local admission refused before construction or transport; the connection is intact.
            if refusedUnsupportedImages || error is PromptTextBudgetExceeded || writeReceipt?.isRevokedBeforeWrite == true {
                if let replacementToken {
                    abandonSteeringReplacement(token: replacementToken)
                }
                if !steeringActivePrompt, state == .promptRunning {
                    state = .sessionOpen
                }
                throw error
            }
            if error is CancellationError {
                throw error
            }
            // The provider ended only this turn and keeps its session: fail the turn without
            // cancelling or retiring the session, so the next user message reuses it. Never resent.
            if let preserved = error as? ACPSessionPreservingPromptFailure,
               state == .promptRunning, process != nil, self.sessionID == sessionID
            {
                log("ACP prompt failed; provider session stays open: \(preserved.userMessage)")
                cancelPendingPermissionRequestsLocally()
                emitTerminal(state: .failed, errorText: preserved.userMessage)
                state = .sessionOpen
                lastPromptFailurePreservedSession = true
                throw error
            }
            let message = displayText(for: provider.normalizeError(error))
            if case ControllerError.requestTimedOut = error {
                emit(.stream(AIStreamResult(type: "error", text: message)))
                log("ACP prompt request timed out; cancelling prompt")
            } else {
                log("ACP prompt request failed; cancelling prompt: \(message)")
            }
            emitTerminal(state: .failed, errorText: message)
            if state != .closing, state != .closed {
                state = .failed
            }
            await cancelPrompt()
            throw error
        }
        diagnose(.phaseCompleted("prompt"))
        let stopReason = response["stopReason"] as? String
        // The stderr consumer task may not have processed pending stderr lines
        // before the JSON-RPC response unblocks sendRequest. Yield to let the
        // actor drain pending stderr so openCodeEmptyPromptDiagnosticMessage
        // sees the error line.
        await Task.yield()
        // The matching RPC response confirms input; publish its host provenance before sealing.
        if let acknowledgeBeforeTerminal {
            await acknowledgeBeforeTerminal()
            guard activePromptTurnID == promptTurnID, state == .promptRunning else {
                settlePromptTurn(promptTurnID, result: .success(()))
                return
            }
        }
        if steersWithoutCancellingPrompt, activePromptTurnID != promptTurnID {
            settlePromptTurn(promptTurnID, result: .success(()))
            return
        }
        if openCodeLimitGrace != nil, Task.isCancelled {
            let error = CancellationError()
            settlePromptTurn(promptTurnID, result: .failure(error))
            throw error
        }
        if let diagnosticMessage = openCodeEmptyPromptDiagnosticMessage(from: response, stopReason: stopReason) {
            #if DEBUG
                if isRawACPCaptureEnabled {
                    capturePromptTraceEvent(
                        kind: "session.prompt.empty_content",
                        payload: [
                            "sessionId": sessionID,
                            "promptTurnID": promptTurnID.uuidString,
                            "diagnostic": diagnosticMessage,
                            "response": response,
                            "observedSessionUpdates": promptTraceCountersPayload()
                        ]
                    )
                }
            #endif
            emit(.stream(AIStreamResult(type: "final_content", text: diagnosticMessage)))
        }
        retireSupersededPromptRequest(with: .acknowledgedSuccessor)
        var stop = messageStopResult(from: response, sessionID: sessionID, stopReason: stopReason)
        if antigravityIdleStartTurnID == promptTurnID, stopReason == "end_turn",
           antigravityOpenToolIDs.isEmpty, !antigravityToolInventoryUncertain
        {
            stop.antigravityQuietEvidence = .idleStartEndTurn
        }
        emit(.stream(stop))
        emitTerminal(
            state: terminalState(for: stopReason),
            errorText: terminalErrorText(for: stopReason),
            promptTurnID: promptTurnID
        )
        if state != .closing, state != .closed {
            state = .sessionOpen
        }
        settlePromptTurn(promptTurnID, result: .success(()))
    }

    /// Apply a selected model. `forceRPC` bypasses the same-model no-op skip for providers that
    /// only advertise model-scoped parameter metadata (e.g. OpenCode `effort`) *after* a model
    /// set; callers with pending parameter selections pass `true` so the metadata is advertised
    /// before the selections are applied.
    package func setSessionModel(_ rawModel: String, forceRPC: Bool = false) async throws {
        try await configurationMutationMutex.withLock { [weak self] in
            guard let self else { throw CancellationError() }
            try await setSessionModelSerialized(rawModel, forceRPC: forceRPC)
        }
    }

    func setSessionModelSerialized(_ rawModel: String, forceRPC: Bool = false) async throws {
        guard let sessionID else {
            throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
        }
        let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, model.lowercased() != "default" else { return }
        guard state == .sessionOpen || state == .promptRunning else {
            throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
        }

        switch provider.providerID {
        case .openCode, .cursor, .grokBuild, .antigravity, .devin:
            if let sessionModelFailureReason {
                throw ControllerError.protocolViolation("malformed modern model config option: \(sessionModelFailureReason)")
            }
            if provider.providerID == .grokBuild, sessionModelConfigOptionID == nil {
                // Direct (SessionModelState) path: no modern selector was advertised, so
                // model application flows through the provider-owned RPC.
                guard sessionModelDirectSelectionSupported,
                      let directProvider = provider as? ACPDirectSessionModelProvider
                else {
                    throw ControllerError.requestFailed("Grok Build ACP runtime does not advertise model switching.")
                }
                let (matchedOption, snapshotOptions, matchedLiveSnapshot) = try canonicalDirectSessionModelOption(model)
                // Effort-compound selections (`grok-4.6-low`) decompose against the
                // advertised option set — never by suffix guessing — into the base option
                // plus an explicit effort. Bare raws resolve to the model's advertised
                // default effort so a bare pick after a variant pick resets effort instead
                // of silently keeping the previous one.
                guard let decomposition = host.grokDecomposition(
                    raw: matchedOption.rawValue,
                    options: snapshotOptions
                ) else {
                    throw ControllerError.requestFailed("Grok Build model '\(model)' is not in the discovered model set. Refresh Grok Build models and retry.")
                }
                let baseModel = decomposition.base.rawValue
                // "Effort-capable but default unknown" is not "effort-free": a bare pick on
                // such a model could silently keep whatever effort is active. Require an
                // explicit variant instead of guessing.
                if decomposition.explicitEffort == nil,
                   !decomposition.base.supportedReasoningEfforts.isEmpty,
                   decomposition.base.defaultReasoningEffort == nil
                {
                    throw ControllerError.requestFailed(
                        "Grok Build model '\(baseModel)' advertises reasoning efforts but no authoritative default; choose an explicit effort (e.g. \(baseModel)-high)."
                    )
                }
                let resolvedEffort = decomposition.explicitEffort ?? decomposition.base.defaultReasoningEffort
                // Fail closed on unadvertised efforts before any RPC: grok silently ignores
                // unknown efforts while still acknowledging the base model, so an effort
                // outside the base option's advertised list must never leave the client.
                // Effort authority must also come from the LIVE session: a warmed-registry
                // fallback can carry efforts the provider has since removed, and the wire
                // would still Ok the base. Model-only requests may use the warmed snapshot
                // because the echoed base id confirms them.
                if let resolvedEffort {
                    guard decomposition.base.supportedReasoningEfforts.contains(resolvedEffort) else {
                        throw ControllerError.requestFailed(
                            "Grok Build model '\(baseModel)' does not advertise reasoning effort '\(resolvedEffort.rawValue)'."
                        )
                    }
                    guard matchedLiveSnapshot else {
                        throw ControllerError.requestFailed(
                            "Grok Build effort selection requires the live session model set. Refresh Grok Build models and retry."
                        )
                    }
                }
                let canonicalModel = host.grokCompoundRaw(base: baseModel, effort: resolvedEffort)
                // A nil resolved effort means "no effort mutation requested" (effort-free
                // model), not "no active effort" — it always no-ops when the base matches.
                let effortAlreadyMatches = resolvedEffort.map {
                    normalizedDirectEffort(discoveredSessionModels?.currentEffortRaw) == normalizedDirectEffort($0.rawValue)
                } ?? true
                if discoveredSessionModels?.currentModelRaw == baseModel, effortAlreadyMatches {
                    return
                }
                let selectionRequest = directProvider.makeDirectModelSelectionRequest(
                    sessionID: sessionID,
                    baseModelRaw: baseModel,
                    reasoningEffortRaw: resolvedEffort?.rawValue
                )
                // A rejected direct selection preserves the session's current model. The
                // provider owns the acknowledgement wire shape (it changed between grok 1.0.x
                // and the unified 2.0.x agent-host). Fail closed: only a confirmed echo of the
                // requested base model may update local model authority — missing, malformed,
                // or mismatched acknowledgements leave the session's real current model
                // unknown, so local state must not move.
                let selectionBaselineSequence = inboundMessageSequence
                let selectionResponse: RequestResponse
                do {
                    selectionResponse = try await sendRequestResponse(
                        method: selectionRequest.method,
                        params: selectionRequest.params
                    )
                } catch let rejection as ACPDirectModelSelectionRejection {
                    throw ControllerError.requestFailed("Grok Build rejected model '\(canonicalModel)': \(rejection.reason)", code: rejection.code)
                } catch {
                    // Any other throw (timeout, EOF, cancellation, decode failure, other error
                    // response) is an ambiguous post-dispatch outcome: the request may have
                    // been applied.
                    invalidateDirectModelAuthorityAfterAmbiguousOutcome(sessionID: sessionID, snapshotOptions: snapshotOptions)
                    throw error
                }
                let effortConfirmedByAcknowledgement: Bool
                switch directProvider.parseDirectModelSelectionAcknowledgement(
                    selectionResponse.result,
                    for: selectionRequest
                ) {
                case let .confirmed(effortConfirmed):
                    effortConfirmedByAcknowledgement = effortConfirmed
                case let .rejected(reason):
                    // An exclusive rejection is confirmed: the session's current model is
                    // untouched, so local authority stays valid.
                    throw ControllerError.requestFailed("Grok Build rejected model '\(canonicalModel)': \(reason)")
                case let .ambiguous(description):
                    // Ambiguous post-send outcome: the server may or may not have applied
                    // anything, and neither the requested nor the prior model is confirmed.
                    // Invalidate current model/effort authority so stale state can never
                    // short-circuit a corrective selection; the advertised options remain
                    // live and valid.
                    invalidateDirectModelAuthorityAfterAmbiguousOutcome(sessionID: sessionID, snapshotOptions: snapshotOptions)
                    throw ControllerError.protocolViolation(
                        "Grok Build did not confirm model '\(canonicalModel)': \(description)"
                    )
                }
                #if DEBUG
                    await debugSuspendConfigurationMutationPostcheckIfNeeded()
                #endif
                guard hasLiveProviderSession, self.sessionID == sessionID else { throw ControllerError.transportClosed }
                // Never overwrite a different-base report that arrived after this acknowledgement.
                if let reported = discoveredSessionModels,
                   reported.currentModelRaw != baseModel,
                   let reportSequence = reported.currentEffortInboundSequence,
                   reportSequence > selectionResponse.inboundSequence
                {
                    throw ControllerError.protocolViolation("newer ACP configuration state no longer confirms requested model '\(baseModel)'")
                }
                // The selection was already validated as a snapshot member; never append
                // recovery options here — an appended compound would lack effortVariant
                // provenance and later read back as a real base.
                let updatedOptions = discoveredSessionModels?.options
                    ?? host.resolvedModelSnapshot(for: provider.providerID)?.options
                    ?? []
                // A base-only acknowledgement confirms only the base. Preserve effort only
                // from a report that arrived after dispatch and names this acknowledged base;
                // a newer model-only or mode-only snapshot cannot turn old effort into fresh
                // confirmation. An acknowledgement that echoed the exact requested effort
                // confirms it, unless a report for this base arrived after the acknowledgement.
                let reported = discoveredSessionModels
                let reportNamesBase = reported?.currentModelRaw == baseModel
                let hasFreshEffortReport = reportNamesBase
                    && reported?.currentEffortInboundSequence.map { $0 > selectionBaselineSequence } == true
                let hasPostAcknowledgementEffortReport = reportNamesBase
                    && reported?.currentEffortInboundSequence.map { $0 > selectionResponse.inboundSequence } == true
                var updated = ACPDiscoveredSessionModels(
                    options: updatedOptions,
                    currentModelRaw: baseModel,
                    currentEffortRaw: hasFreshEffortReport ? reported?.currentEffortRaw : nil
                )
                if effortConfirmedByAcknowledgement, !hasPostAcknowledgementEffortReport, let resolvedEffort {
                    updated.currentEffortRaw = resolvedEffort.rawValue
                }
                discoveredSessionModels = updated
                publishDiscoveredSessionModelsIfGloballyAuthoritative(updated)
                return
            }
            if provider.providerID == .cursor,
               normalizedCursorModelAlias(model) == host.cursorAutoModelRaw,
               sessionModelConfigOptionID == nil
            {
                return
            }
            if provider.providerID == .devin,
               let entry = host.devinThinkingSelection(for: model)
            {
                // Devin ACP rejects effort-encoded IDs as `model` values: select the advertised
                // family model, then its `thought_level`. The choice is validated against the
                // live session's definition, so an unadvertised effort fails before any prompt.
                try await setSessionModelViaConfigOptionsRPC(entry.advertisedModelRaw, sessionID: sessionID, forceRPC: forceRPC)
                try Task.checkCancellation()
                let report = try await applySessionModelParameterSelectionsSerialized([
                    ACPModelParameterSelection(
                        providerID: .devin,
                        baseModelRaw: entry.advertisedModelRaw,
                        kind: .thinking,
                        configID: entry.configID,
                        valueRaw: entry.choiceRaw
                    )
                ])
                try report.validateNoSkippedSelections()
                return
            }
            try await setSessionModelViaConfigOptionsRPC(model, sessionID: sessionID, forceRPC: forceRPC)
        }
    }

    /// Validation for direct (non-configOptions) model selection: exact/case-insensitive
    /// match against the live session snapshot first, then the warmed persisted registry
    /// (a `session/load` response may legitimately omit model metadata on some providers).
    func canonicalDirectSessionModelOption(
        _ requestedValue: String
    ) throws -> (option: AgentModelOption, options: [AgentModelOption], matchedLiveSnapshot: Bool) {
        if let live = discoveredSessionModels {
            if let match = live.option(matching: requestedValue) {
                return (match, live.options, sessionModelSnapshotHasLiveAuthority)
            }
            throw ControllerError.requestFailed("Grok Build session does not advertise model '\(requestedValue)'.")
        }
        if let warmed = host.resolvedModelSnapshot(for: provider.providerID),
           let match = warmed.option(matching: requestedValue)
        {
            return (match, warmed.options, false)
        }
        throw ControllerError.requestFailed("Grok Build model '\(requestedValue)' is not in the discovered model set. Refresh Grok Build models and retry.")
    }

    func normalizedDirectEffort(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed.lowercased()
    }

    /// Clears current model/effort authority after an ambiguous `session/set_model` outcome
    /// (post-dispatch throw, or a missing/malformed/mixed/mismatched acknowledgement). The
    /// advertised options stay — they came from the live session or warmed registry and are
    /// still the valid advertisement — but nothing about the session's current model or
    /// effort is confirmed anymore. Works for warmed-only sessions too (discoveredSessionModels
    /// may be nil there), and never promotes warmed data to live authority.
    func invalidateDirectModelAuthorityAfterAmbiguousOutcome(sessionID: String, snapshotOptions: [AgentModelOption]) {
        // Shutdown fails pending RPCs. Their catch blocks must not republish a
        // cleared selection over a newer session's catalog.
        guard self.sessionID == sessionID, state != .closing, state != .closed else { return }
        let options = discoveredSessionModels?.options ?? snapshotOptions
        guard !options.isEmpty else { return }
        let cleared = ACPDiscoveredSessionModels(
            options: options,
            currentModelRaw: nil,
            currentEffortRaw: nil
        )
        discoveredSessionModels = cleared
        publishDiscoveredSessionModelsIfGloballyAuthoritative(cleared)
    }

    /// Discovers the model-scoped configuration a provider only advertises after a model
    /// set (OpenCode's `effort` selector), by forcing one verified model-selector mutation
    /// and returning the refreshed session snapshot.
    ///
    /// The forced RPC is the point: OpenCode's bootstrap `session/new` advertises only the
    /// `model` and `mode` selectors, so skipping a "no-op" model set when the requested model
    /// is already current would return bootstrap metadata unchanged and hide `effort`
    /// entirely. The response flows through the same verified mutation path as interactive
    /// selection — there is no second, unverified writer.
    package func discoverSessionModelParameters(for modelRaw: String) async throws -> ACPDiscoveredSessionModels {
        try await configurationMutationMutex.withLock { [weak self] in
            guard let self else { throw CancellationError() }
            return try await discoverSessionModelParametersSerialized(modelRaw)
        }
    }

    func discoverSessionModelParametersSerialized(_ modelRaw: String) async throws -> ACPDiscoveredSessionModels {
        guard let sessionID else {
            throw ControllerError.invalidState(expected: "sessionOpen", actual: state)
        }
        guard state == .sessionOpen else {
            throw ControllerError.invalidState(expected: "sessionOpen", actual: state)
        }
        guard provider.supportsParameterizedModelPicker else {
            throw ControllerError.requestFailed("ACP provider does not advertise a parameterized model picker.")
        }
        let model = modelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw ControllerError.requestFailed("Session model parameter discovery requires a non-empty model.")
        }
        if let sessionModelFailureReason {
            throw ControllerError.protocolViolation("malformed modern model config option: \(sessionModelFailureReason)")
        }
        // Force the selector RPC even when the requested model is already current — see the
        // doc comment on the public operation.
        try await setSessionModelViaConfigOptionsRPC(model, sessionID: sessionID, forceRPC: true)
        guard let snapshot = discoveredSessionModels,
              let currentModelRaw = snapshot.currentModelRaw
        else {
            throw ControllerError.protocolViolation("Session model parameter discovery produced no session snapshot.")
        }
        // Never return metadata belonging to a different model than the one requested.
        guard host.canonicalParameterModelRaw(currentModelRaw, providerID: provider.providerID)
            == host.canonicalParameterModelRaw(model, providerID: provider.providerID)
        else {
            throw ControllerError.protocolViolation(
                "Session model parameter discovery confirmed a different model than requested '\(model)'."
            )
        }
        return snapshot
    }

    /// Sends one verified model-selector mutation over `session/set_config_option` using the
    /// selector ID parsed from `session/new` (`sessionModelConfigOptionID`).
    ///
    /// `forceRPC: true` sends the selector RPC even when the requested value already matches
    /// the session's current model. Interactive selection callers pass `false` to keep the
    /// no-op fast path; model-parameter discovery passes `true` because providers like
    /// OpenCode only advertise model-scoped config options (e.g. `effort`) in response to a
    /// model set, so skipping the RPC would leave discovery blind.
    func setSessionModelViaConfigOptionsRPC(
        _ model: String,
        sessionID: String,
        forceRPC: Bool
    ) async throws {
        guard let sessionModelConfigOptionID else {
            throw ControllerError.requestFailed("ACP runtime does not advertise model switching through configOptions.")
        }
        guard let mappedConfigValue = sessionModelConfigValue(forSelectedModel: model) else {
            throw ControllerError.requestFailed("ACP runtime does not advertise a safe config value for selected model '\(model)'.")
        }
        let configValue = try canonicalSessionModelValue(mappedConfigValue)
        if configValue != model {
            log("Mapping selected model \(model) to ACP config value \(configValue)")
        }
        if !forceRPC, discoveredSessionModels?.currentModelRaw == configValue {
            return
        }
        let response = try await sendRequestResponse(
            method: "session/set_config_option",
            params: [
                "sessionId": sessionID,
                "configId": sessionModelConfigOptionID,
                "value": configValue
            ]
        )
        try await applyVerifiedConfigOptionsMutationResponse(
            response,
            requiredModeValue: nil,
            requiredModelValue: configValue
        )
    }

    package func setSessionMode(_ modeID: String) async throws {
        try await configurationMutationMutex.withLock { [weak self] in
            guard let self else { throw CancellationError() }
            try await setSessionModeSerialized(modeID)
        }
    }

    package func applySessionModelParameterSelections(
        _ selections: [ACPModelParameterSelection]
    ) async throws -> ACPModelParameterApplicationReport {
        try await configurationMutationMutex.withLock { [weak self] in
            guard let self else { throw CancellationError() }
            return try await applySessionModelParameterSelectionsSerialized(selections)
        }
    }

    func applySessionModelParameterSelectionsSerialized(
        _ selections: [ACPModelParameterSelection]
    ) async throws -> ACPModelParameterApplicationReport {
        guard let sessionID else {
            throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
        }
        guard state == .sessionOpen || state == .promptRunning else {
            throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
        }
        guard provider.supportsParameterizedModelPicker else {
            return .init(applied: [], skipped: selections)
        }

        let normalized = host.normalizedModelParameterSelections(selections).sorted {
            if $0.kind.sortOrder != $1.kind.sortOrder {
                return $0.kind.sortOrder < $1.kind.sortOrder
            }
            return $0.configID < $1.configID
        }
        typealias PendingSelection = (
            selection: ACPModelParameterSelection,
            currentModelRaw: String,
            definition: ACPModelParameterDefinition,
            choice: ACPModelParameterChoice
        )
        var pending: [PendingSelection] = []
        var alreadyCurrent: [ACPModelParameterSelection] = []
        var skipped: [ACPModelParameterSelection] = []

        // Resolve the complete batch before sending any parameter mutation. A stale or
        // unsupported selection makes the run fail closed; applying earlier valid entries first
        // would leave the provider partially configured even though no prompt is submitted.
        for selection in normalized {
            guard selection.providerID == provider.providerID,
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
                  }),
                  let definition = parameterSet.definition(kind: selection.kind),
                  host.parameterIdentityMatches(
                      selection,
                      providerID: provider.providerID,
                      baseModelRaw: parameterSet.baseModelRaw,
                      kind: definition.kind
                  ),
                  let choice = definition.choice(matching: selection.valueRaw)
            else {
                skipped.append(selection)
                continue
            }
            if definition.currentValueRaw == choice.rawValue {
                alreadyCurrent.append(selection)
            } else {
                pending.append((selection, currentModel, definition, choice))
            }
        }

        guard skipped.isEmpty else {
            return .init(applied: [], alreadyCurrent: alreadyCurrent, skipped: skipped)
        }

        var applied: [ACPModelParameterSelection] = []
        for resolved in pending {
            let response = try await sendRequestResponse(
                method: "session/set_config_option",
                params: [
                    "sessionId": sessionID,
                    "configId": resolved.definition.configID,
                    "value": resolved.choice.rawValue
                ]
            )
            try await applyVerifiedConfigOptionsMutationResponse(
                response,
                requiredModeValue: nil,
                requiredModelValue: nil,
                requiredParameter: (resolved.definition.configID, resolved.choice.rawValue)
            )
            applied.append(.init(
                providerID: resolved.selection.providerID,
                baseModelRaw: resolved.currentModelRaw,
                kind: resolved.selection.kind,
                configID: resolved.definition.configID,
                valueRaw: resolved.choice.rawValue
            ))
        }
        return .init(applied: applied, alreadyCurrent: alreadyCurrent, skipped: [])
    }

    func setSessionModeSerialized(_ modeID: String) async throws {
        guard let sessionID else {
            throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
        }
        let trimmedModeID = modeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModeID.isEmpty else { return }
        guard state == .sessionOpen || state == .promptRunning else {
            throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
        }
        // Installed agy already owns Yolo at launch; not every version advertises a mode selector.
        if antigravityLaunchedWithYolo, trimmedModeID == "yolo" { return }
        guard let snapshot = sessionModeSnapshot else {
            if let sessionModeFailureReason {
                throw ControllerError.protocolViolation("malformed modern session mode config option: \(sessionModeFailureReason)")
            }
            if trimmedModeID.caseInsensitiveCompare("default") == .orderedSame {
                return
            }
            throw ControllerError.requestFailed("ACP runtime does not advertise a modern session mode configOptions selector.")
        }
        let requestedMode = if provider.providerID == .antigravity,
                               ["auto_edit", "yolo"].contains(trimmedModeID),
                               !snapshot.availableValues.contains(trimmedModeID),
                               snapshot.availableValues.contains("accept-edits")
        {
            "accept-edits"
        } else {
            trimmedModeID
        }
        let canonicalModeID = try canonicalSessionModeValue(requestedMode, in: snapshot)
        if snapshot.currentValue == canonicalModeID {
            return
        }

        let response = try await sendRequestResponse(
            method: "session/set_config_option",
            params: [
                "sessionId": sessionID,
                "configId": snapshot.configID,
                "value": canonicalModeID
            ]
        )
        try await applyVerifiedConfigOptionsMutationResponse(
            response,
            requiredModeValue: canonicalModeID,
            requiredModelValue: nil
        )
    }

    package enum OverseerPermissionResponseResult: Equatable {
        case submitted
        /// The request vanished or authorization failed at the final check. Nothing was sent.
        case notSubmitted
        /// No genuine one-time option exists for the requested decision. Nothing was sent.
        case noOneTimeOption
        case failed
    }

    /// Explicit observer answer under **Answer prompts**, strictly scoped to this one request.
    ///
    /// Accept selects only a genuine one-time allow option; decline selects only a one-time reject
    /// and otherwise reports `cancelled`, never a persistent reject; cancel reports `cancelled`.
    /// Session-wide decisions are refused. `authorize` is the final suspension point before sending.
    package func respondToPermissionRequestForOverseer(
        id: String,
        decision: AgentApprovalDecision,
        authorize: @MainActor @Sendable () async -> Bool
    ) async -> OverseerPermissionResponseResult {
        guard let storageKey = permissionStorageKeyByApprovalID[id],
              let initial = pendingPermissionRequests[storageKey]
        else { return .notSubmitted }
        let options = initial.options.map { (optionID: $0.optionID, kind: $0.kind) }
        let selectedOptionID: String?
        switch decision {
        case .accept:
            guard let optionID = host.permissionOneTimeAllow(
                options: options,
                providerID: provider.providerID
            ) else { return .noOneTimeOption }
            selectedOptionID = optionID
        case .decline:
            selectedOptionID = host.permissionOneTimeReject(options: options)
        case .cancel:
            selectedOptionID = nil
        case .acceptForSession, .acceptWithExecpolicyAmendment:
            return .noOneTimeOption
        }
        guard await authorize(),
              permissionStorageKeyByApprovalID[id] == storageKey,
              let pending = pendingPermissionRequests[storageKey],
              pending.request.id == initial.request.id
        else { return .notSubmitted }
        do {
            if let selectedOptionID {
                try sendPermissionSelectionResponse(id: pending.rpcID, optionID: selectedOptionID)
            } else {
                try sendJSONLine([
                    "jsonrpc": "2.0",
                    "id": pending.rpcID.jsonValue,
                    "result": ["outcome": ["outcome": "cancelled"]]
                ])
            }
            removePendingPermissionRequest(approvalID: id)
            return .submitted
        } catch {
            log("Failed to submit Overseer ACP permission response: \(error.localizedDescription)")
            return .failed
        }
    }

    /// Validate the owning run after a mode change, then check the provider's
    /// live mode and the same pending approval immediately before writing.
    package func respondToPendingPermissionAfterModeChange(
        id: String, expectedID: UUID, authorize: @Sendable () async -> Bool
    ) async -> Bool {
        guard let key = permissionStorageKeyByApprovalID[id],
              pendingPermissionRequests[key]?.request.id == expectedID,
              await authorize(), state == .promptRunning,
              permissionStorageKeyByApprovalID[id] == key,
              let pending = pendingPermissionRequests[key], pending.request.id == expectedID
        else { return false }
        if provider.providerID == .cursor { return respondToPendingPermissionRequestForFullAccess(id: id) }
        guard provider.providerID == .openCode,
              sessionModeSnapshot?.currentValue == OpenCodeAgentConfig.managedFullAccessSessionModeID,
              let option = preferredAllowOptionID(for: pending.options, sessionScoped: true)
        else { return false }
        do {
            try sendPermissionSelectionResponse(id: pending.rpcID, optionID: option)
            removePendingPermissionRequest(approvalID: id)
            return true
        } catch {
            log("Failed to respond to pending OpenCode permission request: \(error.localizedDescription)")
            return false
        }
    }

    /// Applying full access to an already surfaced prompt uses the same per-request
    /// policy as a new request. Ineligible prompts remain available for manual approval.
    @discardableResult
    package func respondToPendingPermissionRequestForFullAccess(id: String) -> Bool {
        guard state == .promptRunning,
              let storageKey = permissionStorageKeyByApprovalID[id],
              let pending = pendingPermissionRequests[storageKey],
              let optionID = fullAccessAutoApprovalOptionID(for: pending.options)
        else { return false }
        // No suspension between checking the current flag/request and sending: the
        // actor owns both, so preference changes and cancellation cannot interleave.
        do {
            try sendPermissionSelectionResponse(id: pending.rpcID, optionID: optionID)
            removePendingPermissionRequest(approvalID: id)
            return true
        } catch {
            log("Failed to apply full access to pending ACP permission request: \(error.localizedDescription)")
            return false
        }
    }

    package func respondToPermissionRequest(
        id: String,
        decision: AgentApprovalDecision
    ) async {
        guard let pending = removePendingPermissionRequest(approvalID: id) else {
            return
        }
        let result: [String: Any] = switch decision {
        case .cancel:
            [
                "outcome": [
                    "outcome": "cancelled"
                ]
            ]
        case .accept, .acceptForSession, .acceptWithExecpolicyAmendment:
            if let optionID = preferredAllowOptionID(
                for: pending.options,
                sessionScoped: decision != .accept
            ) {
                ["outcome": ["outcome": "selected", "optionId": optionID]]
            } else {
                ["outcome": ["outcome": "cancelled"]]
            }
        case .decline:
            if let optionID = preferredRejectOptionID(for: pending.options) {
                [
                    "outcome": [
                        "outcome": "selected",
                        "optionId": optionID
                    ]
                ]
            } else {
                [
                    "outcome": [
                        "outcome": "cancelled"
                    ]
                ]
            }
        }

        do {
            try sendJSONLine([
                "jsonrpc": "2.0",
                "id": pending.rpcID.jsonValue,
                "result": result
            ])
        } catch {
            let message = "Failed to submit ACP approval decision: \(error.localizedDescription)"
            emit(.stream(AIStreamResult(
                type: "error",
                text: message
            )))
            failPendingRequests(with: ControllerError.requestFailed(message))
            emitTerminal(state: .failed, errorText: message)
            if state != .closing, state != .closed {
                state = .failed
            }
        }
    }

    package func cancelPrompt() async {
        if let held = heldSteeringReplacement {
            heldSteeringReplacement = nil
            if let terminal = held.heldTerminal {
                emitTerminal(state: terminal.state, errorText: terminal.errorText)
            }
        }
        guard sessionID != nil else { return }
        do {
            try sendSessionCancelNotification()
        } catch {
            log("ACP cancel send failed: \(error.localizedDescription)")
        }
        cancelPendingPermissionRequestsLocally()
    }

    #if DEBUG
        package func debugPromptSettlementWaiterCount() -> Int {
            promptSettlementWaitersByTurnID.values.reduce(0) { $0 + $1.count }
        }
    #endif

    package func abandonSteeringReplacement(token: SteeringReplacementToken) {
        guard let held = heldSteeringReplacement, held.token == token else { return }
        heldSteeringReplacement = nil
        if let terminal = held.heldTerminal {
            emitTerminal(state: terminal.state, errorText: terminal.errorText)
        }
    }

    package func interruptActivePromptForSteering(timeoutSeconds: TimeInterval = 15) async throws {
        _ = try await interruptActivePromptForSteering(
            timeoutSeconds: timeoutSeconds,
            replacementBatchID: nil
        )
    }

    package func interruptActivePromptForSteering(
        timeoutSeconds: TimeInterval = 15,
        replacementBatchID: UUID?
    ) async throws -> SteeringInterruptDisposition {
        guard sessionID != nil else {
            throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
        }
        // A turn the provider failed while keeping its session has already ended its run; steering
        // into that run is refused, as after any failed turn. The next run's turn clears this.
        guard !lastPromptFailurePreservedSession else {
            throw ControllerError.invalidState(expected: "a turn still in progress", actual: state)
        }
        #if DEBUG
            if testHoldNextSteeringInterrupt {
                testHoldNextSteeringInterrupt = false
                testSteeringInterruptEntered = true
                testSteeringInterruptEntryWaiter?.resume()
                testSteeringInterruptEntryWaiter = nil
                await withCheckedContinuation { testSteeringInterruptGate = $0 }
            }
        #endif
        log("ACP steering interrupt requested state=\(state.rawValue) hasActiveTurn=\(activePromptTurnID != nil)")

        if let promptTurnID = activePromptTurnID {
            guard state == .promptRunning || state == .sessionOpen else {
                throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
            }
            let token = replacementBatchID.map {
                SteeringReplacementToken(predecessorPromptTurnID: promptTurnID, replacementBatchID: $0)
            }
            if let token {
                heldSteeringReplacement = HeldSteeringReplacement(token: token, heldTerminal: nil)
            }
            do {
                if state == .promptRunning {
                    log("ACP steering interrupt sending session/cancel turn=\(promptTurnID)")
                    try sendSessionCancelNotification()
                } else {
                    log("ACP steering interrupt waiting stale active turn=\(promptTurnID) state=\(state.rawValue)")
                }
                cancelPendingPermissionRequestsLocally()
                try await waitForPromptSettlement(turnID: promptTurnID, timeoutSeconds: timeoutSeconds)
            } catch {
                if let token {
                    abandonSteeringReplacement(token: token)
                }
                throw error
            }
            if activePromptTurnID == promptTurnID {
                log("ACP steering interrupt clearing settled turn still marked active turn=\(promptTurnID) state=\(state.rawValue)")
                settlePromptTurn(promptTurnID, result: .success(()))
            }
            log("ACP steering interrupt prompt settled turn=\(promptTurnID) state=\(state.rawValue) hasActiveTurn=\(activePromptTurnID != nil)")
            guard state != .closing, state != .closed, state != .failed else {
                if let token {
                    abandonSteeringReplacement(token: token)
                }
                throw ControllerError.transportClosed
            }
            if let token {
                if let held = heldSteeringReplacement, held.token == token {
                    if held.heldTerminal?.state == .completed {
                        abandonSteeringReplacement(token: token)
                        if state == .promptRunning {
                            state = .sessionOpen
                        }
                        return .predecessorCompleted
                    }
                    resetPerTurnStateForSteeringPrompt()
                    if state == .promptRunning {
                        state = .sessionOpen
                    }
                    return .interrupted(token)
                }
                // Token was cleared while awaiting settlement (e.g. Stop or process-wide failure).
                if state == .promptRunning {
                    state = .sessionOpen
                }
                return .predecessorCompleted
            }
            resetPerTurnStateForSteeringPrompt()
            if state == .promptRunning {
                state = .sessionOpen
            }
            return .predecessorCompleted
        }

        guard state == .sessionOpen || state == .promptRunning else {
            throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
        }
        if state == .promptRunning {
            log("ACP steering interrupt found promptRunning without active turn; resetting state for steering")
            state = .sessionOpen
        } else {
            log("ACP steering interrupt skipped; controller already sessionOpen")
        }
        if replacementBatchID == nil {
            resetPerTurnStateForSteeringPrompt()
            return .predecessorCompleted
        }
        if !didEmitTerminal {
            resetPerTurnStateForSteeringPrompt()
            return .readyWithoutPredecessor
        }
        return .predecessorCompleted
    }

    func sendSessionCancelNotification() throws {
        guard let sessionID else { return }
        try sendJSONLine([
            "jsonrpc": "2.0",
            "method": "session/cancel",
            "params": [
                "sessionId": sessionID
            ]
        ])
    }

    @discardableResult
    func removePendingPermissionRequest(approvalID: String) -> PendingPermissionRequest? {
        guard let storageKey = permissionStorageKeyByApprovalID.removeValue(forKey: approvalID) else { return nil }
        return pendingPermissionRequests.removeValue(forKey: storageKey)
    }

    func cancelPendingPermissionRequestsLocally() {
        let pending = pendingPermissionRequests.values
        pendingPermissionRequests.removeAll()
        permissionStorageKeyByApprovalID.removeAll()
        for request in pending {
            do {
                try sendJSONLine([
                    "jsonrpc": "2.0",
                    "id": request.rpcID.jsonValue,
                    "result": [
                        "outcome": [
                            "outcome": "cancelled"
                        ]
                    ]
                ])
            } catch {
                log("Failed to cancel ACP permission request \(request.rpcID.displayValue): \(error.localizedDescription)")
            }
            emit(.approvalCancelled(request.request.requestID))
        }
    }

    func resetPerTurnStateForSteeringPrompt() {
        didEmitTerminal = false
        eventStreamFinished = false
        suppressSessionLoadReplayUpdates = false
    }

    func waitForPromptSettlement(turnID: UUID, timeoutSeconds: TimeInterval) async throws {
        guard activePromptTurnID == turnID else { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                guard let self else { throw ControllerError.transportClosed }
                try await waitForPromptSettlement(turnID: turnID)
            }
            group.addTask { [launchDescription, diagnosticHint = timeoutDiagnosticHint()] in
                let duration = UInt64((timeoutSeconds * 1_000_000_000).rounded())
                try await Task.sleep(nanoseconds: duration)
                throw ControllerError.requestTimedOut(
                    method: "session/cancel",
                    timeoutSeconds: timeoutSeconds,
                    launchDescription: launchDescription,
                    diagnosticHint: diagnosticHint
                )
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    func waitForPromptSettlement(turnID: UUID) async throws {
        guard activePromptTurnID == turnID else { return }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if activePromptTurnID != turnID {
                    continuation.resume(returning: ())
                    return
                }
                promptSettlementWaitersByTurnID[turnID, default: []].append(
                    PromptSettlementWaiter(id: waiterID, continuation: continuation)
                )
            }
        } onCancel: {
            Task { await self.cancelPromptSettlementWaiter(turnID: turnID, waiterID: waiterID) }
        }
    }

    func cancelPromptSettlementWaiter(turnID: UUID, waiterID: UUID) {
        guard var waiters = promptSettlementWaitersByTurnID[turnID],
              let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let waiter = waiters.remove(at: index)
        promptSettlementWaitersByTurnID[turnID] = waiters.isEmpty ? nil : waiters
        waiter.continuation.resume(throwing: CancellationError())
    }

    func failAllPromptSettlementWaiters(with error: Error) {
        activePromptTurnID = nil
        let waiters = promptSettlementWaitersByTurnID.values.flatMap(\.self)
        promptSettlementWaitersByTurnID.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: error)
        }
    }

    func retireSupersededPromptRequest(with disposition: SupersededPromptFailure) {
        // A live provider may never settle the earlier prompt. Release its caller at
        // the successor's terminal, but still recognize a late reply by its exact RPC ID.
        guard let key = supersededPromptRequestKey else { return }
        supersededPromptRequestKey = nil
        guard let request = pendingRequests.removeValue(forKey: key) else { return }
        retiredPromptRequestKeys.insert(key)
        request.timeoutTask?.cancel()
        request.continuation.resume(throwing: disposition)
    }

    func settlePromptTurn(_ turnID: UUID, result: Result<Void, Error>) {
        if supersededPromptTurnID == turnID {
            supersededPromptTurnID = nil
            supersededPromptRequestKey = nil
        }
        if activePromptTurnID == turnID {
            activePromptTurnID = nil
            activePromptRequestKey = nil
        }
        let waiters = promptSettlementWaitersByTurnID.removeValue(forKey: turnID) ?? []
        for waiter in waiters {
            switch result {
            case .success:
                waiter.continuation.resume(returning: ())
            case let .failure(error):
                waiter.continuation.resume(throwing: error)
            }
        }
    }

    package func shutdown() async {
        #if DEBUG
            debugResumeConfigurationMutationPostcheck()
        #endif
        if let shutdownTask {
            log("Joining ACP controller shutdown")
            await shutdownTask.value
            return
        }
        guard state != .closed else { return }
        state = .closing
        // The original producer is retained before the first suspension. Cancellation of a
        // caller must not turn `.closing` into a false completion acknowledgement.
        let task = Task { await self.performShutdown() }
        shutdownTask = task
        await task.value
    }

    func performShutdown() async {
        await oracleRequestContext?.heartbeat?.stop()
        recentDevinToolCalls.removeAll()
        recentDevinToolCallIDs.removeAll()
        promptImagesSupported = false
        log("Shutting down ACP controller")

        await cancelPrompt()
        failAllPromptSettlementWaiters(with: ControllerError.transportClosed)
        failPendingRequests(with: ControllerError.transportClosed)

        stdoutChannel?.finish()
        stderrChannel?.finish()
        stdoutConsumerTask?.cancel()
        stderrConsumerTask?.cancel()
        processWaitTask?.cancel()

        if let process {
            process.stdout.readabilityHandler = nil
            process.stderr.readabilityHandler = nil
            process.stdin?.closeFile()
            _ = await ProcessTermination.terminateAndReap(pid: process.pid, processGroupID: process.processGroupID)
        }

        await clearExpectedAgentPIDIfNeeded()
        await cleanupLaunchArtifacts()
        await host.finishControllerResources()

        stdoutChannel = nil
        stderrChannel = nil
        stdoutConsumerTask = nil
        stderrConsumerTask = nil
        processWaitTask = nil
        process = nil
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
        sessionID = nil
        suppressSessionLoadReplayUpdates = false
        state = .closed
        finishEventsIfNeeded()
    }
}
