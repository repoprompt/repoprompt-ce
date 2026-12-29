import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext

extension AgentRunMCPToolService {
    func decoratedRunValue(
        snapshot: AgentRunMCPSnapshot,
        workflow: AgentWorkflowDefinition? = nil,
        delivery: AgentModeViewModel.MCPInstructionDispatch? = nil,
        wakeReason: AgentRunSessionStore.WakeReason? = nil,
        warning: String? = nil,
        steeringMessage: String? = nil,
        isDispatchReceipt: Bool = false
    ) -> Value {
        var object = snapshot.asObject()
        if let warning = warning?.trimmingCharacters(in: .whitespacesAndNewlines), !warning.isEmpty {
            object["warning"] = .string(warning)
        }
        if let workflow {
            object["workflow_id"] = .string(workflow.id)
            object["workflow_name"] = .string(workflow.displayName)
        }
        if let meta = metadataObject(for: snapshot, delivery: delivery, wakeReason: wakeReason) {
            object["_meta"] = .object(meta)
        } else if isDispatchReceipt, snapshot.status.isTerminal, let delivery,
                  [.queuedFollowUp, .queuedClaudeInterrupt, .queuedACPInterrupt].contains(delivery)
        {
            // The predecessor can finish between accepting an instruction and
            // taking the immediate snapshot. Its answer is not the queued reply.
            object["_meta"] = .object(["delivery": .string(delivery.rawValue)])
            AgentRunMCPSnapshot.removeAssistantText(from: &object)
        }
        // After a steer dispatch into an active run, the assistant_text is from the
        // *previous* turn and would confuse the caller into thinking the steer produced
        // no new output.  Strip it so the caller sees a clean "instruction accepted" response.
        if !snapshot.status.isTerminal,
           delivery?.isActiveRunDispatch == true || wakeReason?.suppressesAssistantPreview == true
        {
            AgentRunMCPSnapshot.removeAssistantText(from: &object)
        }
        if wakeReason == .steeringRequested {
            object["status_text"] = .string("Wait interrupted by a new steering instruction; the agent run is still running.")
            var wait: [String: Value] = [
                "result": .string("interrupted_by_steering"),
                "instruction": .string(agentRunSteeringWakeNote)
            ]
            if let steeringMessage {
                wait["steering_message"] = .string(steeringMessage)
            }
            object["wait"] = .object(wait)
        }
        return .object(object)
    }

    nonisolated func decoratedMultiWaitValue(
        snapshot: AgentRunMCPSnapshot,
        sessionIDs: [UUID],
        result: String,
        snapshots: [AgentRunMCPSnapshot]? = nil,
        pendingSessionIDs: [UUID]? = nil
    ) -> Value {
        var object = snapshot.asObject()
        object["_meta"] = .object(["wait_result": .string(result)])
        object["wait"] = .object([
            "mode": .string("any"),
            "result": .string(result),
            "winner_session_id": result == "timed_out" || result == "startup_pending" || result == "expired" || result == "superseded"
                ? .null : .string(snapshot.sessionID.uuidString),
            "session_ids": .array(sessionIDs.map { .string($0.uuidString) }),
            "waited_count": .int(sessionIDs.count),
            "pending_session_ids": .array(
                (pendingSessionIDs ?? sessionIDs.filter { $0 != snapshot.sessionID }).map { .string($0.uuidString) }
            ),
            "instruction": .null
        ])
        if let snapshots {
            object["snapshots"] = .array(snapshots.map { .object($0.asObject()) })
        }
        return .object(object)
    }

    nonisolated func decoratedMultiWaitSupersededValue(
        snapshot: AgentRunMCPSnapshot,
        sessionIDs: [UUID],
        snapshots: [AgentRunMCPSnapshot],
        pendingSessionIDs: [UUID]
    ) -> Value {
        let value = decoratedMultiWaitValue(
            snapshot: snapshot,
            sessionIDs: sessionIDs,
            result: "superseded",
            snapshots: snapshots,
            pendingSessionIDs: pendingSessionIDs
        )
        guard var object = value.objectValue else { return value }
        var meta = object["_meta"]?.objectValue ?? [:]
        meta["wake_reason"] = .string("superseded_turn")
        object["_meta"] = .object(meta)
        return .object(object)
    }

    nonisolated func decoratedMultiPollValue(
        sessionIDs: [UUID],
        snapshots: [AgentRunMCPSnapshot],
        overseers: [UUID: Value] = [:]
    ) -> Value {
        let interestingIDs = snapshots.filter { isInterestingSnapshot($0) }.map(\.sessionID)
        let runningIDs = snapshots.filter { $0.status == .running }.map(\.sessionID)
        let terminalIDs = snapshots.filter(\.status.isTerminal).map(\.sessionID)
        return .object([
            "poll": .object([
                "mode": .string("many"),
                "session_ids": .array(sessionIDs.map { .string($0.uuidString) }),
                "polled_count": .int(sessionIDs.count),
                "interesting_session_ids": .array(interestingIDs.map { .string($0.uuidString) }),
                "running_session_ids": .array(runningIDs.map { .string($0.uuidString) }),
                "terminal_session_ids": .array(terminalIDs.map { .string($0.uuidString) })
            ]),
            "snapshots": .array(snapshots.map {
                var object = $0.asObject()
                if let overseer = overseers[$0.sessionID] { object["overseer"] = overseer }
                return .object(object)
            })
        ])
    }

    func metadataObject(
        for snapshot: AgentRunMCPSnapshot,
        delivery: AgentModeViewModel.MCPInstructionDispatch?,
        wakeReason: AgentRunSessionStore.WakeReason?
    ) -> [String: Value]? {
        guard !snapshot.status.isTerminal else { return nil }
        var metadata: [String: Value] = [:]
        if let delivery {
            switch delivery {
            case .queuedFollowUp, .queuedClaudeInterrupt, .queuedACPInterrupt, .deliveredIntoWaitingContinuation, .dispatchedCodexTurn:
                metadata["delivery"] = .string(delivery.rawValue)
            case .startedRun:
                break
            }
        }
        if let wakeReason {
            metadata["wake_reason"] = .string(wakeReason.rawValue)
            if wakeReason == .steeringRequested {
                metadata["note"] = .string(agentRunSteeringWakeNote)
            }
        }
        return metadata.isEmpty ? nil : metadata
    }

    func wakeReason(from object: [String: Value]) -> AgentRunSessionStore.WakeReason? {
        guard let raw = object["_meta"]?.objectValue?["wake_reason"]?.stringValue else { return nil }
        return AgentRunSessionStore.WakeReason(rawValue: raw)
    }

    func steeringMessage(from object: [String: Value]) -> String? {
        object["wait"]?.objectValue?["steering_message"]?.stringValue
    }

    func snapshot(from object: [String: Value]) throws -> AgentRunMCPSnapshot {
        guard let sessionIDRaw = object["session_id"]?.stringValue,
              let sessionID = UUID(uuidString: sessionIDRaw),
              let statusRaw = object["status"]?.stringValue,
              let status = AgentRunMCPSnapshot.Status(rawValue: statusRaw)
        else {
            throw MCPError.internalError("Agent run snapshot identity or status was malformed.")
        }
        let session = object["session"]?.objectValue
        let agent = object["agent"]?.objectValue
        let runID = object["run_id"]?.stringValue.flatMap(UUID.init(uuidString:))
        let interaction: AgentRunMCPSnapshot.Interaction?
        if let rawInteraction = object["interaction"] {
            guard let interactionObject = rawInteraction.objectValue else {
                throw MCPError.internalError("Agent run snapshot interaction was malformed.")
            }
            interaction = try self.interaction(from: interactionObject)
        } else {
            interaction = nil
        }
        let hookGate: AgentRunMCPSnapshot.HookGate?
        if let rawHookGate = object["hook_gate"] {
            guard let hookGateObject = rawHookGate.objectValue,
                  let decodedHookGate = self.hookGate(from: hookGateObject)
            else {
                throw MCPError.internalError("Agent run snapshot hook gate was malformed.")
            }
            hookGate = decodedHookGate
        } else {
            hookGate = nil
        }
        let updatedAt = object["updated_at"]?.stringValue.flatMap(Self.timestampFormatter.date(from:)) ?? Date()
        let tabID = (session?["context_id"] ?? session?["tab_id"])?.stringValue.flatMap(UUID.init(uuidString:))
        let parentSessionID = session?["parent_session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
        let failureReason = object["failure_reason"]?.stringValue.flatMap(AgentRunMCPSnapshot.FailureReason.init(rawValue:))
        let worktreeBindings = try worktreeBindings(from: object)
        let activeWorktreeMerges = try activeWorktreeMerges(from: object)
        let modelParameterSelections = try modelParameterSelections(from: agent)
        // An absent state key with no bindings means the producer did not publish binding
        // knowledge (legacy or resident/expired payload); never infer `unbound` from it.
        let worktreeBindingState = object["worktree_binding_state"]?.stringValue
            .flatMap(AgentRunMCPSnapshot.WorktreeBindingState.init(rawValue:))
            ?? (worktreeBindings.isEmpty ? .unknown : nil)
        let parentIsWorktreeBound = object["parent_worktree_bound"]?.boolValue
        // Keep the published truncation state explicitly: a bounded preview may be shorter than
        // the cap (byte-only truncation, oversized grapheme), so it cannot be re-derived.
        let assistantPreview = object["assistant_text"]?.stringValue
        let assistantPreviewTotalCharacters = object["assistant_text_truncated"]?.boolValue == true
            ? object["assistant_text_characters"]?.intValue ?? assistantPreview?.count
            : nil
        return AgentRunMCPSnapshot(
            sessionID: sessionID,
            runID: runID,
            tabID: tabID,
            sessionName: session?["name"]?.stringValue,
            agentRaw: agent?["id"]?.stringValue,
            agentDisplayName: agent?["name"]?.stringValue,
            modelRaw: agent?["model"]?.stringValue,
            reasoningEffortRaw: agent?["reasoning_effort"]?.stringValue,
            modelParameterSelections: modelParameterSelections,
            status: status,
            statusText: object["status_text"]?.stringValue,
            latestAssistantPreview: assistantPreview,
            latestAssistantPreviewTotalCharacters: assistantPreviewTotalCharacters,
            interaction: interaction,
            hookGate: hookGate,
            transcriptItemCount: object["transcript_item_count"]?.intValue ?? 0,
            updatedAt: updatedAt,
            parentSessionID: parentSessionID,
            failureReason: failureReason,
            worktreeBindings: worktreeBindings,
            appActiveWorktreeMerges: activeWorktreeMerges,
            worktreeBindingState: worktreeBindingState,
            parentIsWorktreeBound: parentIsWorktreeBound
        )
    }

    func modelParameterSelections(
        from agent: [String: Value]?
    ) throws -> [AgentRunMCPSnapshot.ModelParameterSelection] {
        guard let raw = agent?["model_parameters"] else { return [] }
        guard let values = raw.arrayValue else {
            throw MCPError.internalError("Agent run snapshot model parameters were malformed.")
        }
        return try values.enumerated().map { index, value in
            guard let object = value.objectValue,
                  let providerID = object["provider_id"]?.stringValue,
                  let baseModelRaw = object["base_model"]?.stringValue,
                  let kind = object["kind"]?.stringValue,
                  let configID = object["config_id"]?.stringValue,
                  let valueRaw = object["value"]?.stringValue
            else {
                throw MCPError.internalError(
                    "Agent run snapshot model_parameters[\(index)] was malformed."
                )
            }
            return AgentRunMCPSnapshot.ModelParameterSelection(
                providerID: providerID,
                baseModelRaw: baseModelRaw,
                kind: kind,
                configID: configID,
                valueRaw: valueRaw
            )
        }
    }

    func hookGate(from object: [String: Value]) -> AgentRunMCPSnapshot.HookGate? {
        guard let statusRaw = object["status"]?.stringValue,
              let status = AgentRunMCPSnapshot.HookGate.Status(rawValue: statusRaw),
              let approvedHookCount = object["approved_hook_count"]?.intValue,
              let resolvedAtRaw = object["resolved_at"]?.stringValue,
              let resolvedAt = Self.timestampFormatter.date(from: resolvedAtRaw)
        else {
            return nil
        }
        let skippedHookCount: Int?
        if let rawSkippedHookCount = object["skipped_hook_count"] {
            guard let decodedSkippedHookCount = rawSkippedHookCount.intValue else {
                return nil
            }
            skippedHookCount = decodedSkippedHookCount
        } else {
            skippedHookCount = nil
        }
        return .init(
            status: status,
            approvedHookCount: approvedHookCount,
            skippedHookCount: skippedHookCount,
            resolvedAt: resolvedAt
        )
    }

    func activeWorktreeMerges(from object: [String: Value]) throws -> [AgentSessionWorktreeMergeSummary] {
        guard let rawValue = object["active_worktree_merges"] else { return [] }
        guard let values = rawValue.arrayValue else {
            throw MCPError.internalError("Agent run snapshot active worktree merges were malformed.")
        }
        return try values.map { value in
            guard let object = value.objectValue,
                  let id = object["id"]?.stringValue,
                  let statusRaw = object["status"]?.stringValue,
                  let status = AgentSessionWorktreeMergeOperation.Status(rawValue: statusRaw),
                  let repositoryID = object["repository_id"]?.stringValue,
                  let repoKey = object["repo_key"]?.stringValue,
                  let sourceWorktreeID = object["source_worktree_id"]?.stringValue,
                  let sourceLabel = object["source_label"]?.stringValue,
                  let sourcePath = object["source_path"]?.stringValue,
                  let targetWorktreeID = object["target_worktree_id"]?.stringValue,
                  let targetLabel = object["target_label"]?.stringValue,
                  let targetPath = object["target_path"]?.stringValue,
                  let updatedAtRaw = object["updated_at"]?.stringValue,
                  let updatedAt = Self.timestampFormatter.date(from: updatedAtRaw)
            else {
                throw MCPError.internalError("Agent run snapshot active worktree merge was malformed.")
            }
            return AgentSessionWorktreeMergeSummary(
                id: id,
                status: status,
                sourceWorktreeID: sourceWorktreeID,
                sourceLabel: sourceLabel,
                sourceBranch: object["source_branch"]?.stringValue,
                sourcePath: sourcePath,
                targetWorktreeID: targetWorktreeID,
                targetLabel: targetLabel,
                targetBranch: object["target_branch"]?.stringValue,
                targetPath: targetPath,
                repositoryID: repositoryID,
                repoKey: repoKey,
                conflictFileCount: object["conflict_file_count"]?.intValue ?? 0,
                updatedAt: updatedAt
            )
        }
    }

    func worktreeBindings(from object: [String: Value]) throws -> [AgentRunMCPSnapshot.WorktreeBinding] {
        if let rawValue = object["worktree_bindings"] {
            guard let values = rawValue.arrayValue else {
                throw MCPError.internalError("Agent run snapshot worktree bindings were malformed.")
            }
            return try values.map { value in
                guard let object = value.objectValue,
                      let binding = worktreeBinding(from: object)
                else {
                    throw MCPError.internalError("Agent run snapshot worktree binding was malformed.")
                }
                return binding
            }
        }
        if let object = object["worktree"]?.objectValue,
           let binding = worktreeBinding(from: object)
        {
            return [binding]
        }
        return []
    }

    func worktreeBinding(from object: [String: Value]) -> AgentRunMCPSnapshot.WorktreeBinding? {
        guard let id = object["id"]?.stringValue,
              let repositoryID = object["repository_id"]?.stringValue,
              let repoKey = object["repo_key"]?.stringValue,
              let logicalRootPath = object["logical_root_path"]?.stringValue,
              let worktreeID = object["worktree_id"]?.stringValue,
              let worktreeRootPath = object["worktree_root_path"]?.stringValue,
              let boundAtRaw = object["bound_at"]?.stringValue,
              let boundAt = Self.timestampFormatter.date(from: boundAtRaw),
              let source = object["source"]?.stringValue
        else {
            return nil
        }
        return AgentRunMCPSnapshot.WorktreeBinding(
            id: id,
            repositoryID: repositoryID,
            repoKey: repoKey,
            logicalRootPath: logicalRootPath,
            logicalRootName: object["logical_root_name"]?.stringValue,
            worktreeID: worktreeID,
            worktreeRootPath: worktreeRootPath,
            worktreeName: object["worktree_name"]?.stringValue,
            branch: object["branch"]?.stringValue,
            head: object["head"]?.stringValue,
            visualLabel: object["visual_label"]?.stringValue,
            visualColorHex: object["visual_color_hex"]?.stringValue,
            boundAt: boundAt,
            source: source,
            unavailable: object["unavailable"]?.boolValue ?? false
        )
    }

    func interaction(from object: [String: Value]) throws -> AgentRunMCPSnapshot.Interaction {
        guard let idRaw = object["id"]?.stringValue,
              let id = UUID(uuidString: idRaw),
              let kindRaw = object["kind"]?.stringValue,
              let kind = AgentRunMCPSnapshot.Interaction.Kind(rawValue: kindRaw),
              let responseTypeRaw = object["response_type"]?.stringValue,
              let responseType = AgentRunMCPSnapshot.Interaction.ResponseType(rawValue: responseTypeRaw)
        else {
            throw MCPError.internalError("Agent run snapshot interaction identity was malformed.")
        }
        let options = try interactionOptions(from: object["options"])
        let fields: [AgentRunMCPSnapshot.Interaction.Field]
        if let rawFields = object["fields"] {
            guard let fieldValues = rawFields.arrayValue else {
                throw MCPError.internalError("Agent run snapshot interaction fields were malformed.")
            }
            fields = try fieldValues.map { field in
                guard let fieldObject = field.objectValue,
                      let id = fieldObject["id"]?.stringValue,
                      let prompt = fieldObject["prompt"]?.stringValue
                else {
                    throw MCPError.internalError("Agent run snapshot interaction field was malformed.")
                }
                return try .init(
                    id: id,
                    header: optionalString(in: fieldObject, key: "header"),
                    prompt: prompt,
                    context: optionalString(in: fieldObject, key: "context"),
                    isSecret: optionalBool(in: fieldObject, key: "is_secret") ?? false,
                    allowsOther: optionalBool(in: fieldObject, key: "allows_other") ?? false,
                    allowsMultiple: nullableBool(in: fieldObject, key: "allows_multiple"),
                    allowsCustom: nullableBool(in: fieldObject, key: "allows_custom"),
                    emitAllowsOther: fieldObject.keys.contains("allows_other"),
                    options: interactionOptions(from: fieldObject["options"])
                )
            }
        } else {
            fields = []
        }
        let details: [AgentRunMCPSnapshot.Interaction.Detail]
        if let rawDetails = object["details"] {
            guard let detailValues = rawDetails.arrayValue else {
                throw MCPError.internalError("Agent run snapshot interaction details were malformed.")
            }
            details = try detailValues.map { detail in
                guard let detailObject = detail.objectValue,
                      let label = detailObject["label"]?.stringValue,
                      let value = detailObject["value"]?.stringValue
                else {
                    throw MCPError.internalError("Agent run snapshot interaction detail was malformed.")
                }
                return try .init(
                    label: label,
                    value: value,
                    isCode: optionalBool(in: detailObject, key: "is_code") ?? false
                )
            }
        } else {
            details = []
        }
        return try .init(
            id: id,
            kind: kind,
            responseType: responseType,
            title: optionalString(in: object, key: "title"),
            prompt: optionalString(in: object, key: "prompt"),
            context: optionalString(in: object, key: "context"),
            allowsMultiple: nullableBool(in: object, key: "allows_multiple"),
            options: options,
            fields: fields,
            details: details
        )
    }

    func interactionOptions(
        from value: Value?
    ) throws -> [AgentRunMCPSnapshot.Interaction.Option] {
        guard let value else { return [] }
        guard let optionValues = value.arrayValue else {
            throw MCPError.internalError("Agent run snapshot interaction options were malformed.")
        }
        return try optionValues.map { option in
            guard let optionObject = option.objectValue,
                  let label = optionObject["label"]?.stringValue
            else {
                throw MCPError.internalError("Agent run snapshot interaction option was malformed.")
            }
            return try .init(
                label: label,
                description: optionalString(in: optionObject, key: "description")
            )
        }
    }

    func optionalString(in object: [String: Value], key: String) throws -> String? {
        guard let value = object[key] else { return nil }
        if case .null = value {
            return nil
        }
        guard let string = value.stringValue else {
            throw MCPError.internalError("Agent run snapshot interaction contained a malformed string field.")
        }
        return string
    }

    func optionalBool(in object: [String: Value], key: String) throws -> Bool? {
        guard let value = object[key] else { return nil }
        guard let bool = value.boolValue else {
            throw MCPError.internalError("Agent run snapshot interaction contained a malformed boolean field.")
        }
        return bool
    }

    func nullableBool(in object: [String: Value], key: String) throws -> Bool? {
        guard let value = object[key] else { return nil }
        if case .null = value {
            return nil
        }
        return try optionalBool(in: object, key: key)
    }

    func collectCurrentSnapshots(sessionIDs: [UUID], read: RunReadAccess) async -> [AgentRunMCPSnapshot] {
        var snapshots: [AgentRunMCPSnapshot] = []
        snapshots.reserveCapacity(sessionIDs.count)
        for sessionID in sessionIDs {
            await snapshots.append(read.snapshot(sessionID))
        }
        return snapshots
    }

    nonisolated func isInterestingSnapshot(_ snapshot: AgentRunMCPSnapshot) -> Bool {
        snapshot.isActionableForMCPWait
    }

    nonisolated func pendingSessionIDs(from snapshots: [AgentRunMCPSnapshot]) -> [UUID] {
        snapshots.filter { !isInterestingSnapshot($0) }.map(\.sessionID)
    }

    /// Only when no live or terminal `AgentRunSessionStore` registration exists and the active
    /// workspace's canonical host activation was refused, reject `poll`/`wait` with the actionable
    /// activation failure instead of returning a misleading `expired` handle advising `agent_run.steer`.
    func requireWorkspaceAdoptionNotFailedIfUnregistered(
        sessionID: UUID,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel
    ) async throws {
        guard currentSnapshotProvider == nil else { return }
        let expectedWorkspaceID = targetWindow.workspaceManager.activeWorkspaceID
        if agentModeVM === targetWindow.agentModeViewModel, expectedWorkspaceID == nil {
            return
        }
        guard let refusalError = agentModeVM.workspaceActivationRefusalMCPError(
            expectedWorkspaceID: expectedWorkspaceID
        ) else { return }
        let runtime = AgentMCPCanonicalSessionResolver.readMCPRuntime(sessionID: sessionID, agentModeVM: agentModeVM)
        if let registration = runtime.registration(sessionID: sessionID) {
            if await AgentRunSessionStore.snapshot(for: registration) != nil
                || runtime.mcpSnapshot(registration: registration) != nil
            {
                return
            }
        }
        if case .unavailable = runtime.controlRead(sessionID: sessionID) {
            return
        }
        throw refusalError
    }

    func currentSnapshot(
        sessionID: UUID,
        registration suppliedRegistration: AgentRunSessionStore.Registration? = nil,
        agentModeVM: AgentModeViewModel
    ) async -> AgentRunMCPSnapshot {
        let runtime = AgentMCPCanonicalSessionResolver.readMCPRuntime(sessionID: sessionID, agentModeVM: agentModeVM)
        return await currentSnapshot(sessionID: sessionID, registration: suppliedRegistration, runtime: runtime) {
            await currentSnapshotProvider?(sessionID, agentModeVM)
        }
    }

    func currentSnapshot(
        sessionID: UUID,
        registration suppliedRegistration: AgentRunSessionStore.Registration? = nil,
        runtime: AgentSessionMCPRuntime,
        providedSnapshot: (@MainActor () async -> AgentRunMCPSnapshot?)? = nil
    ) async -> AgentRunMCPSnapshot {
        let registration = suppliedRegistration ?? runtime.registration(sessionID: sessionID)
        let storedSnapshot: AgentRunMCPSnapshot? = if let registration {
            await AgentRunSessionStore.snapshot(for: registration)
        } else {
            nil
        }
        if let storedSnapshot, storedSnapshot.status.isTerminal {
            return storedSnapshot
        }
        if let providedSnapshot = await providedSnapshot?() {
            return providedSnapshot
        }
        guard let registration else {
            return unavailableControlReadSnapshot(sessionID: sessionID, runtime: runtime)
                ?? Self.agentRunExpiredSnapshot(sessionID: sessionID)
        }
        if let liveSnapshot = runtime.mcpSnapshot(registration: registration) {
            return liveSnapshot
        }
        if let storedSnapshot {
            return storedSnapshot
        }
        return Self.agentRunExpiredSnapshot(sessionID: sessionID)
    }

    func resolveMessage(_ value: Value?, name: String) throws -> String {
        let message = normalizedString(value) ?? ""
        guard !message.isEmpty else {
            throw MCPError.invalidParams("\(name) is required.")
        }
        return message
    }

    private struct ParsedAnswers {
        let flat: [String: [String]]
        let structured: [String: AgentAskUserAnswer]
        let hasStructuredObjects: Bool
        let valueShapes: [String: AgentModeViewModel.MCPInteractionResponsePayload.AnswerValueShape]
        let hasNormalizedFieldNames: Bool
    }

    static func parseRunResponse(_ args: [String: Value]) throws -> (AgentMCPInteractionResponsePayload, AgentRunPostActionWaitOptions) {
        let options = try AgentRunPostActionWaitOptions.response(args, defaultWaitSeconds: capturedDefaultWaitTimeoutSeconds())
        let payload = try parseResponsePayload(args: args.filter { $0.key != "wait" && $0.key != "timeout_seconds" })
        return (payload, options)
    }

    /// Shared with `agent_session_link respond`, so both surfaces accept exactly the same answers.
    static func parseResponsePayload(args: [String: Value]) throws -> AgentModeViewModel.MCPInteractionResponsePayload {
        let parsedAnswers: ParsedAnswers = if let rawAnswers = args["answers"] {
            try parseAnswers(rawAnswers)
        } else {
            ParsedAnswers(
                flat: [:],
                structured: [:],
                hasStructuredObjects: false,
                valueShapes: [:],
                hasNormalizedFieldNames: false
            )
        }

        let responseArgument: AgentModeViewModel.MCPInteractionResponsePayload.ResponseArgument = switch args["response"] {
        case nil:
            .missing
        case let value? where value.stringValue != nil:
            .scalar(value.stringValue ?? "")
        case .some:
            .nonScalar
        }
        let responseRaw = payloadNormalizedString(args["response"])
        let explicitSkip: Bool
        if let skipValue = args["skip"] {
            guard let skipBool = skipValue.boolValue else {
                throw MCPError.invalidParams("skip must be a boolean.")
            }
            explicitSkip = skipBool
        } else {
            explicitSkip = false
        }
        let responseIsSkipSentinel = responseRaw?.lowercased() == "skip"
        let isSkip = explicitSkip || responseIsSkipSentinel
        if isSkip, !parsedAnswers.flat.isEmpty || !parsedAnswers.structured.isEmpty {
            throw MCPError.invalidParams("skip cannot be combined with answers.")
        }
        if explicitSkip, responseRaw != nil, !responseIsSkipSentinel {
            throw MCPError.invalidParams("skip cannot be combined with response.")
        }
        let content = try parseAgentJSONObject(args["content"], name: "content")
        let meta = try parseAgentJSONObject(args["meta"] ?? args["_meta"], name: "meta")

        let routingArgumentNames = Set(["op", "session_id", "interaction_id"])
        return AgentModeViewModel.MCPInteractionResponsePayload(
            suppliedArgumentNames: Set(args.keys).subtracting(routingArgumentNames),
            text: responseRaw,
            skip: isSkip,
            explicitSkip: explicitSkip,
            responseArgument: responseArgument,
            amendment: payloadNormalizedString(args["amendment"]),
            answerValueShapesByQuestionID: parsedAnswers.valueShapes,
            hasNormalizedAnswerFieldNames: parsedAnswers.hasNormalizedFieldNames,
            answersByQuestionID: parsedAnswers.flat,
            askUserAnswersByQuestionID: parsedAnswers.structured,
            hasStructuredAnswerObjects: parsedAnswers.hasStructuredObjects,
            elicitationActionRaw: isSkip ? nil : responseRaw,
            elicitationContent: content,
            elicitationMeta: meta
        )
    }

    static func parseAgentJSONObject(_ value: Value?, name: String) throws -> [String: AgentJSONValue] {
        guard let value else { return [:] }
        guard let object = value.objectValue else {
            throw MCPError.invalidParams("\(name) must be an object.")
        }
        return try object.reduce(into: [String: AgentJSONValue]()) { partialResult, entry in
            partialResult[entry.key] = try agentJSONValue(from: entry.value)
        }
    }

    static func agentJSONValue(from value: Value) throws -> AgentJSONValue {
        switch value {
        case .null:
            return .null
        case let .bool(boolValue):
            return .bool(boolValue)
        case let .int(intValue):
            return .int(intValue)
        case let .double(doubleValue):
            return .double(doubleValue)
        case let .string(stringValue):
            return .string(stringValue)
        case let .array(values):
            return try .array(values.map { try agentJSONValue(from: $0) })
        case let .object(object):
            return try .object(object.reduce(into: [String: AgentJSONValue]()) { partialResult, entry in
                partialResult[entry.key] = try agentJSONValue(from: entry.value)
            })
        default:
            throw MCPError.invalidParams("Unsupported JSON value in MCP response payload.")
        }
    }

    private static func parseAnswers(_ value: Value) throws -> ParsedAnswers {
        guard let object = value.objectValue else {
            throw MCPError.invalidParams("answers must be an object keyed by question ID.")
        }
        var flat = [String: [String]]()
        var structured = [String: AgentAskUserAnswer]()
        var hasStructuredObjects = false
        var valueShapes = [String: AgentModeViewModel.MCPInteractionResponsePayload.AnswerValueShape]()
        var hasNormalizedFieldNames = false
        for entry in object {
            let questionID = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            hasNormalizedFieldNames = hasNormalizedFieldNames || questionID != entry.key
            guard !questionID.isEmpty else {
                throw MCPError.invalidParams("answers cannot contain an empty question ID.")
            }

            let valueShape: AgentModeViewModel.MCPInteractionResponsePayload.AnswerValueShape
            if entry.value.stringValue != nil {
                valueShape = .scalarString
            } else if entry.value.arrayValue != nil {
                valueShape = .stringArray
            } else if entry.value.objectValue != nil {
                valueShape = .structuredObject
                hasStructuredObjects = true
            } else {
                throw MCPError.invalidParams("answers['\(questionID)'] must be a string, array of strings, or object.")
            }
            let parsed = try parseAnswerValue(entry.value, questionID: questionID)
            valueShapes[questionID] = valueShape
            flat[questionID] = parsed.answers
            structured[questionID] = parsed
        }
        return ParsedAnswers(
            flat: flat,
            structured: structured,
            hasStructuredObjects: hasStructuredObjects,
            valueShapes: valueShapes,
            hasNormalizedFieldNames: hasNormalizedFieldNames
        )
    }

    static func parseAnswerValue(_ value: Value, questionID: String) throws -> AgentAskUserAnswer {
        if let answer = value.stringValue {
            return AgentAskUserAnswer(
                answers: [answer],
                selectedOptions: [],
                customResponse: nil,
                skipped: false
            )
        }
        if let answerArray = value.arrayValue {
            let answers = try parseAnswerStringArray(answerArray, name: "answers['\(questionID)']")
            return AgentAskUserAnswer(
                answers: answers,
                selectedOptions: [],
                customResponse: nil,
                skipped: false
            )
        }
        guard let answerObject = value.objectValue else {
            throw MCPError.invalidParams("answers['\(questionID)'] must be a string, array of strings, or object.")
        }

        let skipped = answerObject["skipped"]?.boolValue == true || answerObject["skip"]?.boolValue == true
        let selectedOptions = try parseOptionalAnswerStrings(
            answerObject["selected_options"] ?? answerObject["selectedOptions"],
            name: "answers['\(questionID)'].selected_options"
        ) ?? []
        let customResponse = payloadNormalizedString(answerObject["custom_response"] ?? answerObject["customResponse"])
        let explicitAnswers = try parseOptionalAnswerStrings(
            answerObject["answers"],
            name: "answers['\(questionID)'].answers"
        )

        let answers: [String] = if let explicitAnswers {
            explicitAnswers
        } else {
            selectedOptions + (customResponse.map { [$0] } ?? [])
        }

        if skipped {
            let hasAnswerContent = !answers.isEmpty || !selectedOptions.isEmpty || customResponse != nil
            guard !hasAnswerContent else {
                throw MCPError.invalidParams("answers['\(questionID)'] cannot be skipped and answered at the same time.")
            }
            return AgentAskUserAnswer(answers: [], selectedOptions: [], customResponse: nil, skipped: true)
        }

        return AgentAskUserAnswer(
            answers: answers,
            selectedOptions: selectedOptions,
            customResponse: customResponse,
            skipped: false
        )
    }

    static func parseOptionalAnswerStrings(_ value: Value?, name: String) throws -> [String]? {
        guard let value else { return nil }
        if let answer = value.stringValue {
            return [answer]
        }
        guard let answerArray = value.arrayValue else {
            throw MCPError.invalidParams("\(name) must be a string or array of strings.")
        }
        return try parseAnswerStringArray(answerArray, name: name)
    }

    static func parseAnswerStringArray(_ values: [Value], name: String) throws -> [String] {
        try values.map { element -> String in
            guard let text = element.stringValue else {
                throw MCPError.invalidParams("\(name) must contain only strings.")
            }
            return text
        }
    }

    static func payloadNormalizedString(_ value: Value?) -> String? {
        let trimmed = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Resolves session_id for control operations (poll/wait/cancel/steer/respond).
    /// Accepts both full UUIDs and short IDs for a uniform caller experience.
    ///
    /// Resolution is deliberately not authorization: `authorizeControlTargets` runs on every resolved
    /// target so a disclosed full UUID cannot reach an unrelated session.
    func resolveControlSessionID(
        reference raw: String,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel
    ) async throws -> UUID {
        if let uuid = UUID(uuidString: raw) {
            return uuid
        }
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available to resolve session_id '\(raw)'.")
        }
        guard let resolved = try await agentModeVM.mcpResolveSessionID(reference: raw, workspace: workspace) else {
            throw MCPError.invalidParams("Session '\(raw)' was not found. Provide a full UUID or a valid short ID.")
        }
        return resolved
    }

    func resolveControlSessionID(
        _ args: [String: Value],
        operation: DomainAgentSessionTargetOperation,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel,
        metadata: RequestMetadata
    ) async throws -> UUID {
        guard let raw = normalizedString(args["session_id"]) else {
            throw MCPError.invalidParams("session_id is required for agent_run control operations.")
        }
        let sessionID = try await resolveControlSessionID(
            reference: raw,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM
        )
        try await authorizeControlTargets(
            operation: operation,
            sessionIDs: [sessionID],
            reference: raw,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            metadata: metadata
        )
        return sessionID
    }

    /// Common execution-time gate for every target-bearing `agent_run` operation.
    ///
    /// Oversight never grants raw child access here. An unrelated steer is redirected before child
    /// capture to the exact-link transaction; other operations keep their original child authority.
    func authorizeControlTargets(
        operation: DomainAgentSessionTargetOperation,
        sessionIDs: [UUID],
        reference: String?,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel,
        metadata: RequestMetadata
    ) async throws {
        let caller = await AgentSessionTargetOperationGuard.resolveCaller(
            metadata: metadata,
            targetWindow: targetWindow,
            resolveSpawnParentSessionID: resolveSpawnParentSessionID
        )
        guard caller != .administrativePrincipal else { return }
        let workspace = targetWindow.workspaceManager.activeWorkspace
        for sessionID in sessionIDs {
            do {
                try await AgentSessionTargetOperationGuard.require(
                    operation: operation,
                    caller: caller,
                    sessionID: sessionID,
                    reference: sessionIDs.count == 1 ? reference : nil,
                    agentModeVM: agentModeVM,
                    workspace: workspace
                )
            } catch {
                if operation == .runSteer, caller.agentSessionID != nil, forwardOversightSteer != nil {
                    throw OversightSteerRouting.required(metadata)
                }
                throw error
            }
        }
    }

    static func parseSessionIDArray(_ args: [String: Value]) throws -> [String] {
        if AgentMCPToolHelpers.normalizedString(args["session_id"]) != nil {
            throw MCPError.invalidParams("Specify either session_id or session_ids, not both.")
        }
        guard let raw = args["session_ids"] else {
            throw MCPError.invalidParams("session_ids is required for multi-session wait.")
        }
        guard let values = raw.arrayValue, !values.isEmpty else {
            throw MCPError.invalidParams("session_ids must be a non-empty array of session IDs.")
        }
        return try values.map { value -> String in
            guard let reference = AgentMCPToolHelpers.normalizedString(value) else {
                throw MCPError.invalidParams("session_ids must contain only non-empty strings.")
            }
            return reference
        }
    }

    func resolveControlSessionIDs(
        _ references: [String],
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel
    ) async throws -> [UUID] {
        var resolved: [UUID] = []
        var seen: Set<UUID> = []
        for reference in references {
            let sessionID = try await resolveControlSessionID(
                reference: reference,
                targetWindow: targetWindow,
                agentModeVM: agentModeVM
            )
            if seen.insert(sessionID).inserted {
                resolved.append(sessionID)
            }
        }
        guard !resolved.isEmpty else {
            throw MCPError.invalidParams("session_ids did not resolve to any sessions.")
        }
        return resolved
    }

    func requireUUID(_ value: Value?, name: String) throws -> UUID {
        guard let raw = normalizedString(value), let uuid = UUID(uuidString: raw) else {
            throw MCPError.invalidParams("\(name) must be a UUID string.")
        }
        return uuid
    }

    func requireNonEmptyString(_ value: Value?, name: String) throws -> String {
        guard let normalized = normalizedString(value), !normalized.isEmpty else {
            throw MCPError.invalidParams("\(name) is required.")
        }
        return normalized
    }

    func normalizedString(_ value: Value?) -> String? {
        let trimmed = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    func parseBool(_ value: Value?) -> Bool? {
        switch value {
        case let .bool(boolValue):
            boolValue
        case let .string(stringValue):
            switch stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes":
                true
            case "false", "0", "no":
                false
            default:
                nil
            }
        case let .int(intValue):
            intValue != 0
        case let .double(doubleValue):
            doubleValue != 0
        case .null, .array(_), .object:
            nil
        default:
            nil
        }
    }

    static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

private extension AgentRunSessionStore.WakeReason {
    var suppressesAssistantPreview: Bool {
        switch self {
        case .instructionDelivered, .steeringRequested:
            true
        }
    }
}
