import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
#if canImport(Darwin)
    import Darwin
#endif

@MainActor
extension CodexAgentModeCoordinator {
    func ensureCodexToolTrackingForReadySessionIfNeeded(for session: AgentTabSession, runID: UUID) async {
        guard shouldManageCodexTooling else { return }
        guard session.selectedAgent == .codexExec else { return }
        guard session.runID == runID else { return }
        guard session.codexController?.hasActiveThread == true else { return }
        await ensureCodexToolTrackingIfNeeded(for: session, runID: runID)
    }

    func ensureCodexToolTrackingIfNeeded(for session: AgentTabSession, runID: UUID) async {
        guard shouldManageCodexTooling else { return }
        await startCodexToolTracking(for: session, runID: runID)
    }

    func startCodexToolTracking(for session: AgentTabSession, runID: UUID) async {
        let capturedOwner = session.runID == runID ? session.activeRunOwnership : nil
        let controller = toolTrackingByTabID[session.tabID] ?? {
            let c = AgentToolTrackingController()
            toolTrackingByTabID[session.tabID] = c
            return c
        }()
        await controller.startTracking(
            runID: runID,
            attemptID: capturedOwner?.attemptID,
            clientNameHint: AgentProviderKind.codexExec.mcpClientNameHint,
            onCalled: { [weak self, weak session] invocationID, toolName, argsJSON in
                guard let self, let session else { return }
                if let capturedOwner, !session.isCurrentRunAttemptForCurrentBinding(capturedOwner, expectedRunID: runID) { return }
                handleCodexToolCall(invocationID: invocationID, toolName: toolName, argsJSON: argsJSON, session: session)
            },
            onCompleted: { [weak self, weak session] invocationID, toolName, argsJSON, resultJSON, isError in
                guard let self, let session else { return }
                if let capturedOwner, !session.isCurrentRunAttemptForCurrentBinding(capturedOwner, expectedRunID: runID) { return }
                handleCodexToolResult(invocationID: invocationID, toolName: toolName, argsJSON: argsJSON, resultJSON: resultJSON, isError: isError, session: session)
            }
        )
    }

    func handleCodexToolCall(
        invocationID: UUID?,
        toolName: String,
        argsJSON: String?,
        session: AgentTabSession
    ) {
        guard isRepoPromptTrackerToolName(toolName) else { return }
        logCodexTranscriptOrdering(
            "tracker toolCall received",
            session: session,
            extra: "tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil")"
        )
        recordCodexWatchdogProgress(for: session)
        updateCodexStallWatchdogState(for: session)
        sealAssistantBoundary(session)
        guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
        let toolItem = AgentChatItem.toolCall(
            name: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            sequenceIndex: session.nextSequenceIndex
        )
        session.appendItem(toolItem)
        presentationRuntime.requestUIRefresh(for: session)
    }

    func handleCodexToolResult(
        invocationID: UUID?,
        toolName: String,
        argsJSON: String?,
        resultJSON: String,
        isError: Bool,
        session: AgentTabSession
    ) {
        guard isRepoPromptTrackerToolName(toolName) else { return }
        logCodexTranscriptOrdering(
            "tracker toolResult received",
            session: session,
            extra: "tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil") isError=\(isError)"
        )
        recordCodexWatchdogProgress(for: session)
        updateCodexStallWatchdogState(for: session)
        sealAssistantBoundary(session)
        guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
        let canonicalToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(toolName) ?? toolName
        // Without an invocation ID even a name-only match can have different arguments.
        let fallbackArgsJSON = invocationID == nil ? argsJSON : nil
        var correlationPath = "none"
        var inspectedItemCount = 0
        let matchingIndex: Int? = {
            func namesMatch(_ candidate: String?) -> Bool {
                (MCPIntegrationHelper.canonicalRepoPromptToolName(candidate) ?? candidate) == canonicalToolName
            }
            if let invocationID {
                let indexedCandidates = session.indexedToolItemIndices(invocationID: invocationID)
                inspectedItemCount += indexedCandidates.count
                if let indexedMatch = indexedCandidates.last(where: { namesMatch(session.items[$0].toolName) }) {
                    correlationPath = "invocation_id"
                    return indexedMatch
                }
                let fallback = session.activeTurnToolItemIndices(where: {
                    $0.toolInvocationID == invocationID && namesMatch($0.toolName)
                })
                inspectedItemCount += fallback.scannedItemCount
                correlationPath = fallback.lastIndex == nil ? "none" : "invocation_id_active_turn_scan"
                return fallback.lastIndex
            }
            let fallbackSignature = AgentTabSession.canonicalToolInvocationSignature(
                toolName: canonicalToolName,
                argsJSON: fallbackArgsJSON
            )
            let signatureCandidates = session.indexedToolItemIndices(signature: fallbackSignature)
            inspectedItemCount += signatureCandidates.count
            if let argsMatchedIndex = signatureCandidates.last(where: {
                session.items[$0].toolInvocationID == nil && namesMatch(session.items[$0].toolName)
            }) {
                correlationPath = "signature"
                return argsMatchedIndex
            }
            let signatureFallback = session.activeTurnToolItemIndices(where: {
                $0.toolInvocationID == nil
                    && namesMatch($0.toolName)
                    && AgentTabSession.canonicalToolInvocationSignature(
                        toolName: $0.toolName,
                        argsJSON: $0.toolArgsJSON
                    ) == fallbackSignature
            })
            inspectedItemCount += signatureFallback.scannedItemCount
            if let argsMatchedIndex = signatureFallback.lastIndex {
                correlationPath = "signature_active_turn_scan"
                return argsMatchedIndex
            }
            let normalizedToolName = AgentTabSession.normalizedToolCorrelationName(canonicalToolName)
            let nameCandidates = session.indexedNilInvocationToolItemIndices(
                normalizedToolName: normalizedToolName
            )
            inspectedItemCount += nameCandidates.count
            if let nameMatchedIndex = nameCandidates.last(where: { namesMatch(session.items[$0].toolName) }) {
                correlationPath = "name_fallback"
                return nameMatchedIndex
            }
            let nameFallback = session.activeTurnToolItemIndices(where: {
                $0.toolInvocationID == nil && namesMatch($0.toolName)
            })
            inspectedItemCount += nameFallback.scannedItemCount
            correlationPath = nameFallback.lastIndex == nil ? "none" : "name_active_turn_scan"
            return nameFallback.lastIndex
        }()
        MCPToolObserverAttributionContext.record(
            correlationPath: correlationPath,
            scannedItemCount: inspectedItemCount
        )
        if let index = matchingIndex {
            // Prevent apply_patch terminal → running regression.
            if Self.shouldIgnoreApplyPatchRunningRegression(
                existingResultJSON: session.items[index].toolResultJSON,
                incomingResultJSON: resultJSON,
                toolName: toolName
            ) {
                return
            }
        }
        let finalArgsJSON: String? = if invocationID == nil {
            fallbackArgsJSON
        } else if let index = matchingIndex,
                  let existingArgs = session.items[index].toolArgsJSON,
                  Self.normalizedExternalToolName(toolName) != "write_stdin"
        {
            existingArgs
        } else {
            argsJSON
        }
        applyCodexToolResult(
            matchedIndex: matchingIndex, updateInvocationID: false, toolName: toolName,
            invocationID: invocationID, argsJSON: finalArgsJSON, resultJSON: resultJSON, isError: isError, session: session
        )
        presentationRuntime.requestUIRefresh(for: session)
    }

    private func applyCodexToolResult(
        matchedIndex: Int?, updateInvocationID: Bool, toolName: String,
        invocationID: UUID?, argsJSON: String?, resultJSON: String, isError: Bool?, session: AgentTabSession
    ) {
        if let index = matchedIndex {
            var updated = session.items[index]
            updated.kind = .toolResult
            if updateInvocationID { updated.toolInvocationID = invocationID ?? updated.toolInvocationID }
            updated.toolResultJSON = resultJSON
            updated.toolArgsJSON = argsJSON ?? updated.toolArgsJSON
            updated.toolIsError = isError
            updated.text = resultJSON
            session.replaceItem(at: index, with: updated)
        } else {
            session.appendItem(.toolResult(
                name: toolName, invocationID: invocationID, argsJSON: argsJSON,
                resultJSON: resultJSON, isError: isError, sequenceIndex: session.nextSequenceIndex
            ))
        }
        reconcileCodexCommandExecutionRunningUpdate(
            toolName: toolName, argsJSON: argsJSON, resultJSON: resultJSON, isError: isError, session: session
        )
    }

    /// Returns `true` when an incoming apply_patch running payload should be ignored
    /// because the existing transcript item already holds a terminal result.
    private static func shouldIgnoreApplyPatchRunningRegression(
        existingResultJSON: String?,
        incomingResultJSON: String,
        toolName: String
    ) -> Bool {
        let normalized = Self.normalizedExternalToolName(toolName)
        guard normalized == "apply_patch" else { return false }
        guard CodexNativeSessionController.applyPatchResultIndicatesTerminal(raw: existingResultJSON) else {
            return false
        }
        return CodexNativeSessionController.applyPatchResultIndicatesRunning(raw: incomingResultJSON)
    }

    private func enqueueAssistantDelta(
        _ delta: String,
        scope explicitScope: CodexNativeSessionController.ItemScope? = nil,
        session: AgentTabSession
    ) {
        guard !delta.isEmpty else { return }
        let effectiveScope = explicitScope ?? session.pendingCodexAssistantScope
        if let pendingScope = session.pendingCodexAssistantScope,
           let effectiveScope,
           pendingScope != effectiveScope
        {
            sealAssistantBoundary(session)
        } else if explicitScope != nil,
                  session.pendingCodexAssistantScope == nil,
                  !session.pendingAssistantDelta.isEmpty
                  || session.items.last.map({ $0.kind == .assistant && $0.isStreaming }) == true
        {
            sealAssistantBoundary(session)
        }
        if let effectiveScope {
            session.pendingCodexAssistantScope = effectiveScope
        }
        let index = session.codexAssistantRowIndex(scope: effectiveScope)
        session.enqueueCodexAssistantText(delta, at: index)
        guard session.assistantDeltaFlushTask == nil else { return }
        session.assistantDeltaTaskGeneration &+= 1
        let taskGeneration = session.assistantDeltaTaskGeneration
        let assistantDeltaFlushDelayNanos = assistantDeltaFlushDelayNanos
        session.assistantDeltaFlushTask = Task { [weak self, session] in
            do {
                try await Task.sleep(nanoseconds: assistantDeltaFlushDelayNanos)
            } catch {
                return
            }
            await session.deliverTimedAssistantDelta(generation: taskGeneration) {
                guard !Task.isCancelled, session.flushPendingCodexAssistantDeltaState() else { return }
                session.assistantDeltaFlushGeneration &+= 1
                self?.presentationRuntime.assistantDeltaApplied(
                    session,
                    sourceItemsRevision: session.sourceItemsRevision,
                    flushGeneration: session.assistantDeltaFlushGeneration
                )
            }
        }
    }

    func clearPendingAssistantDelta(_ session: AgentTabSession) {
        session.clearPendingAssistantDelta()
        session.pendingCodexAssistantScope = nil
    }

    #if DEBUG
        func test_enqueueAssistantDelta(_ delta: String, scope: CodexItemScope? = nil, session: AgentTabSession) {
            enqueueAssistantDelta(delta, scope: scope, session: session)
        }

        func test_flushPendingAssistantDelta(_ session: AgentTabSession) {
            flushPendingAssistantDelta(session)
        }
    #endif

    private func flushPendingAssistantDelta(_ session: AgentTabSession) {
        guard !session.pendingAssistantDelta.isEmpty || session.assistantDeltaFlushTask != nil else { return }
        guard session.flushPendingCodexAssistantDeltaState() else {
            session.clearPendingAssistantDelta()
            return
        }
        session.assistantDeltaFlushGeneration &+= 1
        presentationRuntime.assistantDeltaApplied(
            session,
            sourceItemsRevision: session.sourceItemsRevision,
            flushGeneration: session.assistantDeltaFlushGeneration
        )
    }

    private func sealAssistantBoundary(_ session: AgentTabSession) {
        let didFlush = session.flushPendingCodexAssistantDeltaState()
        let didSeal = session.endActiveAssistantSegment()
        session.pendingCodexAssistantScope = nil
        guard didFlush || didSeal else { return }
        session.assistantDeltaFlushGeneration &+= 1
        presentationRuntime.assistantDeltaApplied(
            session,
            sourceItemsRevision: session.sourceItemsRevision,
            flushGeneration: session.assistantDeltaFlushGeneration
        )
    }

    private func reconcileAssistantCompletion(
        _ payload: CodexNativeSessionController.AssistantCompletionPayload,
        session: AgentTabSession
    ) {
        if session.pendingCodexAssistantScope == payload.scope {
            flushPendingAssistantDelta(session)
            session.pendingCodexAssistantScope = nil
        } else if !session.pendingAssistantDelta.isEmpty
            || session.assistantDeltaFlushTask != nil
            || session.items.last.map({ $0.kind == .assistant && $0.isStreaming }) == true
        {
            sealAssistantBoundary(session)
        }

        guard session.reconcileCodexAssistantCompletion(payload) else { return }
        session.assistantDeltaFlushGeneration &+= 1
        presentationRuntime.assistantDeltaApplied(
            session,
            sourceItemsRevision: session.sourceItemsRevision,
            flushGeneration: session.assistantDeltaFlushGeneration
        )
    }

    func setRunningStatus(
        _ text: String?,
        source: AgentTabSession.RunningStatusSource?,
        session: AgentTabSession,
        urgent: Bool = false
    ) {
        guard session.updateRunningStatus(text, source: source) else { return }
        presentationRuntime.requestUIRefresh(for: session, urgent: urgent)
    }

    private func applyReasoningDelta(
        _ payload: CodexNativeSessionController.ReasoningDeltaPayload,
        session: AgentTabSession
    ) {
        let outcome = session.applyCodexReasoningDelta(payload, normalize: ReasoningTextFormatter.normalize)
        if let title = outcome.statusTitle {
            setRunningStatus(title, source: .reasoning, session: session, urgent: true)
        } else if let previousStatusTitle = outcome.clearedPreviousStatusTitle,
                  session.runningStatusSource == .reasoning,
                  session.runningStatusText == previousStatusTitle
        {
            setRunningStatus(nil, source: nil, session: session, urgent: true)
        }
        if outcome.didUpdateTranscript {
            presentationRuntime.requestUIRefresh(for: session)
        }
    }

    private func reconcileReasoningCompletion(
        _ payload: CodexNativeSessionController.ReasoningCompletionPayload,
        session: AgentTabSession
    ) {
        let outcome = session.reconcileCodexReasoningCompletion(payload, normalize: ReasoningTextFormatter.normalize)
        if let latestStatusTitle = outcome.latestStatusTitle {
            setRunningStatus(latestStatusTitle, source: .reasoning, session: session, urgent: true)
        } else if session.runningStatusSource == .reasoning {
            setRunningStatus(nil, source: nil, session: session, urgent: true)
        }
        if outcome.didChange {
            presentationRuntime.requestUIRefresh(for: session)
        }
    }

    private func finalizeStreamingItems(in session: AgentTabSession) {
        guard session.items.contains(where: \.isStreaming) else { return }
        session.mutateItemsBatch(touchActivity: false) { items in
            for index in items.indices where items[index].isStreaming {
                items[index].isStreaming = false
            }
        }
    }

    func drainCodexTerminalOutput(
        _ session: AgentTabSession,
        turnStatus: CodexNativeSessionController.TurnStatus
    ) {
        flushCommandExecutionRunningUpdates(session: session)
        flushPendingAssistantDelta(session)
        finalizeStreamingItems(in: session)
        finalizePendingToolCalls(in: session, turnStatus: turnStatus)
        finalizeLingeringRunningCommandExecutionResults(in: session, turnStatus: turnStatus)
        reconcilePersistedCodexCommandStatusIfNeeded(session: session, force: true)
        session.bumpProviderTerminalDrainGeneration()
    }

    func finalizeCodexRun(
        _ session: AgentTabSession,
        turnStatus: CodexNativeSessionController.TurnStatus,
        reason: String,
        errorMessage: String? = nil,
        notifyOnCompleted: Bool = true,
        deleteDeferredFilesWhenFailureHasNoInFlight: Bool = false,
        providerSuccessor: AgentRunTerminalCommitBarrier.ProviderSuccessor? = nil,
        expectedOwnership: AgentRunOwnership? = nil
    ) async {
        guard let ownership = session.activeRunOwnership,
              let terminalCommitBarrier,
              let terminalSessionBinder
        else {
            return
        }
        guard expectedOwnership == nil || expectedOwnership == ownership else { return }
        let expectedRunID = session.runID
        let resumeTimedOut = session.codexNativeStartupDisposition == .resumeTimedOut
        if resumeTimedOut {
            // Consume the startup failure exactly once, before any terminal await.
            session.codexNativeStartupDisposition = nil
        }
        drainCodexTerminalOutput(session, turnStatus: turnStatus)

        clearCodexRecoveryAttempt(
            for: session.runID,
            runAttemptID: ownership.attemptID
        )
        clearCodexAuthRecoveryAttempt(for: session.runID)
        clearCodexPendingAuthRetryTurn(session)
        cancelCodexTransportClosedFallback(for: session.tabID)
        resetTrackedCodexTurns(session)
        // Terminalizing without a correlated completion — a server request issue, a watchdog
        // teardown — retires the very turn the queue is waiting on. Resetting tracked turns
        // without resolving the queue here is what would leave the pump nothing to wait for.
        reconcileCodexFallbackQueueForUnidentifiedOwnerTerminal(
            session: session,
            reason: "Codex queued follow-ups were cancelled because the run ended before the turn they followed was identified."
        )
        resetCodexWatchdogState(session)
        clearCodexNativeToolLiveness(session)
        session.resetCodexStreamingTransientState()
        clearCodexPendingInteractions(in: session)

        let terminalState: AgentSessionRunState = switch turnStatus {
        case .completed:
            .completed
        case .interrupted:
            .cancelled
        case .failed:
            .failed
        }
        let attachmentDisposition: DomainAgentRunAttachmentTurnDisposition = if turnStatus == .failed {
            if deleteDeferredFilesWhenFailureHasNoInFlight,
               case .idle = session.attachmentTurnState
            {
                .deleteFiles
            } else {
                .restoreToPending
            }
        } else {
            .deleteFiles
        }
        let terminalBinding = terminalSessionBinder(session)
        let request = AgentRunTerminalCommitBarrier.Request(
            binding: terminalBinding,
            ownership: ownership,
            expectedRunID: expectedRunID,
            terminalState: terminalState,
            source: "codex.finalize.\(reason)",
            errorText: errorMessage,
            failureReason: turnStatus == .failed
                ? (Self.hasBlockedOversizedResume(session) ? .resumeHistoryTooLarge : (resumeTimedOut ? .resumeTimedOut : nil))
                : nil,
            attachmentDisposition: attachmentDisposition,
            finalizeNonCodexUsage: false,
            // A provider retry owns this boundary. The explicit queue waits for its completion.
            supportsFollowUp: providerSuccessor == nil,
            providerSuccessor: providerSuccessor,
            notifyTurnComplete: turnStatus == .completed && notifyOnCompleted,
            providerDrainGeneration: session.providerTerminalDrainGeneration,
            providerBuffersAreDrained: { [weak self] in
                self?.codexTerminalBuffersAreDrained(session) == true
            },
            postCommit: { [weak self] _, _ in
                guard let self else { return }
                presentationRuntime.requestUIRefresh(for: session, urgent: true)
                // Session-scoped Computer Use remains armed across local-user turns. Catalog
                // repair and idle reclamation must not retire its otherwise reusable controller.
                //
                // The repair is deliberately *not* gated on `providerSuccessor == nil`. A successor
                // that is still accepted or retryable is the fallback queue head, so the repair's
                // fallback-ownership guard already refuses to abandon it. A successor that was stale
                // or permanently rejected leaves no queue behind — gating on its mere presence would
                // strand the cycle on a session that has nothing left to re-drive it.
                codexRepairSessionLinkCatalogIfQuiescent(for: session)
                if session.codexController != nil {
                    scheduleCodexIdleShutdownIfNeeded(for: session, reason: reason)
                }
            }
        )
        _ = await terminalCommitBarrier.commit(request)
        if let providerSuccessor {
            scheduleCodexFallbackSuccessorRetryIfNeeded(
                session: session,
                request: request,
                providerSuccessor: providerSuccessor
            )
        }
    }

    private func codexEventScopeMatches(
        _ event: CodexNativeSessionController.Event,
        session: AgentTabSession
    ) -> Bool {
        let scope: (threadID: String?, turnID: String?, itemID: String?)? = switch event {
        case let .toolCall(_, _, _, identity?):
            (identity.threadID, identity.turnID, identity.callID)
        case let .toolResult(_, _, _, _, _, identity?):
            (identity.threadID, identity.turnID, identity.callID)
        case let .canonicalAssistantDelta(_, itemScope):
            (nil, itemScope.turnID, itemScope.itemID)
        case let .assistantCompleted(payload):
            (nil, payload.scope.turnID, payload.scope.itemID)
        case let .reasoningDelta(payload) where payload.scope != nil:
            (nil, payload.scope?.turnID, payload.scope?.itemID)
        case let .reasoningCompleted(payload):
            (nil, payload.scope.turnID, payload.scope.itemID)
        case let .livenessActivity(activity):
            (activity.threadID, activity.turnID, activity.itemID)
        case let .errorNotification(notification):
            (notification.threadID, notification.turnID, notification.itemID)
        default:
            nil
        }
        guard let scope else { return true }
        if let threadID = scope.threadID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !threadID.isEmpty,
           threadID != session.codexConversationID
        {
            return false
        }
        if let turnID = scope.turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !turnID.isEmpty
        {
            guard turnID == session.codexAuthoritativeActiveTurn?.turnID else {
                return false
            }
        }
        if scope.itemID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
           session.codexAuthoritativeActiveTurn == nil,
           session.codexAnonymousActiveTurn == nil
        {
            return false
        }
        return true
    }

    func handleCodexNativeEvent(
        _ event: CodexNativeSessionController.Event,
        session: AgentTabSession,
        sourceController: (any CodexSessionControlling)? = nil,
        dispatchedOnEventTask: Bool
    ) async {
        AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] handleEvent \(debugCodexEventSummary(event)) tab=\(session.tabID)")
        if let sourceController {
            guard let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, sourceController)
            else {
                #if DEBUG
                    if perfRecorder.isEnabled {
                        let metricKind = codexEventMetricKind(event)
                        perfRecorder.increment("provider.codex.event.staleDropped.\(metricKind)", tabID: session.tabID)
                        perfRecorder.event("provider.codex.event.staleDropped", tabID: session.tabID, fields: ["kind": metricKind])
                    }
                #endif
                return
            }
        }
        guard codexEventScopeMatches(event, session: session) else {
            #if DEBUG
                let metricKind = codexEventMetricKind(event)
                perfRecorder.increment("provider.codex.event.staleScopeDropped.\(metricKind)", tabID: session.tabID)
            #endif
            return
        }
        if let ownership = session.activeRunOwnership {
            let progress: (kind: AgentRunLivenessSignalKind, stage: AgentRunLifecycleStage, retryIntent: AgentRunRetryIntent) = switch event {
            case .toolCall, .toolResult, .commandExecutionRunning:
                (.toolActivity, .running, .none)
            case .approvalRequest, .permissionsRequest, .mcpElicitationRequest, .requestUserInput, .serverRequestIssue:
                (.interaction, .waitingForInteraction, .none)
            case .error:
                (.providerEvent, .retrying, .applicationManaged)
            case let .errorNotification(notification) where notification.willRetry != true:
                (.providerEvent, .retrying, .applicationManaged)
            case let .livenessActivity(activity):
                switch activity.kind {
                case .mcpToolProgress, .commandOrProcessOutput, .processExited, .turnPlanUpdated, .turnDiffUpdated, .itemPlanDelta, .hookLifecycle, .warning:
                    (.toolActivity, .running, .none)
                case .serverRequestResolved:
                    (.interaction, .running, .none)
                default:
                    (.providerEvent, .running, .none)
                }
            case let .errorNotification(notification) where notification.willRetry == true:
                (.providerEvent, .retrying, .providerManaged)
            default:
                (.providerEvent, .running, .none)
            }
            session.recordRunProgress(
                ownership: ownership,
                kind: progress.kind,
                stage: progress.stage,
                retryIntent: progress.retryIntent
            )
        }
        #if DEBUG
            if perfRecorder.isEnabled {
                let metricKind = codexEventMetricKind(event)
                perfRecorder.increment("provider.codex.event.accepted.\(metricKind)", tabID: session.tabID)
                perfRecorder.event(
                    "provider.codex.event.accepted",
                    tabID: session.tabID,
                    fields: [
                        "kind": metricKind,
                        "active": String(session.runState.isActive)
                    ]
                )
            }
        #endif
        let shouldKeepTransportClosedFallback: Bool = {
            let message: String
            switch event {
            case let .error(rawMessage):
                message = rawMessage
            case let .errorNotification(notification):
                let willRetry = notification.willRetry ?? Self.isRetriableStreamErrorMessage(notification.message)
                guard !willRetry else { return false }
                message = notification.message
            default:
                return false
            }
            return session.runState.isActive
                && !hasPendingCodexInteraction(for: session)
                && message.localizedCaseInsensitiveContains("transport closed")
        }()
        if !shouldKeepTransportClosedFallback {
            cancelCodexTransportClosedFallback(for: session.tabID)
        }
        let eventTimestamp = Date()
        session.codexLastEventAt = eventTimestamp
        recordCodexWatchdogProgress(for: session, at: eventTimestamp)
        defer {
            updateCodexStallWatchdogState(for: session)
        }
        switch event {
        case let .assistantDelta(delta):
            guard session.runState.isActive else { return }
            guard !delta.isEmpty else { return }
            clearCodexPendingAuthRetryTurn(session)
            enqueueAssistantDelta(delta, session: session)
            return
        case let .canonicalAssistantDelta(text, scope):
            guard session.runState.isActive else { return }
            guard !text.isEmpty else { return }
            clearCodexPendingAuthRetryTurn(session)
            enqueueAssistantDelta(text, scope: scope, session: session)
            return
        case let .assistantCompleted(payload):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            reconcileAssistantCompletion(payload, session: session)
            return
        case let .reasoningDelta(payload):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            applyReasoningDelta(payload, session: session)
            return
        case let .reasoningCompleted(payload):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            reconcileReasoningCompletion(payload, session: session)
            return
        case .responseUsage:
            return
        case let .tokenUsage(usage):
            guard session.runState.isActive else { return }
            usageRuntime.applyCodexNativeContextUsage(usage, session: session)
            session.isDirty = true
            presentationRuntime.requestUIRefresh(for: session, scope: .runtimeMetrics)
            persistenceRuntime?.scheduleSaveForCommandOutput(session: session, minInterval: 2.0)
        case let .approvalRequest(request):
            guard session.runState.isActive else { return }
            CodexComputerUsePolicy.logApprovalDecision(
                path: .approval, server: nil, armed: session.codexControllerFeatureState?.computerUseEnabled == true,
                approvalPolicy: session.permissionProfile.codexApprovalPolicy, sandboxMode: session.permissionProfile.codexSandboxMode, outcome: "surface"
            )
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            session.enqueuePendingApproval(request)
            AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
            presentationRuntime.requestUIRefresh(for: session, urgent: true)
            mcpRuntime?.handleObservedMCPStateChange(for: session)
        case let .permissionsRequest(request):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            session.pendingPermissionsRequest = request
            AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
            presentationRuntime.requestUIRefresh(for: session, urgent: true)
            mcpRuntime?.handleObservedMCPStateChange(for: session)
        case let .mcpElicitationRequest(request):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            let alreadyPending = session.pendingMCPElicitationRequest?.receipt == request.receipt
            let alreadyQueued = session.queuedMCPElicitationRequests.contains { $0.receipt == request.receipt }
            guard !alreadyPending, !alreadyQueued else { return }
            if session.pendingMCPElicitationRequest == nil {
                session.pendingMCPElicitationRequest = request
            } else {
                session.queuedMCPElicitationRequests.append(request)
            }
            AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
            presentationRuntime.requestUIRefresh(for: session, urgent: true)
            mcpRuntime?.handleObservedMCPStateChange(for: session)
        case let .requestUserInput(request):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            // Auto-approve RepoPrompt MCP tool approval requests instead of forwarding to the parent agent.
            // Codex expects the literal option label (e.g. "Allow"), not a generic "accept" decision.
            let computerUseArmed = session.codexControllerFeatureState?.computerUseEnabled == true
            if !computerUseArmed, Self.shouldAutoApproveCodexMCPToolRequest(request) {
                let response = Self.buildAutoApprovalResponse(for: request)
                await session.codexController?.respondToServerRequest(receipt: request.receipt, result: response.jsonObject)
                return
            }
            let autoApproveCompanion = CodexComputerUsePolicy.automaticallyApprovesCompanion(
                armed: computerUseArmed && session.isCodexComputerUseArmed
                    && session.codexComputerUseOwnershipTransitionHolds.isEmpty && CodexComputerUseWorkflow.isEnabled,
                approvalPolicy: session.permissionProfile.codexApprovalPolicy,
                sandboxMode: session.permissionProfile.codexSandboxMode
            )
            if computerUseArmed,
               let response = request.repoPromptOneShotAutoApprovalResponse
               ?? (autoApproveCompanion ? request.companionOneShotAutoApprovalResponse : nil),
               let controller = session.codexController
            {
                CodexComputerUsePolicy.logApprovalDecision(
                    path: .requestUserInput, server: request.repoPromptAutoApprovalVerified ? MCPIntegrationHelper.repoPromptMCPServerName : "computer-use", armed: true,
                    approvalPolicy: session.permissionProfile.codexApprovalPolicy, sandboxMode: session.permissionProfile.codexSandboxMode, outcome: "accept"
                )
                await controller.respondToServerRequest(receipt: request.receipt, result: response.jsonObject)
                return
            }
            let request = computerUseArmed ? request.computerUseReviewRequest : request
            let alreadyPending = session.pendingUserInputRequest?.receipt == request.receipt
            let alreadyQueued = session.queuedUserInputRequests.contains { $0.receipt == request.receipt }
            guard !alreadyPending, !alreadyQueued else {
                return
            }
            if request.questions.contains(where: \.isLegacyMCPToolApproval) {
                CodexComputerUsePolicy.logApprovalDecision(
                    path: .requestUserInput, server: request.repoPromptAutoApprovalVerified ? MCPIntegrationHelper.repoPromptMCPServerName : (request.computerUseCompanionVerified ? "computer-use" : nil), armed: computerUseArmed,
                    approvalPolicy: session.permissionProfile.codexApprovalPolicy, sandboxMode: session.permissionProfile.codexSandboxMode, outcome: "surface"
                )
            }
            if session.pendingUserInputRequest == nil {
                session.pendingUserInputRequest = request
            } else {
                session.queuedUserInputRequests.append(request)
            }
            AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
            presentationRuntime.requestUIRefresh(for: session, urgent: true)
        case let .serverRequestIssue(issue):
            if await attemptManagedCodexAuthRecovery(
                for: session,
                issue: issue,
                message: issue.message,
                sourceController: sourceController,
                cancelEventTask: !dispatchedOnEventTask
            ) {
                return
            }
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "server-request-\(issue.kind.rawValue)",
                errorMessage: issue.message,
                notifyOnCompleted: false,
                deleteDeferredFilesWhenFailureHasNoInFlight: true
            )
        case let .toolCall(toolName, invocationID, argsJSON, _):
            guard session.runState.isActive else { return }
            let toolName = AgentToolNamePolicy.accepted(toolName) ?? AgentToolNamePolicy.fallbackName
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            noteCodexNativeToolCall(
                toolName: toolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                session: session,
                at: eventTimestamp
            )
            if AgentToolTrackingSupport.isExplicitRepoPromptTool(toolName) {
                AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] skip native explicit RepoPrompt toolCall tool=\(toolName)")
                return
            }
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
            if Self.normalizedExternalToolName(toolName) == "bash" {
                let didUpdate = ensureLiveBashExecutionState(
                    toolName: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    processID: Self.extractProcessIDFromArgsJSON(argsJSON),
                    session: session,
                    observedAt: eventTimestamp
                ) != nil
                if didUpdate {
                    AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] ensure bash anchor/live-state tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil") liveCount=\(session.bashLiveExecutionByKey.count) totalItems=\(session.items.count)")
                    presentationRuntime.requestUIRefresh(for: session)
                }
                return
            }
            let toolItem = AgentChatItem.toolCall(
                name: toolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(toolItem)
            AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] append toolCall tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil") argsChars=\(argsJSON?.count ?? 0) totalItems=\(session.items.count)")
            presentationRuntime.requestUIRefresh(for: session)
        case let .toolResult(toolName, invocationID, argsJSON, resultJSON, isError, _):
            guard session.runState.isActive else { return }
            let toolName = AgentToolNamePolicy.accepted(toolName) ?? AgentToolNamePolicy.fallbackName
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            let parsedBashResult = Self.normalizedExternalToolName(toolName) == "bash"
                ? BashToolResultParser.parseLivenessMetadata(raw: resultJSON)
                : nil
            if let parsedBashResult, parsedBashResult.isRunning {
                noteCodexNativeToolCall(
                    toolName: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    session: session,
                    at: eventTimestamp
                )
                noteCodexNativeToolRunningSignal(
                    invocationID: invocationID,
                    processID: parsedBashResult.processID,
                    session: session,
                    at: eventTimestamp
                )
            } else {
                completeCodexNativeTool(
                    toolName: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    session: session
                )
            }
            // Transcript suppression only; the liveness span above must still close.
            if AgentToolTrackingSupport.isExplicitRepoPromptTool(toolName) {
                AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] skip native explicit RepoPrompt toolResult tool=\(toolName)")
                return
            }
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
            if Self.normalizedExternalToolName(toolName) == "bash" {
                if let parsedBashResult, parsedBashResult.isRunning {
                    if let terminalApplyResult = applyLateRunningOutputToTerminalBashResultIfNeeded(
                        toolName: toolName,
                        invocationID: invocationID,
                        argsJSON: argsJSON,
                        processID: parsedBashResult.processID,
                        appendedOutput: BashToolResultParser.parse(raw: resultJSON, argsJSON: argsJSON).output,
                        session: session
                    ) {
                        guard terminalApplyResult.didChange else { return }
                        presentationRuntime.requestUIRefresh(for: session)
                        persistenceRuntime?.scheduleSave(for: session)
                        return
                    }
                    let didUpdateLive = upsertLiveBashExecution(
                        toolName: toolName,
                        invocationID: invocationID,
                        argsJSON: argsJSON,
                        parsedResult: Self.parsedBashLivenessResult(metadata: parsedBashResult, argsJSON: argsJSON),
                        metadata: parsedBashResult,
                        session: session,
                        observedAt: eventTimestamp
                    )
                    let shouldMaterializeRunningOutput = canMaterializeRunningBashOutput(for: session)
                    let didMaterialize = shouldMaterializeRunningOutput
                        ? (existingBashExecutionLookup(
                            invocationID: invocationID,
                            processID: parsedBashResult.processID,
                            fallbackSignature: Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON),
                            session: session
                        ).map { materializeRunningBashExecution($0.state, session: session) } ?? false)
                        : false
                    if didUpdateLive || didMaterialize {
                        presentationRuntime.requestUIRefresh(
                            for: session,
                            scope: shouldMaterializeRunningOutput ? .full : .transcriptRuntime
                        )
                    }
                    return
                }
                if finalizeLiveBashExecution(
                    toolName: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    resultJSON: resultJSON,
                    statusWord: parsedBashResult?.statusWord ?? (isError == true ? "failed" : "completed"),
                    isError: isError,
                    session: session,
                    observedAt: eventTimestamp
                ) {
                    AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] finalize bash toolResult tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil") liveCount=\(session.bashLiveExecutionByKey.count)")
                    presentationRuntime.requestUIRefresh(for: session)
                    persistenceRuntime?.scheduleSave(for: session)
                }
                return
            }
            // Resolve matching transcript item across all match paths.
            let matchedIndex: Int? = {
                if let invocationID,
                   let index = session.items.lastIndex(where: { $0.toolInvocationID == invocationID })
                {
                    return index
                }
                if let idx = CodexCommandExecutionTranscriptProjector.matchingBashToolResultIndex(
                    in: session.items,
                    toolName: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    resultJSON: resultJSON
                ) {
                    return idx
                }
                guard invocationID == nil else { return nil }
                return session.items.lastIndex(where: {
                    $0.kind == .toolCall
                        && $0.toolInvocationID == nil
                        && $0.toolName == toolName
                })
            }()
            // Prevent apply_patch terminal → running regression across all match paths.
            if let matchedIndex, Self.shouldIgnoreApplyPatchRunningRegression(
                existingResultJSON: session.items[matchedIndex].toolResultJSON,
                incomingResultJSON: resultJSON,
                toolName: toolName
            ) {
                return
            }
            let isInvocationMatch = matchedIndex.map {
                invocationID != nil && session.items[$0].toolInvocationID == invocationID
            } ?? false
            applyCodexToolResult(
                matchedIndex: matchedIndex, updateInvocationID: !isInvocationMatch, toolName: toolName,
                invocationID: invocationID, argsJSON: argsJSON, resultJSON: resultJSON, isError: isError, session: session
            )
            AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] apply toolResult tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil") isError=\(isError.map(String.init(describing:)) ?? "nil") resultChars=\(resultJSON.count) totalItems=\(session.items.count)")
            presentationRuntime.requestUIRefresh(for: session)
        case let .commandExecutionRunning(runningUpdate):
            guard session.runState.isActive
                || shouldApplyCommandExecutionRunningUpdateToInactiveSession(runningUpdate, session: session)
            else { return }
            clearCodexPendingAuthRetryTurn(session)
            if runningUpdate.sealsAssistantBoundary {
                sealAssistantBoundary(session)
            } else {
                flushPendingAssistantDelta(session)
            }
            noteCodexNativeToolRunningSignal(
                invocationID: runningUpdate.invocationID,
                processID: runningUpdate.processID,
                session: session,
                at: eventTimestamp
            )
            enqueueCommandExecutionRunningUpdate(runningUpdate, session: session)
        case let .turnStarted(turnID):
            cancelCodexIdleShutdown(for: session.tabID)
            clearStaleCodexPendingInteractionsForNewTurn(turnID, session: session)
            guard let turnKind = installAuthoritativeCodexTurnForStart(
                turnID: turnID,
                session: session,
                sourceController: sourceController
            ) else {
                return
            }
            if let identity = session.codexAuthoritativeActiveTurn {
                bindCodexFallbackQueueToStartedTurn(identity, session: session)
            }
            // A transport start can arrive after the MCP instruction wait has parked. Keep
            // that live continuation authoritative for routing (and its timeout), while still
            // installing the turn identity above for completion correlation.
            if session.runState != .waitingForUser || session.instructionContinuation == nil {
                let statusText = turnKind == .compact ? "Compacting context…" : "Thinking…"
                setRunningStatus(statusText, source: .transport, session: session, urgent: true)
                session.runState = .running
            }
            presentationRuntime.setAgentRunActive(session, isActive: true)
            presentationRuntime.requestUIRefresh(for: session, urgent: true)
        case let .turnCompleted(turnID, status, failure):
            let completionOwnership = session.activeRunOwnership
            if bufferCodexTurnCompletionDuringReattachIfNeeded(
                turnID: turnID,
                status: status,
                failure: failure,
                session: session,
                sourceController: sourceController
            ) {
                return
            }
            guard let completion = correlatedCodexTurnKindForCompletion(
                turnID: turnID,
                session: session
            ) else {
                return
            }
            let failureMessage = status == .failed
                ? (failure?.message ?? "Codex turn failed.")
                : nil
            if let failureMessage,
               await attemptManagedCodexAuthRecovery(
                   for: session,
                   issue: nil,
                   message: failureMessage,
                   sourceController: sourceController,
                   cancelEventTask: !dispatchedOnEventTask
               )
            {
                return
            }
            let turnKind = completion.turnKind
            let completedIdentity = completion.authoritativeIdentity
            // The lifecycle start event can land before the accepted receipt is recorded, in
            // which case it never rebound the queue. Upgrade here so successor matching and
            // blocked-queue abandonment both see the authoritative blocker.
            if let completedIdentity {
                upgradeCodexFallbackHookGateOwnerBlocker(to: completedIdentity, session: session)
            }
            var earlyCompletion: EarlyCompletion?
            defer {
                if let earlyCompletion, earlyCompletionsByDispatchOwner[earlyCompletion.owner] === earlyCompletion {
                    earlyCompletionsByDispatchOwner.removeValue(forKey: earlyCompletion.owner)
                    earlyCompletion.sender?.resume()
                }
            }
            let providerSuccessor = await codexFallbackSuccessorForCompletion(
                turnID: turnID,
                status: status,
                completedIdentity: completedIdentity,
                earlyCompletion: &earlyCompletion,
                session: session
            )
            abandonCodexFallbackQueueBlockedByTerminalTurn(
                completedIdentity,
                status: status,
                session: session
            )
            if completedIdentity == nil {
                reconcileCodexFallbackQueueForUnidentifiedOwnerTerminal(
                    session: session,
                    reason: "Codex queued follow-ups were cancelled because the turn they followed ended with \(status) without an identifiable turn."
                )
            }
            if turnKind == .compact {
                if status == .completed {
                    markCodexContextCompacted(session)
                    var state = session.selfCompactState
                    if let active = state.active,
                       active.compactRunID == session.runID,
                       active.compactRunAttemptID == session.activeRunAttemptID,
                       active.canAcceptCompactConfirmation
                    {
                        state.active?.compactTurnSucceeded = true
                        session.selfCompactState = state
                        persistenceRuntime?.scheduleSave(for: session)
                    }
                }
                await finalizeCodexRun(
                    session,
                    turnStatus: status,
                    reason: "compact-turn-completed-\(status)",
                    errorMessage: failureMessage,
                    providerSuccessor: providerSuccessor
                )
                AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] compact turnCompleted turnID=\(turnID ?? "nil") status=\(status) runState=\(session.runState)")
                return
            }
            if session.runState == .cancelled, status != .interrupted {
                return
            }
            if session.runState == .failed, status != .failed {
                return
            }
            await finalizeCodexRun(
                session,
                turnStatus: status,
                reason: "turn-completed-\(status)",
                errorMessage: failureMessage,
                providerSuccessor: providerSuccessor,
                expectedOwnership: completionOwnership
            )
            AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] turnCompleted turnID=\(turnID ?? "nil") status=\(status) items=\(session.items.count) runState=\(session.runState)")
        case .contextCompacted:
            markCodexContextCompacted(session)
        case let .livenessActivity(activity):
            guard session.runState.isActive else { return }
            if !activity.activeFlags.isEmpty {
                reconcileCodexReportedWaitingFlags(activity.activeFlags, session: session)
            }
            if activity.kind == .threadStatusChanged,
               activity.activeFlags.isEmpty,
               session.runningStatusSource == .transport
            {
                setRunningStatus("Codex is active…", source: .transport, session: session, urgent: true)
            }
            presentationRuntime.setAgentRunActive(session, isActive: true)
            presentationRuntime.requestUIRefresh(for: session, scope: .runtimeMetrics)
        case let .errorNotification(notification):
            let willRetry: Bool
            if let structuredWillRetry = notification.willRetry {
                willRetry = structuredWillRetry
            } else {
                willRetry = Self.isRetriableStreamErrorMessage(notification.message)
                recordCodexRetryHeuristicFallback(session: session, message: notification.message)
            }
            await handleCodexErrorEvent(
                notification.message, willRetry: willRetry, session: session, sourceController: sourceController,
                cancelEventTask: !dispatchedOnEventTask,
                isCapacityRetry: Self.isCodexCapacityRetryNotification(notification),
                notificationTurnID: notification.turnID
            )
        case let .error(message):
            let willRetry = Self.isRetriableStreamErrorMessage(message)
            recordCodexRetryHeuristicFallback(session: session, message: message)
            await handleCodexErrorEvent(
                message, willRetry: willRetry, session: session, sourceController: sourceController,
                cancelEventTask: !dispatchedOnEventTask
            )
        case let .system(message):
            let systemItem = AgentChatItem.system(message, sequenceIndex: session.nextSequenceIndex)
            session.appendItem(systemItem)
            presentationRuntime.requestUIRefresh(for: session)
        }
    }

    /// `isCapacityRetry` marks a notice Codex attributes to a provider capacity rejection.
    private func handleCodexErrorEvent(
        _ message: String, willRetry: Bool, session: AgentTabSession,
        sourceController: (any CodexSessionControlling)?, cancelEventTask: Bool,
        isCapacityRetry: Bool = false, notificationTurnID: String? = nil
    ) async {
        if willRetry, session.runState.isActive {
            if let ownership = session.activeRunOwnership {
                session.recordRunProgress(
                    ownership: ownership,
                    kind: .providerEvent,
                    stage: .retrying,
                    retryIntent: .providerManaged
                )
            }
            if isCapacityRetry {
                noteCodexCapacityRetry(session: session, notificationTurnID: notificationTurnID)
            }
            if isCapacityRetry,
               let retry = Self.codexRetryAttempt(fromReconnectMessage: message)
            {
                setCodexWatchdogOwnedStatus(
                    Self.codexCapacityRetryStatusText(attempt: retry.attempt, maxAttempts: retry.maxAttempts),
                    source: .reconnect,
                    session: session
                )
            } else {
                setRunningStatus(message, source: .reconnect, session: session, urgent: true)
            }
            presentationRuntime.setAgentRunActive(session, isActive: true)
            presentationRuntime.requestUIRefresh(for: session, urgent: true, scope: .runtimeMetrics)
            return
        }
        if await attemptManagedCodexAuthRecovery(
            for: session,
            issue: nil,
            message: message,
            sourceController: sourceController,
            cancelEventTask: cancelEventTask
        ) {
            return
        }
        await handleTerminalCodexError(
            message,
            session: session,
            sourceController: sourceController
        )
    }

    private func handleTerminalCodexError(
        _ message: String,
        session: AgentTabSession,
        sourceController: (any CodexSessionControlling)?
    ) async {
        let isTransportClosed = message.localizedCaseInsensitiveContains("transport closed")
        if isTransportClosed {
            if !session.runState.isActive {
                _ = invalidateCodexControllerForReconnect(
                    session: session,
                    expectedController: sourceController,
                    source: "transport-closed",
                    cancelEventTask: false
                )
                setRunningStatus(nil, source: nil, session: session)
                clearCodexPendingInteractions(in: session)
                AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
                mcpRuntime?.handleObservedMCPStateChange(for: session)
                presentationRuntime.setAgentRunActive(session, isActive: false)
                presentationRuntime.requestUIRefresh(for: session, urgent: true)
                persistenceRuntime?.scheduleSave(for: session)
                scheduleCodexIdleShutdownIfNeeded(for: session, reason: "transport-closed-idle")
                return
            }
            if !hasPendingCodexInteraction(for: session) {
                setRunningStatus("Reconnecting…", source: .reconnect, session: session, urgent: true)
                presentationRuntime.setAgentRunActive(session, isActive: true)
                presentationRuntime.requestUIRefresh(for: session, urgent: true, scope: .runtimeMetrics)
                if let sourceController {
                    scheduleCodexTransportClosedFallback(for: session, sourceController: sourceController)
                }
            }
            return
        }
        await finalizeCodexRun(
            session,
            turnStatus: .failed,
            reason: "error",
            errorMessage: message,
            notifyOnCompleted: false,
            deleteDeferredFilesWhenFailureHasNoInFlight: true
        )
    }

    private func recordCodexRetryHeuristicFallback(
        session: AgentTabSession,
        message: String
    ) {
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment("provider.codex.retry.heuristicFallback", tabID: session.tabID)
                perfRecorder.event(
                    "provider.codex.retry.heuristicFallback",
                    tabID: session.tabID,
                    fields: ["message": String(message.prefix(160))]
                )
            }
        #endif
    }
}
