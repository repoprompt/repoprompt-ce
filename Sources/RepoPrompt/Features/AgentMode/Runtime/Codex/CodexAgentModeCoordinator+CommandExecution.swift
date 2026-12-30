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
    static func normalizedExternalToolName(_ raw: String?) -> String? {
        CodexCommandExecutionReducer.normalizedExternalToolName(raw)
    }

    static func extractProcessIDFromArgsJSON(_ argsJSON: String?) -> String? {
        CodexCommandExecutionReducer.extractProcessIDFromArgsJSON(argsJSON)
    }

    static func canonicalProcessIDSet(_ raw: String?) -> Set<String> {
        CodexCommandExecutionReducer.canonicalProcessIDSet(raw)
    }

    static func processIDsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        CodexCommandExecutionReducer.processIDsMatch(lhs, rhs)
    }

    func existingBashExecutionLookup(
        invocationID: UUID?,
        processID: String?,
        fallbackSignature: String?,
        session: AgentTabSession
    ) -> (key: String, state: AgentBashLiveExecutionState)? {
        session.existingBashExecutionLookup(
            invocationID: invocationID,
            processID: processID,
            fallbackSignature: fallbackSignature
        )
    }

    func shouldApplyCommandExecutionRunningUpdateToInactiveSession(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession
    ) -> Bool {
        session.shouldApplyCommandExecutionRunningUpdateToInactiveSession(runningUpdate)
    }

    func canMaterializeRunningBashOutput(for session: AgentTabSession) -> Bool {
        // An independent host owns the transcript regardless of where it is presented.
        routingOwner?.identity.kind == .independent
            || presentationRuntime.canPublishActiveTranscriptBindings(for: session)
    }

    func applyLateRunningOutputToTerminalBashResultIfNeeded(
        toolName: String = "bash",
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?,
        appendedOutput: String?,
        session: AgentTabSession
    ) -> LiveBashRunningApplyResult? {
        session.applyLateRunningOutputToTerminalBashResultIfNeeded(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: processID,
            appendedOutput: appendedOutput
        )
    }

    func ensureLiveBashExecutionState(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?,
        metadata: BashToolResultParser.Metadata? = nil,
        session: AgentTabSession,
        observedAt: Date,
        createAnchorIfNeeded: Bool = true
    ) -> AgentBashLiveExecutionState? {
        session.ensureLiveBashExecutionState(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: processID,
            metadata: metadata,
            observedAt: observedAt,
            createAnchorIfNeeded: createAnchorIfNeeded
        )
    }

    @discardableResult
    func upsertLiveBashExecution(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        parsedResult: BashToolResultParser.ParsedResult,
        metadata: BashToolResultParser.Metadata? = nil,
        session: AgentTabSession,
        observedAt: Date,
        createAnchorIfNeeded: Bool = true
    ) -> Bool {
        session.upsertLiveBashExecution(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            parsedResult: parsedResult,
            metadata: metadata,
            observedAt: observedAt,
            createAnchorIfNeeded: createAnchorIfNeeded
        )
    }

    static func parsedBashLivenessResult(
        metadata: BashToolResultParser.Metadata,
        argsJSON: String?
    ) -> BashToolResultParser.ParsedResult {
        CodexCommandExecutionReducer.parsedBashLivenessResult(metadata: metadata, argsJSON: argsJSON)
    }

    @discardableResult
    func applyLiveBashRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession,
        observedAt: Date
    ) -> LiveBashRunningApplyResult {
        session.applyLiveBashRunningUpdate(
            runningUpdate,
            observedAt: observedAt,
            canMaterializeRunningOutput: canMaterializeRunningBashOutput(for: session)
        )
    }

    @discardableResult
    func materializeRunningBashExecution(
        _ state: AgentBashLiveExecutionState,
        session: AgentTabSession
    ) -> Bool {
        session.materializeRunningBashExecution(state)
    }

    @discardableResult
    func finalizeLiveBashExecution(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        resultJSON: String?,
        statusWord: String,
        isError: Bool?,
        session: AgentTabSession,
        observedAt: Date
    ) -> Bool {
        flushPendingCommandRunningUpdatesBeforeFinalization(session: session, observedAt: observedAt)
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: resultJSON)
        let fallbackSignature = Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        guard let liveState = existingBashExecutionLookup(
            invocationID: invocationID,
            processID: metadata.processID,
            fallbackSignature: fallbackSignature,
            session: session
        )?.state ?? ensureLiveBashExecutionState(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: metadata.processID,
            session: session,
            observedAt: observedAt
        ) else {
            return false
        }
        return commitBashCompletion(
            liveState, invocationID: invocationID, argsJSON: argsJSON, resultJSON: resultJSON,
            statusWord: statusWord, isError: isError, session: session
        )
    }

    @discardableResult
    func commitBashCompletion(
        _ liveState: AgentBashLiveExecutionState,
        invocationID: UUID?, argsJSON: String?, resultJSON: String?,
        statusWord: String, isError: Bool?, session: AgentTabSession
    ) -> Bool {
        session.commitBashCompletion(
            liveState,
            invocationID: invocationID,
            argsJSON: argsJSON,
            resultJSON: resultJSON,
            statusWord: statusWord,
            isError: isError
        )
    }

    func rebuildLiveBashExecutionState(from session: AgentTabSession) {
        session.rebuildLiveBashExecutionState()
    }

    @discardableResult
    func flushPendingCommandRunningUpdatesBeforeFinalization(
        session: AgentTabSession,
        observedAt: Date
    ) -> LiveBashRunningApplyResult {
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningFlushUsesLiveOutputDelay = false
        guard !session.pendingCommandRunningByKey.isEmpty else { return .noChange }
        let updates = Array(session.pendingCommandRunningByKey.values)
        session.pendingCommandRunningByKey.removeAll()
        var applyResult: LiveBashRunningApplyResult = .noChange
        for update in updates {
            applyResult.merge(applyLiveBashRunningUpdate(update, session: session, observedAt: observedAt))
            logCodex("[AgentModeVM][CodexUI] commandExecutionRunning pre-finalize invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)")
        }
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment("provider.codex.commandRunning.flushBeforeFinalize", tabID: session.tabID)
                perfRecorder.event(
                    "provider.codex.commandRunning.flushBeforeFinalize",
                    tabID: session.tabID,
                    fields: [
                        "batchSize": String(updates.count),
                        "didChange": String(applyResult.didChange)
                    ]
                )
            }
        #endif
        return applyResult
    }

    private func commandRunningCoalesceDelayNanos(
        for update: CodexNativeSessionController.CommandExecutionRunningUpdate
    ) -> UInt64 {
        if update.sealsAssistantBoundary {
            return commandRunningStatusCoalesceDelayNanos
        }
        let hasOutput = update.appendedOutput?.isEmpty == false
        return hasOutput ? commandRunningLiveOutputCoalesceDelayNanos : commandRunningStatusCoalesceDelayNanos
    }

    #if DEBUG
        func test_installTransportClosedFallback(_ task: Task<Void, Never>, tabID: UUID) {
            codexTransportClosedFallbackTasksByTabID.set(tabID, task: task)
        }

        @_spi(TestSupport)
        public func test_dispatchCodexFallbackHead(
            session: AgentTabSession,
            expectedQueueID: UUID,
            beginsSuccessorAttempt: Bool
        ) async -> Bool {
            await dispatchCodexFallbackHead(
                session: session,
                expectedQueueID: expectedQueueID,
                beginsSuccessorAttempt: beginsSuccessorAttempt
            )
        }

        @_spi(TestSupport)
        public func test_gateFirstTurnForProjectHooks(
            session: AgentTabSession,
            controller: any CodexSessionControlling
        ) async throws {
            if let dispatchOwnerToken = try await gateFirstTurnForProjectHooks(
                session: session,
                controller: controller
            ) {
                session.finishCodexHookGateOwnerDispatch(
                    token: dispatchOwnerToken,
                    succeeded: true
                )
            }
        }

        func testStartCodexToolTracking(for session: AgentTabSession, runID: UUID) async {
            await startCodexToolTracking(for: session, runID: runID)
        }

        func testFlushCodexToolTracking(for session: AgentTabSession) async {
            await toolTrackingByTabID[session.tabID]?.waitForPendingEventDeliveries()
        }

        func testStopCodexToolTracking(for session: AgentTabSession) async {
            await stopCodexToolTrackingAndWait(for: session)
        }

        func test_handleCodexNativeEvent(
            _ event: CodexNativeSessionController.Event,
            session: AgentTabSession,
            sourceController: (any CodexSessionControlling)? = nil,
            dispatchedOnEventTask: Bool = false
        ) async {
            await handleCodexNativeEvent(
                event,
                session: session,
                sourceController: sourceController,
                dispatchedOnEventTask: dispatchedOnEventTask
            )
        }

        @_spi(TestSupport)
        public func test_attemptCodexStallRecovery(
            session: AgentTabSession
        ) async -> Bool {
            guard let runAttemptID = session.activeRunAttemptID else { return false }
            return switch await attemptCodexRecovery(
                session: session,
                trigger: .stallWatchdog,
                sourceController: session.codexController,
                expectedRunAttemptID: runAttemptID
            ) {
            case .unrecoverable:
                true
            case .recovered, .skipped:
                false
            }
        }

        @_spi(TestSupport)
        public func test_attemptCodexStreamRecovery(session: AgentTabSession) async -> Bool {
            guard let attemptID = session.activeRunAttemptID else { return false }
            if case .unrecoverable = await attemptCodexRecovery(
                session: session, trigger: .unexpectedStreamEnd,
                sourceController: session.codexController, expectedRunAttemptID: attemptID
            ) { return true }
            return false
        }

        @_spi(TestSupport)
        public static func test_shouldRetryCodexStartWithoutResume(
            existingRef: CodexNativeSessionController.SessionRef?,
            errorDescription: String
        ) -> Bool {
            let error = NSError(
                domain: "CodexAgentModeCoordinatorTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: errorDescription]
            )
            return shouldRetryCodexStartWithoutResume(existingRef: existingRef, error: error)
        }

        @_spi(TestSupport)
        public static func test_shouldRetryCodexStartWithoutResume(
            existingRef: CodexNativeSessionController.SessionRef?,
            method: String,
            code: Int?,
            message: String
        ) -> Bool {
            shouldRetryCodexStartWithoutResume(
                existingRef: existingRef,
                error: CodexAppServerClient.ClientError.requestFailed(.init(
                    method: method,
                    code: code,
                    message: message,
                    data: nil
                ))
            )
        }

        @_spi(TestSupport)
        public func test_hasPendingCodexStart(for session: AgentTabSession) -> Bool {
            pendingCodexStartsByTabID[session.tabID]?.sessionID == ObjectIdentifier(session)
        }

    #endif

    func enqueueCommandExecutionRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession
    ) {
        let key = CodexCommandExecutionReducer.commandRunningUpdateKey(runningUpdate)
        if let previous = session.pendingCommandRunningByKey[key],
           !CodexCommandExecutionReducer.compatibleBashInvocation(runningUpdate.invocationID, previous.invocationID)
        {
            // The same process identifier has been reused. Preserve arrival order without
            // combining unrelated output or splitting ordinary ID-less continuations.
            flushCommandExecutionRunningUpdates(session: session)
        }
        let didMerge = session.pendingCommandRunningByKey[key] != nil
        if let existing = session.pendingCommandRunningByKey[key] {
            session.pendingCommandRunningByKey[key] = CodexCommandExecutionReducer.mergeCommandRunningUpdates(
                existing,
                with: runningUpdate,
                maxCharacters: Self.maxMergedCommandRunningOutputCharacters
            )
        } else {
            session.pendingCommandRunningByKey[key] = runningUpdate
        }
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment("provider.codex.commandRunning.enqueue", tabID: session.tabID)
                if didMerge {
                    perfRecorder.increment("provider.codex.commandRunning.merge", tabID: session.tabID)
                }
                perfRecorder.event(
                    "provider.codex.commandRunning.enqueue",
                    tabID: session.tabID,
                    fields: [
                        "merged": String(didMerge),
                        "pendingKeys": String(session.pendingCommandRunningByKey.count),
                        "outputChars": String(runningUpdate.appendedOutput?.count ?? 0)
                    ]
                )
            }
        #endif
        let delayNanos = commandRunningCoalesceDelayNanos(for: runningUpdate)
        let usesLiveOutputDelay = delayNanos == commandRunningLiveOutputCoalesceDelayNanos
        if let existingTask = session.pendingCommandRunningFlushTask {
            guard session.pendingCommandRunningFlushUsesLiveOutputDelay, !usesLiveOutputDelay else { return }
            existingTask.cancel()
            session.pendingCommandRunningFlushTask = nil
        }
        session.pendingCommandRunningFlushUsesLiveOutputDelay = usesLiveOutputDelay
        session.pendingCommandRunningFlushTask = Task { [weak self, weak session] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled else { return }
            guard let self, let session else { return }
            flushCommandExecutionRunningUpdates(session: session)
        }
    }

    func flushCommandExecutionRunningUpdates(session: AgentTabSession) {
        #if DEBUG
            let diagnosticsStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningFlushUsesLiveOutputDelay = false
        guard !session.pendingCommandRunningByKey.isEmpty else { return }
        let updates = Array(session.pendingCommandRunningByKey.values)
        session.pendingCommandRunningByKey.removeAll()
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment("provider.codex.commandRunning.flush", tabID: session.tabID)
                perfRecorder.event(
                    "provider.codex.commandRunning.flushStart",
                    tabID: session.tabID,
                    fields: ["batchSize": String(updates.count)]
                )
            }
        #endif

        let observedAt = Date()
        var applyResult: LiveBashRunningApplyResult = .noChange
        for update in updates {
            applyResult.merge(applyLiveBashRunningUpdate(update, session: session, observedAt: observedAt))
            logCodex("[AgentModeVM][CodexUI] commandExecutionRunning invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)")
        }
        guard applyResult.didChange else {
            #if DEBUG
                if perfRecorder.isEnabled {
                    perfRecorder.increment("provider.codex.commandRunning.flushNoChange", tabID: session.tabID)
                    perfRecorder.event("provider.codex.commandRunning.flushNoChange", tabID: session.tabID, fields: ["batchSize": String(updates.count)])
                }
            #endif
            return
        }
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment("provider.codex.commandRunning.flushDidUpdate", tabID: session.tabID)
                if let diagnosticsStartMS {
                    perfRecorder.event(
                        "provider.codex.commandRunning.flushComplete",
                        tabID: session.tabID,
                        fields: [
                            "batchSize": String(updates.count),
                            "duration": perfRecorder.formatElapsedMS(since: diagnosticsStartMS),
                            "liveBash": String(session.bashLiveExecutionByKey.count)
                        ]
                    )
                }
            }
        #endif
        switch applyResult {
        case .noChange:
            break
        case .liveStateOnly:
            presentationRuntime.requestUIRefresh(for: session, scope: .transcriptRuntime)
        case .materializedTranscript:
            presentationRuntime.requestUIRefresh(for: session)
        }
    }
}
