import Combine
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptHTTPProviders
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

extension OracleViewModel {
    // MARK: - Prompt

    @MainActor
    func sendPromptFromPromptViewModel() async {
        await startNewChatSession(name: "New Chat")

        storeTextAndSend(for: currentSessionID, promptViewModel.promptText)
        // Only copy stored prompts into Chat when the Chat preset is Manual.
        // For non-manual presets, do not push prompt selections over since the user
        // has no clear visibility into them in that context, and presets may manage
        // their own meta-instructions.
        let isManualChatPreset = promptViewModel.currentChatPreset().id == ChatPreset.BuiltIn.manual.id
        if isManualChatPreset {
            promptViewModel.selectedPromptIDsForChat = promptViewModel.selectedPromptIDs
            // Ensure chat meta-instructions reflect the copied selection
            promptViewModel.updateMetaInstructions()
        }

        // Defer focus change to avoid triggering during layout passes
        DispatchQueue.main.async { [weak self] in
            self?.focusInputField = true
        }
    }

    @MainActor
    func removeMessage(_ messageId: UUID, from sessionID: UUID) async {
        // If removing the last AI message, skip partial parse,
        // because the user wants to discard it entirely:
        let generation = sessionSwitchGeneration
        guard currentSessionID == sessionID, sessionSwitchInProgressID == nil,
              messageStore[sessionID]?.contains(where: { $0.id == messageId }) == true,
              OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: sessionID) == nil else { return }
        if let last = messageStore[sessionID]?.last, last.id == messageId, !last.isUser {
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: true)
            guard currentSessionID == sessionID, sessionSwitchGeneration == generation,
                  messageStore[sessionID]?.last?.id == messageId,
                  OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: sessionID) == nil else { return }
        }
        withSessionMessages(sessionID) { msgs in
            msgs.removeAll { $0.id == messageId }
        }
        if sessionIDByMessageId[messageId] == sessionID {
            sessionIDByMessageId.removeValue(forKey: messageId)
        }

        // if no more AI messages exist, reset the current query ID:
        if runStateBySession[sessionID]?.activeQueryId == messageId {
            clearSessionStreaming(sessionID)
        }
        autosaveChatHistory(for: sessionID)
    }

    /// Edits a user message and resends the conversation from that point.
    /// If the message being edited is not the last user message, forks the chat.
    @MainActor
    func editAndResendMessage(messageId: UUID, newContent: String, in sessionID: UUID) async -> Bool {
        guard !newContent.isEmpty, !Task.isCancelled, currentSession?.id == sessionID, sessionSwitchInProgressID == nil,
              !isSessionStreaming(sessionID), OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: sessionID) == nil,
              let history = messageStore[sessionID],
              let index = history.firstIndex(where: { $0.id == messageId }), history[index].isUser else { return false }

        if index > 0, index < history.count - 1 {
            // Editing in the middle forks the prefix. Never fall back to the focused session.
            guard let forkID = await forkChatSession(from: history[index - 1].id, in: sessionID) else { return false }
            return await sendMessage(newContent, sessionID: forkID) != nil
        }

        guard OracleHistoryAdmission.shared.activeTurn(for: sessionID) == nil else { return false }
        return await sendMessage(newContent, sessionID: sessionID, replacingUserMessageID: messageId) != nil
    }

    func validatedOverrideAIMessage(
        _ overrideAIMessage: AIMessage,
        newUserMessage: String,
        selectionOverride: StoredSelection?,
        overrideMode: PromptViewModel.PlanActMode?
    ) -> AIMessage? {
        guard selectionOverride != nil else {
            print("Warning: Ignoring overrideAIMessage without selectionOverride to keep prompt scope aligned with UI metadata.")
            return nil
        }
        guard overrideMode != nil else {
            print("Warning: Ignoring overrideAIMessage without overrideMode.")
            return nil
        }
        let packagedUserMessage = """
        <user_instructions>
        \(newUserMessage)
        </user_instructions>
        """
        guard let lastUserMessage = overrideAIMessage.conversationMessages.last(where: { $0.role == .user })?.content,
              lastUserMessage == newUserMessage || lastUserMessage == packagedUserMessage
        else {
            print("Warning: Ignoring overrideAIMessage because its final user message does not match the current send input.")
            return nil
        }
        return overrideAIMessage
    }

    // MARK: - Main Send/Receive Flow

    func workspaceForOracleAdmission(_ workspaceID: UUID?) -> WorkspaceModel? {
        if let workspaceID { return workspaceManager.workspace(withID: workspaceID) }
        return workspaceManager.activeWorkspace
    }

    func beginPhysicalOracleTurn(sessionID: UUID, workspaceID: UUID?) throws -> OracleHistoryAdmission.Turn {
        guard OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: sessionID) == nil else {
            throw ChatToolError.invalidParams("Oracle work is busy. Collect its result before continuing.")
        }
        return try OracleHistoryAdmission.shared.beginTurn(
            sessionID: sessionID, workspaceID: workspaceID, workspace: workspaceForOracleAdmission(workspaceID), origin: .physical(ObjectIdentifier(self))
        )
    }

    func finishPhysicalOracleTurn(_ turn: OracleHistoryAdmission.Turn) async {
        if let workspaceID = turn.workspaceID {
            await drainTrackedAutosaves(for: workspaceID, sessionID: turn.sessionID)
        }
        if activeQueryId(for: turn.sessionID) == turn.queryID {
            clearSessionStreaming(turn.sessionID)
            clearMCPSessionUIState(for: turn.sessionID)
        }
        OracleHistoryAdmission.shared.finishTurn(turn)
    }

    func ownsPhysicalOracleTurn(queryID: UUID, sessionID: UUID) -> Bool {
        guard let turn = OracleHistoryAdmission.shared.activeTurn(for: sessionID) else { return false }
        return turn.queryID == queryID && turn.origin == .physical(ObjectIdentifier(self))
    }

    @MainActor
    @discardableResult
    func sendMessage(
        _ newUserMessage: String,
        sessionID: UUID? = nil,
        overrideModel: AIModel? = nil,
        overrideChatPresetID: UUID? = nil,
        oraclePromptConfiguration: OraclePromptConfiguration? = nil,
        overrideMode: PromptViewModel.PlanActMode? = nil,
        gitInclusionOverride: GitInclusion? = nil,
        gitBaseOverride: String? = nil,
        selectionOverride: StoredSelection? = nil,
        lookupContextOverride: WorkspaceLookupContext? = nil,
        reviewGitContextOverride: FrozenPromptGitReviewContext? = nil,
        overrideAIMessage: AIMessage? = nil,
        oracleAttachments: [OracleAttachment] = [],
        completionPolicy: OracleResponseCompletionPolicy = .interactive,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil,
        onQueryCreated: ((UUID) -> Void)? = nil,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil,
        backgroundJob: OracleBackgroundInvocationRegistry.Job? = nil,
        backgroundLaneIndex: Int = 0,
        reservedTurn: OracleHistoryAdmission.Turn? = nil,
        replacingUserMessageID: UUID? = nil
    ) async -> UUID? {
        guard !newUserMessage.isEmpty, contextBuilderScope?.isLive != false else { return nil }
        _ = true

        let targetSessionID: UUID
        if let sessionID {
            targetSessionID = sessionID
        } else if let currentSessionID {
            targetSessionID = currentSessionID
        } else {
            await startNewChatSession()
            guard let currentSessionID else { return nil }
            targetSessionID = currentSessionID
        }

        if backgroundJob == nil, OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: targetSessionID) != nil { return nil }
        let admission = OracleHistoryAdmission.shared
        if let incumbent = admission.activeTurn(for: targetSessionID), incumbent.queryID != reservedTurn?.queryID {
            guard incumbent.origin == .physical(ObjectIdentifier(self)), physicalOracleWork[incumbent.queryID] != nil else { return nil }
            if finalizingAIResponses.contains(incumbent.queryID) || activeQueryId(for: targetSessionID) != incumbent.queryID {
                try? await waitForOracleTurnFinalization(incumbent.queryID)
            } else {
                await cancelAIResponse(in: targetSessionID, skipPartialParseAndSave: false, contextBuilderSuccessor: contextBuilderScope)
            }
        }

        guard contextBuilderScope?.isLive != false else { return nil }
        ensureSessionStorage(targetSessionID)

        // Create the user message
        // Only suspend when images are attached so the text-only path keeps
        // creating the user message synchronously on the main actor.
        let preparationID = oracleAttachments.isEmpty ? nil : UUID()
        runStateBySession[targetSessionID]?.pendingAttachmentPreparationID = preparationID
        defer {
            if let preparationID,
               runStateBySession[targetSessionID]?.pendingAttachmentPreparationID == preparationID
            {
                runStateBySession[targetSessionID]?.pendingAttachmentPreparationID = nil
            }
        }
        let fileAttachments: [AIChatFileAttachment]
        do {
            if oracleAttachments.isEmpty {
                fileAttachments = []
            } else {
                #if DEBUG
                    if let override = oracleImageThumbnailsForTesting {
                        fileAttachments = try await override(oracleAttachments)
                    } else {
                        fileAttachments = try await AIChatFileAttachment.thumbnails(from: oracleAttachments)
                    }
                #else
                    fileAttachments = try await AIChatFileAttachment.thumbnails(from: oracleAttachments)
                #endif
            }
        } catch {
            return nil
        }
        guard !Task.isCancelled, contextBuilderScope?.isLive != false,
              preparationID == nil || runStateBySession[targetSessionID]?.pendingAttachmentPreparationID == preparationID
        else { return nil }
        if preparationID != nil {
            runStateBySession[targetSessionID]?.pendingAttachmentPreparationID = nil
        }
        let turn: OracleHistoryAdmission.Turn
        if let reservedTurn {
            guard ownsPhysicalOracleTurn(queryID: reservedTurn.queryID, sessionID: targetSessionID) else { return nil }
            do { try admission.requirePublication(reservedTurn) } catch { return nil }
            turn = reservedTurn
        } else {
            let workspaceID = sessions.first(where: { $0.id == targetSessionID })?.workspaceID
            guard let admittedTurn = try? beginPhysicalOracleTurn(sessionID: targetSessionID, workspaceID: workspaceID) else { return nil }
            turn = admittedTurn
        }
        var publishedQuery = false
        defer {
            if !publishedQuery, reservedTurn == nil { admission.finishTurn(turn) }
        }
        // Do not truncate an edit until this turn is admitted. Replacing the first
        // user message restarts the conversation, while the last replaces one row.
        var replaceFrom: Int?
        if let replacingUserMessageID {
            guard contextBuilderScope == nil, currentSessionID == targetSessionID, sessionSwitchInProgressID == nil,
                  let history = messageStore[targetSessionID],
                  let index = history.firstIndex(where: { $0.id == replacingUserMessageID }),
                  history[index].isUser, index == 0 || index == history.count - 1 else { return nil }
            replaceFrom = index
        }
        if overrideModel == nil {
            clearMCPSessionUIState(for: targetSessionID)
        }
        let userId = UUID()
        let userMessage = AIChatMessage(
            id: userId,
            content: newUserMessage,
            isUser: true,
            sequenceIndex: nextSequenceIndex(for: targetSessionID),
            fileAttachments: fileAttachments
        )
        withSessionMessages(targetSessionID) { msgs in
            if let replaceFrom {
                for old in msgs[replaceFrom...] where sessionIDByMessageId[old.id] == targetSessionID {
                    sessionIDByMessageId.removeValue(forKey: old.id)
                }
                msgs.removeSubrange(replaceFrom...)
            }
            msgs.append(userMessage)
        }
        registerMessage(userId, sessionID: targetSessionID)

        let conversation = buildConversationEntries(for: targetSessionID)

        // Gather currently selected file paths
        let selectedPaths = selectionOverride?.selectedPaths ?? promptViewModel.fileManager.selectedFiles.map(\.fullPath)

        let presetModel = promptViewModel.modelFromCurrentChatPreset()
        let model = overrideModel ?? presetModel ?? promptViewModel.preferredAIModel

        // Check if the selected model is actually available (provider configured)
        #if DEBUG
            if let contextBuilderScope { contextBuilderBeforeAvailabilityForTesting?(contextBuilderScope, model) }
        #endif
        // A revoked lane adds no error turn: it falls through to the bind below, which refuses and
        // rolls back the user turn.
        if !promptViewModel.isModelAvailable(model), contextBuilderScope?.isLive != false {
            // Show error in chat instead of silently falling back
            let errorMessage = AIChatMessage(
                id: turn.queryID,
                content: "Error: The model '\(model.displayName)' is not available. Please check that the \(model.providerType.displayName) API key is configured in Settings.",
                isUser: false,
                isFinalized: true
            )
            withSessionMessages(targetSessionID) { msgs in
                msgs.append(errorMessage)
            }
            registerMessage(errorMessage.id, sessionID: targetSessionID)
            clearMCPSessionUIState(for: targetSessionID) // This send ends here; drop the label set for it.
            autosaveChatHistory(for: targetSessionID)
            await finishPhysicalOracleTurn(turn)
            await finalisationHub.fulfil(
                errorMessage.id,
                outcome: .failed(message: errorMessage.content)
            )
            return errorMessage.id
        }

        // Derive a string representation for storage / UI
        let modelDisplayName = model.displayName

        // Normal UI sends should remember the chat controls immediately.  Final
        // autosave can happen after the user switches compose tabs; by then
        // promptViewModel may already reflect the destination tab.
        if overrideModel == nil, selectionOverride == nil {
            refreshSessionChatControlsFromLivePromptState(for: targetSessionID)
        }

        // Create a placeholder AI response
        let aiResponseId = turn.queryID
        guard contextBuilderScope?.bind(queryID: aiResponseId) != false else {
            // Refused before any query exists: undo this call's own user turn (no suspension since the
            // append), so the lane chat never keeps an unanswered turn that a continuation would replay.
            withSessionMessages(targetSessionID) { msgs in msgs.removeAll { $0.id == userId } }
            purgeMessageCaches(for: userId)
            return nil
        }
        contextBuilderScopes[aiResponseId] = contextBuilderScope
        let aiPlaceholder = AIChatMessage(
            id: aiResponseId,
            content: "",
            isUser: false,
            sequenceIndex: nextSequenceIndex(for: targetSessionID),
            allowedFilePaths: selectedPaths,
            modelName: modelDisplayName
        )
        withSessionMessages(targetSessionID) { msgs in
            msgs.append(aiPlaceholder)
        }
        registerMessage(aiResponseId, sessionID: targetSessionID)
        completionPolicies[aiResponseId] = contextBuilderScope == nil ? completionPolicy : .providerCompleted
        if oraclePromptConfiguration != nil {
            oracleControlledResponseIDs.insert(aiResponseId)
        }
        setSessionStreaming(targetSessionID, queryId: aiResponseId, streamId: nil)
        publishedQuery = true
        onQueryCreated?(aiResponseId)
        let backgroundQuery = backgroundJob.map { _ in backgroundOracleQueryIdentity(sessionID: targetSessionID, queryID: aiResponseId) }

        if currentSessionID == targetSessionID {
            updateLatestTokenCounts()
        }

        let producerTask = Task {
            var providerCleanupHandle: ProviderConversationCleanupHandle?
            do {
                let canPublish: @MainActor @Sendable () -> Bool = {
                    self.ownsPhysicalOracleTurn(queryID: aiResponseId, sessionID: targetSessionID) &&
                        self.activeQueryId(for: targetSessionID) == aiResponseId &&
                        self.canCommitContextBuilderLane(contextBuilderScope, backgroundQuery: backgroundQuery)
                }
                let shouldContinueStreaming = {
                    !Task.isCancelled && canPublish() && backgroundJob?.isCancellationRequested != true
                }
                guard shouldContinueStreaming() else {
                    throw CancellationError()
                }

                var aiMessage: AIMessage
                if let overrideAIMessage = overrideAIMessage.flatMap({
                    self.validatedOverrideAIMessage(
                        $0,
                        newUserMessage: newUserMessage,
                        selectionOverride: selectionOverride,
                        overrideMode: overrideMode
                    )
                }) {
                    aiMessage = overrideAIMessage
                } else {
                    let chatPreset: ChatPreset = if let oraclePromptConfiguration {
                        oraclePromptConfiguration.chatPreset
                    } else if let presetID = overrideChatPresetID,
                              let overridePreset = ChatPresetManager.shared.preset(with: presetID)
                    {
                        overridePreset
                    } else {
                        promptViewModel.currentChatPreset()
                    }
                    let overrideContext = oraclePromptConfiguration?.promptContext
                        ?? promptViewModel.resolvedPromptContext(from: chatPreset)

                    aiMessage = try await promptViewModel.packagePrompt(
                        conversation: conversation,
                        overrideModel: model,
                        overridePromptConfig: overrideContext,
                        overrideChatPreset: chatPreset,
                        oraclePromptConfiguration: oraclePromptConfiguration,
                        overrideMode: overrideMode,
                        gitInclusionOverride: gitInclusionOverride,
                        gitBaseOverride: gitBaseOverride,
                        selectionOverride: selectionOverride,
                        lookupContextOverride: lookupContextOverride,
                        reviewGitContextOverride: reviewGitContextOverride
                    )
                }
                if !oracleAttachments.isEmpty {
                    aiMessage.attachments = oracleAttachments
                }
                guard shouldContinueStreaming() else {
                    throw CancellationError()
                }
                #if DEBUG
                    OracleReviewPackagingDiagnostics.recordSubmission(aiMessage)
                    let (streamID, stream) = if let transportOverride =
                        oraclePostPackagingTransportOverrideForTesting
                    {
                        try await transportOverride(aiMessage, model)
                    } else {
                        try await aiQueriesService.sendPrompt(aiMessage, model: model)
                    }
                #else
                    let (streamID, stream) = try await aiQueriesService.sendPrompt(
                        aiMessage,
                        model: model
                    )
                #endif

                self.physicalOracleWork[aiResponseId]?.streamID = streamID
                guard shouldContinueStreaming(), contextBuilderScope?.bindStream(streamID) != false else {
                    await aiQueriesService.cancelStream(id: streamID)
                    await aiQueriesService.waitForProducer(id: streamID)
                    throw CancellationError()
                }

                if canPublish() {
                    self.streamIDsByQueryId[aiResponseId] = streamID
                    self.setSessionStreaming(targetSessionID, queryId: aiResponseId, streamId: streamID)
                }

                let streamSession = OracleStreamCoalescerSession { snapshot, stream in
                    guard canPublish() else { return }
                    self.ephemeralState.setReasoningContent(snapshot.reasoning, for: aiResponseId)
                    self.withSessionMessages(targetSessionID) { msgs in
                        if let idx = stream.coalescer.resolveMessageIndex(in: msgs, id: aiResponseId) {
                            msgs[idx].updateContent(snapshot.content)
                            msgs[idx].updateReasoningContent(snapshot.reasoning)
                        }
                    }
                    onProgress?(snapshot.content, snapshot.reasoning.isEmpty ? nil : snapshot.reasoning)
                }
                self.physicalOracleWork[aiResponseId]?.bufferedOutput = streamSession
                // A throwing stream never reaches the normal end-of-stream flush. Publish
                // accepted deltas before error handling reads the transcript, while still owned.
                defer { streamSession.flushNow() }

                var latestTokenInfo = ChatTokenInfo()
                var incompleteProviderReason: String?
                var streamEndDiagnostics: ProviderStreamEndDiagnostics?
                var didFinalize = false

                for try await output in stream {
                    guard shouldContinueStreaming() else { throw CancellationError() }
                    if let diagnostics = output.streamEndDiagnostics {
                        // Count-only end-of-stream facts: not activity, content, or an outcome.
                        streamEndDiagnostics = diagnostics
                        continue
                    }
                    let activityKind = Self.lifecycleActivityKind(for: output)
                    if output.isTransportActivity {
                        if canPublish() {
                            if activityKind == nil
                                || self.recordObservedStreamActivity(for: aiResponseId, at: self.streamWatchdogNow)
                            {
                                #if DEBUG
                                    self.streamOutputObservedForTesting?(aiResponseId, output)
                                #endif
                            }
                        }
                        continue
                    }

                    let delta = output.text
                    let reasoningDelta = output.reasoning
                    let tokenInfo = output.tokens
                    if tokenInfo.promptTokens != nil || tokenInfo.completionTokens != nil || tokenInfo.cost != nil {
                        latestTokenInfo = tokenInfo
                    }
                    let isStreamFinalized = output.isFinal
                    if case let .incomplete(reason) = output.terminalOutcome {
                        incompleteProviderReason = reason
                    }
                    if let cleanupHandle = output.cleanupHandle {
                        providerCleanupHandle = cleanupHandle
                    }

                    if canPublish() {
                        let sawText = !delta.isEmpty
                        let now = self.streamWatchdogNow
                        let activityAdmitted = activityKind == nil
                            || self.recordObservedStreamActivity(for: aiResponseId, at: now)
                        if activityAdmitted {
                            if sawText {
                                self.hasSeenNonReasoningText.insert(aiResponseId)
                                self.lastTextStreamActivityAt[aiResponseId] = now
                            }
                            streamSession.coalescer.append(delta: delta, reasoningDelta: reasoningDelta)
                            // Supervised lanes revoke publication synchronously at their deadline.
                            // Their last admitted output must already be in the saved transcript.
                            streamSession.flushOrSchedule(
                                isActiveSession: self.currentSessionID == targetSessionID,
                                sawText: sawText,
                                forceImmediate: isStreamFinalized || contextBuilderScope != nil
                            )
                            #if DEBUG
                                self.streamOutputObservedForTesting?(aiResponseId, output)
                            #endif
                        }
                    }

                    if isStreamFinalized {
                        didFinalize = true
                        break
                    }
                }

                streamSession.flushNow()
                let finalOutcome: OracleMessageFinalizationOutcome
                if didFinalize {
                    if canPublish() {
                        self.withSessionMessages(targetSessionID) { msgs in
                            if let idx = streamSession.coalescer.resolveMessageIndex(in: msgs, id: aiResponseId) {
                                msgs[idx].updateTokenInfo(latestTokenInfo)
                            }
                        }
                        if self.currentSessionID == targetSessionID {
                            self.updateLatestTokenCounts()
                        }
                        self.providerStopSeen.insert(aiResponseId)
                        self.emitMessageLifecycleActivity(.providerStopObserved, for: aiResponseId)
                        self.cancelStreamInactivityWatchdog(for: aiResponseId)
                    }
                    finalOutcome = .providerCompleted
                } else {
                    guard canPublish() else {
                        self.scheduleUnownedProviderCleanup(providerCleanupHandle, model: model)
                        return
                    }
                    self.cancelStreamInactivityWatchdog(for: aiResponseId)
                    self.withSessionMessages(targetSessionID) { msgs in
                        if let idx = streamSession.coalescer.resolveMessageIndex(in: msgs, id: aiResponseId) {
                            msgs[idx].updateTokenInfo(latestTokenInfo)
                        }
                    }
                    if self.currentSessionID == targetSessionID {
                        self.updateLatestTokenCounts()
                    }
                    finalOutcome = if let incompleteProviderReason {
                        .providerTerminatedIncomplete(reason: incompleteProviderReason)
                    } else {
                        .streamEndedWithoutProviderCompletion(diagnostics: streamEndDiagnostics)
                    }
                }

                let finalPartialBuffer = streamSession.coalescer.partialBuffer
                let cleanupHandle = providerCleanupHandle
                if contextBuilderScope != nil { providerCleanupHandle = nil }
                let finalizer = Task {
                    await self.finalizeAIResponse(
                        aiResponseId: aiResponseId,
                        sessionID: targetSessionID,
                        partialBuffer: finalPartialBuffer,
                        outcome: finalOutcome,
                        contextBuilderScope: contextBuilderScope,
                        backgroundQuery: backgroundQuery
                    )
                    if contextBuilderScope == nil {
                        await self.cleanupOracleProviderConversation(cleanupHandle, model: model)
                    }
                }
                contextBuilderScope?.retain(finalizer)
                backgroundJob?.retainQueryWork(laneIndex: backgroundLaneIndex, task: finalizer)
                if contextBuilderScope != nil {
                    self.scheduleUnownedProviderCleanup(cleanupHandle, model: model, after: finalizer)
                }
            } catch {
                #if DEBUG
                    OracleReviewPackagingDiagnostics.recordFailure(error)
                #endif
                let cleanupHandle = providerCleanupHandle
                if contextBuilderScope != nil { providerCleanupHandle = nil }
                let errorWork = Task {
                    await handleSendMessageError(error, aiResponseId: aiResponseId, sessionID: targetSessionID, contextBuilderScope: contextBuilderScope, backgroundQuery: backgroundQuery)
                    if contextBuilderScope == nil {
                        await self.cleanupOracleProviderConversation(cleanupHandle, model: model)
                    }
                }
                contextBuilderScope?.retain(errorWork)
                backgroundJob?.retainQueryWork(laneIndex: backgroundLaneIndex, task: errorWork)
                if contextBuilderScope != nil {
                    self.scheduleUnownedProviderCleanup(cleanupHandle, model: model, after: errorWork)
                }
            }
        }
        physicalOracleWork[aiResponseId] = PhysicalOracleWork(producer: producerTask, streamID: nil)
        contextBuilderScope?.retain(producerTask)
        backgroundJob?.retainQueryWork(laneIndex: backgroundLaneIndex, task: producerTask, cancelOnStop: true)
        return aiResponseId
    }

    func canCommitContextBuilderLane(_ scope: ContextBuilderOracleLaneScope?, backgroundQuery: OracleBackgroundInvocationRegistry.QueryIdentity? = nil) -> Bool {
        if let backgroundQuery {
            guard runStateBySession[backgroundQuery.sessionID]?.activeQueryId == nil || runStateBySession[backgroundQuery.sessionID]?.activeQueryId == backgroundQuery.queryID,
                  messageStore[backgroundQuery.sessionID]?.contains(where: { $0.id == backgroundQuery.queryID && !$0.isUser }) == true
            else { return false }
        }
        guard let scope else { return true }
        guard scope.isLive else { return false }
        guard let queryID = scope.queryID else { return true }
        let active = runStateBySession[scope.sessionID]?.activeQueryId
        if active == queryID { return true }
        // The finalizer clears streaming before publishing its hub result. That gap is still
        // owned, but a replacement query is never ours to mutate or clear.
        return active == nil && messageStore[scope.sessionID]?.first(where: { $0.id == queryID })?.isFinalized == true
    }

    /// Called only after the lane has latched/revoked. Capture identity before awaits and release
    /// both stream and strict-waiter dependencies before the lane joins any owned task.
    func releaseContextBuilderLane(_ scope: ContextBuilderOracleLaneScope) async {
        guard let queryID = scope.queryID else { return } // Terminal unavailable-model/setup failure.
        let streamID = scope.streamID
        cancelFinalizationWatchdog(for: queryID)
        clearStreamActivityTracking(for: queryID)
        streamIDsByQueryId.removeValue(forKey: queryID)
        contextBuilderScopes.removeValue(forKey: queryID)
        if runStateBySession[scope.sessionID]?.activeQueryId == queryID {
            var droppedEmptyPlaceholder = false
            withSessionMessages(scope.sessionID) { messages in
                guard let index = messages.firstIndex(where: { $0.id == queryID }) else { return }
                if messages[index].content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Like an ordinary cancel: keep the dispatched user turn, not an empty assistant turn.
                    messages.remove(at: index)
                    droppedEmptyPlaceholder = true
                } else {
                    messages[index].setIsFinalized(true)
                }
            }
            clearSessionStreaming(scope.sessionID)
            clearMCPSessionUIState(for: scope.sessionID)
            // Save the admitted transcript now; the waiter's unpin can unload this chat unsaved.
            autosaveChatHistory(for: scope.sessionID)
            // Purge after saving, as an ordinary cancel does: the save still needs this query's
            // session mapping to keep the lane's frozen Oracle settings.
            if droppedEmptyPlaceholder { purgeMessageCaches(for: queryID) }
        }
        if let streamID { await aiQueriesService.cancelStream(id: streamID) }
        // fulfil is first-wins: cleanup must never replace an authoritative outcome already stored.
        await concludeFinalisation(queryID, sessionID: scope.sessionID, outcome: .cancelled)
        #if DEBUG
            contextBuilderLaneReleasedForTesting?(scope)
        #endif
    }

    /// Remote disposal is best-effort and is not cancelled or joined by the local lane scope.
    /// Transfer the producer's handle before scheduling so its catch path cannot delete twice.
    func scheduleUnownedProviderCleanup(
        _ handle: ProviderConversationCleanupHandle?,
        model: AIModel,
        after localWork: Task<Void, Never>? = nil
    ) {
        guard let handle else { return }
        let cleanup = Task {
            await localWork?.value
            await self.cleanupOracleProviderConversation(handle, model: model)
        }
        #if DEBUG
            providerCleanupTaskScheduledForTesting?(cleanup)
        #endif
    }

    func cleanupOracleProviderConversation(
        _ handle: ProviderConversationCleanupHandle?,
        model: AIModel
    ) async {
        guard let handle else { return }
        #if DEBUG
            if let providerConversationCleanupForTesting {
                await providerConversationCleanupForTesting(handle)
                return
            }
        #endif
        let outcome = await aiQueriesService.cleanupProviderConversation(handle: handle, model: model, action: .delete)
        #if DEBUG
            print("[OracleViewModel] provider conversation cleanup action=delete provider=\(handle.provider) status=\(outcome.status) message=\(outcome.message ?? "")")
        #endif
    }

    // MARK: - Finalise an AI response

    func finalizeAIResponse(
        aiResponseId: UUID,
        sessionID: UUID,
        partialBuffer: String,
        outcome: OracleMessageFinalizationOutcome,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil,
        backgroundQuery: OracleBackgroundInvocationRegistry.QueryIdentity? = nil
    ) async {
        let canPublish: @MainActor @Sendable () -> Bool = {
            self.ownsPhysicalOracleTurn(queryID: aiResponseId, sessionID: sessionID) &&
                self.activeQueryId(for: sessionID) == aiResponseId &&
                self.canCommitContextBuilderLane(contextBuilderScope, backgroundQuery: backgroundQuery)
        }
        guard canPublish() else { return }
        // Single-flight finalisation: provider stop, watchdogs, and cancellation can
        // all race to finalize the same message.
        if finalizingAIResponses.contains(aiResponseId) {
            return
        }
        if messageStore[sessionID]?.first(where: { $0.id == aiResponseId })?.isFinalized == true {
            return
        }
        // A watchdog can begin finalization before the producer exits.
        physicalOracleWork[aiResponseId]?.bufferedOutput?.flushNow()
        finalizingAIResponses.insert(aiResponseId)
        emitMessageLifecycleActivity(.finalizationStarted, for: aiResponseId)
        defer { finalizingAIResponses.remove(aiResponseId) }

        // Cancel any watchdog to prevent duplicate finalization
        await MainActor.run {
            guard canPublish() else { return }
            self.cancelFinalizationWatchdog(for: aiResponseId)
            self.clearStreamActivityTracking(for: aiResponseId)
            self.streamIDsByQueryId.removeValue(forKey: aiResponseId)
        }

        // 1️⃣ Snapshot the final assistant text (MainActor)
        var finalContent = await MainActor.run { () -> String in
            messageStore[sessionID]?.first(where: { $0.id == aiResponseId })?
                .content ?? partialBuffer
        }
        if case let .providerTerminatedIncomplete(reason) = outcome {
            let error = OracleContextBuilderCompletionError.providerTerminatedIncomplete(reason: reason)
            let incompleteContent = finalContent + "\n\n--\nError:\n\(error.localizedDescription)"
            finalContent = incompleteContent
            await MainActor.run {
                guard canPublish() else { return }
                self.withSessionMessages(sessionID) { msgs in
                    if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                        msgs[idx].updateContent(incompleteContent)
                    }
                }
            }
        }

        #if DEBUG
            if let contextBuilderScope { await contextBuilderBeforeFinalizationForTesting?(contextBuilderScope) }
        #endif
        // 2️⃣ Process final display content before toggling the finished flags that external tools poll for.
        await processAIResponse(finalContent, forQueryId: aiResponseId, sessionID: sessionID, contextBuilderScope: contextBuilderScope, backgroundQuery: backgroundQuery)
        guard canPublish() else { return }

        // 3️⃣ Now – and only now – mark the message / chat turn as complete.
        await MainActor.run {
            guard canPublish() else { return }
            self.withSessionMessages(sessionID) { msgs in
                if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                    msgs[idx].setIsFinalized(true)
                }
            }
            // Trigger notification when AI response is complete
            let session = sessions.first(where: { $0.id == sessionID })
            NotificationService.shared.notifyChatComplete(
                chatName: session?.name,
                groupID: sessionID,
                agentLink: session.flatMap(ChatNotificationAgentLink.init(chatSession:)),
                fallbackToDockBounce: true
            )
        }

        guard canPublish() else { return }
        // 4️⃣ Persist the fully‑processed session state
        // When finalizing after a delegate‑edit retry, force autosave so XML results persist
        // even if the assistant message text hasn't changed (avoids "no meaningful changes" skip).
        let finalizedResponse = messageStore[sessionID]?.first { $0.id == aiResponseId }
        let storedResponse = sessions.first { $0.id == sessionID }?.messages.first { $0.id == aiResponseId }
        let usageChanged = finalizedResponse?.promptTokens != storedResponse?.promptTokens
            || finalizedResponse?.completionTokens != storedResponse?.completionTokens
            || finalizedResponse?.cost != storedResponse?.cost
        let shouldForceAutosave = activeRetryTask != nil || usageChanged
        autosaveChatHistory(for: sessionID, force: shouldForceAutosave)

        // 5️⃣ Notify observers and any waiters that this message is finalised
        emitMessageLifecycleActivity(.finalizationCompleted, for: aiResponseId)
        await concludeFinalisation(aiResponseId, sessionID: sessionID, outcome: outcome)
    }

    func concludeFinalisation(
        _ id: UUID, sessionID: UUID,
        outcome: OracleMessageFinalizationOutcome
    ) async {
        completionPolicies.removeValue(forKey: id)
        oracleControlledResponseIDs.remove(id)
        if let turn = OracleHistoryAdmission.shared.activeTurn(for: sessionID),
           turn.queryID == id, turn.origin == .physical(ObjectIdentifier(self))
        {
            await physicalOracleWork[id]?.producer.value
            if let streamID = physicalOracleWork[id]?.streamID { await aiQueriesService.waitForProducer(id: streamID) }
            await finishPhysicalOracleTurn(turn)
            physicalOracleWork.removeValue(forKey: id)
        }
        await finalisationHub.fulfil(id, outcome: outcome)
    }

    // MARK: - Error Handling

    @MainActor
    func handleSendMessageError(
        _ error: Error, aiResponseId: UUID, sessionID: UUID,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil,
        backgroundQuery: OracleBackgroundInvocationRegistry.QueryIdentity? = nil
    ) async {
        guard ownsPhysicalOracleTurn(queryID: aiResponseId, sessionID: sessionID), activeQueryId(for: sessionID) == aiResponseId,
              canCommitContextBuilderLane(contextBuilderScope, backgroundQuery: backgroundQuery) else { return }
        // Clear MCP model info on error
        clearMCPSessionUIState(for: sessionID)

        // Cancel any watchdog for this response and clear activity/stream tracking
        cancelFinalizationWatchdog(for: aiResponseId)
        clearStreamActivityTracking(for: aiResponseId)
        streamIDsByQueryId.removeValue(forKey: aiResponseId)

        if error is CancellationError {
            emitMessageLifecycleActivity(.streamCancelled, for: aiResponseId)
            print("AI response was cancelled.")
            guard let index = messageStore[sessionID]?.firstIndex(where: { $0.id == aiResponseId }) else {
                clearSessionStreaming(sessionID)
                await concludeFinalisation(aiResponseId, sessionID: sessionID, outcome: .cancelled)
                return
            }

            if messageStore[sessionID]?[index].isFinalized == true {
                clearSessionStreaming(sessionID)
                await concludeFinalisation(aiResponseId, sessionID: sessionID, outcome: .cancelled)
                return
            }

            let finalContent = messageStore[sessionID]?[index].content ?? ""
            if finalContent.isEmpty {
                withSessionMessages(sessionID) { msgs in
                    if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                        msgs.remove(at: idx)
                    }
                }
                autosaveChatHistory(for: sessionID)
                purgeMessageCaches(for: aiResponseId)
                clearSessionStreaming(sessionID)
                await concludeFinalisation(aiResponseId, sessionID: sessionID, outcome: .cancelled)
                return
            }

            let finalizer = Task {
                await self.finalizeAIResponse(
                    aiResponseId: aiResponseId,
                    sessionID: sessionID,
                    partialBuffer: finalContent,
                    outcome: .cancelled,
                    contextBuilderScope: contextBuilderScope,
                    backgroundQuery: backgroundQuery
                )
            }
            contextBuilderScope?.retain(finalizer)
            if backgroundQuery != nil { await finalizer.value }
            return
        }

        emitMessageLifecycleActivity(.streamFailed, for: aiResponseId)

        // Pass token count to error message handler for non-cancellation errors
        let tokenCount = promptViewModel.totalTokenCount
        let errorMessage = userFriendlyErrorMessage(for: error, tokenCount: tokenCount)
        if messageStore[sessionID]?.contains(where: { $0.id == aiResponseId }) == true {
            let appendedErrorBlock = "\n\n--\nError:\n\(errorMessage)"
            withSessionMessages(sessionID) { msgs in
                if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                    msgs[idx].appendContent(appendedErrorBlock)
                    msgs[idx].setIsFinalized(true)
                }
            }
            autosaveChatHistory(for: sessionID)
        } else {
            let errorMessageModel = AIChatMessage(
                content: errorMessage,
                isUser: false,
                isFinalized: true
            )
            withSessionMessages(sessionID) { msgs in
                msgs.append(errorMessageModel)
            }
            registerMessage(errorMessageModel.id, sessionID: sessionID)
            autosaveChatHistory(for: sessionID)
        }

        clearSessionStreaming(sessionID)
        await concludeFinalisation(
            aiResponseId,
            sessionID: sessionID,
            outcome: .failed(message: errorMessage)
        )
    }

    // MARK: - Conversation Entries Helper

    /// Builds conversation entries from raw user and assistant text.
    @MainActor
    func buildConversationEntries(for sessionID: UUID) -> [ConversationEntry] {
        guard let sessionMessages = messageStore[sessionID] else { return [] }
        return sessionMessages.map { msg in
            let role: ConversationEntry.Role = msg.isUser ? .user : .assistant
            return ConversationEntry(role: role, content: msg.content)
        }
    }

    func userFriendlyErrorMessage(for error: Error, tokenCount: Int = 0) -> String {
        if let unavailable = error as? PromptSelectedFileContentUnavailableError,
           let description = unavailable.errorDescription
        {
            return description
        }
        guard let err = error as NSError?, err.domain == NSURLErrorDomain else {
            // Check if this is an OpenAI request too large error
            if let openAIError = error as? CustomOpenAIProviderError {
                switch openAIError {
                case .requestTooLarge:
                    var message = "Request too large. The model has strict token limits and the provided request exceeds them."
                    if tokenCount > 0 {
                        message += "\n\nCurrent request size: ~\(tokenCount.formatted()) tokens"
                        message += "\nTip: Try deselecting some files to reduce the context size."
                    }
                    return message
                default:
                    // Check if it's the vague "no additional details" error
                    let errorString = error.asFriendlyString()
                    if errorString.contains("no additional details") {
                        var message = "OpenAI error: Request failed. This often occurs when the request is too large or there are insufficient credits on your account."
                        if tokenCount > 0 {
                            message += "\n\nCurrent request size: ~\(tokenCount.formatted()) tokens"
                            message += "\nTip: Try deselecting some files to reduce the context size."
                        }
                        return message
                    }
                    return errorString
                }
            }

            // Also check for the generic error string case
            let errorString = error.asFriendlyString()
            if errorString.contains("no additional details") {
                var message = "Request failed. This often occurs when the request is too large or there are insufficient credits on your account."
                if tokenCount > 0 {
                    message += "\n\nCurrent request size: ~\(tokenCount.formatted()) tokens"
                    message += "\nTip: Try deselecting some files to reduce the context size."
                }
                return message
            }

            return errorString
        }
        switch err.code {
        case NSURLErrorTimedOut:
            return "The request timed out. Please check your internet connection and try again."
        case NSURLErrorCannotConnectToHost:
            return "Unable to connect to the server. Please try again later."
        case NSURLErrorNetworkConnectionLost:
            return "The network connection was lost. Please check your internet connection and try again."
        case NSURLErrorNotConnectedToInternet:
            return "No internet connection. Please check your network settings and try again."
        case NSURLErrorSecureConnectionFailed:
            return "Secure connection failed."
        default:
            return "\(error.asFriendlyString())"
        }
    }

    // MARK: - Resend, Clear

    @MainActor
    func resendLastMessage() {
        guard let sessionID = currentSessionID, !isSessionStreaming(sessionID),
              OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: sessionID) == nil else { return }
        guard let lastUserMessageIndex = messages.lastIndex(where: { $0.isUser }) else { return }

        let lastUserContent = messages[lastUserMessageIndex].content
        let removedIds = messages[lastUserMessageIndex ..< messages.endIndex].map(\.id)
        withSessionMessages(sessionID) { msgs in
            msgs.removeSubrange(lastUserMessageIndex ..< msgs.endIndex)
        }
        for id in removedIds {
            sessionIDByMessageId.removeValue(forKey: id)
        }
        Task { [weak self] in
            await self?.sendMessage(lastUserContent)
        }
    }

    @MainActor
    func clearChat() async {
        if let id = currentSessionID, OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: id) != nil { return }
        if messages.isEmpty { return }
        if let session = currentSession, session.oracleGroupID != nil {
            await deleteSession(session)
            return
        }
        if let sessionID = currentSessionID {
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: true)
        }
        if let session = currentSession {
            await deleteSession(session)
            return
        }
        // Clear messages while preserving ephemeral state
        dropMessagesSafely()
        setCurrentQueryId(nil)
        isNewChat = true
    }

    func cancelReponseForUI() {
        guard let sessionID = currentSessionID else { return }
        if OracleBackgroundInvocationRegistry.shared.cancelSingle(chatID: sessionID) { return }
        Task { [weak self] in
            await self?.cancelAIResponse(in: sessionID, skipPartialParseAndSave: false)
        }
    }

    /// Cancel an active headless (plan/question) stream for a specific tab.
    /// Called by ContextBuilderAgentViewModel when user cancels background plan generation.
    @MainActor
    func cancelHeadlessStream(forTabID tabID: UUID) async {
        await headlessRuntime.cancelStream(for: tabID)
    }

    @MainActor
    func cancelStreaming(in sessionID: UUID) async {
        await cancelAIResponse(in: sessionID, skipPartialParseAndSave: false)
    }

    // MARK: - Tab Close Cleanup

    func hasActiveWork(forTabID tabID: UUID) -> Bool {
        headlessRuntime.hasActiveStream(for: tabID) || sessions.contains { session in
            session.composeTabID == tabID
                && (streamingSessions.contains(session.id) || runStateBySession[session.id]?.pendingAttachmentPreparationID != nil)
        }
    }

    /// Called before compose tabs are closed. Cancels all running streams for those tabs.
    @MainActor
    func handleComposeTabsWillClose(_ tabIDs: Set<UUID>) async {
        for tabID in tabIDs {
            guard PromptViewModel.permitsPostStashCleanup(tabID: tabID) else { continue }
            // Exact subagent archive admits idle Oracle owners and must not drain unrelated
            // work by tab address after the stash commits.
            if !PromptViewModel.hasExactPostStashCleanup, let workspaceID = workspaceManager.activeWorkspaceID {
                await OracleBackgroundInvocationRegistry.shared.closeAll(workspaceID: workspaceID, tabID: tabID).value
            }
            guard PromptViewModel.permitsPostStashCleanup(tabID: tabID) else { continue }
            // 1. Cancel headless stream (plan/question generation) for this tab
            if headlessRuntime.hasActiveStream(for: tabID) {
                await cancelHeadlessStream(forTabID: tabID)
            }

            guard PromptViewModel.permitsPostStashCleanup(tabID: tabID) else { continue }
            // 2. Cancel normal chat streaming sessions associated with this tab
            let sessionsForTab = sessions.filter { $0.composeTabID == tabID }
            let cleanupOwnerIsCurrent: (@MainActor () -> Bool)? = if PromptViewModel.hasExactPostStashCleanup {
                { PromptViewModel.permitsPostStashCleanup(tabID: tabID) }
            } else {
                nil
            }
            for session in sessionsForTab {
                if windowOwnedStreamingSessions.contains(session.id) {
                    await cancelAIResponse(
                        in: session.id, skipPartialParseAndSave: true, cleanupOwnerIsCurrent: cleanupOwnerIsCurrent,
                        preserveGlobalRetryTask: cleanupOwnerIsCurrent != nil
                    )
                }
            }

            // 3. Clear ephemeral drafts for this tab
            if PromptViewModel.permitsPostStashCleanup(tabID: tabID) { ephemeralDrafts.removeValue(forKey: tabID) }
        }
    }

    @MainActor
    func cancelAIResponse(
        in sessionID: UUID, skipPartialParseAndSave: Bool = false,
        contextBuilderSuccessor: ContextBuilderOracleLaneScope? = nil,
        cleanupOwnerIsCurrent: (@MainActor () -> Bool)? = nil,
        preserveGlobalRetryTask: Bool = false
    ) async {
        guard cleanupOwnerIsCurrent?() != false else { return }
        runStateBySession[sessionID]?.pendingAttachmentPreparationID = nil
        if let turn = liveOracleTurns[sessionID], turn.queryID == activeQueryId(for: sessionID) {
            turn.cancel()
            return
        }
        if let query = runStateBySession[sessionID]?.activeQueryId, let scope = contextBuilderScopes[query] {
            await scope.cancelAndDrain()
            return
        }
        // A grouped lane never owns the unrelated global retry task.
        if contextBuilderSuccessor == nil, !preserveGlobalRetryTask {
            activeRetryTask?.cancel()
            activeRetryTask = nil
        }

        // Targeted cancel for the current chat stream only (not headless/context-builder streams)
        let qid = runStateBySession[sessionID]?.activeQueryId
        let streamId = runStateBySession[sessionID]?.activeStreamId ?? (qid.flatMap { streamIDsByQueryId[$0] })
        if let streamId {
            await aiQueriesService.cancelStream(id: streamId)
        }
        #if DEBUG
            await workspaceChatSessionCancellationBeforeCleanupForTesting?(sessionID, qid)
        #endif
        // Another terminal path can clear streaming while its final write is still pending.
        guard runStateBySession[sessionID]?.activeQueryId == qid else {
            if let qid, ownsPhysicalOracleTurn(queryID: qid, sessionID: sessionID) {
                try? await waitForOracleTurnFinalization(qid)
            }
            return
        }
        if let qid, !ownsPhysicalOracleTurn(queryID: qid, sessionID: sessionID) { return }

        if let qid, let work = physicalOracleWork[qid] {
            // Group callers also retain onProgress when they skip parsing and saving.
            work.bufferedOutput?.flushNow()
            work.producer.cancel()
        }
        if cleanupOwnerIsCurrent?() != false {
            clearSessionStreaming(sessionID)
            clearMCPSessionUIState(for: sessionID)
        }
        if let qid {
            cancelFinalizationWatchdog(for: qid)
            clearStreamActivityTracking(for: qid)
            streamIDsByQueryId.removeValue(forKey: qid)
        }

        guard !skipPartialParseAndSave, cleanupOwnerIsCurrent?() != false,
              contextBuilderSuccessor?.isLive != false, let queryId = qid
        else {
            if let qid {
                await concludeFinalisation(qid, sessionID: sessionID, outcome: .cancelled)
            }
            return
        }

        guard let idx = messageStore[sessionID]?.firstIndex(where: { $0.id == queryId && !$0.isUser }) else {
            await concludeFinalisation(queryId, sessionID: sessionID, outcome: .cancelled)
            return
        }

        let finalContent = messageStore[sessionID]?[idx].content.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if finalContent.isEmpty {
            withSessionMessages(sessionID) { msgs in
                if let index = msgs.firstIndex(where: { $0.id == queryId && !$0.isUser }) {
                    msgs.remove(at: index)
                }
            }
            autosaveChatHistory(for: sessionID)
            purgeMessageCaches(for: queryId)
            await concludeFinalisation(queryId, sessionID: sessionID, outcome: .cancelled)
            return
        }

        withSessionMessages(sessionID) { msgs in
            if let index = msgs.firstIndex(where: { $0.id == queryId && !$0.isUser }) {
                msgs[index].setIsFinalized(true)
            }
        }
        await processAIResponse(
            finalContent, forQueryId: queryId, sessionID: sessionID,
            contextBuilderScope: contextBuilderSuccessor,
            allowClearedQuery: true
        )
        guard ownsPhysicalOracleTurn(queryID: queryId, sessionID: sessionID) else { return }
        guard cleanupOwnerIsCurrent?() != false, contextBuilderSuccessor?.isLive != false else {
            await concludeFinalisation(queryId, sessionID: sessionID, outcome: .cancelled)
            return
        }
        autosaveChatHistory(for: sessionID)

        // Notify any waiters that this message is finalised (cancelled)
        await concludeFinalisation(queryId, sessionID: sessionID, outcome: .cancelled)
    }

    @MainActor
    func cancelAllActiveSessionStreams(cleanupOwnerIsCurrent: (@MainActor () -> Bool)? = nil) async {
        guard cleanupOwnerIsCurrent?() != false else { return }
        for sessionID in Array(runStateBySession.keys) {
            runStateBySession[sessionID]?.pendingAttachmentPreparationID = nil
        }
        let activeSessions = windowOwnedStreamingSessions
        for sessionID in activeSessions {
            guard cleanupOwnerIsCurrent?() != false else { return }
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: true, cleanupOwnerIsCurrent: cleanupOwnerIsCurrent)
        }
    }

    nonisolated static func parseSingleRawMessage(_ stored: StoredMessage) -> AIChatMessage {
        var message = AIChatMessage(
            id: stored.id,
            content: stored.rawText,
            isUser: stored.isUser,
            isFinalized: true,
            sequenceIndex: stored.sequenceIndex,
            allowedFilePaths: stored.allowedFilePaths ?? [],
            modelName: stored.modelName,
            fileAttachments: stored.fileAttachments ?? []
        )

        let tokenInfo = ChatTokenInfo(
            promptTokens: stored.promptTokens,
            completionTokens: stored.completionTokens,
            cost: stored.cost
        )
        message.updateTokenInfo(tokenInfo)
        return message
    }

    @MainActor
    func renameComposeTabIfDefault(tabID: UUID, sessionName: String) {
        let trimmed = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        // A placeholder ("Untitled Chat", "New Chat") is no better than "T3"; for agent-owned Oracle
        // chats it would also become the agent session's display name.
        guard !ChatSession.isPlaceholderName(trimmed) else { return }
        guard let tab = workspaceManager.composeTab(with: tabID) else { return }
        guard tab.hasDefaultName else { return }
        if tab.name != trimmed {
            promptViewModel.renameComposeTab(tabID, to: trimmed)
        }
    }

    // MARK: - Finalise an AI response

    func processAIResponse(
        _ finalContent: String,
        forQueryId queryId: UUID,
        sessionID: UUID,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil,
        allowClearedQuery: Bool = false,
        backgroundQuery: OracleBackgroundInvocationRegistry.QueryIdentity? = nil
    ) async {
        let canCommit: @MainActor @Sendable () -> Bool = {
            let active = self.activeQueryId(for: sessionID)
            return self.ownsPhysicalOracleTurn(queryID: queryId, sessionID: sessionID)
                && (active == queryId || (allowClearedQuery && active == nil))
                && self.canCommitContextBuilderLane(contextBuilderScope, backgroundQuery: backgroundQuery)
        }
        guard canCommit() else { return }
        var mutableContent = finalContent

        // 1️⃣ Optional <chatName …/> extraction.
        if let extractedName = ChatNameExtractor
            .extractAndRemove(from: &mutableContent)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !extractedName.isEmpty
        {
            await MainActor.run {
                guard canCommit() else { return }
                if let idx = sessions.firstIndex(where: { $0.id == sessionID }) {
                    if sessions[idx].name == "New Chat" {
                        sessions[idx].name = extractedName
                        print("Chat session renamed to: \(extractedName)")
                    }
                    if let tabID = sessions[idx].composeTabID {
                        renameComposeTabIfDefault(tabID: tabID, sessionName: sessions[idx].name)
                    }
                }
            }
        } else {
            await MainActor.run {
                guard canCommit() else { return }
                guard let idx = sessions.firstIndex(where: { $0.id == sessionID }),
                      let tabID = sessions[idx].composeTabID else { return }
                renameComposeTabIfDefault(tabID: tabID, sessionName: sessions[idx].name)
            }
        }

        await MainActor.run {
            guard canCommit() else { return }
            self.withSessionMessages(sessionID) { msgs in
                if let msgIdx = msgs.firstIndex(where: { $0.id == queryId }) {
                    msgs[msgIdx].updateContent(mutableContent)
                }
            }
        }
    }

    @MainActor
    func parseAndMergeChanges(forMessageId messageId: UUID) async {
        print("Ignoring unsupported merge request for message \(messageId).")
    }

    @MainActor
    func restoreChanges(forMessageId messageId: UUID) async {
        print("Ignoring unsupported restore request for message \(messageId).")
    }

    // MARK: - Rename Session

    @MainActor
    func renameSession(id: UUID, newName: String) {
        guard OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: id) == nil else { return }
        guard !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            print("Cannot rename session to an empty name.")
            return
        }
        guard let index = sessions.firstIndex(where: { $0.id == id }) else {
            print("Session \(id) not found for renaming.")
            return
        }
        if sessions[index].oracleGroupID != nil {
            let session = sessions[index]
            Task { [weak self] in
                do {
                    try await self?.renameOracleGroup(containing: session, newName: newName)
                    self?.setSessionOperationError(nil)
                } catch {
                    self?.setSessionOperationError(error.asFriendlyString())
                }
            }
            return
        }

        sessions[index].name = newName

        // Persist the rename: use the appropriate save method based on whether
        // this is the current session or not.
        if id == currentSessionID {
            // Current session: autosaveChatHistory updates from live messages
            autosaveChatHistory(force: true)
        } else {
            // Non-current session: explicitly save it (stub-safe via autosaveSession)
            let sessionToSave = sessions[index]
            scheduleTrackedAutosave(for: sessionToSave) { [weak self] in
                guard let self else { return }
                do {
                    let savedURL = try await autosaveSession(sessionToSave)
                    // Update the sessions array with the saved fileURL
                    if let idx = sessions.firstIndex(where: { $0.id == id }) {
                        sessions[idx].fileURL = savedURL
                        sessions[idx].savedAt = Date()
                    }
                } catch {
                    print("Error saving renamed session: \(error)")
                }
            }
        }
    }

    // MARK: - Utilities

    func getChatMessage(withId id: UUID) -> AIChatMessage? {
        if let sessionID = sessionIDByMessageId[id],
           let sessionMessages = messageStore[sessionID]
        {
            return sessionMessages.first { $0.id == id }
        }
        return messages.first { $0.id == id }
    }

    @MainActor
    func updateMessage(withId id: UUID, _ mutate: (inout AIChatMessage) -> Void) {
        guard let sessionID = sessionIDByMessageId[id] else { return }
        withSessionMessages(sessionID) { msgs in
            if let idx = msgs.firstIndex(where: { $0.id == id }) {
                mutate(&msgs[idx])
            }
        }
    }

    func isLatestMessage(_ message: AIChatMessage) -> Bool {
        let visibleMessages = visibleMessages(containing: message)
        return visibleMessages.last?.id == message.id
    }

    func visibleMessages(containing message: AIChatMessage) -> [AIChatMessage] {
        if let sessionID = sessionIDByMessageId[message.id],
           let sessionMessages = messageStore[sessionID]
        {
            return sessionMessages
        }
        return messages
    }

    func packageConversationHistory() -> String {
        var history = "<conversation_history>\n"
        if let session = currentSession, session.name != "New Chat", !session.name.isEmpty {
            history += "<chatName=\"\(session.name)\"/>\n"
        }
        for i in 0 ..< (messages.count - 1) {
            let msg = messages[i]
            if msg.isUser {
                history += "{user message: \(msg.content)}\n"
            } else {
                history += "{AI response: \(msg.content)}\n"
            }
        }
        history += "</conversation_history>"
        print(history)
        return history
    }

    @MainActor
    func restoreFileSelection(from message: AIChatMessage) async {
        let paths = message.allowedFilePaths
        guard !paths.isEmpty else { return }
        await promptViewModel.fileManager.selectFiles(
            withPaths: paths,
            allowEmpty: false,
            clear: true
        )
    }

    func storeTextAndSend(for sessionId: UUID?, _ text: String) {
        storeDraftText(for: sessionId, text)
        programmaticSetText.send(text)
    }

    /// Programmatically set the input text via the PassthroughSubject
    func programmaticallySetText(_ newText: String) {
        programmaticSetText.send(newText)
    }

    /// Store draft text for a specific session
    func storeDraftText(for sessionId: UUID?, _ text: String) {
        guard let sid = sessionId else { return }
        ephemeralDrafts[sid] = text
        inputText = text
    }

    /// Retrieve draft text for a specific session
    func retrieveDraftText(for sessionId: UUID?) -> String {
        guard let sid = sessionId else { return "" }
        return ephemeralDrafts[sid] ?? ""
    }

    // ------------------------------------------------------------------
    // MARK: – File-selection helpers (used by file-list popover)

    /// ------------------------------------------------------------------
    /// Adds every stored path from the given assistant message to the
    /// current selection *without* clearing existing selections.
    @MainActor
    func addFileSelection(from message: AIChatMessage) async {
        guard !message.allowedFilePaths.isEmpty else { return }
        await promptViewModel.fileManager.selectFiles(
            withPaths: message.allowedFilePaths,
            allowEmpty: false,
            clear: false // ← additive
        )
    }

    /// Toggles a single path on or off in the current file-tree selection.
    @MainActor
    func toggleFileSelection(path: String, select: Bool) async {
        if select {
            promptViewModel.fileManager.selectPath(path, kind: .file)
        } else {
            promptViewModel.fileManager.deselectPath(path, kind: .file)
        }
    }

    /// Returns `true` when the given relative path is currently selected in the file tree.
    @MainActor
    func isFileSelected(_ path: String) -> Bool {
        promptViewModel.fileManager.isFileSelected(path)
    }
}

/// Coalesces high-frequency Oracle SSE text and reasoning chunks into bounded UI flushes,
/// skips reasoning normalization on non-reasoning chunks, and caches the streaming message index.
struct OracleStreamCoalescer {
    struct FlushSnapshot: Equatable {
        let content: String
        let reasoning: String
    }

    static let defaultActiveIntervalNanos: UInt64 = 33_000_000
    static let defaultBackgroundIntervalNanos: UInt64 = 250_000_000

    private(set) var partialBuffer = ""
    private(set) var rawReasoningBuffer = ""
    private(set) var normalizedReasoningBuffer = ""
    private(set) var reasoningNormalizationCount = 0
    private var reasoningDirty = false
    private var hasPendingChanges = false
    private var hasPublishedFirstText = false
    private var lastFlushUptimeNanos: UInt64?
    private var cachedMessageIndex: Int?
    let activeIntervalNanos: UInt64
    let backgroundIntervalNanos: UInt64

    init(
        activeIntervalNanos: UInt64 = defaultActiveIntervalNanos,
        backgroundIntervalNanos: UInt64 = defaultBackgroundIntervalNanos
    ) {
        self.activeIntervalNanos = activeIntervalNanos
        self.backgroundIntervalNanos = backgroundIntervalNanos
    }

    var hasPendingFlush: Bool {
        hasPendingChanges
    }

    mutating func append(delta: String, reasoningDelta: String?) {
        if !delta.isEmpty {
            partialBuffer += delta
            hasPendingChanges = true
        }
        if let reasoningDelta, !reasoningDelta.isEmpty {
            rawReasoningBuffer += reasoningDelta
            reasoningDirty = true
            hasPendingChanges = true
        }
    }

    func remainingDelayNanos(nowNanos: UInt64, isActiveSession: Bool) -> UInt64 {
        guard let lastFlushUptimeNanos else { return 0 }
        let interval = isActiveSession ? activeIntervalNanos : backgroundIntervalNanos
        let elapsed = nowNanos - min(nowNanos, lastFlushUptimeNanos)
        return interval - min(interval, elapsed)
    }

    func shouldFlushNow(
        nowNanos: UInt64,
        isActiveSession: Bool,
        sawText: Bool,
        forceImmediate: Bool
    ) -> Bool {
        guard hasPendingChanges else { return false }
        if forceImmediate { return true }
        if sawText, !hasPublishedFirstText { return true }
        return remainingDelayNanos(nowNanos: nowNanos, isActiveSession: isActiveSession) == 0
    }

    mutating func takeFlushSnapshot(nowNanos: UInt64) -> FlushSnapshot? {
        guard hasPendingChanges else { return nil }
        if reasoningDirty {
            normalizedReasoningBuffer = ReasoningTextFormatter.normalize(rawReasoningBuffer)
            reasoningDirty = false
            reasoningNormalizationCount += 1
        }
        hasPendingChanges = false
        if !partialBuffer.isEmpty {
            hasPublishedFirstText = true
        }
        lastFlushUptimeNanos = nowNanos
        return FlushSnapshot(content: partialBuffer, reasoning: normalizedReasoningBuffer)
    }

    mutating func resolveMessageIndex(in messages: [AIChatMessage], id: UUID) -> Int? {
        if let cached = cachedMessageIndex,
           messages.indices.contains(cached),
           messages[cached].id == id
        {
            return cached
        }
        let found = messages.firstIndex(where: { $0.id == id })
        cachedMessageIndex = found
        return found
    }
}

@MainActor
final class OracleStreamCoalescerSession {
    var coalescer = OracleStreamCoalescer()
    private var trailingFlush: (deadline: UInt64, task: Task<Void, Never>)?
    private let publish: @MainActor (OracleStreamCoalescer.FlushSnapshot, OracleStreamCoalescerSession) -> Void

    init(publish: @escaping @MainActor (OracleStreamCoalescer.FlushSnapshot, OracleStreamCoalescerSession) -> Void) {
        self.publish = publish
    }

    func flushNow(nowNanos: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        trailingFlush?.task.cancel()
        trailingFlush = nil
        guard let snapshot = coalescer.takeFlushSnapshot(nowNanos: nowNanos) else { return }
        publish(snapshot, self)
    }

    func flushOrSchedule(isActiveSession: Bool, sawText: Bool, forceImmediate: Bool) {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        if coalescer.shouldFlushNow(
            nowNanos: nowNanos,
            isActiveSession: isActiveSession,
            sawText: sawText,
            forceImmediate: forceImmediate
        ) {
            flushNow(nowNanos: nowNanos)
        } else if coalescer.hasPendingFlush {
            let deadline = nowNanos + coalescer.remainingDelayNanos(nowNanos: nowNanos, isActiveSession: isActiveSession)
            if let trailingFlush, trailingFlush.deadline <= deadline { return }
            trailingFlush?.task.cancel()
            let task = Task { [weak self] in
                let now = DispatchTime.now().uptimeNanoseconds
                if now < deadline {
                    do {
                        try await Task.sleep(nanoseconds: deadline - now)
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                self?.flushNow()
            }
            trailingFlush = (deadline, task)
        }
    }
}
