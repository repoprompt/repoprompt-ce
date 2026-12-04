import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

@MainActor
extension ACPIntegratedAgentModeRunner {
    // MARK: - Tool Tracking (per-tab, using shared AgentToolTrackingController)

    @MainActor
    final class ToolTrackingState {
        fileprivate var controllerByTabID: [UUID: AgentToolTrackingController] = [:]
        fileprivate var runIDByTabID: [UUID: UUID] = [:]
        fileprivate var trackerInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
        fileprivate var providerInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
        fileprivate var providerInvocationByTrackerInvocationIDByTabID: [UUID: [UUID: UUID]] = [:]
        fileprivate var providerPlaceholderInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
        fileprivate var qualifiedAntigravitySelfNoopIDsByTabID: [UUID: Set<UUID>] = [:]
        fileprivate var accountedAntigravitySelfNoopRowIDsByTabID: [UUID: Set<UUID>] = [:]
    }

    private enum ToolObservationSource: Equatable { case tracker, provider }

    @MainActor private final class OracleToolAssociation {
        var rowID: UUID?
        var groupID: OracleGroupID?
        var turnID: OracleTurnID?
    }

    /// A provider abort may retire MCP observers before the canonical group finishes draining.
    /// Capture the exact row while correlation is live, then reconcile only that owned row.
    func oracleToolSettlementCallbacks(
        session: AgentTabSession,
        invocationID: UUID,
        toolName: String,
        isOwnerCurrent: @escaping @MainActor @Sendable () -> Bool
    ) -> OracleToolSettlementCallbacks? {
        guard let ownership = session.activeRunOwnership, let runID = session.runID,
              let sessionID = session.activeAgentSessionID else { return nil }
        let association = OracleToolAssociation()
        return OracleToolSettlementCallbacks(
            prepared: { [weak self, weak session] groupID, turnID in
                guard let self, let session else { return }
                await toolTrackingState.controllerByTabID[session.tabID]?.waitForPendingEventDeliveries()
                guard association.rowID == nil, isOwnerCurrent(), session.activeAgentSessionID == sessionID,
                      session.runID == runID, session.activeRunOwnership == ownership else { return }
                let rowInvocation = providerInvocation(forTrackerInvocationID: invocationID, tabID: session.tabID) ?? invocationID
                guard let row = session.items.last(where: {
                    $0.toolInvocationID == rowInvocation && MCPIntegrationHelper.normalizedRepoPromptToolName($0.toolName ?? "") == toolName
                }) else { return }
                association.rowID = row.id
                association.groupID = groupID
                association.turnID = turnID
            },
            settled: { [weak self, weak session] result, turnID, reconciliationGuidance in
                guard let self, let session, isOwnerCurrent(), session.activeAgentSessionID == sessionID,
                      session.runID == nil || session.runID == runID,
                      result.groupID == association.groupID, turnID == association.turnID,
                      session.activeRunOwnership == ownership || (session.activeRunOwnership == nil && session.runLifecycle.lastTerminalCommitRevision?.ownership == ownership),
                      let rowID = association.rowID, let index = session.items.firstIndex(where: { $0.id == rowID }) else { return }
                var row = session.items[index]
                let hadResult = hasNonEmptyPayload(row.toolResultJSON)
                var fields = ContextBuilderOracleGroupReply(
                    result: result, reconciliationGuidance: reconciliationGuidance
                ).toMCPFields()
                fields["chat_id"] = .string(result.primary.chatID)
                if let response = result.primary.response { fields["response"] = .string(response) }
                let payload = ToolOutputFormatter.rawJSONString(.object(fields))
                row.kind = .toolResult
                row.toolResultJSON = payload
                row.text = payload
                // Group coverage does not undo the provider's cancelled transport terminal.
                row.toolIsError = row.toolIsError == true || session.runLifecycle.lastTerminalCommitRevision?.terminalState == .cancelled
                if !hadResult { toolTrackingHooks.addToolOutputTokens(payload, session) }
                session.replaceItem(at: index, with: row)
                toolTrackingHooks.requestUIRefresh(session, true)
                toolTrackingHooks.scheduleSave(session)
            }
        )
    }

    func startToolTracking(
        for session: AgentTabSession,
        runID: UUID,
        clientNameHint: String
    ) async {
        guard session.runID == runID, session.runState.isActive else { return }
        #if DEBUG
            print("[ACPAgentRunToolTracking] ACP startToolTracking session=\(session.activeAgentSessionID?.uuidString ?? "nil") tab=\(session.tabID.uuidString) agent=\(session.selectedAgent.rawValue) runID=\(runID.uuidString) clientHint=\(clientNameHint)")
        #endif
        resetACPToolCorrelation(for: session.tabID)
        toolTrackingState.runIDByTabID[session.tabID] = runID
        let controller = toolTrackingState.controllerByTabID[session.tabID] ?? {
            let c = AgentToolTrackingController()
            toolTrackingState.controllerByTabID[session.tabID] = c
            return c
        }()
        await controller.startTracking(
            runID: runID,
            clientNameHint: clientNameHint,
            onCalled: { [weak self, weak session] invocationID, toolName, args in
                guard let self, let session else { return }
                handleTrackerToolCall(invocationID: invocationID, toolName: toolName, args: args, session: session)
            },
            onCompleted: { [weak self, weak session] invocationID, toolName, args, resultJSON, isError in
                guard let self, let session else { return }
                handleTrackerToolResult(invocationID: invocationID, toolName: toolName, args: args, resultJSON: resultJSON, isError: isError, session: session)
            }
        )
    }

    func prepareToolTrackingTeardown(
        for session: AgentTabSession,
        matchingRunID: UUID? = nil
    ) -> AgentRunAttemptTerminalResources.Teardown? {
        if let matchingRunID, toolTrackingState.runIDByTabID[session.tabID] != matchingRunID {
            return nil
        }
        toolTrackingState.runIDByTabID.removeValue(forKey: session.tabID)
        guard let controller = toolTrackingState.controllerByTabID.removeValue(forKey: session.tabID) else { return nil }
        resetACPToolCorrelation(for: session.tabID)
        return { await controller.stopTracking() }
    }

    func setRunningStatus(
        _ text: String?,
        source: AgentTabSession.RunningStatusSource?,
        session: AgentTabSession,
        urgent: Bool = false
    ) {
        guard session.updateRunningStatus(text, source: source) else {
            if urgent {
                hooks.bindingObservation.updateBindings(session)
                hooks.presentation.requestUIRefresh(session, true)
            }
            return
        }
        hooks.bindingObservation.updateBindings(session)
        hooks.presentation.requestUIRefresh(session, urgent)
    }

    func initialTransportStatusText(for _: AgentProviderKind) -> String {
        "Preparing…"
    }

    func waitingForConnectionStatusText(for _: AgentProviderKind) -> String {
        "Waiting for connection…"
    }

    // MARK: - Tracker Callbacks

    private func prepareTrackerToolEvent(
        invocationID: UUID, toolName: String, args: [String: Value]?, session: AgentTabSession
    ) -> (String?, String, UUID) {
        toolTrackingHooks.flushPendingAssistantDelta(session)
        toolTrackingHooks.endActiveAssistantSegment(session)
        toolTrackingHooks.endActiveReasoningSegment(session)
        let argsJSON = AgentToolTrackingController.encodeArgsToJSON(args)
        let storedToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(toolName) ?? toolName
        toolTrackingState.trackerInvocationIDsByTabID[session.tabID, default: []].insert(invocationID)
        let resolvedInvocationID = providerInvocation(forTrackerInvocationID: invocationID, tabID: session.tabID) ?? invocationID
        return (argsJSON, storedToolName, resolvedInvocationID)
    }

    private func handleTrackerToolCall(
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        session: AgentTabSession
    ) {
        guard AgentToolTrackingSupport.isRepoPromptTool(toolName) else { return }
        guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
        #if DEBUG
            if MCPIntegrationHelper.normalizedRepoPromptToolName(toolName) == "agent_run" {
                print("[ACPAgentRunToolTracking] ACP tracker call session=\(session.activeAgentSessionID?.uuidString ?? "nil") invocation=\(invocationID.uuidString) tool=\(toolName) itemCountBefore=\(session.items.count)")
            }
        #endif
        let (argsJSON, storedToolName, resolvedInvocationID) = prepareTrackerToolEvent(
            invocationID: invocationID, toolName: toolName, args: args, session: session
        )
        if let index = correlatedToolItemIndex(
            in: session,
            storedToolName: storedToolName,
            invocationID: resolvedInvocationID,
            argsJSON: argsJSON,
            source: .tracker,
            allowNameOnlyFallback: false
        ) {
            var updated = session.items[index]
            let hadArgs = hasAccountableToolPayload(updated.toolArgsJSON)
            if let existingInvocationID = updated.toolInvocationID,
               existingInvocationID != invocationID
            {
                recordProviderInvocation(existingInvocationID, forTrackerInvocationID: invocationID, tabID: session.tabID)
                removeProviderPlaceholderInvocation(existingInvocationID, tabID: session.tabID)
            } else {
                updated.toolInvocationID = invocationID
            }
            updated.toolName = storedToolName
            updated.toolArgsJSON = argsJSON ?? updated.toolArgsJSON
            if updated.kind == .toolCall {
                updated.text = argsJSON ?? ""
            }
            if !hadArgs, hasAccountableToolPayload(argsJSON) {
                toolTrackingHooks.addToolInputTokens(argsJSON, session)
            }
            session.replaceItem(at: index, with: updated)

        } else {
            if hasAccountableToolPayload(argsJSON) {
                toolTrackingHooks.addToolInputTokens(argsJSON, session)
            }
            let toolItem = AgentChatItem.toolCall(
                name: storedToolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(toolItem)
        }
        toolTrackingHooks.requestUIRefresh(session, false)
        toolTrackingHooks.scheduleSave(session)
    }

    private func handleTrackerToolResult(
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        resultJSON: String,
        isError: Bool,
        session: AgentTabSession
    ) {
        guard AgentToolTrackingSupport.isRepoPromptTool(toolName) else { return }
        guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
        #if DEBUG
            if MCPIntegrationHelper.normalizedRepoPromptToolName(toolName) == "agent_run" {
                print("[ACPAgentRunToolTracking] ACP tracker result session=\(session.activeAgentSessionID?.uuidString ?? "nil") invocation=\(invocationID.uuidString) tool=\(toolName) isError=\(isError) resultChars=\(resultJSON.count) itemCountBefore=\(session.items.count)")
            }
        #endif
        let (argsJSON, storedToolName, resolvedInvocationID) = prepareTrackerToolEvent(
            invocationID: invocationID, toolName: toolName, args: args, session: session
        )
        if let index = correlatedToolItemIndex(
            in: session,
            storedToolName: storedToolName,
            invocationID: resolvedInvocationID,
            argsJSON: argsJSON,
            source: .tracker,
            allowNameOnlyFallback: true
        ) {
            var updated = session.items[index]
            let previousResult = updated.toolResultJSON
            updated.kind = .toolResult
            if let existingInvocationID = updated.toolInvocationID,
               existingInvocationID != resolvedInvocationID
            {
                recordProviderInvocation(existingInvocationID, forTrackerInvocationID: invocationID, tabID: session.tabID)
            } else {
                updated.toolInvocationID = resolvedInvocationID
            }
            updated.toolName = storedToolName
            updated.toolArgsJSON = argsJSON ?? updated.toolArgsJSON
            if let payload = AgentToolResultPayloadRetention.resolvedPayload(
                existing: updated.toolResultJSON,
                incoming: resultJSON,
                incomingIsError: isError,
                requireObjectReplacement: true
            ) {
                updated.toolResultJSON = payload
                updated.toolIsError = isError
                updated.text = payload
            }
            accountToolOutput(resultJSON, item: updated, previousResult: previousResult, source: .tracker, session: session)
            session.replaceItem(at: index, with: updated)
        } else {
            var toolResultItem = AgentChatItem.toolResult(
                name: storedToolName,
                invocationID: resolvedInvocationID,
                resultJSON: resultJSON,
                isError: isError,
                sequenceIndex: session.nextSequenceIndex
            )
            toolResultItem.toolArgsJSON = argsJSON
            accountToolOutput(resultJSON, item: toolResultItem, previousResult: nil, source: .tracker, session: session)
            session.appendItem(toolResultItem)
        }
        toolTrackingHooks.requestUIRefresh(session, false)
        toolTrackingHooks.scheduleSave(session)
    }

    private func indexedThenActiveTurnToolCandidates(
        indexedIndices: [Int],
        session: AgentTabSession,
        where predicate: (AgentChatItem) -> Bool
    ) -> (indices: [Int], inspectedItemCount: Int, usedFallbackScan: Bool) {
        let indexedMatches = indexedIndices.filter { predicate(session.items[$0]) }
        if !indexedMatches.isEmpty || !indexedIndices.isEmpty {
            return (indexedMatches, indexedIndices.count, false)
        }
        let fallback = session.activeTurnToolItemIndices(where: predicate)
        return (
            fallback.indices,
            indexedIndices.count + fallback.scannedItemCount,
            !fallback.indices.isEmpty
        )
    }

    private func correlatedToolItemIndex(
        in session: AgentTabSession,
        storedToolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        source: ToolObservationSource,
        allowNameOnlyFallback: Bool
    ) -> Int? {
        var inspectedItemCount = 0
        if let invocationID {
            let callCandidates = indexedThenActiveTurnToolCandidates(
                indexedIndices: session.indexedToolItemIndices(invocationID: invocationID),
                session: session,
                where: {
                    $0.kind == .toolCall
                        && $0.toolInvocationID == invocationID
                        && self.shouldUpdateExistingToolCall(
                            $0,
                            storedToolName: storedToolName,
                            argsJSON: argsJSON,
                            tabID: session.tabID
                        )
                }
            )
            inspectedItemCount += callCandidates.inspectedItemCount
            if let index = callCandidates.indices.last {
                MCPToolObserverAttributionContext.record(
                    correlationPath: callCandidates.usedFallbackScan
                        ? "invocation_id_call_active_turn_scan"
                        : "invocation_id_call",
                    scannedItemCount: inspectedItemCount
                )
                return index
            }
            let resultCandidates = indexedThenActiveTurnToolCandidates(
                indexedIndices: session.indexedToolItemIndices(invocationID: invocationID),
                session: session,
                where: {
                    // An exact invocation ID identifies the same call even when a
                    // provider re-sends its completion with different or missing
                    // args (Devin over ACP), so it must not become a second card.
                    $0.kind == .toolResult
                        && $0.toolInvocationID == invocationID
                }
            )
            inspectedItemCount += resultCandidates.inspectedItemCount
            if let index = resultCandidates.indices.last {
                MCPToolObserverAttributionContext.record(
                    correlationPath: resultCandidates.usedFallbackScan
                        ? "invocation_id_result_active_turn_scan"
                        : "invocation_id_result",
                    scannedItemCount: inspectedItemCount
                )
                return index
            }
        }
        let isAntigravitySelfNoop = session.selectedAgent == .antigravity && storedToolName == MCPWindowToolName.selfNoop
        let qualifiedSelfNoopIDs = toolTrackingState.qualifiedAntigravitySelfNoopIDsByTabID[session.tabID] ?? []
        // Exact IDs can still update their own row. Cross-source guesses require
        // the provider's original RepoPrompt scope, even for sparse results.
        if isAntigravitySelfNoop, source == .provider, invocationID.map(qualifiedSelfNoopIDs.contains) != true {
            MCPToolObserverAttributionContext.record(correlationPath: "none", scannedItemCount: inspectedItemCount)
            return nil
        }
        func canPair(_ item: AgentChatItem) -> Bool {
            if isAntigravitySelfNoop, source == .tracker, item.toolInvocationID.map(qualifiedSelfNoopIDs.contains) != true {
                return false
            }
            return canPairObservation(item, source: source, tabID: session.tabID)
        }

        let signature = toolInvocationSignature(toolName: storedToolName, argsJSON: argsJSON)
        if argsJSON != nil {
            // Lifecycle state cannot override FIFO: a delayed start can belong
            // to an older completed row while an identical newer call is pending.
            let candidates = indexedThenActiveTurnToolCandidates(
                indexedIndices: session.indexedToolItemIndices(signature: signature),
                session: session,
                where: {
                    ($0.kind == .toolCall || $0.kind == .toolResult)
                        && canPair($0)
                        && self.toolInvocationSignature(toolName: $0.toolName, argsJSON: $0.toolArgsJSON) == signature
                }
            )
            inspectedItemCount += candidates.inspectedItemCount
            if let index = candidates.indices.first {
                session.noteUncertainToolCorrelation()
                MCPToolObserverAttributionContext.record(
                    correlationPath: candidates.usedFallbackScan ? "signature_active_turn_scan" : "signature",
                    scannedItemCount: inspectedItemCount
                )
                return index
            }
        }
        // Antigravity attaches a summary to the ACP self_noop update but omits
        // it from the MCP call. Treat it as empty only for cross-source pairing.
        let providerHasSummary = isAntigravitySelfNoop && source == .provider && isToolSummaryOnly(argsJSON)
        let trackerHasEmptyArgs = isAntigravitySelfNoop && source == .tracker && isPlaceholderToolArgs(argsJSON)
        if (source == .provider && isPlaceholderToolArgs(argsJSON))
            || providerHasSummary || source == .tracker
        {
            // Either observation may arrive after the other source's terminal row.
            // Missing inputs cannot identify a signature; pair oldest unpaired
            // observation without erasing real inputs or terminal state.
            let normalizedToolName = AgentTabSession.normalizedToolCorrelationName(storedToolName)
            let candidates = session.activeTurnToolItemIndices(where: {
                ($0.kind == .toolCall || $0.kind == .toolResult)
                    && AgentTabSession.normalizedToolCorrelationName($0.toolName) == normalizedToolName
                    && canPair($0)
                    && (
                        source == .provider && !providerHasSummary
                            || self.isPlaceholderToolArgs($0.toolArgsJSON)
                            || (trackerHasEmptyArgs && self.isToolSummaryOnly($0.toolArgsJSON))
                    )
            })
            inspectedItemCount += candidates.scannedItemCount
            if let index = candidates.indices.first {
                session.noteUncertainToolCorrelation()
                MCPToolObserverAttributionContext.record(correlationPath: "late_placeholder_active_turn_scan", scannedItemCount: inspectedItemCount)
                return index
            }
        }
        if allowNameOnlyFallback {
            let normalizedToolName = AgentTabSession.normalizedToolCorrelationName(storedToolName)
            let fallback = session.activeTurnToolItemIndices(where: {
                $0.kind == .toolCall
                    && canPair($0)
                    && AgentTabSession.normalizedToolCorrelationName($0.toolName) == normalizedToolName
            })
            inspectedItemCount += fallback.scannedItemCount
            MCPToolObserverAttributionContext.record(
                correlationPath: fallback.indices.first == nil ? "none" : "name_active_turn_scan",
                scannedItemCount: inspectedItemCount
            )
            if !fallback.indices.isEmpty { session.noteUncertainToolCorrelation() }
            return fallback.indices.first
        }
        MCPToolObserverAttributionContext.record(
            correlationPath: "none",
            scannedItemCount: inspectedItemCount
        )
        return nil
    }

    private func shouldUpdateExistingToolCall(
        _ item: AgentChatItem,
        storedToolName: String,
        argsJSON: String?,
        tabID: UUID
    ) -> Bool {
        guard item.kind == .toolCall else { return false }
        return hasExactToolInvocationSignature(item, storedToolName: storedToolName, argsJSON: argsJSON)
            || hasSameNormalizedToolName(item.toolName, storedToolName)
            || isKnownProviderPlaceholder(item, tabID: tabID)
    }

    private func hasExactToolInvocationSignature(
        _ item: AgentChatItem,
        storedToolName: String,
        argsJSON: String?
    ) -> Bool {
        toolInvocationSignature(toolName: item.toolName, argsJSON: item.toolArgsJSON)
            == toolInvocationSignature(toolName: storedToolName, argsJSON: argsJSON)
    }

    private func hasSameNormalizedToolName(_ existingToolName: String?, _ incomingToolName: String) -> Bool {
        let existing = MCPIntegrationHelper.normalizedRepoPromptToolName(existingToolName ?? "")
        let incoming = MCPIntegrationHelper.normalizedRepoPromptToolName(incomingToolName)
        return !existing.isEmpty && existing == incoming
    }

    private func isKnownProviderPlaceholder(_ item: AgentChatItem, tabID: UUID) -> Bool {
        isProviderPlaceholderInvocation(item.toolInvocationID, tabID: tabID)
            && isPlaceholderToolArgs(item.toolArgsJSON)
    }

    private func recordProviderInvocation(_ providerInvocationID: UUID, forTrackerInvocationID trackerInvocationID: UUID, tabID: UUID) {
        var mappings = toolTrackingState.providerInvocationByTrackerInvocationIDByTabID[tabID, default: [:]]
        mappings[trackerInvocationID] = providerInvocationID
        toolTrackingState.providerInvocationByTrackerInvocationIDByTabID[tabID] = mappings
    }

    private func recordProviderPlaceholderInvocationIfNeeded(_ invocationID: UUID?, argsJSON: String?, tabID: UUID) {
        guard let invocationID, isPlaceholderToolArgs(argsJSON) else { return }
        var placeholders = toolTrackingState.providerPlaceholderInvocationIDsByTabID[tabID, default: []]
        placeholders.insert(invocationID)
        toolTrackingState.providerPlaceholderInvocationIDsByTabID[tabID] = placeholders
    }

    private func removeProviderPlaceholderInvocation(_ invocationID: UUID?, tabID: UUID) {
        guard let invocationID,
              var placeholders = toolTrackingState.providerPlaceholderInvocationIDsByTabID[tabID] else { return }
        placeholders.remove(invocationID)
        toolTrackingState.providerPlaceholderInvocationIDsByTabID[tabID] = placeholders.isEmpty ? nil : placeholders
    }

    private func isProviderPlaceholderInvocation(_ invocationID: UUID?, tabID: UUID) -> Bool {
        guard let invocationID else { return false }
        return toolTrackingState.providerPlaceholderInvocationIDsByTabID[tabID]?.contains(invocationID) == true
    }

    private func providerInvocation(forTrackerInvocationID trackerInvocationID: UUID, tabID: UUID) -> UUID? {
        toolTrackingState.providerInvocationByTrackerInvocationIDByTabID[tabID]?[trackerInvocationID]
    }

    /// Signatures pair observations, not invocations: two identical calls from
    /// the same source must remain distinct. Aliases stay valid until run reset.
    private func canPairObservation(_ item: AgentChatItem, source: ToolObservationSource, tabID: UUID) -> Bool {
        guard let id = item.toolInvocationID else { return true }
        let mappings = toolTrackingState.providerInvocationByTrackerInvocationIDByTabID[tabID, default: [:]]
        switch source {
        case .tracker:
            return toolTrackingState.providerInvocationIDsByTabID[tabID]?.contains(id) == true
                && toolTrackingState.trackerInvocationIDsByTabID[tabID]?.contains(id) != true
                && !mappings.values.contains(id)
        case .provider:
            return toolTrackingState.trackerInvocationIDsByTabID[tabID]?.contains(id) == true
                && toolTrackingState.providerInvocationIDsByTabID[tabID]?.contains(id) != true
                && mappings[id] == nil
        }
    }

    private func resetACPToolCorrelation(for tabID: UUID) {
        toolTrackingState.providerInvocationByTrackerInvocationIDByTabID[tabID] = nil
        toolTrackingState.providerPlaceholderInvocationIDsByTabID[tabID] = nil
        toolTrackingState.qualifiedAntigravitySelfNoopIDsByTabID[tabID] = nil
        toolTrackingState.accountedAntigravitySelfNoopRowIDsByTabID[tabID] = nil
        toolTrackingState.trackerInvocationIDsByTabID[tabID] = nil
        toolTrackingState.providerInvocationIDsByTabID[tabID] = nil
    }

    private func toolInvocationSignature(toolName: String?, argsJSON: String?) -> String {
        AgentTabSession.canonicalToolInvocationSignature(
            toolName: toolName,
            argsJSON: argsJSON
        )
    }

    private func hasNonEmptyPayload(_ payload: String?) -> Bool {
        payload?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func accountToolOutput(
        _ payload: String, item: AgentChatItem, previousResult: String?, source: ToolObservationSource, session: AgentTabSession
    ) {
        guard hasNonEmptyPayload(payload) else { return }
        if session.selectedAgent == .antigravity, item.toolName == MCPWindowToolName.selfNoop {
            // Pairing can change the invocation ID or store lifecycle JSON before a real result.
            if source == .provider, AgentToolResultPayloadRetention.isProviderLifecycleOnly(payload) { return }
            guard toolTrackingState.accountedAntigravitySelfNoopRowIDsByTabID[session.tabID, default: []].insert(item.id).inserted else { return }
        } else {
            guard !hasNonEmptyPayload(previousResult) else { return }
        }
        toolTrackingHooks.addToolOutputTokens(payload, session)
    }

    private func hasAccountableToolPayload(_ payload: String?) -> Bool {
        hasNonEmptyPayload(payload) && !isPlaceholderToolArgs(payload)
    }

    private func normalizedProviderToolName(_ name: String, session: AgentTabSession) -> String {
        let server = RepoPromptMCPServerConfiguration.defaultServerName
        let tool = MCPWindowToolName.selfNoop
        // Antigravity uses single underscores on the wire; keep the server qualification for pairing.
        guard session.selectedAgent == .antigravity, name == "mcp_\(server)_\(tool)" else { return name }
        return "mcp__\(server)__\(tool)"
    }

    private func recordQualifiedAntigravitySelfNoop(
        _ invocationID: UUID?, toolName: String, storedToolName: String, session: AgentTabSession
    ) {
        // Rows store the canonical name, so preserve the ACP server qualification by invocation.
        guard session.selectedAgent == .antigravity, storedToolName == MCPWindowToolName.selfNoop,
              MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix(toolName), let invocationID else { return }
        toolTrackingState.qualifiedAntigravitySelfNoopIDsByTabID[session.tabID, default: []].insert(invocationID)
    }

    private func isToolSummaryOnly(_ payload: String?) -> Bool {
        guard let payload,
              let args = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { return false }
        return args.count == 1 && args["toolSummary"] is String
    }

    private func isPlaceholderToolArgs(_ payload: String?) -> Bool {
        guard let payload = payload?.trimmingCharacters(in: .whitespacesAndNewlines), !payload.isEmpty else {
            return true
        }
        return canonicalizedJSON(payload) == "{}"
    }

    private func canonicalizedJSON(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
        else {
            return raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard JSONSerialization.isValidJSONObject(object),
              let canonicalData = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let canonical = String(data: canonicalData, encoding: .utf8)
        else {
            return raw
        }
        return canonical
    }

    #if DEBUG
        func testConsumeQuietEvents(_ events: [NormalizedAgentRuntimeEvent], session: AgentTabSession, runID: UUID, owner: AgentRunOwnership) async {
            let stream = AsyncStream<NormalizedAgentRuntimeEvent> { continuation in
                for event in events {
                    continuation.yield(event)
                }
                continuation.finish()
            }
            _ = await consumeEvents(stream, session: session, runID: runID, runAttemptID: owner.attemptID)
        }

        func testRetireToolCorrelation(tabID: UUID) {
            resetACPToolCorrelation(for: tabID)
        }

        func testHandleTrackerToolCall(
            invocationID: UUID,
            toolName: String,
            args: [String: Value]?,
            session: AgentTabSession
        ) {
            handleTrackerToolCall(invocationID: invocationID, toolName: toolName, args: args, session: session)
        }

        func testHandleTrackerToolResult(
            invocationID: UUID,
            toolName: String,
            args: [String: Value]?,
            resultJSON: String,
            isError: Bool,
            session: AgentTabSession
        ) {
            handleTrackerToolResult(
                invocationID: invocationID,
                toolName: toolName,
                args: args,
                resultJSON: resultJSON,
                isError: isError,
                session: session
            )
        }

        func testSyncACPSelectedModelFromRegistryIfNeeded(
            agentKind: AgentProviderKind,
            session: AgentTabSession
        ) -> Bool {
            syncACPSelectedModelFromRegistryIfNeeded(agentKind: agentKind, session: session)
        }

        static func testClassifyTransientTerminal(
            state: AgentSessionRunState,
            errorText: String?
        ) async -> (
            result: DomainAgentRunExecutionResult,
            errorText: String?,
            trace: [DomainAgentRunExecutionTraceEvent]
        ) {
            let operationResult: TransientOperationResult = switch state {
            case .completed:
                .completed
            case .cancelled:
                .cancelled
            case .failed:
                .failed(errorText: errorText)
            default:
                fatalError("Test requires a terminal ACP state")
            }
            let classification = await executeTransientOperation { operationResult }
            return (
                classification.report.result,
                classification.errorText,
                classification.report.trace
            )
        }

        static func testClassifyTransientSupersession() async -> (
            result: DomainAgentRunExecutionResult,
            errorText: String?,
            trace: [DomainAgentRunExecutionTraceEvent]
        ) {
            let classification = await executeTransientOperation { .superseded }
            return (
                classification.report.result,
                classification.errorText,
                classification.report.trace
            )
        }

        static func testValidateModelParameterApplicationReport(
            _ report: ACPModelParameterApplicationReport
        ) throws {
            try report.validateNoSkippedSelections()
        }

        static func testPerformConfigurationSequenceIfCurrent(
            isCurrent: () -> Bool,
            operations: [() async throws -> Void]
        ) async throws -> Bool {
            try await performConfigurationSequenceIfCurrent(
                isCurrent: isCurrent,
                operations: operations
            )
        }

        static func testExplicitSelectedModel(
            agentKind: AgentProviderKind,
            modelString: String?
        ) throws -> String? {
            try explicitSelectedModel(agentKind: agentKind, modelString: modelString)
        }
    #endif

    // MARK: - Provider Stream Tool Event Handling

    func syncACPSelectedModelFromRegistryIfNeeded(
        agentKind: AgentProviderKind,
        session: AgentTabSession
    ) -> Bool {
        guard let providerID = agentKind.acpProviderID,
              providerID != .cursor,
              let snapshot = AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: providerID)
        else {
            return false
        }
        let selectedModelRaw = session.selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedIsDefault = selectedModelRaw.isEmpty
            || selectedModelRaw.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
        let selectedOption = snapshot.option(matching: selectedModelRaw)
        let selectedIsPlaceholder = selectedIsDefault || selectedOption?.isPlaceholderDefault == true
        guard selectedIsPlaceholder else { return false }
        if let preferredModelRaw = snapshot.preferredModelRaw,
           session.selectedModelRaw.caseInsensitiveCompare(preferredModelRaw) != .orderedSame
        {
            session.selectedModelRaw = preferredModelRaw
            return true
        }
        if !snapshot.contains(rawModel: session.selectedModelRaw) {
            session.selectedModelRaw = AgentModelCatalog.defaultModelRaw(for: agentKind)
            return true
        }
        return false
    }

    @discardableResult
    func handleToolStreamEvent(
        _ event: AgentToolStreamEvent,
        session: AgentTabSession
    ) -> Bool {
        // ACP provider events carry the provider's tool invocation IDs, while the
        // MCP tracker sees RepoPrompt's internal invocation IDs. Render explicit
        // RepoPrompt tool cards here so AgentModeViewModel can remain provider-neutral.
        switch event {
        case let .toolCall(call):
            let toolName = normalizedProviderToolName(call.toolName, session: session)
            guard AgentToolTrackingSupport.isRepoPromptTool(toolName) else { return false }
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return true }
            #if DEBUG
                if MCPIntegrationHelper.normalizedRepoPromptToolName(call.toolName) == "agent_run" {
                    print("[ACPAgentRunToolTracking] ACP provider tool_call session=\(session.activeAgentSessionID?.uuidString ?? "nil") invocation=\(call.invocationID?.uuidString ?? "nil") tool=\(call.toolName) argsChars=\(call.argsJSON?.count ?? 0) itemCountBefore=\(session.items.count)")
                }
            #endif
            toolTrackingHooks.flushPendingAssistantDelta(session)
            toolTrackingHooks.endActiveAssistantSegment(session)
            toolTrackingHooks.endActiveReasoningSegment(session)
            let storedToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(toolName) ?? toolName
            recordQualifiedAntigravitySelfNoop(call.invocationID, toolName: toolName, storedToolName: storedToolName, session: session)
            if let id = call.invocationID { toolTrackingState.providerInvocationIDsByTabID[session.tabID, default: []].insert(id) }
            if let index = correlatedToolItemIndex(
                in: session,
                storedToolName: storedToolName,
                invocationID: call.invocationID,
                argsJSON: call.argsJSON,
                source: .provider,
                allowNameOnlyFallback: false
            ) {
                var updated = session.items[index]
                let hadArgs = hasAccountableToolPayload(updated.toolArgsJSON)
                if let trackerInvocationID = updated.toolInvocationID,
                   let providerInvocationID = call.invocationID,
                   trackerInvocationID != providerInvocationID
                {
                    recordProviderInvocation(providerInvocationID, forTrackerInvocationID: trackerInvocationID, tabID: session.tabID)
                    updated.toolInvocationID = providerInvocationID
                } else {
                    updated.toolInvocationID = updated.toolInvocationID ?? call.invocationID
                }
                updated.toolName = storedToolName
                if !isPlaceholderToolArgs(call.argsJSON) || isPlaceholderToolArgs(updated.toolArgsJSON) {
                    updated.toolArgsJSON = call.argsJSON ?? updated.toolArgsJSON
                }
                if updated.kind == .toolCall { updated.text = updated.toolArgsJSON ?? "" }
                if !hadArgs, hasAccountableToolPayload(call.argsJSON) {
                    toolTrackingHooks.addToolInputTokens(call.argsJSON, session)
                }
                session.replaceItem(at: index, with: updated)
            } else {
                if hasAccountableToolPayload(call.argsJSON) {
                    toolTrackingHooks.addToolInputTokens(call.argsJSON, session)
                }
                let toolItem = AgentChatItem.toolCall(
                    name: storedToolName,
                    invocationID: call.invocationID,
                    argsJSON: call.argsJSON,
                    sequenceIndex: session.nextSequenceIndex
                )
                session.appendItem(toolItem)
                recordProviderPlaceholderInvocationIfNeeded(call.invocationID, argsJSON: call.argsJSON, tabID: session.tabID)
            }
            toolTrackingHooks.requestUIRefresh(session, false)
            toolTrackingHooks.scheduleSave(session)
            return true

        case let .toolResult(result):
            // ACP terminal updates can omit title/name. Only an exact invocation
            // already owned by RepoPrompt can supply that missing identity.
            let knownToolName = result.invocationID.flatMap { id in
                session.indexedToolItemIndices(invocationID: id).last.flatMap { session.items[$0].toolName }
            }
            let providerToolName = normalizedProviderToolName(result.toolName, session: session)
            let toolName = AgentToolTrackingSupport.isRepoPromptTool(providerToolName) ? providerToolName : (knownToolName ?? providerToolName)
            guard AgentToolTrackingSupport.isRepoPromptTool(toolName) else { return false }
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return true }
            if let id = result.invocationID { toolTrackingState.providerInvocationIDsByTabID[session.tabID, default: []].insert(id) }
            #if DEBUG
                if MCPIntegrationHelper.normalizedRepoPromptToolName(toolName) == "agent_run" {
                    print("[ACPAgentRunToolTracking] ACP provider tool_result session=\(session.activeAgentSessionID?.uuidString ?? "nil") invocation=\(result.invocationID?.uuidString ?? "nil") tool=\(result.toolName) isError=\(result.isError) resultChars=\(result.resultJSON.count) itemCountBefore=\(session.items.count)")
                }
            #endif
            toolTrackingHooks.flushPendingAssistantDelta(session)
            toolTrackingHooks.endActiveAssistantSegment(session)
            toolTrackingHooks.endActiveReasoningSegment(session)
            removeProviderPlaceholderInvocation(result.invocationID, tabID: session.tabID)
            let storedToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(toolName) ?? toolName
            recordQualifiedAntigravitySelfNoop(result.invocationID, toolName: providerToolName, storedToolName: storedToolName, session: session)
            if let index = correlatedToolItemIndex(
                in: session,
                storedToolName: storedToolName,
                invocationID: result.invocationID,
                argsJSON: result.argsJSON,
                source: .provider,
                allowNameOnlyFallback: true
            ) {
                var updated = session.items[index]
                let previousResult = updated.toolResultJSON
                updated.kind = .toolResult
                updated.toolName = storedToolName
                if let trackerID = updated.toolInvocationID, let providerID = result.invocationID, trackerID != providerID {
                    recordProviderInvocation(providerID, forTrackerInvocationID: trackerID, tabID: session.tabID)
                    updated.toolInvocationID = providerID
                } else {
                    updated.toolInvocationID = updated.toolInvocationID ?? result.invocationID
                }
                if !isPlaceholderToolArgs(result.argsJSON) || isPlaceholderToolArgs(updated.toolArgsJSON) {
                    updated.toolArgsJSON = result.argsJSON ?? updated.toolArgsJSON
                }
                if let payload = AgentToolResultPayloadRetention.resolvedPayload(
                    existing: updated.toolResultJSON,
                    incoming: result.resultJSON,
                    incomingIsError: result.isError,
                    requireObjectReplacement: true
                ) {
                    updated.toolResultJSON = payload
                    updated.toolIsError = result.isError
                    updated.text = payload
                }
                if result.isError == true { updated.toolIsError = true }
                accountToolOutput(result.resultJSON, item: updated, previousResult: previousResult, source: .provider, session: session)
                session.replaceItem(at: index, with: updated)
            } else {
                var toolResultItem = AgentChatItem.toolResult(
                    name: storedToolName,
                    invocationID: result.invocationID,
                    resultJSON: result.resultJSON,
                    isError: result.isError,
                    sequenceIndex: session.nextSequenceIndex
                )
                toolResultItem.toolArgsJSON = result.argsJSON
                accountToolOutput(result.resultJSON, item: toolResultItem, previousResult: nil, source: .provider, session: session)
                session.appendItem(toolResultItem)
            }
            toolTrackingHooks.requestUIRefresh(session, false)
            toolTrackingHooks.scheduleSave(session)
            return true

        case let .legacyEvent(legacy):
            guard AgentToolTrackingSupport.isRepoPromptTool(legacy.toolName) else { return false }
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(legacy.toolName) else { return true }
            toolTrackingHooks.flushPendingAssistantDelta(session)
            toolTrackingHooks.endActiveAssistantSegment(session)
            toolTrackingHooks.endActiveReasoningSegment(session)
            let storedToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(legacy.toolName) ?? legacy.toolName
            let toolItem = AgentChatItem.toolCall(
                name: storedToolName,
                argsJSON: nil,
                sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(toolItem)
            toolTrackingHooks.requestUIRefresh(session, false)
            toolTrackingHooks.scheduleSave(session)
            return true
        }
    }
}
