import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Provider event application and buffered transcript mutation. Presentation is optional; accepted
/// stream events, usage and terminal transcript repair remain runtime work when it detaches.
@MainActor
final class AgentSessionStreamRuntime {
    private weak var scope: AgentSessionRuntimeStore.Scope?
    private let usage: AgentSessionUsageRuntime
    private let persistence: AgentSessionPersistenceRuntime
    private let presentation: AgentSessionPresentationRuntime
    private var runService: AgentModeRunService? {
        scope?.execution
    }

    weak var codexCoordinator: CodexAgentModeCoordinator?
    var assistantFlushDelay: () async throws -> Void = { try await Task.sleep(nanoseconds: 25_000_000) }
    var backgroundAssistantFlushDelay: () async throws -> Void = { try await Task.sleep(nanoseconds: 250_000_000) }
    var claudeReasoningStatusFlushDelay: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }

    var claudeReasoningStatusNowNanos: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    var claudeReasoningStatusMinIntervalNanos: UInt64 = AgentSessionStreamRuntime.claudeReasoningStatusUpdateIntervalNanos
    #if DEBUG
        var claudeReasoningExtractionEnabled = ClaudeReasoningExtractionFeature.isEnabled
    #else
        private let claudeReasoningExtractionEnabled = ClaudeReasoningExtractionFeature.isEnabled
    #endif

    init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
        usage = scope.usage
        persistence = scope.persistence
        presentation = scope.presentation
    }

    func makeRunHooks() -> AgentModeRunService.TranscriptProjectionHooks {
        .init(
            handleHeadlessStreamResult: { [self] result, session, runID, attemptID in
                await handleStreamResult(result, session: session, runID: runID, runAttemptID: attemptID)
            },
            finalizeStreamingItems: { [self] in finalizeStreamingItems(in: $0) },
            finalizePendingToolCalls: { [self] session, state in
                _ = finalizePendingToolCalls(in: session, terminalState: state, includeExplicitRepoPromptToolCalls: AgentTranscriptQualityRepair.shouldFinalizeExplicitRepoPromptTools(context: .liveTerminal(agentKind: session.selectedAgent)))
            },
            finalizePendingToolCallsWithUpperBound: { [self] session, state, upperBound in
                _ = finalizePendingToolCalls(in: session, terminalState: state, includeExplicitRepoPromptToolCalls: AgentTranscriptQualityRepair.shouldFinalizeExplicitRepoPromptTools(context: .liveTerminal(agentKind: session.selectedAgent)), maxSequenceIndexExclusive: upperBound)
            },
            flushPendingAssistantDelta: { [self] in flushPendingAssistantDelta($0) },
            beginClaudeProviderOutputSegment: { [self] in flushPendingAssistantDelta($0)
                endActiveAssistantSegment($0)
            },
            clearPendingAssistantDelta: { [self] in clearPendingAssistantDelta($0) }
        )
    }

    func makeToolTrackingHooks() -> AgentToolTrackingHooks {
        .init(
            flushPendingAssistantDelta: { [self] in flushPendingAssistantDelta($0) },
            endActiveAssistantSegment: { [self] in endActiveAssistantSegment($0) },
            endActiveReasoningSegment: { [self] in endActiveReasoningSegment($0) },
            sealAssistantBoundary: { [self] in flushPendingAssistantDelta($0)
                endActiveAssistantSegment($0)
            },
            requestUIRefresh: { [presentation] in presentation.makeRunHooks().requestUIRefresh($0, $1) },
            scheduleSave: { [persistence] in persistence.scheduleSave(for: $0) },
            addToolInputTokens: { [usage] in usage.addToolInputTokens($0, for: $1) },
            addToolOutputTokens: { [usage] in usage.addToolOutputTokens($0, for: $1) }
        )
    }

    private static let claudeReasoningStatusBufferCharacterLimit = 4000
    private static let claudeReasoningStatusUpdateIntervalNanos: UInt64 = 120_000_000

    #if DEBUG
        private static func claudeReasoningDebug(_ message: @autoclosure () -> String) {
            guard ClaudeReasoningExtractionFeature.isEnabled else { return }
            let line = "[ClaudeReasoningDebug][ViewModel] \(message())"
            print(line)
            ClaudeReasoningDebugLog.append(line)
        }
    #else
        private static func claudeReasoningDebug(_ message: @autoclosure () -> String) {}
    #endif

    static func claudeReasoningDebugSnippet(_ text: String, limit: Int = 160) -> String {
        AgentClaudeReasoningPreviewFormatter.debugSnippet(text, limit: limit)
    }

    static func claudeReasoningStatusPreview(from rawBuffer: String) -> String? {
        AgentClaudeReasoningPreviewFormatter.preview(from: rawBuffer, normalize: ReasoningTextFormatter.normalize)
    }

    @discardableResult
    func setTransportRunningStatus(
        _ text: String?,
        session: AgentTabSession,
        allowOverrideReasoning: Bool = false
    ) -> Bool {
        session.setTransportRunningStatus(text, allowOverrideReasoning: allowOverrideReasoning)
    }

    @discardableResult
    func applyClaudeReasoningStatusDelta(_ delta: String, session: AgentTabSession) -> Bool {
        guard claudeReasoningExtractionEnabled else { return false }
        guard session.selectedAgent.usesClaudeNativeRuntime else {
            Self.claudeReasoningDebug("drop delta for non-Claude-native agent tab=\(session.tabID.uuidString) selectedAgent=\(session.selectedAgent.rawValue)")
            return false
        }
        let trimmedDelta = delta.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDelta.isEmpty else {
            Self.claudeReasoningDebug("drop empty reasoning delta tab=\(session.tabID.uuidString)")
            return false
        }
        Self.claudeReasoningDebug("apply delta tab=\(session.tabID.uuidString) deltaLen=\(delta.count) trimmedLen=\(trimmedDelta.count) snippet=\(Self.claudeReasoningDebugSnippet(delta)) statusBefore=\(session.runningStatusText ?? "nil") sourceBefore=\(String(describing: session.runningStatusSource))")
        session.claudeReasoningStatusBuffer += delta
        if session.claudeReasoningStatusBuffer.count > Self.claudeReasoningStatusBufferCharacterLimit {
            session.claudeReasoningStatusBuffer = String(session.claudeReasoningStatusBuffer.suffix(Self.claudeReasoningStatusBufferCharacterLimit))
            Self.claudeReasoningDebug("trimmed reasoning buffer tab=\(session.tabID.uuidString) bufferLen=\(session.claudeReasoningStatusBuffer.count)")
        }
        // A single pending task reads the latest bounded buffer. Do not build a second
        // preview per token, even if the previous display string did not change.
        guard session.claudeReasoningStatusFlushTask == nil else { return false }
        let now = claudeReasoningStatusNowNanos()
        let interval = claudeReasoningStatusMinIntervalNanos
        var delay = interval
        if session.runningStatusSource == .reasoning {
            if let last = session.claudeReasoningLastPreviewNanos {
                let elapsed = now - min(last, now)
                delay = interval - min(interval, elapsed)
            } else {
                delay = 0
            }
            if delay == 0 { return publishClaudeReasoningStatus(session) }
        }

        let binding = session.currentRestorationBindingToken
        let attempt = session.activeRunAttemptID
        let capturedScope = scope
        session.claudeReasoningStatusFlushTask = Task { [self, session, capturedScope, delay] in
            do {
                try await claudeReasoningStatusFlushDelay(delay)
            } catch {
                if !Task.isCancelled { session.claudeReasoningStatusFlushTask = nil }
                return
            }
            // A cancelled task no longer owns this slot. A new preview may already be queued.
            guard !Task.isCancelled else { return }
            session.claudeReasoningStatusFlushTask = nil
            guard capturedScope?.sessions[session.tabID] === session,
                  session.currentRestorationBindingToken == binding,
                  session.activeRunAttemptID == attempt,
                  session.selectedAgent.usesClaudeNativeRuntime
            else {
                session.clearClaudeReasoningStatus(clearDisplayedStatus: false)
                return
            }
            _ = publishClaudeReasoningStatus(session)
        }
        return false
    }

    private func publishClaudeReasoningStatus(_ session: AgentTabSession) -> Bool {
        session.claudeReasoningLastPreviewNanos = claudeReasoningStatusNowNanos()
        guard let preview = Self.claudeReasoningStatusPreview(from: session.claudeReasoningStatusBuffer),
              session.setRunningStatus(preview, source: .reasoning)
        else { return false }
        presentation.makeRunHooks().requestUIRefresh(session, false)
        return true
    }

    @discardableResult
    func clearClaudeReasoningStatus(_ session: AgentTabSession) -> Bool {
        guard session.selectedAgent.usesClaudeNativeRuntime else { return false }
        let shouldLog = !session.claudeReasoningStatusBuffer.isEmpty
            || session.claudeReasoningStatusFlushTask != nil
            || session.runningStatusSource == .reasoning
        if shouldLog {
            Self.claudeReasoningDebug("clear status tab=\(session.tabID.uuidString) bufferLen=\(session.claudeReasoningStatusBuffer.count) pending=\(session.claudeReasoningStatusFlushTask != nil) source=\(String(describing: session.runningStatusSource))")
        }
        let changed = session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        if shouldLog {
            Self.claudeReasoningDebug("clear status complete tab=\(session.tabID.uuidString) changed=\(changed) statusAfter=\(session.runningStatusText ?? "nil") sourceAfter=\(String(describing: session.runningStatusSource))")
        }
        return changed
    }

    func handleStreamResult(
        _ result: AIStreamResult,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID
    ) async {
        if session.activeRunAttemptID != runAttemptID,
           let reroutedSession = scope?.sessions.values.first(where: {
               $0.runID == runID && $0.activeRunAttemptID == runAttemptID
           }),
           reroutedSession !== session
        {
            await handleStreamResult(
                result,
                session: reroutedSession,
                runID: runID,
                runAttemptID: runAttemptID
            )
            return
        }
        guard session.runID == runID,
              session.activeRunAttemptID == runAttemptID,
              let owner = session.activeRunOwnership,
              session.isCurrentRunAttemptForCurrentBinding(owner) else { return }
        var shouldUpdateBindings = false
        @MainActor func outputStartKey() -> Int {
            let attemptStart = session.activeRunAttemptStartSequenceIndex.flatMap {
                $0.attemptID == owner.attemptID ? $0.startSequenceIndex : nil
            } ?? session.nextSequenceIndex
            let providerStart = session.claudeProviderOutputBoundary.flatMap {
                $0.attemptID == owner.attemptID ? $0.startSequenceIndex : nil
            }
            return max(attemptStart, providerStart ?? attemptStart)
        }

        @MainActor func consumedProviderToolEvent(_ toolName: String) -> Bool {
            flushPendingAssistantDelta(session)
            endActiveAssistantSegment(session)
            endActiveReasoningSegment(session)
            if runService?.handleProviderToolStreamEvent(result, session: session) == true {
                shouldUpdateBindings = true
                return true
            }
            return AgentToolTrackingSupport.shouldSuppressProviderToolEvent(
                toolName: toolName, invocationID: result.toolInvocationID
            )
        }
        switch result.type {
        case "content":
            // Normal content text
            guard let content = result.text, !content.isEmpty else { break }
            shouldUpdateBindings = clearClaudeReasoningStatus(session) || shouldUpdateBindings
            enqueueAssistantDelta(content, session: session)

        case "final_content":
            // Final authoritative message content for the turn.
            guard let content = result.text else { break }
            shouldUpdateBindings = clearClaudeReasoningStatus(session) || shouldUpdateBindings
            // Materialize any pending content delta first so we preserve ordering.
            flushPendingAssistantDelta(session)
            if session.applyFinalAssistantContent(content, outputStart: outputStartKey()) {
                shouldUpdateBindings = true
            }

        case "reasoning":
            guard claudeReasoningExtractionEnabled else { break }
            // Claude provider-internal reasoning/thinking traces update only the
            // transient running-status row. They are intentionally never added to
            // the persisted chat transcript.
            Self.claudeReasoningDebug("handleStreamResult reasoning tab=\(session.tabID.uuidString) hasReasoning=\(result.reasoning != nil) textLen=\(result.text?.count ?? 0) reasoningLen=\(result.reasoning?.count ?? 0) selectedAgent=\(session.selectedAgent.rawValue)")
            if session.selectedAgent.usesClaudeNativeRuntime,
               let reasoning = result.reasoning ?? result.text
            {
                applyClaudeReasoningStatusDelta(reasoning, session: session)
            } else {
                Self.claudeReasoningDebug("reasoning result ignored tab=\(session.tabID.uuidString) usesClaudeNative=\(session.selectedAgent.usesClaudeNativeRuntime)")
            }

        case "tool_call":
            // Structured tool call event with args. Keep any Claude reasoning
            // status visible through tool execution; it is replaced by the next
            // reasoning update or cleared when assistant content starts.
            guard let toolName = result.toolName else { break }
            let argsJSON = result.toolArgsJSON ?? result.toolArgs
            if consumedProviderToolEvent(toolName) { break }
            usage.addToolInputTokens(argsJSON, for: session)
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { break }
            if AgentToolTrackingSupport.shouldAutoCompleteProviderToolCall(
                for: session,
                toolName: toolName,
                invocationID: result.toolInvocationID
            ) {
                let syntheticResultJSON = AgentToolTrackingSupport.syntheticCompletedToolResultJSON(
                    note: "Provider emitted tool_call without a matching tool_result event."
                )
                var toolResultItem = AgentChatItem.toolResult(
                    name: toolName,
                    invocationID: result.toolInvocationID,
                    resultJSON: syntheticResultJSON,
                    isError: false,
                    sequenceIndex: session.nextSequenceIndex
                )
                toolResultItem.toolArgsJSON = argsJSON
                session.appendItem(toolResultItem)
            } else {
                let toolItem = AgentChatItem.toolCall(name: toolName, invocationID: result.toolInvocationID, argsJSON: argsJSON, sequenceIndex: session.nextSequenceIndex)
                session.appendItem(toolItem)
            }
            shouldUpdateBindings = true

        case "tool_result":
            // Structured tool result event with output. Preserve Claude reasoning
            // status across tool results.
            guard let toolName = result.toolName else { break }
            let outputJSON = result.toolResultJSON ?? result.toolOutput ?? ""
            let argsJSON = result.toolArgsJSON ?? result.toolArgs
            if consumedProviderToolEvent(toolName) { break }
            usage.addToolOutputTokens(outputJSON, for: session)
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { break }
            session.applyToolResultPayload(
                name: toolName,
                invocationID: result.toolInvocationID,
                argsJSON: argsJSON,
                outputJSON: outputJSON,
                isError: result.toolIsError,
                outputStart: outputStartKey()
            )
            codexCoordinator?.reconcileCodexCommandExecutionRunningUpdate(
                toolName: toolName,
                argsJSON: argsJSON,
                resultJSON: outputJSON,
                isError: result.toolIsError,
                session: session
            )
            shouldUpdateBindings = true

        case "event":
            // Legacy tool usage event (e.g., "Using tool: read_file") - fallback for compatibility
            if let eventText = result.text, eventText.hasPrefix("Using tool: ") {
                flushPendingAssistantDelta(session)
                endActiveAssistantSegment(session)
                endActiveReasoningSegment(session)
                let toolName = String(eventText.dropFirst("Using tool: ".count))
                if AgentToolTrackingSupport.shouldSuppressProviderToolEvent(toolName: toolName, invocationID: nil) {
                    break
                }
                guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { break }
                let toolItem = AgentChatItem.toolCall(name: toolName, argsJSON: nil, sequenceIndex: session.nextSequenceIndex)
                session.appendItem(toolItem)
                shouldUpdateBindings = true
            }

        case "tool_progress":
            if let progress = result.text?.trimmingCharacters(in: .whitespacesAndNewlines), !progress.isEmpty {
                shouldUpdateBindings = setTransportRunningStatus(progress, session: session) || shouldUpdateBindings
            }

        case "status":
            usage.nonCodexContextUsageEstimator(for: session.selectedAgent)?.ingestStatusSignal(result.text, session: session)
            let statusText = session.selectedAgent.usesClaudeNativeRuntime
                ? AgentClaudeReasoningPreviewFormatter.displayableStatusText(result.text)
                : result.text?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let statusText, !statusText.isEmpty {
                shouldUpdateBindings = setTransportRunningStatus(statusText, session: session) || shouldUpdateBindings
            } else if session.selectedAgent.usesClaudeNativeRuntime,
                      result.text?.range(of: "Permission mode:", options: [.caseInsensitive]) != nil,
                      session.runningStatusSource != .reasoning
            {
                shouldUpdateBindings = session.setRunningStatus(nil, source: nil) || shouldUpdateBindings
            }

        case "usage":
            if usage.ingestNonCodexUsageReport(
                promptTokens: result.promptTokens,
                completionTokens: result.completionTokens,
                contextUsedTokens: result.contextUsedTokens,
                modelContextWindow: result.modelContextWindow,
                session: session
            ) {
                shouldUpdateBindings = true
            }

        case "auth_status":
            if let status = result.text?.trimmingCharacters(in: .whitespacesAndNewlines), !status.isEmpty {
                shouldUpdateBindings = setTransportRunningStatus(status, session: session, allowOverrideReasoning: true) || shouldUpdateBindings
                let systemItem = AgentChatItem.system(status, sequenceIndex: session.nextSequenceIndex)
                session.appendItem(systemItem)
                shouldUpdateBindings = true
            }

        case "session_state_changed":
            // Claude Code lifecycle event — update run-state UI only, no transcript rows.
            let state = result.text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            switch state {
            case "idle":
                shouldUpdateBindings = clearClaudeReasoningStatus(session) || shouldUpdateBindings
                shouldUpdateBindings = session.setRunningStatus(nil, source: nil) || shouldUpdateBindings
            case "running":
                // Keep active reasoning previews; otherwise show the generic fallback.
                if session.runningStatusText == nil {
                    shouldUpdateBindings = setTransportRunningStatus("Thinking…", session: session) || shouldUpdateBindings
                }
            default:
                if !state.isEmpty {
                    // Humanize: replace underscores with spaces, capitalize words
                    let humanized = state.replacingOccurrences(of: "_", with: " ").capitalized
                    shouldUpdateBindings = setTransportRunningStatus(humanized, session: session) || shouldUpdateBindings
                }
            }

        case "task_progress":
            // Claude Code task progress — update running status text, no transcript rows.
            // Do not displace a visible Claude reasoning preview.
            if let progressText = result.text?.trimmingCharacters(in: .whitespacesAndNewlines),
               !progressText.isEmpty
            {
                shouldUpdateBindings = setTransportRunningStatus(progressText, session: session) || shouldUpdateBindings
            }

        case "system":
            // System messages - skip lifecycle messages that don't need UI display.
            // Preserve Claude reasoning previews until the next reasoning or assistant message.
            if let text = result.text, !text.isEmpty {
                usage.nonCodexContextUsageEstimator(for: session.selectedAgent)?.ingestSystemSignal(text, session: session)
                flushPendingAssistantDelta(session)
                endActiveAssistantSegment(session)
                // Filter out agent lifecycle messages that shouldn't appear in chat
                let skipMessages = ["Agent initialized", "Agent completed", "Agent cancelled"]
                guard !skipMessages.contains(text) else { break }
                let systemItem = AgentChatItem.system(text, sequenceIndex: session.nextSequenceIndex)
                session.appendItem(systemItem)
                shouldUpdateBindings = true
            }

        case "error":
            // Error messages. Preserve Claude reasoning previews until terminal
            // finalization clears run state.
            if let text = result.text, !text.isEmpty {
                flushPendingAssistantDelta(session)
                endActiveAssistantSegment(session)
                let errorItem = AgentChatItem.error(text, sequenceIndex: session.nextSequenceIndex)
                session.appendItem(errorItem)
                shouldUpdateBindings = true
            }

        case "message_stop":
            shouldUpdateBindings = clearClaudeReasoningStatus(session) || shouldUpdateBindings
            shouldUpdateBindings = session.setRunningStatus(nil, source: nil) || shouldUpdateBindings
            flushPendingAssistantDelta(session)
            endActiveAssistantSegment(session)
            // Stream completed - assistant streaming segments already finalized above.

            // Store provider session ID for resumption (native Claude or ACP runtimes).
            if let sessionID = result.providerSessionID,
               session.selectedAgent.usesClaudeNativeRuntime || session.selectedAgent.acpProviderID != nil
            {
                session.providerSessionID = sessionID
                session.providerCleanupHandle = ProviderConversationCleanupHandle.resolved(
                    provider: session.selectedAgent.rawValue,
                    explicit: nil,
                    providerSessionID: sessionID,
                    codexConversationID: session.codexConversationID,
                    codexRolloutPath: session.codexRolloutPath
                )
                session.isDirty = true
                persistence.scheduleSave(for: session)
            }

            // Track per-turn token usage for resumable non-Codex agents.
            if usage.ingestNonCodexTurnFinalization(
                promptTokens: result.promptTokens,
                completionTokens: result.completionTokens,
                contextUsedTokens: result.contextUsedTokens,
                modelContextWindow: result.modelContextWindow,
                session: session
            ) {
                persistence.scheduleSave(for: session)
            }
            shouldUpdateBindings = true

        case AIStreamResult.lifecycleType:
            // Lifecycle events (init/complete/cancel) are not rendered in chat
            // They're handled via session.runState for UI state management
            break

        default:
            break
        }

        if shouldUpdateBindings {
            presentation.makeRunHooks().requestUIRefresh(session, false)
        }
    }

    func finalizeStreamingItems(in session: AgentTabSession) {
        session.finalizeStreamingItems()
    }

    @discardableResult
    func finalizePendingToolCalls(
        in session: AgentTabSession,
        terminalState: AgentSessionRunState,
        includeExplicitRepoPromptToolCalls: Bool = false
    ) -> Int {
        finalizePendingToolCalls(
            in: session,
            terminalState: terminalState,
            includeExplicitRepoPromptToolCalls: includeExplicitRepoPromptToolCalls,
            maxSequenceIndexExclusive: nil
        )
    }

    @discardableResult
    func finalizePendingToolCalls(
        in session: AgentTabSession,
        terminalState: AgentSessionRunState,
        includeExplicitRepoPromptToolCalls: Bool = false,
        maxSequenceIndexExclusive: Int?
    ) -> Int {
        let finalizedCount: Int
        if let scope {
            finalizedCount = scope.finalizePendingToolCalls(
                in: session,
                terminalState: terminalState,
                includeExplicitRepoPromptToolCalls: includeExplicitRepoPromptToolCalls,
                maxSequenceIndexExclusive: maxSequenceIndexExclusive
            )
        } else {
            finalizedCount = session.finalizePendingToolCalls(
                terminalState: terminalState,
                includeExplicitRepoPromptToolCalls: includeExplicitRepoPromptToolCalls,
                maxSequenceIndexExclusive: maxSequenceIndexExclusive
            )
            if finalizedCount > 0 {
                AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: .manualRefresh)
                presentation.derivedTranscriptChanged(session)
            }
        }
        #if DEBUG
            if includeExplicitRepoPromptToolCalls || finalizedCount > 0 {
                let tail = session.items.suffix(6).map { item in
                    let tool = item.toolName ?? "-"
                    return "\(item.sequenceIndex):\(item.kind.rawValue):\(tool)"
                }.joined(separator: " | ")
                print("[ACPAgentRunToolTracking] finalizePendingToolCalls session=\(session.activeAgentSessionID?.uuidString ?? "nil") agent=\(session.selectedAgent.rawValue) state=\(terminalState.rawValue) includeExplicit=\(includeExplicitRepoPromptToolCalls) finalized=\(finalizedCount) tail=\(tail)")
            }
        #endif
        return finalizedCount
    }

    @discardableResult
    nonisolated static func finalizePendingToolCallsInItems(
        _ items: inout [AgentChatItem],
        terminalState: AgentSessionRunState,
        includeExplicitRepoPromptToolCalls: Bool = false,
        maxSequenceIndexExclusive: Int?
    ) -> Int {
        AgentTabSession.finalizePendingToolCallsInItems(
            &items,
            terminalState: terminalState,
            includeExplicitRepoPromptToolCalls: includeExplicitRepoPromptToolCalls,
            maxSequenceIndexExclusive: maxSequenceIndexExclusive
        )
    }

    func enqueueAssistantDelta(_ delta: String, session: AgentTabSession) {
        let delay = presentation.isActivelyPresenting(session)
            ? assistantFlushDelay
            : backgroundAssistantFlushDelay
        if let scope {
            scope.enqueueAssistantDelta(delta, for: session, delay: delay)
        } else {
            session.pendingAssistantDelta += delta
        }
    }

    func clearPendingAssistantDelta(_ session: AgentTabSession) {
        session.clearPendingAssistantDelta()
    }

    func flushPendingAssistantDelta(_ session: AgentTabSession) {
        if let scope {
            scope.flushPendingAssistantDelta(for: session)
        } else {
            guard !session.pendingAssistantDelta.isEmpty else { return }
            let delta = session.pendingAssistantDelta
            session.clearPendingAssistantDelta()
            if session.applyAssistantDelta(delta) {
                session.assistantDeltaFlushGeneration &+= 1
                presentation.assistantDeltaApplied(
                    session,
                    sourceItemsRevision: session.sourceItemsRevision,
                    flushGeneration: session.assistantDeltaFlushGeneration
                )
            }
        }
    }

    @discardableResult
    func applyAssistantDelta(_ delta: String, session: AgentTabSession) -> Bool {
        session.applyAssistantDelta(delta)
    }

    func endActiveAssistantSegment(_ session: AgentTabSession) {
        session.endActiveAssistantSegment()
    }

    func applyReasoningDelta(_ delta: String, groupID: String?, session: AgentTabSession) {
        session.applyReasoningDelta(delta, groupID: groupID)
    }

    func endActiveReasoningSegment(_ session: AgentTabSession) {
        session.endActiveReasoningSegment()
    }
}
