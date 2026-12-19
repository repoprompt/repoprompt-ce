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
    /// Keep the missing-rollout replacement phase even when no binding response arrives.
    struct CodexFreshStartFallbackFailure: LocalizedError {
        let underlyingError: Error

        var errorDescription: String? {
            underlyingError.localizedDescription
        }
    }

    func startCodexNativeSession(
        controller: (any CodexSessionControlling)?,
        existingRef: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        developerInstructions: CodexDeveloperInstructionPlan,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?,
        allowMissingRolloutFallback: Bool,
        requiredResumeThreadID: String? = nil,
        beforeStart: (() async -> Bool)? = nil
    ) async throws -> CodexNativeSessionStartResult {
        guard let controller else {
            return CodexNativeSessionStartResult(
                sessionRef: nil,
                fallbackReason: nil,
                disposition: nil
            )
        }
        guard requiredResumeThreadID.map({ $0 == existingRef?.conversationID }) != false else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        do {
            guard await beforeStart?() ?? true else { throw CancellationError() }
            let ref = try await controller.startOrResume(
                existing: existingRef,
                baseInstructions: baseInstructions,
                developerInstructions: existingRef == nil ? developerInstructions.newThread : developerInstructions.resume,
                model: model,
                reasoningEffort: reasoningEffort,
                serviceTier: serviceTier
            )
            guard requiredResumeThreadID.map({ $0 == ref.conversationID }) != false else {
                throw CodexAppServerClient.ClientError.invalidResponse
            }
            return CodexNativeSessionStartResult(
                sessionRef: ref,
                fallbackReason: nil,
                disposition: existingRef == nil ? .fresh : .resumed
            )
        } catch {
            guard allowMissingRolloutFallback,
                  Self.shouldRetryCodexStartWithoutResume(existingRef: existingRef, error: error)
            else {
                throw error
            }
            logCodex("[AgentModeVM][CodexReconnect] resume failed due to missing rollout path; retrying with a fresh thread start")
            guard await beforeStart?() ?? true else { throw CancellationError() }
            do {
                let ref = try await controller.startOrResume(
                    existing: nil,
                    baseInstructions: baseInstructions,
                    developerInstructions: developerInstructions.newThread,
                    model: model,
                    reasoningEffort: reasoningEffort,
                    serviceTier: serviceTier
                )
                return CodexNativeSessionStartResult(
                    sessionRef: ref,
                    fallbackReason: .missingRollout,
                    disposition: .resumeFellBackToFresh
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw CodexFreshStartFallbackFailure(underlyingError: error)
            }
        }
    }

    static func shouldRetryCodexStartWithoutResume(
        existingRef: CodexNativeSessionController.SessionRef?,
        error: Error
    ) -> Bool {
        guard existingRef != nil, !Task.isCancelled else { return false }
        if error is CancellationError {
            return false
        }
        if case let CodexAppServerClient.ClientError.requestFailed(failure) = error,
           CodexAppServerClient.isMissingRolloutPathResolutionMessage(failure.message)
        {
            // A recognized typed diagnostic must not fall through to the looser
            // NSError text classifier after its method or path is rejected.
            return ["thread/resume", "thread/memoryMode/set"].contains(failure.method)
                && failure.code != -32601 && failure.code != -32602
                && CodexAppServerClient.isMissingRolloutPathResolutionMessage(
                    failure.message,
                    expectedRolloutPath: existingRef?.rolloutPath
                )
        }

        let nsError = error as NSError
        let candidates = [
            error.localizedDescription,
            nsError.localizedFailureReason,
            nsError.localizedRecoverySuggestion
        ].compactMap(\.self)

        return candidates.contains {
            isMissingRolloutErrorMessage($0, expectedRolloutPath: existingRef?.rolloutPath)
        }
    }

    static func hasResumeEligibleCodexHistory(_ items: [AgentChatItem]) -> Bool {
        items.contains { item in
            switch item.kind {
            case .assistant, .assistantInline, .toolCall, .toolResult, .system, .error, .thinking:
                true
            case .user:
                false
            }
        }
    }

    private static func normalizedCodexResumeTimeoutTarget(
        conversationID: String?,
        rolloutPath: String?
    ) -> AgentCodexResumeTimeoutState? {
        let normalizedConversationID = conversationID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedConversationID = normalizedConversationID?.isEmpty == false ? normalizedConversationID : nil
        guard resolvedConversationID != nil || rolloutPath != nil else {
            return nil
        }
        return AgentCodexResumeTimeoutState(
            conversationID: resolvedConversationID,
            rolloutPath: rolloutPath,
            consecutiveTimeouts: 0
        )
    }

    static func isCodexResumeAttempt(_ existingRef: CodexNativeSessionController.SessionRef?) -> Bool {
        guard let existingRef else { return false }
        return normalizedCodexResumeTimeoutTarget(
            conversationID: existingRef.conversationID,
            rolloutPath: existingRef.rolloutPath
        ) != nil
    }

    static func codexResumeCandidate(
        for session: AgentTabSession,
        skipResumeWhenNoPriorCodexHistory: Bool,
        isLocalHandover: Bool = false
    ) -> CodexNativeSessionController.SessionRef? {
        // A rejected fresh handover can require transport reconnection without a thread to resume.
        // A saved rollout still needs the controller's normal reference validation.
        if isLocalHandover, session.codexRolloutPath == nil,
           (session.codexConversationID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        // A failed pre-turn start deliberately clears the transient reconnect flag,
        // but its previously committed reference remains the next send's candidate.
        guard session.codexNeedsReconnect
            || (
                session.codexController?.hasActiveThread != true
                    && (session.codexConversationID != nil || session.codexRolloutPath != nil)
            )
        else { return nil }
        if skipResumeWhenNoPriorCodexHistory,
           !hasResumeEligibleCodexHistory(session.items)
        {
            return nil
        }
        return CodexNativeSessionController.SessionRef(
            conversationID: session.codexConversationID ?? "",
            rolloutPath: session.codexRolloutPath,
            model: session.codexModel,
            reasoningEffort: session.codexReasoningEffort,
            instructionMode: session.codexInstructionMode
        )
    }

    /// RepoPrompt developer instructions for this session's next bind. Eligibility decides whether a
    /// new thread may use Codex's own base instructions; a resume follows the conversation's
    /// recorded mode, so later role or parent changes cannot strip a native thread's guidance.
    static func codexDeveloperInstructionPlan(for session: AgentTabSession) -> CodexDeveloperInstructionPlan {
        CodexDeveloperInstructionPlan.resolve(
            note: AgentModePrompts.codexNativeDeveloperNote(),
            eligibleForNativeStart: session.mcpControlContext?.taskLabelKind == nil && session.parentSessionID == nil,
            conversationMode: session.codexInstructionMode
        )
    }

    static func codexNativeSessionFailurePrefix(attemptedResume: Bool) -> String {
        attemptedResume ? "Codex native resume failed:" : "Codex native start failed:"
    }

    static func codexNativeSessionFailurePrefix(
        disposition: AgentCodexNativeStartupDisposition
    ) -> String {
        disposition == .resumed || disposition == .resumeTimedOut ? "Codex native resume failed:" : "Codex native start failed:"
    }

    static func isCodexNativeSessionFailureText(
        _ text: String,
        disposition: AgentCodexNativeStartupDisposition? = nil
    ) -> Bool {
        let matchesDisposition = disposition.map {
            text.hasPrefix(codexNativeSessionFailurePrefix(disposition: $0))
        } ?? false
        return matchesDisposition
            || text.hasPrefix(codexNativeSessionFailurePrefix(attemptedResume: false))
            || text.hasPrefix(codexNativeSessionFailurePrefix(attemptedResume: true))
    }

    #if DEBUG
        static func debugIsCodexNativeSessionFailureText(
            _ text: String,
            disposition: AgentCodexNativeStartupDisposition?
        ) -> Bool {
            isCodexNativeSessionFailureText(text, disposition: disposition)
        }
    #endif

    func resetCodexResumeTimeoutState(for session: AgentTabSession) {
        session.codexResumeTimeoutState = .init()
    }

    @discardableResult
    private func recordCodexResumeTimeout(
        for session: AgentTabSession,
        existingRef: CodexNativeSessionController.SessionRef
    ) -> Int {
        guard let target = Self.normalizedCodexResumeTimeoutTarget(
            conversationID: existingRef.conversationID,
            rolloutPath: existingRef.rolloutPath
        ) else {
            resetCodexResumeTimeoutState(for: session)
            return 0
        }

        if session.codexResumeTimeoutState.conversationID == target.conversationID,
           session.codexResumeTimeoutState.rolloutPath == target.rolloutPath
        {
            session.codexResumeTimeoutState.consecutiveTimeouts += 1
        } else {
            session.codexResumeTimeoutState = AgentCodexResumeTimeoutState(
                conversationID: target.conversationID,
                rolloutPath: target.rolloutPath,
                consecutiveTimeouts: 1
            )
        }

        let count = session.codexResumeTimeoutState.consecutiveTimeouts
        logCodex("[AgentModeVM][CodexReconnect] recorded resume timeout for tab \(session.tabID) targetConversation=\(target.conversationID ?? "nil") targetRollout=\(target.rolloutPath ?? "nil") count=\(count)")
        return count
    }

    @discardableResult
    func recordCodexResumeTimeoutIfNeeded(
        session: AgentTabSession,
        existingRef: CodexNativeSessionController.SessionRef,
        error: Error
    ) -> Int? {
        guard CodexAppServerClient.isTimeoutError(error) else {
            return nil
        }
        return recordCodexResumeTimeout(for: session, existingRef: existingRef)
    }

    func makeCodexRunLease(
        tabID: UUID,
        runID: UUID,
        taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        allowsAgentExternalControlTools: Bool = false,
        routingStateOwner: (@MainActor @Sendable () -> Bool)? = nil,
        reusingController: (any CodexSessionControlling)? = nil
    ) -> MCPBootstrapLease? {
        guard shouldManageCodexTooling else { return nil }
        mcpRuntime?.mcpBindPendingAgentRunOracleReviewContext(tabID: tabID, runID: runID)
        let leaseSpec = MCPBootstrapLeaseSpec.agentMode(
            tabID: tabID,
            runID: runID,
            gateID: UUID(),
            windowID: windowID,
            agent: .codexExec,
            taskLabelKind: taskLabelKind,
            allowsAgentExternalControlTools: allowsAgentExternalControlTools
        )
        return MCPBootstrapLease(
            spec: leaseSpec,
            perfRecorder: perfRecorder,
            mcpServerEnabler: mcpServerEnabler,
            policyInstaller: MCPBootstrapLease.agentModePolicyInstaller(connectionPolicyInstaller),
            routingStateOwner: routingStateOwner,
            routingOwner: routingOwner,
            originatingContextSource: originatingContextSource,
            processRegistrationProvider: { await (reusingController as? CodexNativeSessionController)?.routingProcessRegistration() }
        )
    }

    private static func resumeRecoveryMessage() -> String {
        "Codex couldn't resume the previous thread because its rollout file was missing. Started a fresh thread."
    }

    static func resumeTimeoutFailureMessage(error: Error, consecutiveTimeouts: Int) -> String {
        let detail: String = if case let CodexAppServerClient.ClientError.requestFailed(failure) = error {
            "\(failure.method): \(error.localizedDescription)"
        } else {
            error.localizedDescription
        }
        let guidance = consecutiveTimeouts >= 2
            ? "Prefer Handoff to New Chat on an assistant message after repeated timeouts. Retry only if conditions improve. Agent callers: use agent_run start with a handoff summary."
            : "Retry by sending your message again, or use Handoff to New Chat on an assistant message. Agent callers: use agent_run start with a handoff summary."
        return "Codex native resume failed: \(String(detail.prefix(120))). No new thread was started; the previous conversation is unchanged. \(guidance)"
    }

    private static func recoveryMessage(for fallbackReason: CodexNativeSessionFallbackReason) -> String {
        switch fallbackReason {
        case .missingRollout:
            resumeRecoveryMessage()
        }
    }

    static func oversizedResumeFailureMessage() -> String {
        "Codex native resume failed: the previous thread's history was too large to load. No new thread was started; the previous conversation is unchanged. Use Handoff to New Chat on an assistant message to carry this task's context into a new chat."
    }

    static func oversizedResumeTarget(for session: AgentTabSession) -> AgentCodexOversizedResumeTarget {
        .init(
            conversationID: session.codexConversationID?.trimmingCharacters(in: .whitespacesAndNewlines),
            rolloutPath: session.codexRolloutPath
        )
    }

    static func hasBlockedOversizedResume(_ session: AgentTabSession) -> Bool {
        guard let blocked = session.codexOversizedResumeTarget else { return false }
        return blocked == oversizedResumeTarget(for: session)
    }

    func appendOversizedResumeFailure(to session: AgentTabSession) {
        if session.items.last?.kind == .error,
           session.items.last?.text == Self.oversizedResumeFailureMessage(),
           session.items.last?.recoveryDiagnostic?.outcome == AgentTranscriptRecoveryDiagnostic.resumeStoppedOutcome,
           session.items.last?.recoveryDiagnostic?.reason == AgentTranscriptRecoveryDiagnostic.resumeFrameTooLargeReason
        {
            return
        }
        var item = AgentChatItem.error(Self.oversizedResumeFailureMessage(), sequenceIndex: session.nextSequenceIndex)
        item.recoveryDiagnostic = AgentTranscriptRecoveryDiagnostic(
            id: item.id,
            timestamp: item.timestamp,
            sequenceIndex: item.sequenceIndex,
            reason: AgentTranscriptRecoveryDiagnostic.resumeFrameTooLargeReason,
            outcome: AgentTranscriptRecoveryDiagnostic.resumeStoppedOutcome,
            previousConversationID: session.codexConversationID,
            text: item.text,
            itemKind: .error
        )
        session.appendItem(item)
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
    }

    private static func missedCodexCompletionRecoveryMessage() -> String {
        "Repo Prompt reconnected after a quiet period and confirmed that Codex completed the turn."
    }

    private static func unresolvedCodexIdleRecoveryMessage() -> String {
        "Codex became idle before the run resolved. Send a message to continue."
    }

    private static func failedCodexIdleRecoveryMessage() -> String {
        "Codex's last turn failed while Repo Prompt was reconnecting."
    }

    private static func isMissingRolloutErrorMessage(
        _ message: String,
        expectedRolloutPath: String?
    ) -> Bool {
        let normalized = message
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let noRolloutFoundPrefix = "no rollout found for thread id "
        if normalized.hasPrefix(noRolloutFoundPrefix) {
            let threadID = normalized.dropFirst(noRolloutFoundPrefix.count)
            if !threadID.isEmpty, !threadID.contains(where: \.isWhitespace) {
                return true
            }
        }

        if CodexAppServerClient.isMissingRolloutPathResolutionMessage(
            message,
            expectedRolloutPath: expectedRolloutPath
        ) {
            return true
        }
        guard normalized.contains("rollout") else { return false }
        let hasLoadFailure = normalized.contains("failed to load rollout")
            || normalized.contains("failed loading rollout")
            || normalized.contains("failed to open rollout")
        let hasMissingFileSignal = normalized.contains("no such file")
            || normalized.contains("os error 2")
            || normalized.contains("enoent")
        return hasLoadFailure && hasMissingFileSignal
    }

    static func isRetriableStreamErrorMessage(_ message: String) -> Bool {
        let normalized = message
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else { return false }
        return normalized.hasPrefix("reconnecting")
            || normalized.contains("reconnecting...")
            || normalized.contains("will retry")
            || normalized.contains("retrying")
    }

    /// Identity comparison is safe because CodexSessionControlling is class-constrained.
    static func sameCodexControllerInstance(
        _ lhs: any CodexSessionControlling,
        _ rhs: any CodexSessionControlling
    ) -> Bool {
        ObjectIdentifier(lhs as AnyObject) == ObjectIdentifier(rhs as AnyObject)
    }

    static func capturedSendIsCurrent(
        session: AgentTabSession,
        sendRunID: UUID,
        sendRunAttemptID: UUID?,
        controller: any CodexSessionControlling
    ) -> Bool {
        session.runID == sendRunID
            && session.activeRunAttemptID == sendRunAttemptID
            && session.codexController.map { sameCodexControllerInstance($0, controller) } == true
    }

    func clearCodexRecoveryAttempt(
        for runID: UUID?,
        runAttemptID: UUID? = nil
    ) {
        guard let runID else { return }
        if let runAttemptID {
            let key = CodexRecoveryAttemptKey(runID: runID, runAttemptID: runAttemptID)
            codexRecoveryAttemptKeys.remove(key)
            codexActiveReattachAttemptKeys.remove(key)
        } else {
            codexRecoveryAttemptKeys = Set(
                codexRecoveryAttemptKeys.filter { $0.runID != runID }
            )
            codexActiveReattachAttemptKeys = Set(
                codexActiveReattachAttemptKeys.filter { $0.runID != runID }
            )
        }
        codexReattachReconciliationsByTabID = codexReattachReconciliationsByTabID.filter { _, reconciliation in
            guard reconciliation.runID == runID else { return true }
            if let runAttemptID {
                return reconciliation.runAttemptID != runAttemptID
            }
            return false
        }
    }

    func scheduleCodexThreadNameSyncIfPossible(
        for session: AgentTabSession,
        name rawName: String?,
        explicitThreadID rawThreadID: String?,
        source: String
    ) {
        guard session.selectedAgent == .codexExec,
              let controller = session.codexController,
              let rawName, !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        let validatedName = AgentSession.validatedName(rawName)
        let trimmedThreadID = rawThreadID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitThreadID = trimmedThreadID?.isEmpty == false ? trimmedThreadID : nil
        let tabID = session.tabID
        pendingCodexThreadNameSyncByTabID[tabID] = PendingCodexThreadNameSync(
            tabID: tabID,
            name: validatedName,
            explicitThreadID: explicitThreadID,
            source: source,
            controller: controller
        )
        guard codexThreadNameSyncTaskByTabID[tabID] == nil else { return }
        let generation = UUID()
        codexThreadNameSyncTaskByTabID[tabID] = (
            generation: generation,
            task: Task { [weak self, weak session] in
                guard let self else { return }
                await runCodexThreadNameSyncLoop(tabID: tabID, generation: generation, session: session)
            }
        )
    }

    private func runCodexThreadNameSyncLoop(
        tabID: UUID,
        generation: UUID,
        session weakSession: AgentTabSession?
    ) async {
        defer {
            if codexThreadNameSyncTaskByTabID[tabID]?.generation == generation {
                codexThreadNameSyncTaskByTabID.removeValue(forKey: tabID)
            }
        }
        while !Task.isCancelled {
            guard let pending = pendingCodexThreadNameSyncByTabID.removeValue(forKey: tabID) else { return }
            guard let session = weakSession,
                  session.selectedAgent == .codexExec,
                  let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, pending.controller)
            else {
                continue
            }
            let sessionThreadID = session.codexConversationID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedThreadID = pending.explicitThreadID
                ?? (sessionThreadID?.isEmpty == false ? sessionThreadID : nil)
            do {
                try await pending.controller.setThreadName(pending.name, threadID: resolvedThreadID)
            } catch is CancellationError {
                return
            } catch {
                logCodex("[AgentModeVM][CodexThreadName] failed to sync thread name for tab \(pending.tabID) source=\(pending.source): \(error.localizedDescription)")
            }
        }
    }

    func cancelCodexThreadNameSync(for tabID: UUID) {
        pendingCodexThreadNameSyncByTabID.removeValue(forKey: tabID)
        codexThreadNameSyncTaskByTabID.removeValue(forKey: tabID)?.task.cancel()
    }

    func stopAllCodexThreadNameSyncTasks() {
        pendingCodexThreadNameSyncByTabID.removeAll()
        let tasks = codexThreadNameSyncTaskByTabID.values.map(\.task)
        codexThreadNameSyncTaskByTabID.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    /// Returns `true` if the caller still owns the run and should proceed with finalization.
    /// Returns `false` if a newer run has started and the caller should silently exit.
    func shouldFinalizeAfterRecovery(
        session: AgentTabSession,
        expectedRunID: UUID?,
        expectedRunAttemptID: UUID? = nil,
        source: String
    ) -> Bool {
        if let expectedRunID {
            guard session.runID == expectedRunID,
                  session.activeRunAttemptID == expectedRunAttemptID,
                  session.runState.isActive
            else {
                if session.runID != expectedRunID {
                    clearCodexRecoveryAttempt(
                        for: expectedRunID,
                        runAttemptID: expectedRunAttemptID
                    )
                }
                let currentRunID = session.runID?.uuidString ?? "nil"
                logCodex("[AgentModeVM][CodexRecovery] ignoring stale \(source) recovery result for tab \(session.tabID); run/attempt moved on from \(expectedRunID.uuidString) to \(currentRunID)")
                return false
            }
            return true
        }

        guard let expectedRunAttemptID,
              session.runID == nil,
              session.activeRunAttemptID == expectedRunAttemptID,
              session.runState.isActive
        else {
            return false
        }
        return true
    }

    func hasCodexStartupClaim(for session: AgentTabSession) -> Bool {
        codexStartupClaimsByTabID[session.tabID]?.sessionID == ObjectIdentifier(session)
    }

    /// Cold compaction resumes the controller before it can begin a turn attempt. Capture
    /// that exact controller startup claim so provider routing can admit the initial connection.
    func captureProviderStartupClaim(for session: AgentTabSession) -> (@MainActor @Sendable () -> Bool)? {
        let tabID = session.tabID
        guard session.selectedAgent == .codexExec,
              let claim = codexStartupClaimsByTabID[tabID], claim.sessionID == ObjectIdentifier(session)
        else { return nil }
        return { [weak self, weak session] in
            guard let session, session.selectedAgent == .codexExec,
                  let current = self?.codexStartupClaimsByTabID[tabID] else { return false }
            return current.sessionID == claim.sessionID && current.token == claim.token
        }
    }

    func stageCodexNativeSessionStartResult(
        _ result: CodexNativeSessionStartResult,
        for session: AgentTabSession,
        preferenceGeneration: Int,
        runID: UUID,
        runAttemptID: UUID?,
        controller: any CodexSessionControlling
    ) -> Bool {
        guard result.sessionRef != nil,
              pendingCodexStartsByTabID[session.tabID]?.sessionID != ObjectIdentifier(session),
              !Task.isCancelled,
              session.runID == runID,
              session.activeRunAttemptID == runAttemptID,
              session.codexController.map({ Self.sameCodexControllerInstance($0, controller) }) == true
        else { return false }
        pendingCodexStartsByTabID[session.tabID] = PendingCodexStart(
            result: result,
            preferenceGeneration: preferenceGeneration,
            sessionID: ObjectIdentifier(session),
            runID: runID,
            runAttemptID: runAttemptID,
            controllerID: ObjectIdentifier(controller),
            controllerGeneration: session.codexControllerGeneration
        )
        return true
    }

    @discardableResult
    func commitPendingCodexStart(for session: AgentTabSession, runID: UUID) -> Bool {
        guard let pending = pendingCodexStartsByTabID[session.tabID],
              !Task.isCancelled,
              pending.sessionID == ObjectIdentifier(session),
              pending.runID == runID,
              session.runID == runID,
              session.activeRunAttemptID == pending.runAttemptID,
              session.codexController.map(ObjectIdentifier.init) == pending.controllerID,
              session.codexControllerGeneration == pending.controllerGeneration
        else { return false }
        pendingCodexStartsByTabID.removeValue(forKey: session.tabID)
        applyCodexNativeSessionStartResult(
            pending.result,
            to: session,
            preferenceGenerationAtStart: pending.preferenceGeneration
        )
        return true
    }

    func discardPendingCodexStart(
        for session: AgentTabSession,
        controllerID: ObjectIdentifier? = nil
    ) {
        guard let pending = pendingCodexStartsByTabID[session.tabID],
              pending.sessionID == ObjectIdentifier(session),
              controllerID == nil || pending.controllerID == controllerID
        else { return }
        pendingCodexStartsByTabID.removeValue(forKey: session.tabID)
        logCodex("[AgentModeVM][CodexBootstrap] discarded uncommitted thread \(pending.result.sessionRef?.conversationID ?? "nil") for tab \(session.tabID)")
    }

    /// A superseded attempt may still own the same live controller. Retire only the
    /// uncommitted instance/generation; never touch a successor controller.
    func retireUncommittedCodexControllerIfInstalled(
        for session: AgentTabSession,
        pending: PendingCodexStart,
        controller: any CodexSessionControlling,
        source: String
    ) {
        guard session.codexControllerGeneration == pending.controllerGeneration,
              session.codexController.map(ObjectIdentifier.init) == pending.controllerID
        else { return }
        _ = invalidateCodexControllerForReconnect(
            session: session,
            expectedController: controller,
            source: source,
            preserveRunID: true
        )
        session.codexNeedsReconnect = false
    }

    func applyCodexNativeSessionStartResult(
        _ startResult: CodexNativeSessionStartResult,
        to session: AgentTabSession,
        preferenceGenerationAtStart: Int
    ) {
        session.codexNativeStartupDisposition = startResult.disposition
        if let fallbackReason = startResult.fallbackReason {
            let noticeText = Self.recoveryMessage(for: fallbackReason)
            let recoveryNoticeItem = AgentChatItem.system(
                noticeText,
                sequenceIndex: session.nextSequenceIndex,
                recoveryDiagnostic: AgentTranscriptRecoveryDiagnostic(
                    reason: fallbackReason.rawValue,
                    outcome: AgentTranscriptRecoveryDiagnostic.freshThreadStartedOutcome,
                    previousConversationID: session.codexConversationID,
                    replacementConversationID: startResult.sessionRef?.conversationID,
                    text: noticeText
                )
            )
            session.appendItem(recoveryNoticeItem)
            presentationRuntime.requestUIRefresh(for: session, urgent: true)
        }
        if let ref = startResult.sessionRef {
            cancelCodexTransportClosedFallback(for: session.tabID)
            if startResult.disposition == .resumed, session.codexTurnState.compactionReconnect?.threadID == ref.conversationID {
                session.codexTurnState.compactionReconnect = nil
            }
            session.codexConversationID = ref.conversationID
            session.codexRolloutPath = ref.rolloutPath
            session.codexInstructionMode = ref.instructionMode
            session.providerCleanupHandle = ProviderConversationCleanupHandle(
                provider: AgentProviderKind.codexExec.rawValue,
                conversationID: ref.conversationID,
                rolloutPath: ref.rolloutPath
            )
            session.codexModel = ref.model
            session.codexReasoningEffort = ref.reasoningEffort
            // Thread-level config is captured by thread/start or thread/resume. turn/start
            // cannot carry config overrides, so a preference change while startOrResume is
            // suspended must remain pending for the next controller reconnect.
            if session.codexToolPreferencesGeneration == preferenceGenerationAtStart {
                session.codexNeedsReconnect = false
                logCodex("[AgentModeVM][CodexReconnect] reconnect flag cleared for tab \(session.tabID) generation=\(preferenceGenerationAtStart)")
            } else {
                session.codexNeedsReconnect = true
                logCodex("[AgentModeVM][CodexReconnect] reconnect preserved after generation mismatch (current=\(session.codexToolPreferencesGeneration) started=\(preferenceGenerationAtStart)); next ensure will rebuild thread config")
            }
            session.isDirty = true
            persistenceRuntime?.scheduleSave(for: session)
            let displayName = presentationRuntime.sessionDisplayName(for: session)
                ?? retainedCodexThreadDisplayName(for: session)
            scheduleCodexThreadNameSyncIfPossible(
                for: session,
                name: displayName,
                explicitThreadID: ref.conversationID,
                source: "start-or-resume"
            )
        }
        resetCodexResumeTimeoutState(for: session)
        session.codexOversizedResumeTarget = nil
    }

    private func retainedCodexThreadDisplayName(for session: AgentTabSession) -> String? {
        guard let execution = linkExecutionRuntime, let scope = execution.scope,
              scope.sessions[session.tabID] === session,
              let endpoint = execution.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              let host = scope.executableHost, let activation = host.workspaceActivation,
              activation.isCurrent, activation.owns(scope: scope, route: host.route)
        else { return nil }
        return activation.executionSessionTitle(for: endpoint)
    }

    private func recoveryFailureMessage(
        for trigger: CodexRecoveryTrigger,
        recoveryAlreadyAttempted: Bool = false
    ) -> String {
        switch trigger {
        case .unexpectedStreamEnd:
            if recoveryAlreadyAttempted {
                return "Codex events stream ended unexpectedly after an automatic recovery attempt. The run may need to be restarted."
            }
            return "Codex events stream ended unexpectedly. The run may need to be restarted."
        case .stallWatchdog:
            if recoveryAlreadyAttempted {
                return "Repo Prompt could not verify Codex's state after an automatic reconnect. Reconnect required."
            }
            return "Repo Prompt could not verify whether the Codex run is still active. Reconnect required."
        }
    }

    private func beginCodexReattachReconciliation(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        expectedTurnID: String,
        expectedTurnKind: AgentTabSession.CodexTurnKind
    ) -> UUID {
        let token = UUID()
        codexReattachReconciliationsByTabID[session.tabID] = .init(
            token: token,
            runID: runID,
            runAttemptID: runAttemptID,
            expectedTurnID: expectedTurnID,
            expectedTurnKind: expectedTurnKind,
            bufferedCompletion: nil
        )
        return token
    }

    private func clearCodexReattachReconciliation(
        for tabID: UUID,
        token: UUID
    ) {
        guard codexReattachReconciliationsByTabID[tabID]?.token == token else { return }
        codexReattachReconciliationsByTabID.removeValue(forKey: tabID)
    }

    func bufferCodexTurnCompletionDuringReattachIfNeeded(
        turnID: String?,
        status: CodexNativeSessionController.TurnStatus,
        failure: CodexNativeSessionController.TurnFailure?,
        session: AgentTabSession,
        sourceController: (any CodexSessionControlling)?
    ) -> Bool {
        guard session.codexAuthoritativeActiveTurn == nil,
              session.codexAnonymousActiveTurn == nil,
              session.runState.isActive,
              let runID = session.runID,
              let runAttemptID = session.activeRunAttemptID,
              let sourceController,
              let activeController = session.codexController,
              Self.sameCodexControllerInstance(activeController, sourceController),
              let normalizedTurnID = turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalizedTurnID.isEmpty,
              var reconciliation = codexReattachReconciliationsByTabID[session.tabID],
              reconciliation.runID == runID,
              reconciliation.runAttemptID == runAttemptID,
              reconciliation.expectedTurnID == normalizedTurnID
        else {
            return false
        }
        if reconciliation.bufferedCompletion == nil {
            reconciliation.bufferedCompletion = .init(
                turnID: normalizedTurnID,
                status: status,
                failure: failure
            )
            codexReattachReconciliationsByTabID[session.tabID] = reconciliation
            recordCodexWatchdogTransition(
                "activeReattachTerminalBuffered",
                session: session
            )
        }
        return true
    }

    private func replayBufferedCodexTurnCompletionIfNeeded(
        reconciliationToken: UUID?,
        session: AgentTabSession,
        controller: any CodexSessionControlling
    ) async -> Bool {
        guard let reconciliationToken,
              let reconciliation = codexReattachReconciliationsByTabID[session.tabID],
              reconciliation.token == reconciliationToken,
              reconciliation.runID == session.runID,
              reconciliation.runAttemptID == session.activeRunAttemptID,
              session.runState.isActive,
              let activeController = session.codexController,
              Self.sameCodexControllerInstance(activeController, controller),
              let completion = reconciliation.bufferedCompletion
        else {
            return false
        }
        if session.codexAuthoritativeActiveTurn == nil {
            let priorPendingTurnKind = session.codexPendingTurnKind
            session.codexPendingTurnKind = reconciliation.expectedTurnKind
            guard installAuthoritativeCodexTurnForStart(
                turnID: reconciliation.expectedTurnID,
                session: session,
                sourceController: controller
            ) != nil else {
                session.codexPendingTurnKind = priorPendingTurnKind
                return false
            }
        }
        guard let identity = session.codexAuthoritativeActiveTurn,
              authoritativeCodexTurnIsCurrent(identity, session: session),
              identity.turnID == reconciliation.expectedTurnID
        else {
            return false
        }
        clearCodexReattachReconciliation(
            for: session.tabID,
            token: reconciliationToken
        )
        await handleCodexNativeEvent(
            .turnCompleted(
                turnID: completion.turnID,
                status: completion.status,
                failure: completion.failure
            ),
            session: session,
            sourceController: controller,
            dispatchedOnEventTask: false
        )
        return true
    }

    func activeCodexReattachReconciliationIsComplete(
        for session: AgentTabSession
    ) -> Bool {
        guard let runID = session.runID,
              let runAttemptID = session.activeRunAttemptID,
              codexActiveReattachAttemptKeys.contains(.init(
                  runID: runID,
                  runAttemptID: runAttemptID
              )),
              codexReattachReconciliationsByTabID[session.tabID] == nil,
              let identity = session.codexAuthoritativeActiveTurn
        else {
            return false
        }
        return authoritativeCodexTurnIsCurrent(identity, session: session)
    }

    func settleCodexIdleRecovery(
        session: AgentTabSession,
        snapshot: CodexNativeSessionController.ThreadSnapshot
    ) async -> CodexRecoveryOutcome {
        let settlement: (
            statusField: String,
            turnStatus: CodexNativeSessionController.TurnStatus,
            reason: String,
            notice: String?,
            errorMessage: String?,
            notifyOnCompleted: Bool,
            deleteDeferredFiles: Bool
        ) = switch snapshot.latestTurnStatus {
        case .some(.completed):
            (
                "completed",
                .completed,
                "stall-watchdog-missed-completion",
                Self.missedCodexCompletionRecoveryMessage(),
                nil,
                true,
                false
            )
        case .some(.failed):
            (
                "failed",
                .failed,
                "stall-watchdog-reconciled-failure",
                nil,
                Self.failedCodexIdleRecoveryMessage(),
                false,
                true
            )
        case .some(.interrupted):
            (
                "interrupted",
                .interrupted,
                "stall-watchdog-idle-interrupted",
                Self.unresolvedCodexIdleRecoveryMessage(),
                nil,
                false,
                false
            )
        case nil:
            (
                "unknown",
                .interrupted,
                "stall-watchdog-idle-unresolved",
                Self.unresolvedCodexIdleRecoveryMessage(),
                nil,
                false,
                false
            )
        }
        if let notice = settlement.notice {
            session.appendItem(AgentChatItem.system(
                notice,
                sequenceIndex: session.nextSequenceIndex
            ))
            persistenceRuntime?.scheduleSave(for: session)
        }
        await finalizeCodexRun(
            session,
            turnStatus: settlement.turnStatus,
            reason: settlement.reason,
            errorMessage: settlement.errorMessage,
            notifyOnCompleted: settlement.notifyOnCompleted,
            deleteDeferredFilesWhenFailureHasNoInFlight: settlement.deleteDeferredFiles
        )
        recordCodexWatchdogTransition(
            "idleSettlement",
            session: session,
            fields: ["status": settlement.statusField]
        )
        return .recovered
    }

    func attemptCodexRecovery(
        session: AgentTabSession,
        trigger: CodexRecoveryTrigger,
        sourceController: (any CodexSessionControlling)?,
        expectedRunAttemptID: UUID
    ) async -> CodexRecoveryOutcome {
        guard session.selectedAgent == .codexExec,
              session.runState.isActive,
              session.activeRunAttemptID == expectedRunAttemptID,
              let recoveryOwnership = session.activeRunOwnership,
              !hasCodexStartupClaim(for: session)
        else {
            return .skipped
        }
        if Self.hasBlockedOversizedResume(session) {
            appendOversizedResumeFailure(to: session)
            return .unrecoverable(nil)
        }
        if trigger == .stallWatchdog {
            guard !hasPendingCodexInteraction(for: session) else {
                return .skipped
            }
        }
        if let sourceController {
            guard let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, sourceController)
            else {
                return .skipped
            }
        }
        let expectedRunID = session.runID
        let recoveryTurnKind: AgentTabSession.CodexTurnKind = session.codexAuthoritativeActiveTurn?.turnKind
            ?? session.codexAnonymousActiveTurn?.turnKind
            ?? session.codexPendingTurnKind
            ?? .unknown
        let recoveryTurnID = session.codexAuthoritativeActiveTurn.flatMap { identity -> String? in
            guard authoritativeCodexTurnIsCurrent(identity, session: session) else { return nil }
            let turnID = identity.turnID.trimmingCharacters(in: .whitespacesAndNewlines)
            return turnID.isEmpty ? nil : turnID
        }
        var stallRecoveryReason: CodexStallRecoveryReason?
        if trigger == .stallWatchdog {
            let referenceDate = codexWatchdogReferenceDate(for: session)
            let expectedProgressGeneration = session.codexWatchdogState.progressGeneration
            let hardToolReasonsBeforeProbe = hardLocalToolLivenessReasons(for: session)
            if !hardToolReasonsBeforeProbe.isEmpty {
                recordCodexWatchdogProgress(for: session)
                recordCodexWatchdogTransition(
                    "toolExempt",
                    session: session,
                    fields: ["reasonCount": String(hardToolReasonsBeforeProbe.count)]
                )
                logCodex("[AgentModeVM][CodexWatchdog] suppressing watchdog for tab \(session.tabID) while strong local tool liveness remains active reasons=\(hardToolReasonsBeforeProbe.joined(separator: ","))")
                return .skipped
            }
            guard let probeController = sourceController ?? session.codexController else {
                return .unrecoverable(recoveryFailureMessage(for: trigger))
            }
            do {
                let snapshot: CodexNativeSessionController.ThreadSnapshot = if hasSoftLocalToolLiveness(for: session),
                                                                               let toolTurnID = currentAuthoritativeNativeToolTurnID(for: session)
                {
                    try await probeController.readNativeToolProbeSnapshot(
                        expectedTurnID: toolTurnID,
                        timeout: codexRecoveryProbeTimeout
                    )
                } else {
                    try await probeController.readThreadSnapshot(
                        includeTurns: true,
                        timeout: codexRecoveryProbeTimeout
                    )
                }
                guard codexWatchdogAttemptRemainsCurrent(
                    session: session,
                    controller: probeController,
                    expectedRunID: expectedRunID,
                    expectedRunAttemptID: expectedRunAttemptID,
                    expectedProgressGeneration: expectedProgressGeneration,
                    checkpoint: "after-snapshot"
                ) else {
                    return .skipped
                }
                let reportsPendingInteraction = snapshot.activeFlags.contains(where: Self.isCodexWaitingOnUserInputFlag)
                    || snapshot.activeFlags.contains(where: Self.isCodexWaitingOnApprovalFlag)
                if reportsPendingInteraction {
                    recordCodexWatchdogProgress(for: session)
                    reconcileCodexReportedWaitingFlags(snapshot.activeFlags, session: session)
                    recordCodexWatchdogTransition(
                        "interactionExempt",
                        session: session,
                        fields: ["activeFlagCount": String(snapshot.activeFlags.count)]
                    )
                    return .skipped
                }

                let blockingNativeToolNames = await probeController.outstandingBlockingNativeToolCallNames()
                guard codexWatchdogAttemptRemainsCurrent(
                    session: session,
                    controller: probeController,
                    expectedRunID: expectedRunID,
                    expectedRunAttemptID: expectedRunAttemptID,
                    expectedProgressGeneration: expectedProgressGeneration,
                    checkpoint: "after-blocking-native-tool-probe"
                ) else {
                    return .skipped
                }
                if !blockingNativeToolNames.isEmpty {
                    recordCodexWatchdogProgress(for: session)
                    recordCodexWatchdogTransition(
                        "toolExempt",
                        session: session,
                        fields: [
                            "reasonCount": String(blockingNativeToolNames.count),
                            "source": "persisted-native-call"
                        ]
                    )
                    logCodex(
                        "[AgentModeVM][CodexWatchdog] suppressing watchdog for tab \(session.tabID) while blocking native tool calls remain active names=\(blockingNativeToolNames.joined(separator: ","))"
                    )
                    return .skipped
                }

                reconcileTerminalNativeToolItems(snapshot, session: session)
                if probeCorroboratesOpenNativeTool(snapshot, session: session) {
                    recordCodexWatchdogProgress(for: session)
                    recordCodexWatchdogTransition(
                        "toolExempt",
                        session: session,
                        fields: ["reasonCount": "1"]
                    )
                    logCodex(
                        "[AgentModeVM][CodexWatchdog] active snapshot corroborated native tool liveness for tab \(session.tabID)"
                    )
                    return .skipped
                }

                let fingerprint = Self.codexWatchdogProbeFingerprint(snapshot)
                if !snapshot.hasActiveTurn {
                    logCodex("[AgentModeVM][CodexWatchdog] stall probe found no active turn for tab \(session.tabID)")
                    let activeTurnID = session.codexAuthoritativeActiveTurn?.turnID
                    let pendingFailure = await probeController.pendingTurnFailure(
                        turnID: activeTurnID
                    )
                    guard codexWatchdogAttemptRemainsCurrent(
                        session: session,
                        controller: probeController,
                        expectedRunID: expectedRunID,
                        expectedRunAttemptID: expectedRunAttemptID,
                        expectedProgressGeneration: expectedProgressGeneration,
                        checkpoint: "after-pending-failure"
                    ) else {
                        return .skipped
                    }
                    if let failure = pendingFailure {
                        let recovered = await attemptManagedCodexAuthRecovery(
                            for: session,
                            issue: nil,
                            message: failure.message,
                            sourceController: probeController
                        )
                        guard codexWatchdogAttemptRemainsCurrent(
                            session: session,
                            controller: probeController,
                            expectedRunID: expectedRunID,
                            expectedRunAttemptID: expectedRunAttemptID,
                            expectedProgressGeneration: expectedProgressGeneration,
                            checkpoint: "after-auth-recovery"
                        ) else {
                            return .skipped
                        }
                        if recovered {
                            return .skipped
                        }
                        await finalizeCodexRun(
                            session,
                            turnStatus: .failed,
                            reason: "stall-watchdog-explicit-error",
                            errorMessage: failure.message,
                            notifyOnCompleted: false,
                            deleteDeferredFilesWhenFailureHasNoInFlight: true
                        )
                        await probeController.acknowledgePendingTurnFailure(
                            turnID: activeTurnID,
                            failure: failure
                        )
                        return .skipped
                    }
                    if ambiguousCodexProbeShouldDefer(
                        fingerprint: fingerprint,
                        kind: "no-active-turn",
                        session: session,
                        referenceDate: referenceDate
                    ) {
                        return .skipped
                    }
                    if expectedRunID == nil {
                        return await settleCodexIdleRecovery(
                            session: session,
                            snapshot: snapshot
                        )
                    }
                    stallRecoveryReason = .idle
                    recordCodexWatchdogTransition(
                        "idleRecoveryStarted",
                        session: session
                    )
                } else {
                    reconcileCodexReportedWaitingFlags(snapshot.activeFlags, session: session)
                    guard activeCodexProbeShouldReattach(
                        fingerprint: fingerprint,
                        session: session,
                        referenceDate: referenceDate
                    ) else {
                        return .skipped
                    }
                    guard expectedRunID != nil else {
                        return .unrecoverable(recoveryFailureMessage(for: trigger))
                    }
                    stallRecoveryReason = .activeReattach
                    recordCodexWatchdogTransition(
                        "activeReattachStarted",
                        session: session
                    )
                }
            } catch {
                guard codexWatchdogAttemptRemainsCurrent(
                    session: session,
                    controller: probeController,
                    expectedRunID: expectedRunID,
                    expectedRunAttemptID: expectedRunAttemptID,
                    expectedProgressGeneration: expectedProgressGeneration,
                    checkpoint: "after-probe-failure"
                ) else {
                    return .skipped
                }
                logCodex("[AgentModeVM][CodexWatchdog] stall probe failed for tab \(session.tabID): \(error.localizedDescription)")
                if ambiguousCodexProbeShouldDefer(
                    fingerprint: "probe-failed",
                    kind: "probe-failed",
                    session: session,
                    referenceDate: referenceDate
                ) {
                    return .skipped
                }
                guard expectedRunID != nil else {
                    return .unrecoverable(recoveryFailureMessage(for: trigger))
                }
                stallRecoveryReason = .probeFailure
                recordCodexWatchdogTransition(
                    "probeRecoveryStarted",
                    session: session,
                    fields: ["kind": "probe-failed"]
                )
            }
        }
        guard !Task.isCancelled,
              session.selectedAgent == .codexExec,
              session.runState.isActive,
              session.isCurrentRunAttemptForCurrentBinding(recoveryOwnership, expectedRunID: expectedRunID),
              !hasCodexStartupClaim(for: session)
        else { return .skipped }
        if let sourceController {
            guard let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, sourceController)
            else {
                return .skipped
            }
        }

        guard let runID = expectedRunID else {
            return .unrecoverable(recoveryFailureMessage(for: trigger))
        }
        let recoveryAttemptKey = CodexRecoveryAttemptKey(
            runID: runID,
            runAttemptID: expectedRunAttemptID
        )
        if trigger == .stallWatchdog, stallRecoveryReason == .activeReattach {
            guard codexActiveReattachAttemptKeys.insert(recoveryAttemptKey).inserted else {
                setRunningStatus("Waiting for response…", source: .transport, session: session, urgent: true)
                _ = deferCodexWatchdogUntilNextProbeWindow(
                    for: session,
                    reason: "active-reattach-already-attempted"
                )
                recordCodexWatchdogTransition(
                    "activeReattachAlreadyAttempted",
                    session: session
                )
                return .skipped
            }
        } else {
            guard codexRecoveryAttemptKeys.insert(recoveryAttemptKey).inserted else {
                return .unrecoverable(recoveryFailureMessage(for: trigger, recoveryAlreadyAttempted: true))
            }
        }

        // Only admitted recovery of this still-owned running attempt is retry activity. Keep
        // skipped probes and waiting dispositions neutral; latch before any startup callback.
        if session.runState == .running, !hasPendingCodexInteraction(for: session) {
            session.recordRunProgress(
                ownership: recoveryOwnership, kind: .stageTransition,
                stage: .retrying, retryIntent: .applicationManaged
            )
        }

        let reattachReconciliationToken: UUID? = if trigger == .stallWatchdog,
                                                    stallRecoveryReason == .activeReattach,
                                                    let recoveryTurnID
        {
            beginCodexReattachReconciliation(
                session: session,
                runID: runID,
                runAttemptID: expectedRunAttemptID,
                expectedTurnID: recoveryTurnID,
                expectedTurnKind: recoveryTurnKind
            )
        } else {
            nil
        }
        defer {
            if let reattachReconciliationToken {
                clearCodexReattachReconciliation(
                    for: session.tabID,
                    token: reattachReconciliationToken
                )
            }
        }

        let recoveryStartedAt = Date()
        setRunningStatus("Reconnecting…", source: .reconnect, session: session, urgent: true)
        session.codexLastEventAt = recoveryStartedAt
        recordCodexWatchdogProgress(for: session, at: recoveryStartedAt)
        presentationRuntime.setAgentRunActive(session, isActive: true)
        presentationRuntime.requestUIRefresh(for: session, urgent: true)

        let cancelEventTask = switch trigger {
        case .unexpectedStreamEnd:
            false
        case .stallWatchdog:
            true
        }
        let invalidated = invalidateCodexControllerForReconnect(
            session: session,
            expectedController: sourceController,
            source: trigger.reconnectSource,
            cancelEventTask: cancelEventTask,
            cancelStallWatchdog: trigger != .stallWatchdog,
            preserveRunID: true
        )
        if !invalidated {
            if let sourceController,
               let activeController = session.codexController,
               !Self.sameCodexControllerInstance(activeController, sourceController)
            {
                return .skipped
            }
            _ = markCodexReconnectNeeded(for: session, source: trigger.reconnectSource)
        }

        await ensureCodexNativeSession(
            session: session,
            policyAlreadyInstalled: false,
            allowMissingRolloutFallback: false,
            preserveExistingRunID: true
        )

        if let recoveredController = session.codexController,
           await replayBufferedCodexTurnCompletionIfNeeded(
               reconciliationToken: reattachReconciliationToken,
               session: session,
               controller: recoveredController
           )
        {
            return .recovered
        }

        guard session.runID == runID,
              session.activeRunAttemptID == expectedRunAttemptID,
              session.runState.isActive,
              let recoveredController = session.codexController,
              recoveredController.hasActiveThread
        else {
            let alreadyReportedStartFailure = session.items.last.map {
                $0.kind == .error && Self.isCodexNativeSessionFailureText($0.text)
            } ?? false
            return .unrecoverable(alreadyReportedStartFailure ? nil : recoveryFailureMessage(for: trigger))
        }

        let recoveredAt = Date()
        session.codexLastEventAt = recoveredAt
        recordCodexWatchdogProgress(for: session, at: recoveredAt)

        if trigger == .stallWatchdog {
            let recoveredSnapshot: CodexNativeSessionController.ThreadSnapshot
            do {
                recoveredSnapshot = try await recoveredController.readThreadSnapshot(
                    includeTurns: true,
                    timeout: codexRecoveryProbeTimeout
                )
            } catch {
                logCodex(
                    "[AgentModeVM][CodexWatchdog] could not reconcile thread after reconnect for tab \(session.tabID): \(error.localizedDescription)"
                )
                if await replayBufferedCodexTurnCompletionIfNeeded(
                    reconciliationToken: reattachReconciliationToken,
                    session: session,
                    controller: recoveredController
                ) {
                    return .recovered
                }
                updateCodexStallWatchdogState(for: session)
                return .recovered
            }
            if await replayBufferedCodexTurnCompletionIfNeeded(
                reconciliationToken: reattachReconciliationToken,
                session: session,
                controller: recoveredController
            ) {
                return .recovered
            }
            guard session.runID == runID,
                  session.activeRunAttemptID == expectedRunAttemptID,
                  session.runState.isActive,
                  let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, recoveredController)
            else {
                return .skipped
            }
            if recoveredSnapshot.hasActiveTurn {
                session.codexPendingTurnKind = recoveryTurnKind
                _ = installAuthoritativeCodexTurnForStart(
                    turnID: recoveredSnapshot.currentTurnID ?? recoveredSnapshot.activeTurnIDs.last,
                    session: session,
                    sourceController: recoveredController
                )
                if await replayBufferedCodexTurnCompletionIfNeeded(
                    reconciliationToken: reattachReconciliationToken,
                    session: session,
                    controller: recoveredController
                ) {
                    return .recovered
                }
                let transition = switch stallRecoveryReason {
                case .some(.activeReattach):
                    "activeReattachCompleted"
                case .some(.idle):
                    "idleRecoverySuperseded"
                case .some(.probeFailure):
                    "probeRecoveryCompleted"
                case nil:
                    "stallRecoveryCompleted"
                }
                setRunningStatus("Waiting for response…", source: .transport, session: session, urgent: true)
                recordCodexWatchdogTransition(
                    transition,
                    session: session
                )
                updateCodexStallWatchdogState(for: session)
                return .recovered
            }
            if let reattachReconciliationToken {
                clearCodexReattachReconciliation(
                    for: session.tabID,
                    token: reattachReconciliationToken
                )
            }
            return await settleCodexIdleRecovery(
                session: session,
                snapshot: recoveredSnapshot
            )
        }

        updateCodexStallWatchdogState(for: session)
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
        return .recovered
    }

    func clearCodexPendingAuthRetryTurn(_ session: AgentTabSession) {
        session.codexPendingAuthRetryTurn = nil
    }

    func clearCodexAuthRecoveryAttempt(for runID: UUID?) {
        guard let runID else { return }
        codexAuthRecoveryAttemptedRunIDs.remove(runID)
    }

    func applySuccessfulCodexNativeSend(
        for session: AgentTabSession,
        runID: UUID,
        attachments: [AgentFileAttachment],
        attachmentReservationID: UUID?
    ) async {
        setRunningStatus("Waiting for response…", source: .transport, session: session, urgent: true)
        attachmentRuntime?.stageConsumedAttachmentFilesForDeferredCleanup(attachments, session: session)
        attachmentRuntime?.markAttachmentsConsumed(for: session, reservationID: attachmentReservationID)
        updateCodexStallWatchdogState(for: session)
    }

    @discardableResult
    func attemptManagedCodexAuthRecovery(
        for session: AgentTabSession,
        issue: CodexNativeSessionController.ServerRequestIssue?,
        message: String,
        sourceController: (any CodexSessionControlling)?,
        cancelEventTask: Bool = true
    ) async -> Bool {
        guard session.selectedAgent == .codexExec, session.runState.isActive else { return false }
        // The in-flight startup owns its provider response and any auth failure until readiness settles.
        if hasCodexStartupClaim(for: session) { return true }
        guard session.pendingApproval == nil, session.runState != .waitingForApproval else { return false }
        if let issue {
            guard CodexManagedAuthRecoveryClassifier.isRecoverable(issue: issue) else { return false }
        } else {
            guard CodexManagedAuthRecoveryClassifier.isRecoverable(message: message) else { return false }
        }
        guard let runID = session.runID,
              var pendingTurn = session.codexPendingAuthRetryTurn,
              !pendingTurn.retryAttempted,
              pendingTurn.externalInputFence?.isCurrent() != false,
              codexAuthRecoveryAttemptedRunIDs.insert(runID).inserted
        else {
            return false
        }

        let computerUseActivationID = session.pendingCodexComputerUseActivation?.id
        let computerUseRecoveryAttemptID = session.activeRunAttemptID
        let computerUseRecoveryStopFence = AgentRunStartStopFence(session: session)
        pendingTurn.retryAttempted = true
        session.codexPendingAuthRetryTurn = pendingTurn
        setRunningStatus("Refreshing Codex authentication…", source: .reconnect, session: session, urgent: true)
        presentationRuntime.requestUIRefresh(for: session, urgent: true)

        switch await authRecovery.refreshManagedAccount() {
        case let .requiresUserLogin(guidance):
            _ = markCodexReconnectNeeded(for: session, source: "managed-auth-recovery-required")
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "managed-auth-recovery-required",
                errorMessage: guidance,
                notifyOnCompleted: false,
                deleteDeferredFilesWhenFailureHasNoInFlight: true
            )
            return true
        case let .executableUnavailable(message), let .temporarilyUnavailable(message):
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "managed-auth-verification-unavailable",
                errorMessage: message,
                notifyOnCompleted: false,
                deleteDeferredFilesWhenFailureHasNoInFlight: true
            )
            return true
        case .recovered:
            break
        }

        if computerUseActivationID != nil {
            guard session.pendingCodexComputerUseActivation?.id == computerUseActivationID,
                  session.runID == runID,
                  session.activeRunAttemptID == computerUseRecoveryAttemptID else { return true }
        }
        _ = invalidateCodexControllerForReconnect(
            session: session,
            expectedController: sourceController,
            source: "managed-auth-recovery",
            cancelEventTask: cancelEventTask,
            preserveRunID: true
        )
        await ensureCodexNativeSession(
            session: session,
            policyAlreadyInstalled: false,
            allowMissingRolloutFallback: false,
            preserveExistingRunID: true
        )
        guard session.runState.isActive,
              let controller = session.codexController,
              controller.hasActiveThread,
              let replayTurn = session.codexPendingAuthRetryTurn
        else {
            _ = markCodexReconnectNeeded(for: session, source: "managed-auth-recovery-no-controller")
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "managed-auth-recovery-no-controller",
                errorMessage: session.codexNativeStartupDisposition == .resumeTimedOut
                    ? nil : CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage,
                notifyOnCompleted: false,
                deleteDeferredFilesWhenFailureHasNoInFlight: true
            )
            return true
        }

        let replayDispatchID = AgentSessionLinkPromptDispatchID.codexNativeSend(runID)
        var acquiredAgentSessionLinkPhysicalDispatch = false
        do {
            guard replayTurn.expectedTurnID == nil else {
                return false
            }
            let routeReadiness = await linkExecutionRuntime?.qualifyProviderInputRoute(for: session) ?? .unavailable
            guard routeReadiness.allowsDispatch else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: replayDispatchID
                )
                return false
            }
            let inputRouteWasCurrent = linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: routeReadiness) == true
            guard session.runID == runID,
                  let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, controller),
                  inputRouteWasCurrent
            else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: replayDispatchID
                )
                return false
            }
            let hookGateDispatchOwnerToken = try await gateFirstTurnForProjectHooks(
                session: session,
                controller: controller
            )
            var dispatched = false
            defer {
                if let hookGateDispatchOwnerToken {
                    session.finishCodexHookGateOwnerDispatch(
                        token: hookGateDispatchOwnerToken,
                        succeeded: dispatched
                    )
                }
            }
            let replayAttemptID = session.activeRunAttemptID
            await controller.prepareUserTurnPermissions()
            let finalReadiness = if routeReadiness == .notRequired,
                                    linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: routeReadiness) != true
            {
                await linkExecutionRuntime?.qualifyProviderInputRoute(for: session) ?? .unavailable
            } else {
                routeReadiness
            }
            func ownsReplayInput() -> Bool {
                !Task.isCancelled && session.runState.isActive
                    && computerUseRecoveryStopFence.permitsStart(of: session)
                    && session.runID == runID && session.activeRunAttemptID == replayAttemptID
                    && session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller)
                    && linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: finalReadiness) == true
            }

            guard ownsReplayInput() else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: replayDispatchID
                )
                return false
            }
            session.noteAcceptedTaskInput() // Application-managed auth replay is never a quiet check-in.
            // This replay bypasses `sendCodexNativeMessage`, so it must preserve accepted input
            // after both readiness gates and against the original logical dispatch ID.
            // Recovery follows possible handoff: reuse only the stored accepted baseline, never
            // harvest a fresh claim or optional input. New updates remain owed to a fresh turn.
            // An accepted Auto-wake must still refuse if its exact accepted authority is gone.
            //
            // Classified by reserved dispatch-ID family rather than by a parsed wake ID, so a
            // malformed Auto-wake identity takes the restrictive branch and is refused instead of
            // falling through to the ordinary replay that may send raw stored text.
            let originalMonitoringDispatchID = replayTurn.monitoringDispatchID
                ?? replayTurn.monitoringClaim?.dispatchID
            let monitoring: AgentSessionLinkDecoratedProviderText?
            let replayText: String
            var acceptedReplayClaim: AgentSessionLinkOutboundPromptClaim?
            if replayTurn.monitoringDispatchContext?.isPeriodic == true {
                guard let endpoint = linkExecutionRuntime?.agentSessionLinkObserverEndpoint(tabID: session.tabID),
                      linkExecutionRuntime?.agentSessionLinkPeriodicWakeIsEligible(session, endpoint: endpoint) == true else { return false }
                if var attempt = session.oversight.pendingAutoWake {
                    guard attempt.isPeriodic,
                          attempt.wakeID == replayTurn.monitoringDispatchContext?.dispatchID.autoWakeID,
                          attempt.phase == .dispatching else { return false }
                    attempt.periodicProducerDispatchID = replayDispatchID
                    session.oversight.pendingAutoWake = attempt
                }
                monitoring = AgentSessionLinkDecoratedProviderText(
                    dispatchContext: replayTurn.monitoringDispatchContext,
                    text: replayTurn.text, claim: nil, mustAbortDispatch: false
                )
                if let claim = replayTurn.monitoringClaim {
                    guard linkExecutionRuntime?.agentSessionLinkCanReuseAcceptedPromptClaim(
                        claim, for: session, dispatchID: claim.dispatchID
                    ) == true else { return false }
                    acceptedReplayClaim = claim
                    replayText = AgentSessionLinkPromptComposer.decorated(replayTurn.text, with: claim)
                } else {
                    replayText = replayTurn.text
                }
            } else if let originalMonitoringDispatchID,
                      originalMonitoringDispatchID.isAutoWakeFamily
            {
                guard let acknowledged = replayTurn.monitoringClaim,
                      linkExecutionRuntime?.agentSessionLinkCanReuseAcceptedPromptClaim(
                          acknowledged,
                          for: session,
                          dispatchID: originalMonitoringDispatchID
                      ) == true
                else {
                    linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                        for: session,
                        dispatchID: originalMonitoringDispatchID
                    )
                    return false
                }
                monitoring = nil
                acceptedReplayClaim = acknowledged
                replayText = AgentSessionLinkPromptComposer.decorated(replayTurn.text, with: acknowledged)
            } else {
                monitoring = nil
                let requiredLaneUnavailable = AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(session, replayDispatchID)
                guard !requiredLaneUnavailable else {
                    linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                        for: session,
                        dispatchID: replayDispatchID
                    )
                    return false
                }
                if let acknowledged = replayTurn.monitoringClaim,
                   linkExecutionRuntime?.agentSessionLinkCanReuseAcceptedPromptClaim(
                       acknowledged,
                       for: session,
                       dispatchID: replayDispatchID
                   ) == true
                {
                    acceptedReplayClaim = acknowledged
                    replayText = AgentSessionLinkPromptComposer.decorated(replayTurn.text, with: acknowledged)
                } else {
                    replayText = replayTurn.text
                }
            }
            // Capture this replay's exact dispatch before transport, independently of whether
            // supplement monitoring exists. Never reconstruct it from a later pending slot.
            let replayDispatchContext = replayTurn.monitoringDispatchContext
                ?? AgentSessionLinkDispatchContext(session: session, dispatchID: replayDispatchID)
            let replayClaim = acceptedReplayClaim
            let replayProof: AgentSessionLinkProviderInputRelease.Proof?
            if let replayClaim, replayClaim.requiresProviderInputProof {
                guard let linkExecutionRuntime else { return false }
                replayProof = await linkExecutionRuntime.agentSessionLinkProveProviderInput(for: session, claim: replayClaim)
                guard ownsReplayInput(), session.activeRunAttemptID == computerUseRecoveryAttemptID else { return false }
            } else {
                replayProof = nil
            }
            // Ordinary auth replay may compose against an existing dispatching wake. Its local
            // wrapper must retain that cohort through acceptance just like the native send path.
            defer { withExtendedLifetime(monitoring?.quietMarkerProducerLifetime) {} }
            let acquiredPhysicalDispatch = linkExecutionRuntime?.agentSessionLinkAcquirePhysicalDispatch(
                for: session,
                dispatchID: replayDispatchID
            ) ?? !AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(session, replayDispatchID)
            guard acquiredPhysicalDispatch else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: replayDispatchID
                )
                return false
            }
            acquiredAgentSessionLinkPhysicalDispatch = true
            try await startCodexHookGateOwnerTurn(
                ownerToken: hookGateDispatchOwnerToken,
                controller: controller,
                session: session
            ) {
                if let auditTurnID = replayTurn.auditTurnID {
                    session.updateAutomationAudit(turnID: auditTurnID) {
                        $0.recordCodexDispatch(.managedAuthReplay)
                    }
                    persistenceRuntime?.scheduleSave(for: session)
                }
                guard await validateCodexComputerUseScope(session: session, controller: controller, activationID: computerUseActivationID) else { throw CancellationError() }
                guard ownsReplayInput(),
                      replayTurn.externalInputFence?.isCurrent() != false,
                      computerUseActivationID == nil || session.activeRunAttemptID == computerUseRecoveryAttemptID
                else { throw CancellationError() }
                var finalReplayText = replayText
                var releasedReplayClaim: AgentSessionLinkOutboundPromptClaim?
                let requiresLaneBatch = replayTurn.monitoringDispatchContext?.isPeriodic != true
                    && originalMonitoringDispatchID?.isAutoWakeFamily == true
                if let replayClaim {
                    guard let released = linkExecutionRuntime?.agentSessionLinkHandoffAcceptedReplay(
                        for: session, claim: replayClaim, proof: replayProof, requiresLaneBatch: requiresLaneBatch
                    ), !released.mustAbortDispatch else { throw CancellationError() }
                    releasedReplayClaim = released.claim
                    finalReplayText = released.text(replayTurn.text)
                }
                let oracle = session.oracleBackgroundAwareness.reserve(session: session, providerID: ObjectIdentifier(controller))
                defer { session.oracleBackgroundAwareness.release(oracle) }
                guard replayTurn.externalInputFence?.isCurrent() != false else { throw CancellationError() }
                let receipt = try await controller.startUserTurnWithPreparedPermissions(
                    text: oracle?.decorating(finalReplayText) ?? finalReplayText,
                    attachments: replayTurn.attachments,
                    model: replayTurn.model,
                    reasoningEffort: replayTurn.reasoningEffort,
                    serviceTier: replayTurn.serviceTier, isolation: #isolation
                ) {
                    guard let claim = releasedReplayClaim, claim.requiresProviderInputProof else { return nil }
                    guard ownsReplayInput(), replayTurn.externalInputFence?.isCurrent() != false,
                          session.activeRunAttemptID == computerUseRecoveryAttemptID,
                          let retry = linkExecutionRuntime?.agentSessionLinkHandoffAcceptedReplay(
                              for: session, claim: claim, proof: replayProof, requiresLaneBatch: requiresLaneBatch
                          ), !retry.mustAbortDispatch else { throw CancellationError() }
                    let baseline = retry.text(replayTurn.text)
                    return oracle?.decorating(baseline) ?? baseline
                }
                session.oracleBackgroundAwareness.accept(oracle)
                if let auditTurnID = replayTurn.auditTurnID {
                    session.updateAutomationAudit(turnID: auditTurnID) {
                        $0.recordCodexStartAccepted(
                            effortRaw: replayTurn.reasoningEffort,
                            autoEffortApplied: replayTurn.autoEffortApplied
                        )
                    }
                    persistenceRuntime?.scheduleSave(for: session)
                }
                return receipt
            }
            dispatched = true
            linkExecutionRuntime?.acceptAgentSessionLinkDispatch(session: session, context: monitoring?.dispatchContext ?? replayDispatchContext, claim: nil)
            await applySuccessfulCodexNativeSend(
                for: session,
                runID: runID,
                attachments: replayTurn.attachments,
                attachmentReservationID: replayTurn.attachmentReservationID
            )
            presentationRuntime.requestUIRefresh(for: session, urgent: true)
            return true
        } catch {
            if acquiredAgentSessionLinkPhysicalDispatch {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchFailure(
                    for: session,
                    dispatchID: replayDispatchID
                )
            }
            _ = markCodexReconnectNeeded(for: session, source: "managed-auth-recovery-replay-failed")
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "managed-auth-recovery-replay-failed",
                errorMessage: CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage,
                notifyOnCompleted: false,
                deleteDeferredFilesWhenFailureHasNoInFlight: true
            )
            return true
        }
    }
}
