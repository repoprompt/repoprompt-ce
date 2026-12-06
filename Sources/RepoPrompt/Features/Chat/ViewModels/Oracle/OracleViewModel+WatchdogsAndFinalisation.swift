import Combine
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptHTTPProviders
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

extension OracleViewModel {
    // MARK: - Finalization Watchdog (prevents 'stuck in progress' state)

    @MainActor
    func addMessageLifecycleActivityObserver(
        for queryId: UUID,
        observer: @escaping MessageLifecycleActivityObserver
    ) -> UUID {
        let observerID = UUID()
        messageLifecycleActivityObservers[queryId, default: [:]][observerID] = observer
        return observerID
    }

    @MainActor
    func removeMessageLifecycleActivityObserver(for queryId: UUID, observerID: UUID) {
        messageLifecycleActivityObservers[queryId]?.removeValue(forKey: observerID)
        if messageLifecycleActivityObservers[queryId]?.isEmpty == true {
            messageLifecycleActivityObservers.removeValue(forKey: queryId)
        }
    }

    static func lifecycleActivityKind(
        for output: ChatStreamOutput
    ) -> OracleMessageLifecycleActivityEvent.Kind? {
        if output.isTransportActivity || !output.text.isEmpty || !(output.reasoning?.isEmpty ?? true) {
            return .streamActivity
        }
        return nil
    }

    @MainActor
    @discardableResult
    func recordObservedStreamActivity(for queryId: UUID, at now: Date) -> Bool {
        guard contextBuilderScopes[queryId]?.observeActivity() != false else { return false }
        lastAnyStreamActivityAt[queryId] = now
        if armStreamInactivityWatchdogThrottled(for: queryId, now: now) {
            emitMessageLifecycleActivity(.streamActivity, for: queryId)
        }
        // Report throttling is not rejection of otherwise admitted output.
        return true
    }

    #if DEBUG
        @MainActor
        func lastObservedStreamActivityForTesting(for queryId: UUID) -> Date? {
            lastAnyStreamActivityAt[queryId]
        }
    #endif

    @MainActor
    func emitMessageLifecycleActivity(
        _ kind: OracleMessageLifecycleActivityEvent.Kind,
        for queryId: UUID
    ) {
        if kind == .providerStopObserved { contextBuilderScopes[queryId]?.observeProviderStop() }
        if kind == .finalizationStarted { contextBuilderScopes[queryId]?.observeFinalizationStart() }
        let event = OracleMessageLifecycleActivityEvent(kind: kind)
        guard let observers = messageLifecycleActivityObservers[queryId] else { return }
        for observer in observers.values {
            observer(event)
        }
    }

    @MainActor
    func currentInactivityGrace(for queryId: UUID) -> TimeInterval {
        let seenText = hasSeenNonReasoningText.contains(queryId)
        return seenText ? Self.postContentGrace : preContentGrace
    }

    @MainActor
    func scheduleStreamInactivityWatchdog(for queryId: UUID) {
        streamInactivityWatchdogs[queryId]?.cancel()
        #if DEBUG
            streamWatchdogScheduledForTesting?(
                queryId, currentInactivityGrace(for: queryId), completionPolicies[queryId] != .providerCompleted
            )
        #endif
        guard completionPolicies[queryId] != .providerCompleted else {
            streamInactivityWatchdogs[queryId] = nil
            return
        }
        let grace = currentInactivityGrace(for: queryId)
        let task = Task { [weak self] in
            guard grace > 0 else { return }
            do {
                #if DEBUG
                    if let sleep = self?.streamWatchdogSleepForTesting {
                        try await sleep(grace)
                    } else {
                        try await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                    }
                #else
                    try await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                #endif
            } catch {
                return
            }
            guard let self else { return }
            await handleStreamInactivityTimeout(for: queryId)
        }
        streamInactivityWatchdogs[queryId] = task
    }

    @MainActor
    func cancelStreamInactivityWatchdog(for queryId: UUID) {
        streamInactivityWatchdogs[queryId]?.cancel()
        streamInactivityWatchdogs[queryId] = nil
    }

    /// Throttled watchdog arm: only re-arms if enough time has passed since the last arm.
    /// This dramatically reduces Task allocations/cancellations during fast streaming.
    @MainActor
    @discardableResult
    func armStreamInactivityWatchdogThrottled(
        for queryId: UUID,
        now: Date = Date()
    ) -> Bool {
        let lastArm = lastInactivityWatchdogArmAt[queryId] ?? .distantPast
        guard now.timeIntervalSince(lastArm) >= minWatchdogArmInterval else { return false }
        lastInactivityWatchdogArmAt[queryId] = now
        scheduleStreamInactivityWatchdog(for: queryId)
        return true
    }

    @MainActor
    func clearStreamActivityTracking(for queryId: UUID) {
        cancelStreamInactivityWatchdog(for: queryId)
        lastAnyStreamActivityAt.removeValue(forKey: queryId)
        lastTextStreamActivityAt.removeValue(forKey: queryId)
        lastInactivityWatchdogArmAt.removeValue(forKey: queryId)
        hasSeenNonReasoningText.remove(queryId)
        providerStopSeen.remove(queryId)
    }

    @MainActor
    func handleStreamInactivityTimeout(for queryId: UUID) async {
        #if DEBUG
            defer { streamWatchdogCheckedForTesting?(queryId) }
        #endif
        guard let sessionID = sessionIDByMessageId[queryId],
              isSessionStreaming(sessionID),
              let idx = messageStore[sessionID]?.firstIndex(where: { $0.id == queryId && !$0.isUser }),
              let message = messageStore[sessionID]?[idx],
              !message.isFinalized
        else {
            streamInactivityWatchdogs[queryId] = nil
            return
        }

        if providerStopSeen.contains(queryId) {
            streamInactivityWatchdogs[queryId] = nil
            return
        }

        if !hasSeenNonReasoningText.contains(queryId) {
            // Respect guarantee: never cancel before first non-reasoning token
            scheduleStreamInactivityWatchdog(for: queryId)
            return
        }

        let lastHeartbeat = lastAnyStreamActivityAt[queryId] ?? lastTextStreamActivityAt[queryId]
        guard let lastAnyActivity = lastHeartbeat else {
            // Missing activity timestamp – be conservative and re-arm
            scheduleStreamInactivityWatchdog(for: queryId)
            return
        }

        let now = streamWatchdogNow
        let grace = currentInactivityGrace(for: queryId)
        if !Self.shouldFireStreamInactivityWatchdog(
            lastActivityAt: lastAnyActivity,
            now: now,
            grace: grace
        ) {
            scheduleStreamInactivityWatchdog(for: queryId)
            return
        }

        emitMessageLifecycleActivity(.streamInactivityWatchdogFired, for: queryId)

        // Targeted cancel for this specific stream
        if let streamId = streamIDsByQueryId[queryId] {
            await aiQueriesService.cancelStream(id: streamId)
            streamIDsByQueryId.removeValue(forKey: queryId)
        }
        let content = message.content
        cancelFinalizationWatchdog(for: queryId)
        clearStreamActivityTracking(for: queryId)
        Task {
            await self.finalizeAIResponse(
                aiResponseId: queryId,
                sessionID: sessionID,
                partialBuffer: content,
                outcome: .interactiveWatchdog
            )
        }
    }

    static func shouldFireStreamInactivityWatchdog(
        lastActivityAt: Date,
        now: Date,
        grace: TimeInterval
    ) -> Bool {
        now.timeIntervalSince(lastActivityAt) > grace
    }

    @MainActor
    func finalizationWatchdogDimensions(
        for queryId: UUID,
        status: String,
        outcome: String? = nil
    ) -> EditFlowPerf.Dimensions {
        EditFlowPerf.Dimensions(
            status: status,
            outcome: outcome,
            activeCount: finalizationWatchdogs.count
        )
    }

    @MainActor
    func scheduleFinalizationWatchdog(for queryId: UUID, delay: TimeInterval = 1.5) {
        guard completionPolicies[queryId] != .providerCompleted else { return }
        guard finalizationWatchdogs[queryId] == nil else {
            EditFlowPerf.event(
                EditFlowPerf.Stage.Finalization.watchdogSkip,
                finalizationWatchdogDimensions(for: queryId, status: "skipped_existing")
            )
            return
        }

        let token = UUID()
        finalizationWatchdogTokens[queryId] = token
        let task = Task { [weak self] in
            guard delay > 0 else {
                guard let self else { return }
                _ = completeFinalizationWatchdog(
                    for: queryId,
                    token: token,
                    status: "zero_delay",
                    shouldFire: false
                )
                return
            }
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            guard let self else { return }
            let shouldFire = completeFinalizationWatchdog(
                for: queryId,
                token: token,
                status: "fired",
                shouldFire: true
            )
            guard shouldFire else { return }
            await finalizationWatchdogFired(for: queryId)
        }
        finalizationWatchdogs[queryId] = task
        emitMessageLifecycleActivity(.finalizationWatchdogArmed, for: queryId)
        EditFlowPerf.event(
            EditFlowPerf.Stage.Finalization.watchdogArm,
            finalizationWatchdogDimensions(for: queryId, status: "armed")
        )
    }

    @MainActor
    func completeFinalizationWatchdog(
        for queryId: UUID,
        token: UUID,
        status: String,
        shouldFire: Bool
    ) -> Bool {
        guard finalizationWatchdogTokens[queryId] == token else {
            EditFlowPerf.event(
                EditFlowPerf.Stage.Finalization.watchdogComplete,
                finalizationWatchdogDimensions(for: queryId, status: "stale")
            )
            return false
        }
        finalizationWatchdogs[queryId] = nil
        finalizationWatchdogTokens[queryId] = nil
        if shouldFire {
            emitMessageLifecycleActivity(.finalizationWatchdogFired, for: queryId)
        }
        EditFlowPerf.event(
            EditFlowPerf.Stage.Finalization.watchdogComplete,
            finalizationWatchdogDimensions(for: queryId, status: status)
        )
        return shouldFire
    }

    @MainActor
    func cancelFinalizationWatchdog(for queryId: UUID) {
        guard let task = finalizationWatchdogs.removeValue(forKey: queryId) else { return }
        task.cancel()
        finalizationWatchdogTokens[queryId] = nil
        emitMessageLifecycleActivity(.finalizationWatchdogCancelled, for: queryId)
        EditFlowPerf.event(
            EditFlowPerf.Stage.Finalization.watchdogCancel,
            finalizationWatchdogDimensions(for: queryId, status: "cancelled")
        )
    }

    @MainActor
    func finalizationWatchdogFired(for queryId: UUID) async {
        // If already finished, nothing to do
        guard let sessionID = sessionIDByMessageId[queryId],
              isSessionStreaming(sessionID),
              let idx = messageStore[sessionID]?.firstIndex(where: { $0.id == queryId }),
              let message = messageStore[sessionID]?[idx],
              !message.isFinalized
        else {
            finalizationWatchdogs[queryId] = nil
            finalizationWatchdogTokens[queryId] = nil
            return
        }

        if providerStopSeen.contains(queryId) {
            finalizationWatchdogs[queryId] = nil
            finalizationWatchdogTokens[queryId] = nil
            return
        }

        if !hasSeenNonReasoningText.contains(queryId) {
            scheduleFinalizationWatchdog(for: queryId, delay: finalizationSilenceGrace)
            return
        }

        let lastActivityCandidate = lastAnyStreamActivityAt[queryId] ?? lastTextStreamActivityAt[queryId]
        guard let lastActivity = lastActivityCandidate else {
            scheduleFinalizationWatchdog(for: queryId, delay: finalizationSilenceGrace)
            return
        }

        let elapsed = Date().timeIntervalSince(lastActivity)
        if elapsed < finalizationSilenceGrace {
            let remaining = max(finalizationSilenceGrace - elapsed, finalizationRetryDelay)
            scheduleFinalizationWatchdog(for: queryId, delay: remaining)
            return
        }

        // Stream likely stuck. Cancel upstream and finalize with current content.
        // Targeted cancel for this specific stream
        if let streamId = streamIDsByQueryId[queryId] {
            await aiQueriesService.cancelStream(id: streamId)
            streamIDsByQueryId.removeValue(forKey: queryId)
        }
        let content = message.content

        // Clear the watchdogs to avoid double-finalization races
        cancelFinalizationWatchdog(for: queryId)
        clearStreamActivityTracking(for: queryId)

        Task {
            await self.finalizeAIResponse(
                aiResponseId: queryId,
                sessionID: sessionID,
                partialBuffer: content,
                outcome: .interactiveWatchdog
            )
        }
    }

    // MARK: - Message Finalisation

    nonisolated func waitForContextBuilderCompletion(_ id: UUID) async throws -> String {
        if await finalisationHub.outcome(for: id) == nil {
            let hasExactMessage = await MainActor.run {
                guard let sessionID = self.sessionIDByMessageId[id],
                      let messages = self.messageStore[sessionID]
                else {
                    return false
                }
                return messages.contains(where: { $0.id == id && !$0.isUser })
            }
            guard hasExactMessage else {
                throw OracleContextBuilderCompletionError.missingExactQuery
            }

            try await waitForOracleTurnFinalization(id)
        }

        guard let outcome = await finalisationHub.outcome(for: id) else {
            throw OracleContextBuilderCompletionError.missingFinalizationOutcome
        }
        switch outcome {
        case .providerCompleted:
            let residentContent = await MainActor.run { () -> String? in
                guard let sessionID = self.sessionIDByMessageId[id],
                      let message = self.messageStore[sessionID]?.first(where: { $0.id == id && !$0.isUser }),
                      message.isFinalized
                else {
                    return nil
                }
                return message.content
            }
            // A non-current unpinned session can be unloaded to a list stub right after autosave
            // completes and streaming clears, before this waiter hops back onto MainActor.
            let content: String? = if let residentContent {
                residentContent
            } else {
                await finalisationHub.finalizedContent(for: id)
            }
            guard let content else {
                throw OracleContextBuilderCompletionError.missingExactQuery
            }
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OracleContextBuilderCompletionError.emptyProcessedContent
            }
            return content
        case let .providerTerminatedIncomplete(reason):
            throw OracleContextBuilderCompletionError.providerTerminatedIncomplete(reason: reason)
        case let .streamEndedWithoutProviderCompletion(diagnostics):
            throw OracleContextBuilderCompletionError.streamEndedWithoutProviderCompletion(diagnostics: diagnostics)
        case .interactiveWatchdog:
            throw OracleContextBuilderCompletionError.interactiveWatchdogFinalization
        case .cancelled:
            throw CancellationError()
        case let .failed(message):
            throw OracleContextBuilderCompletionError.providerStreamFailed(message: message)
        }
    }

    @MainActor
    func backgroundOracleQueryIdentity(sessionID: UUID, queryID: UUID) -> OracleBackgroundInvocationRegistry.QueryIdentity {
        .init(sessionID: sessionID, queryID: queryID)
    }

    @MainActor
    func backgroundOracleQueryIsCurrent(_ query: OracleBackgroundInvocationRegistry.QueryIdentity) -> Bool {
        activeQueryId(for: query.sessionID) == query.queryID
    }

    @MainActor
    func backgroundOracleQuerySnapshot(_ query: OracleBackgroundInvocationRegistry.QueryIdentity) async -> (OracleMessageFinalizationOutcome?, AIChatMessage?) {
        let outcome = await finalisationHub.outcome(for: query.queryID)
        guard canCommitContextBuilderLane(nil, backgroundQuery: query) else { return (nil, nil) }
        return (outcome, messageStore[query.sessionID]?.first(where: { $0.id == query.queryID && !$0.isUser }))
    }

    @MainActor
    func backgroundOracleCompletedResponse(_ query: OracleBackgroundInvocationRegistry.QueryIdentity) async -> String? {
        let (outcome, message) = await backgroundOracleQuerySnapshot(query)
        guard case .providerCompleted? = outcome, let message, message.isFinalized,
              !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return message.content
    }

    nonisolated func waitUntilMessageFinalised(_ id: UUID) async throws {
        let messageState = await MainActor.run { () -> Bool? in
            guard let sessionID = self.sessionIDByMessageId[id],
                  let messages = self.messageStore[sessionID],
                  let message = messages.first(where: { $0.id == id })
            else {
                return nil
            }
            return message.isFinalized
        }
        if messageState == nil {
            return
        }
        if messageState == true {
            return
        }
        let hubCompleted = await finalisationHub.isCompleted(id)
        if hubCompleted {
            return
        }

        try await waitForOracleTurnFinalization(id)
    }

    nonisolated func waitForOracleTurnFinalization(_ id: UUID) async throws {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                Task {
                    await finalisationHub.register(
                        id,
                        waiterID: waiterID,
                        cont: cont
                    )
                }
            }
        } onCancel: {
            Task { await finalisationHub.cancel(id, waiterID: waiterID) }
        }
        try Task.checkCancellation()
    }
}
