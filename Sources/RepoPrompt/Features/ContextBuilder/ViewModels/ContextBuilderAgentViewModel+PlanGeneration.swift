import AppKit
import Combine
import MCP
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

// AgentLogEntry and AgentLogEntryType are defined in Models/Agent/AgentLogModels.swift

extension ContextBuilderAgentViewModel {
    @MainActor
    func effectivePrompt(for tabID: UUID) -> String? {
        guard let tab = workspaceManager?.composeTab(with: tabID) else { return nil }
        let overrides = tab.contextOverrides
        let prompt = overrides.useOverridePrompt
            ? overrides.overridePromptText
            : tab.promptText
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Centralized logic to compute chat name from a tab's title.
    /// Used by both UI auto-plan and MCP plan/question flows.
    @MainActor
    func chatNameForTab(_ tabID: UUID) -> String {
        let tabName = workspaceManager?.composeTab(with: tabID)?.name
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let workspaceName = workspaceManager?.activeWorkspace?.name ?? "Workspace"
        let defaultName = "Plan – \(workspaceName)"
        return (tabName?.isEmpty == false) ? tabName! : defaultName
    }

    /// Starts the run-start-captured automatic analysis after successful discovery.
    func maybeGenerateAutomaticFollowUp(
        _ followUp: ContextBuilderFollowUpType,
        for session: TabSession
    ) {
        guard session.agentRunState == .completed else {
            debugLog("Automatic analysis skipped: run not completed for tab=\(session.tabID)")
            return
        }
        guard !session.didUserCancelActiveContextBuilderRun, !session.isCancelling else {
            debugLog("Automatic analysis skipped: user cancellation detected for tab=\(session.tabID)")
            return
        }
        guard !session.isMCPControlledRun else {
            debugLog("Automatic analysis suppressed for MCP-controlled run tab=\(session.tabID)")
            return
        }
        guard let oracleVM = oracleViewModel else {
            debugLog("Automatic analysis: OracleViewModel not set; skipping for tab=\(session.tabID)")
            return
        }
        guard effectivePrompt(for: session.tabID) != nil else {
            debugLog("Automatic analysis: no effective prompt; skipping for tab=\(session.tabID)")
            return
        }

        let chatName = chatNameForTab(session.tabID)
        let mode = followUp.headlessMode

        debugLog("Automatic analysis: starting background generation for tab=\(session.tabID), mode=\(mode)")
        startBackgroundPlanGeneration(
            tabID: session.tabID,
            oracleViewModel: oracleVM,
            chatName: chatName,
            mode: mode
        )
    }

    /// Start background plan/review/question generation (headless mode).
    /// Called when auto-generate is triggered after Context Builder completes.
    /// Note: Only cancels any existing plan generation for THIS tab, not other tabs.
    /// - Parameters:
    ///   - tabID: The tab to generate for
    ///   - oracleViewModel: The OracleViewModel to use for follow-up generation
    ///   - chatName: Name for the resulting chat session
    ///   - mode: The headless mode (plan/review/chat) - determines which system prompt and generation path to use
    @MainActor
    func startBackgroundPlanGeneration(
        tabID: UUID,
        oracleViewModel: OracleViewModel,
        chatName: String = "Plan",
        mode: HeadlessMode = .plan
    ) {
        // Session must exist - caller ensures tab is valid
        let session = session(for: tabID)
        guard let originWorkspaceID = workspaceID(containing: tabID) else {
            session.backgroundPlanError = ContextBuilderGenerationError.missingWorkspace.errorDescription
            updateRuntimeBindings(from: session)
            return
        }

        // Cancel any existing background plan task for THIS tab only
        session.backgroundPlanTask?.cancel()
        let generationID = UUID()
        session.backgroundPlanGenerationID = generationID

        session.generatedAnswerRoute = nil
        session.isBackgroundPlanGenerating = true
        session.backgroundPlanError = nil
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        clearPendingBackgroundPlanUIRefresh(for: tabID)
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)

        session.backgroundPlanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let session = sessions[tabID] else { return }

            do {
                let reply = try await generatePlanFromDiscovery(
                    tabID: tabID,
                    originWorkspaceID: originWorkspaceID,
                    oracleViewModel: oracleViewModel,
                    chatName: chatName,
                    mode: mode
                )
                guard session.backgroundPlanGenerationID == generationID else { return }
                // generatedAnswerRoute is set inside generatePlanFromDiscovery
                session.isBackgroundPlanGenerating = false
                if let response = reply.response, !response.isEmpty {
                    session.backgroundPlanResponseText = response
                }
                clearPendingBackgroundPlanUIRefresh(for: tabID)
                applyPlanPreview(to: session)
                updateRuntimeBindings(from: session)
            } catch {
                guard session.backgroundPlanGenerationID == generationID else { return }
                // Treat both outer Task cancellation and stream CancellationError as "user cancelled".
                if Task.isCancelled || (error is CancellationError) {
                    session.backgroundPlanResponseText = nil
                    session.backgroundPlanReasoningText = nil
                    session.backgroundPlanError = nil
                } else {
                    session.backgroundPlanError = error.asFriendlyString()
                }
                session.isBackgroundPlanGenerating = false
                clearPendingBackgroundPlanUIRefresh(for: tabID)
                applyPlanPreview(to: session)
                updateRuntimeBindings(from: session)
            }

            // Clear task reference when this run ends for any reason
            session.backgroundPlanGenerationID = nil
            session.backgroundPlanTask = nil
        }
    }

    /// Cancel any in-progress background plan generation for a specific tab and reset to "ready to generate" state.
    /// - Parameter tabID: The tab to cancel. If nil, cancels for the current active tab.
    @MainActor
    func cancelBackgroundPlanGeneration(forTabID tabID: UUID? = nil) {
        let targetTabID = tabID ?? currentTabID
        guard let targetTabID, let session = sessions[targetTabID] else { return }

        // 1) Cancel the underlying follow-up stream in OracleViewModel
        if let oracleVM = oracleViewModel {
            if let followUpSessionID = session.followUpOracleSessionID {
                Task { @MainActor in
                    await oracleVM.cancelStreaming(in: followUpSessionID)
                }
            }
        }

        // 2) Cancel the wrapper task and drain every grouped member before teardown completes.
        session.backgroundPlanTask?.cancel()
        session.backgroundPlanGenerationID = nil
        if let oracleVM = oracleViewModel, session.followUpOracleGroupTask != nil {
            let generation = session.followUpOracleGroupState.generation
            Task { @MainActor [weak self] in
                guard let self, let session = sessions[targetTabID] else { return }
                _ = await cancelAndDrainOracleGroup(
                    in: session,
                    using: oracleVM,
                    expectedGeneration: generation
                )
            }
        }
        session.backgroundPlanTask = nil

        // 3) Reset UI state on the tab
        session.isBackgroundPlanGenerating = false
        session.backgroundPlanError = nil
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        session.generatedAnswerRoute = nil
        session.followUpOracleSessionID = nil
        clearPendingBackgroundPlanUIRefresh(for: targetTabID)
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
    }

    /// Clear background plan state for a specific tab (e.g., when starting a new discovery run).
    /// - Parameter tabID: The tab to clear. If nil, clears for the current active tab.
    @MainActor
    func clearBackgroundPlanState(forTabID tabID: UUID? = nil) {
        cancelBackgroundPlanGeneration(forTabID: tabID)
        // generatedAnswerRoute is cleared in cancelBackgroundPlanGeneration
    }

    /// Claims generation-safe MCP control ownership for discovery plus any follow-up generation.
    @MainActor
    func beginMCPControlledRun(
        forTabID tabID: UUID,
        workspaceID: UUID? = nil,
        responseType: String?,
        planModelName: String?
    ) throws -> UUID {
        let session = session(for: tabID)
        guard session.mcpControlToken == nil else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Context Builder is already MCP-controlled for this tab"]
            )
        }
        let token = UUID()
        session.mcpControlToken = token
        session.mcpWorkspaceID = workspaceID ?? workspaceManager?.activeWorkspaceID
        session.mcpResponseType = responseType
        session.mcpPlanModel = planModelName
        updateRuntimeBindings(from: session)
        return token
    }

    /// Clears MCP control state only when the caller still owns the current generation.
    @MainActor
    func clearMCPControlledRun(forTabID tabID: UUID, controlToken: UUID) {
        guard let session = sessions[tabID], session.mcpControlToken == controlToken else { return }
        session.mcpControlToken = nil
        session.mcpWorkspaceID = nil
        session.mcpResponseType = nil
        session.mcpPlanModel = nil
        updateRuntimeBindings(from: session)
    }

    @MainActor
    func generatedPlanResponseText(for tabID: UUID? = nil) -> String? {
        let targetTabID = tabID ?? currentTabID
        guard let targetTabID, let session = sessions[targetTabID] else { return nil }
        return session.backgroundPlanResponseText
    }

    /// Use the generated plan text as the main prompt.
    /// Sets the prompt text in PromptViewModel and clears the plan generation state.
    @MainActor
    func useGeneratedPlanAsPrompt() {
        guard let tabID = currentTabID,
              let session = sessions[tabID],
              let planText = session.backgroundPlanResponseText,
              !planText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return
        }

        // Set the prompt text
        promptManager.promptText = planText

        // Clear plan state for this tab (keep generatedAnswerRoute for "View in Chat" if desired)
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        session.backgroundPlanError = nil
        clearPendingBackgroundPlanUIRefresh(for: tabID)
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
    }

    func activeRunBehavior(for tabID: UUID?) -> ContextBuilderRunBehavior? {
        guard let tabID,
              let record = runRegistry.activeRecord(tabID: tabID),
              acceptsEvents(from: record)
        else {
            return nil
        }
        return record.session.runStartBehavior
    }

    /// Returns the plan status for a specific tab, centralizing the view's switch logic.
    @MainActor
    func planStatus(for tabID: UUID?) -> ContextBuilderPlanStatus {
        guard let id = tabID, let session = sessions[id] else { return .idle }
        return session.planStatus
    }

    @MainActor
    func failedAnswerRoute(for tabID: UUID?) -> ContextBuilderGeneratedAnswerRoute? {
        guard let tabID else { return nil }
        return sessions[tabID]?.failedAnswerRoute
    }

    /// Returns the current context-builder follow-up Oracle chat ID for a tab, when known.
    @MainActor
    func currentFollowUpOracleChatID(for tabID: UUID?) -> String? {
        if let id = tabID {
            return sessions[id]?.generatedAnswerRoute?.chatID
        }
        return generatedAnswerRoute?.chatID
    }

    // MARK: - MCP Plan/Question Generation

    func promptMode(for mode: HeadlessMode) -> PromptViewModel.PlanActMode {
        switch mode {
        case .plan:
            .plan
        case .review:
            .review
        case .chat:
            .chat
        }
    }

    func waitForFollowUpFinalization(
        in oracleViewModel: OracleViewModel,
        queryID: UUID,
        sessionID: UUID,
        progressReporter: ContextBuilderMCPProgressReporter?,
        activityReporter: ContextBuilderMCPActivityReporter?
    ) async throws -> String {
        let (activityEvents, activityContinuation) = AsyncStream<OracleMessageLifecycleActivityEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(32)
        )
        let observerID = oracleViewModel.addMessageLifecycleActivityObserver(for: queryID) { event in
            activityContinuation.yield(event)
        }
        defer {
            oracleViewModel.removeMessageLifecycleActivityObserver(for: queryID, observerID: observerID)
            activityContinuation.finish()
        }

        return try await ContextBuilderFollowUpFinalizationMonitor.wait(
            activityEvents: activityEvents,
            waitForFinalization: {
                try await oracleViewModel.waitForContextBuilderCompletion(queryID)
            },
            cancelStreaming: {
                await oracleViewModel.cancelStreaming(in: sessionID)
            },
            reportPhase: { phase in
                await progressReporter?(phase)
            },
            reportActivity: { phase, message in
                await activityReporter?(phase, message)
            }
        )
    }

    func cancelAndDrainOracleGroup(
        in session: TabSession,
        using oracleViewModel: OracleViewModel,
        expectedGeneration: UInt64? = nil
    ) async -> Bool {
        if let expectedGeneration,
           session.followUpOracleGroupState.generation != expectedGeneration
        {
            return false
        }
        let task = session.followUpOracleGroupTask
        let supervision = session.followUpOracleGroupSupervision
        _ = session.followUpOracleGroupState.invalidateAndTakeMembers()
        let cleanupGeneration = session.followUpOracleGroupState.generation
        supervision?.cancel()
        task?.cancel()
        // Each captured lane releases its exact stream/waiter before its task joins. Never
        // look up whatever query a member session happens to host after this await.
        if let task { _ = await task.result }
        let stillOwnsCleanup = session.followUpOracleGroupState.generation == cleanupGeneration
        if stillOwnsCleanup {
            session.followUpOracleGroupTask = nil
            session.followUpOracleGroupSupervision = nil
        }
        return stillOwnsCleanup
    }

    @MainActor
    func runFollowUpOracleGroup(
        for tabID: UUID,
        originWorkspaceID: UUID,
        oracleViewModel: OracleViewModel,
        mode: HeadlessMode,
        prompt: String,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext?,
        reviewGitContext: FrozenPromptGitReviewContext,
        finalReviewAuthorization: ContextBuilderFinalReviewAuthorization?,
        agentModeSessionID: UUID?,
        agentModeRunID: UUID?,
        chatName: String,
        execution: ResolvedOracleExecution,
        gitScopeOverride: GitInclusion?,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)?,
        progressReporter: ContextBuilderMCPProgressReporter?,
        activityReporter: ContextBuilderMCPActivityReporter?
    ) async throws -> ChatSendReply {
        let session = session(for: tabID)
        try Task.checkCancellation()
        guard await cancelAndDrainOracleGroup(in: session, using: oracleViewModel) else {
            throw CancellationError()
        }
        let generation = session.followUpOracleGroupState.beginRun()
        let supervision: ContextBuilderOracleGroupSupervision
        #if DEBUG
            supervision = ContextBuilderOracleGroupSupervision(
                clock: oracleGroupClockForTesting ?? { ProcessInfo.processInfo.systemUptime },
                sleep: oracleGroupSleepForTesting ?? { try await Task.sleep(for: .seconds($0)) }
            )
        #else
            supervision = ContextBuilderOracleGroupSupervision()
        #endif
        session.followUpOracleGroupSupervision = supervision
        let groupPrompt = ContextBuilderFrozenOraclePack.prompt(for: mode, prompt: prompt)
        let oracleStore = AppDomainRuntimeComposition.shared.oracleConversationStore

        session.generatedAnswerRoute = nil
        session.isBackgroundPlanGenerating = true
        session.backgroundPlanError = nil
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        session.followUpOracleSessionID = nil
        updateRuntimeBindings(from: session)

        var artifactReservation: OracleArtifactReservation?
        var artifactReservationReleased = false
        do {
            #if DEBUG
                try await runTestHooks?.beforeOracleGroupPackaging?()
            #endif
            await progressReporter?(.payloadPackaging)
            try requireCurrentOracleRun(session: session, generation: generation)
            let aiMessage = try await promptManager.buildHeadlessAIMessage(
                from: HeadlessContextSnapshot(
                    workspaceID: originWorkspaceID,
                    tabID: tabID,
                    promptText: groupPrompt,
                    selection: selection,
                    lookupContext: lookupContext,
                    reviewGitContext: reviewGitContext,
                    finalReviewAuthorization: finalReviewAuthorization
                ),
                model: execution.primaryModel,
                mode: mode,
                gitScopeOverride: mode == .review ? gitScopeOverride : nil,
                oraclePromptConfiguration: execution.promptConfiguration
            )
            try requireCurrentOracleRun(session: session, generation: generation)
            let frozenPack = try await ContextBuilderFrozenOraclePack.make(
                mode: mode,
                prompt: groupPrompt,
                selection: selection,
                message: aiMessage,
                store: oracleStore
            )
            artifactReservation = frozenPack.reservation
            try requireCurrentOracleRun(session: session, generation: generation)
            let packaging = OracleSendPackagingContext(
                sourceTabID: tabID,
                sourceWorkspaceID: originWorkspaceID,
                sourceSelectionRevision: workspaceManager?.selectionRevisionForMCP(
                    workspaceID: originWorkspaceID,
                    tabID: tabID
                ) ?? 0,
                sourceAgentSessionID: agentModeSessionID,
                sourceAgentRunID: agentModeRunID,
                promptText: groupPrompt,
                selection: selection,
                lookupContext: lookupContext,
                reviewGitContext: reviewGitContext,
                prebuiltAIMessage: frozenPack.message,
                provenance: .direct
            )
            let tabContext = OracleSendTabContext(
                tabID: tabID,
                workspaceID: originWorkspaceID,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID,
                activationPolicy: .background,
                packaging: packaging
            )
            let callbacks = AppOracleGroupExecutionCallbacks(
                prepared: { [weak self] groupID, turnID, members in
                    guard let self, let session = sessions[tabID] else { throw CancellationError() }
                    let handles = members.map {
                        ContextBuilderOracleMemberHandle(
                            laneID: $0.laneID,
                            sessionID: $0.memberID.rawValue,
                            chatID: $0.publicChatID
                        )
                    }
                    guard session.followUpOracleGroupState.bind(
                        groupID: groupID,
                        turnID: turnID,
                        members: handles,
                        generation: generation
                    ), let primary = handles.first else { throw CancellationError() }
                    await progressReporter?(.streaming)
                    guard let currentSession = sessions[tabID],
                          currentSession === session,
                          session.followUpOracleGroupState.generation == generation,
                          session.followUpOracleGroupState.groupID == groupID,
                          session.followUpOracleGroupState.turnID == turnID
                    else { throw CancellationError() }
                    session.generatedAnswerRoute = ContextBuilderGeneratedAnswerRoute(
                        workspaceID: originWorkspaceID,
                        tabID: tabID,
                        chatID: primary.chatID
                    )
                    updateRuntimeBindings(from: session)
                },
                progress: { [weak self] event in
                    guard let self, let session = sessions[tabID],
                          session.followUpOracleGroupState.accept(event, generation: generation)
                    else { return }
                    if event.kind == .groupSettled {
                        await progressReporter?(.messageFinalization)
                    } else if let activity = ContextBuilderOracleGroupProgressProjection.activity(for: event) {
                        await activityReporter?(activity.0, activity.1)
                    }
                },
                laneProgress: { [weak self] laneID, text, reasoning in
                    guard let self, let session = sessions[tabID],
                          laneID.index == 0,
                          session.followUpOracleGroupState.acceptsLaneCallback(laneID, generation: generation)
                    else { return }
                    session.backgroundPlanResponseText = text
                    session.backgroundPlanReasoningText = reasoning
                    applyPlanPreview(to: session)
                    requestBackgroundPlanUIRefresh(for: tabID)
                    onProgress?(text, reasoning)
                }
            )
            let args: [String: Value] = [
                "message": .string(groupPrompt),
                "mode": .string(mode.mcpModeName),
                "chat_name": .string(chatName),
                "new_chat": .bool(true),
                "model": .string(execution.primaryModel.rawValue)
            ]
            await progressReporter?(.sessionCreationAndPersist)
            try requireCurrentOracleRun(session: session, generation: generation)
            let task = Task { @MainActor in
                try await oracleViewModel.tool_chatSendWithConfiguredRosterCompletion(
                    args: args,
                    promptVM: promptManager,
                    tabContext: tabContext,
                    frozenInput: frozenPack.input,
                    callbacks: callbacks,
                    resolvedStartExecution: execution,
                    contextBuilderSupervision: supervision
                )
            }
            session.followUpOracleGroupTask = task

            let completion = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                supervision.cancel()
                task.cancel()
            }
            try requireCurrentOracleRun(session: session, generation: generation)
            let groupReply = ContextBuilderOracleGroupReply(
                result: completion.result, reconciliationGuidance: execution.reconciliationGuidance
            )
            guard session.followUpOracleGroupState.matchesFinalResult(
                groupReply.result,
                generation: generation
            ) else {
                throw ChatToolError.internalError(
                    "Context Builder Oracle group result did not match its prepared members"
                )
            }
            try await oracleStore.releaseArtifactReservation(
                frozenPack.reservation,
                removeIfUnreferenced: false
            )
            artifactReservationReleased = true
            #if DEBUG
                await runTestHooks?.afterOracleArtifactReservationReleased?(generation)
            #endif
            try requireCurrentOracleRun(session: session, generation: generation)
            let actions = await OracleConversationHistory.buildForegroundGroupActions(document: completion.terminalDocument)
            try requireCurrentOracleRun(session: session, generation: generation)
            let reply = try session.completeOracleGroupReply(
                groupReply,
                generation: generation,
                originWorkspaceID: originWorkspaceID,
                mode: mode
            ).withActions(actions.isEmpty ? nil : actions)
            clearPendingBackgroundPlanUIRefresh(for: tabID)
            applyPlanPreview(to: session)
            updateRuntimeBindings(from: session)
            return reply
        } catch {
            if !artifactReservationReleased, let artifactReservation {
                try? await oracleStore.releaseArtifactReservation(
                    artifactReservation,
                    removeIfUnreferenced: true
                )
            }
            guard session.followUpOracleGroupState.generation == generation else { throw error }
            let stillOwnsCleanup = await cancelAndDrainOracleGroup(
                in: session,
                using: oracleViewModel,
                expectedGeneration: generation
            )
            guard stillOwnsCleanup else { throw error }
            session.isBackgroundPlanGenerating = false
            if error is CancellationError {
                session.backgroundPlanResponseText = nil
                session.backgroundPlanReasoningText = nil
                session.generatedAnswerRoute = nil
                session.backgroundPlanError = nil
            } else {
                session.backgroundPlanError = error.asFriendlyString()
            }
            clearPendingBackgroundPlanUIRefresh(for: tabID)
            applyPlanPreview(to: session)
            updateRuntimeBindings(from: session)
            throw error
        }
    }

    func requireCurrentOracleRun(
        session: TabSession,
        generation: UInt64
    ) throws {
        try Task.checkCancellation()
        guard session.followUpOracleGroupState.generation == generation else {
            throw CancellationError()
        }
    }

    /// Unified follow-up generator that always streams in a real chat session.
    /// Used by both MCP-triggered follow-ups and UI auto-generate follow-ups.
    @MainActor
    func runFollowUpOracleStream(
        for tabID: UUID,
        originWorkspaceID: UUID,
        oracleViewModel: OracleViewModel,
        mode: HeadlessMode,
        prompt: String,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext? = nil,
        reviewGitContext: FrozenPromptGitReviewContext,
        finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        chatName: String,
        execution: ResolvedOracleExecution,
        mcpSessionUIState: OracleViewModel.MCPSessionUIState? = nil,
        gitScopeOverride: GitInclusion? = nil,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil,
        progressReporter: ContextBuilderMCPProgressReporter? = nil,
        activityReporter: ContextBuilderMCPActivityReporter? = nil
    ) async throws -> ChatSendReply {
        let session = session(for: tabID)
        if execution.roster.count > 1 {
            return try await runFollowUpOracleGroup(
                for: tabID,
                originWorkspaceID: originWorkspaceID,
                oracleViewModel: oracleViewModel,
                mode: mode,
                prompt: prompt,
                selection: selection,
                lookupContext: lookupContext,
                reviewGitContext: reviewGitContext,
                finalReviewAuthorization: finalReviewAuthorization,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID,
                chatName: chatName,
                execution: execution,
                gitScopeOverride: gitScopeOverride,
                onProgress: onProgress,
                progressReporter: progressReporter,
                activityReporter: activityReporter
            )
        }

        // Set initial UI state
        session.generatedAnswerRoute = nil
        session.isBackgroundPlanGenerating = true
        session.backgroundPlanError = nil
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        session.followUpOracleSessionID = nil
        updateRuntimeBindings(from: session)

        let model = execution.primaryModel
        let modeName = mode.mcpModeName
        let promptMode = promptMode(for: mode)

        let isFocusedTab = (promptManager.activeComposeTabID == tabID)
        let activeSessionID = oracleViewModel.workspaceManager.activeChatSessionID(forTabID: tabID) ?? oracleViewModel.currentSessionID
        let isUserStreaming = oracleViewModel.isSessionStreaming(activeSessionID)
        let shouldActivate = isFocusedTab && !isUserStreaming

        var createdSessionID: UUID?
        do {
            try Task.checkCancellation()
            guard session.isBackgroundPlanGenerating else {
                throw CancellationError()
            }

            await progressReporter?(.payloadPackaging)
            let aiMessage = try await promptManager.buildHeadlessAIMessage(
                from: HeadlessContextSnapshot(
                    tabID: tabID,
                    promptText: prompt,
                    selection: selection,
                    lookupContext: lookupContext,
                    reviewGitContext: reviewGitContext,
                    finalReviewAuthorization: finalReviewAuthorization
                ),
                model: model,
                mode: mode,
                gitScopeOverride: mode == .review ? gitScopeOverride : nil,
                oraclePromptConfiguration: execution.promptConfiguration
            )

            try Task.checkCancellation()
            guard session.isBackgroundPlanGenerating else {
                throw CancellationError()
            }

            await progressReporter?(.sessionCreationAndPersist)
            let createdSession = try await oracleViewModel.createSession(
                named: chatName,
                tabID: tabID,
                activateInUI: shouldActivate,
                setActiveForTab: true,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID
            )
            createdSessionID = createdSession.id
            guard let createdSessionIndex = oracleViewModel.sessions.firstIndex(where: { $0.id == createdSession.id }) else {
                throw ChatToolError.internalError("Context Builder Oracle conversation was not created.")
            }
            oracleViewModel.sessions[createdSessionIndex].preferredAIModel = execution.primaryModel.rawValue
            oracleViewModel.sessions[createdSessionIndex].selectedChatPresetID = execution.promptConfiguration.chatPresetID
            oracleViewModel.sessions[createdSessionIndex].oracleExecutionAuthority = .frozen
            oracleViewModel.pinSession(createdSession.id)
            defer { oracleViewModel.unpinSession(createdSession.id) }
            session.followUpOracleSessionID = createdSession.id
            session.generatedAnswerRoute = ContextBuilderGeneratedAnswerRoute(
                workspaceID: originWorkspaceID,
                tabID: tabID,
                chatID: createdSession.shortID
            )
            updateRuntimeBindings(from: session)

            try Task.checkCancellation()
            guard session.isBackgroundPlanGenerating else {
                throw CancellationError()
            }

            if let mcpSessionUIState {
                oracleViewModel.setMCPSessionUIState(mcpSessionUIState, for: createdSession.id)
            } else {
                oracleViewModel.clearMCPSessionUIState(for: createdSession.id)
            }

            try Task.checkCancellation()
            guard session.isBackgroundPlanGenerating else {
                throw CancellationError()
            }

            await progressReporter?(.messageSend)
            guard let queryId = await oracleViewModel.sendMessage(
                prompt,
                sessionID: createdSession.id,
                overrideModel: model,
                overrideChatPresetID: execution.promptConfiguration.chatPresetID,
                oraclePromptConfiguration: execution.promptConfiguration,
                overrideMode: promptMode,
                gitInclusionOverride: mode == .review ? gitScopeOverride : nil,
                selectionOverride: selection,
                lookupContextOverride: lookupContext,
                overrideAIMessage: aiMessage,
                completionPolicy: .providerCompleted,
                onProgress: { [weak self] text, reasoning in
                    guard let self,
                          let session = sessions[tabID],
                          session.isBackgroundPlanGenerating else { return }
                    session.backgroundPlanResponseText = text
                    session.backgroundPlanReasoningText = reasoning
                    applyPlanPreview(to: session)
                    requestBackgroundPlanUIRefresh(for: tabID)
                    onProgress?(text, reasoning)
                }
            ) else {
                throw ChatToolError.internalError("Failed to start follow-up stream")
            }

            guard session.isBackgroundPlanGenerating else {
                throw CancellationError()
            }
            await progressReporter?(.activeQueryAcquisition)
            await progressReporter?(.streaming)
            let responseText = try await waitForFollowUpFinalization(
                in: oracleViewModel,
                queryID: queryId,
                sessionID: createdSession.id,
                progressReporter: progressReporter,
                activityReporter: activityReporter
            )
            guard session.isBackgroundPlanGenerating else {
                throw CancellationError()
            }

            let actions = await OracleConversationHistory.verifiedStandaloneRowActions(
                chatID: createdSession.id, queryID: queryId, response: responseText,
                workspace: workspaceManager?.workspaces.first { $0.id == originWorkspaceID }, tabID: tabID,
                agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID, chatData: oracleViewModel.chatData
            )
            guard session.isBackgroundPlanGenerating else { throw CancellationError() }

            let reply = ChatSendReply(
                chatId: createdSession.id,
                shortId: createdSession.shortID,
                mode: modeName,
                response: responseText,
                errors: nil,
                actions: actions
            )

            session.isBackgroundPlanGenerating = false
            session.followUpOracleSessionID = nil
            session.generatedAnswerRoute = ContextBuilderGeneratedAnswerRoute(
                workspaceID: originWorkspaceID,
                tabID: tabID,
                chatID: reply.shortId
            )
            if let response = reply.response, !response.isEmpty {
                session.backgroundPlanResponseText = response
            }
            clearPendingBackgroundPlanUIRefresh(for: tabID)
            applyPlanPreview(to: session)
            updateRuntimeBindings(from: session)
            workspaceManager?.setActiveChatSessionID(reply.chatId, forTabID: tabID)

            return reply
        } catch {
            if let createdSessionID {
                await oracleViewModel.cancelStreaming(in: createdSessionID)
            }

            if error is CancellationError {
                session.backgroundPlanResponseText = nil
                session.backgroundPlanReasoningText = nil
                session.generatedAnswerRoute = nil
                session.backgroundPlanError = nil
            } else {
                session.backgroundPlanResponseText = nil
                session.backgroundPlanReasoningText = nil
                session.backgroundPlanError = error.asFriendlyString()
            }
            session.isBackgroundPlanGenerating = false
            session.followUpOracleSessionID = nil
            clearPendingBackgroundPlanUIRefresh(for: tabID)
            applyPlanPreview(to: session)
            updateRuntimeBindings(from: session)
            throw error
        }
    }

    /// Run plan or question generation for MCP context_builder.
    /// This method encapsulates all UI state management for MCP-triggered plan/question generation,
    /// including cancellation wiring, progress updates, and cleanup.
    ///
    /// - Parameters:
    ///   - tabID: The tab to generate for
    ///   - oracleViewModel: The OracleViewModel to use for follow-up generation
    ///   - mode: `.plan`, `.chat` (question), or `.review`
    ///   - prompt: The effective prompt text (already computed by caller)
    ///   - selection: The file selection (already computed by caller)
    /// - Returns: The chat reply with chat_id for follow-up
    @MainActor
    func runMCPPlanOrQuestion(
        for identity: WorkspaceSelectionIdentity,
        oracleViewModel: OracleViewModel,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        mode: HeadlessMode,
        execution: ResolvedOracleExecution,
        prompt: String,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext? = nil,
        reviewGitContext: FrozenPromptGitReviewContext,
        finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil,
        gitScopeOverride: GitInclusion? = nil,
        progressReporter: ContextBuilderMCPProgressReporter? = nil,
        activityReporter: ContextBuilderMCPActivityReporter? = nil
    ) async throws -> ChatSendReply {
        let tabID = identity.tabID
        #if DEBUG
            if let runner = runTestHooks?.runMCPFollowUp {
                return try await runner(mode, prompt, selection)
            }
        #endif

        guard let originWorkspaceID = workspaceID(containing: tabID) else {
            throw ContextBuilderGenerationError.missingWorkspace
        }

        let modeName = mode.mcpModeName
        await progressReporter?(.modelResolution)
        do {
            #if DEBUG
                try execution.validateAvailability(
                    using: runTestHooks?.isOracleModelAvailable
                        ?? promptManager.mcpOracleIsProviderConfigured
                )
            #else
                try execution.validateAvailability(using: promptManager.mcpOracleIsProviderConfigured)
            #endif
        } catch {
            throw ChatToolError.invalidParams(error.localizedDescription)
        }
        let mcpSessionUIState = OracleViewModel.MCPSessionUIState(
            modelInfo: "\(modeName.capitalized) mode • \(execution.primaryModel.displayName)",
            overrideModelName: execution.primaryModel.displayName,
            overrideChatPresetName: execution.promptConfiguration.chatPreset.name
        )

        let usesOracleGroup = execution.roster.count > 1
        if workspaceManager?.activeWorkspaceID != identity.workspaceID, !usesOracleGroup {
            let session = session(for: tabID)
            session.generatedAnswerRoute = nil
            session.isBackgroundPlanGenerating = true
            session.backgroundPlanError = nil
            session.backgroundPlanResponseText = nil
            session.backgroundPlanReasoningText = nil
            updateRuntimeBindings(from: session)
            do {
                let reply = try await oracleViewModel.runHeadless(
                    prompt: prompt,
                    modelParam: nil,
                    chatName: chatNameForTab(tabID),
                    tabID: tabID,
                    selection: selection,
                    mode: mode,
                    gitScopeOverride: gitScopeOverride,
                    reviewGitContext: reviewGitContext,
                    workspaceID: identity.workspaceID,
                    lookupContext: lookupContext,
                    resolvedExecution: execution,
                    finalReviewAuthorization: finalReviewAuthorization,
                    agentModeSessionID: agentModeSessionID,
                    agentModeRunID: agentModeRunID,
                    completionPolicy: .providerCompleted,
                    onProgress: { [weak self] text, reasoning in
                        guard let self, let session = sessions[tabID], session.isBackgroundPlanGenerating else { return }
                        session.backgroundPlanResponseText = text
                        session.backgroundPlanReasoningText = reasoning
                    }
                )
                session.isBackgroundPlanGenerating = false
                session.generatedAnswerRoute = ContextBuilderGeneratedAnswerRoute(
                    workspaceID: identity.workspaceID,
                    tabID: tabID,
                    chatID: reply.shortId
                )
                session.backgroundPlanResponseText = reply.response
                workspaceManager?.setActiveChatSessionID(reply.chatId, for: identity)
                updateRuntimeBindings(from: session)
                return reply
            } catch {
                session.isBackgroundPlanGenerating = false
                session.backgroundPlanError = error is CancellationError ? nil : error.asFriendlyString()
                session.backgroundPlanResponseText = nil
                session.backgroundPlanReasoningText = nil
                session.generatedAnswerRoute = nil
                updateRuntimeBindings(from: session)
                throw error
            }
        }

        return try await runFollowUpOracleStream(
            for: tabID,
            originWorkspaceID: originWorkspaceID,
            oracleViewModel: oracleViewModel,
            mode: mode,
            prompt: prompt,
            selection: selection,
            lookupContext: lookupContext,
            reviewGitContext: reviewGitContext,
            finalReviewAuthorization: finalReviewAuthorization,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID,
            chatName: chatNameForTab(tabID),
            execution: execution,
            mcpSessionUIState: mcpSessionUIState,
            gitScopeOverride: gitScopeOverride,
            progressReporter: progressReporter,
            activityReporter: activityReporter
        )
    }

    #if DEBUG
        @MainActor
        func runMCPPlanOrQuestion(
            for tabID: UUID,
            oracleViewModel: OracleViewModel,
            agentModeSessionID: UUID? = nil,
            agentModeRunID: UUID? = nil,
            mode: HeadlessMode,
            execution: ResolvedOracleExecution,
            prompt: String,
            selection: StoredSelection,
            lookupContext: WorkspaceLookupContext? = nil,
            reviewGitContext: FrozenPromptGitReviewContext,
            finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil,
            gitScopeOverride: GitInclusion? = nil,
            progressReporter: ContextBuilderMCPProgressReporter? = nil,
            activityReporter: ContextBuilderMCPActivityReporter? = nil
        ) async throws -> ChatSendReply {
            guard let workspaceID = workspaceManager?.activeWorkspaceID else {
                throw ContextBuilderWorkspaceContextError.missingWorkspace
            }
            return try await runMCPPlanOrQuestion(
                for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID),
                oracleViewModel: oracleViewModel,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID,
                mode: mode,
                execution: execution,
                prompt: prompt,
                selection: selection,
                lookupContext: lookupContext,
                reviewGitContext: reviewGitContext,
                finalReviewAuthorization: finalReviewAuthorization,
                gitScopeOverride: gitScopeOverride,
                progressReporter: progressReporter,
                activityReporter: activityReporter
            )
        }
    #endif

    // MARK: - MCP UI State Setters

    // These allow MCP to update UI progress without going through startBackgroundPlanGeneration

    @MainActor
    func setBackgroundPlanGenerating(_ generating: Bool, forTabID tabID: UUID? = nil) {
        let targetTabID = tabID ?? currentTabID
        guard let targetTabID else { return }
        let session = session(for: targetTabID)
        session.isBackgroundPlanGenerating = generating
        if generating {
            session.backgroundPlanError = nil
            session.backgroundPlanResponseText = nil
            session.backgroundPlanReasoningText = nil
        }
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
    }

    @MainActor
    func setBackgroundPlanResponseText(_ text: String, forTabID tabID: UUID? = nil) {
        let targetTabID = tabID ?? currentTabID
        guard let targetTabID, let session = sessions[targetTabID] else { return }
        session.backgroundPlanResponseText = text
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
    }

    @MainActor
    func setBackgroundPlanReasoningText(_ text: String?, forTabID tabID: UUID? = nil) {
        let targetTabID = tabID ?? currentTabID
        guard let targetTabID, let session = sessions[targetTabID] else { return }
        session.backgroundPlanReasoningText = text
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
    }

    /// Generate an implementation plan using the built context.
    /// Called from UI when user clicks "Generate Plan" after Context Builder completes.
    ///
    /// - Parameters:
    ///   - tabID: The tab containing the discovery results
    ///   - oracleViewModel: The OracleViewModel to use for follow-up generation
    ///   - chatName: Optional name for the resulting chat session
    ///   - mode: The headless mode (plan/review/chat) - determines which system prompt and generation path to use
    ///   - onProgress: Optional callback invoked with accumulated text and reasoning during streaming
    /// - Returns: The chat reply with chat_id for follow-up
    @MainActor
    func generatePlanFromDiscovery(
        tabID: UUID,
        originWorkspaceID: UUID,
        oracleViewModel: OracleViewModel,
        chatName: String? = nil,
        mode: HeadlessMode = .plan,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil
    ) async throws -> ChatSendReply {
        // Get the tab's current state after Context Builder completed
        guard let tab = workspaceManager?.composeTab(with: tabID) else {
            throw ContextBuilderGenerationError.missingTab
        }

        // Effective prompt: override if set, else tab's promptText
        let overrides = tab.contextOverrides
        let prompt = overrides.useOverridePrompt
            ? overrides.overridePromptText
            : tab.promptText

        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ContextBuilderGenerationError.emptyPrompt
        }

        let selection = tab.selection

        // Determine default chat name based on mode
        let defaultChatName = switch mode {
        case .plan: "Plan"
        case .review: "Review"
        case .chat: "Answer"
        }
        let reviewGitContext = mode == .review
            ? await promptManager.freezePromptGitReviewContext(tabID: tabID, base: "HEAD")
            : .automaticOnly()
        let profile = settingsManager.effectiveAgentModelsProfile(workspaceID: originWorkspaceID)
        guard let primaryModelRaw = profile.planningModelRaw else {
            throw ContextBuilderGenerationError.oracleModelUnavailable(
                "Select an Oracle model in Agent Models before generating a follow-up."
            )
        }
        let chatPresetManager = ChatPresetManager.shared
        let chatPresetMode: ChatPresetMode = switch mode {
        case .chat: .chat
        case .plan: .plan
        case .review: .review
        }
        let builtInChatPreset = switch mode {
        case .chat: ChatPreset.BuiltIn.chat
        case .plan: ChatPreset.BuiltIn.plan
        case .review: ChatPreset.BuiltIn.review
        }
        let defaultChatPreset = chatPresetManager.defaultPreset(for: chatPresetMode) ?? builtInChatPreset
        let snapshot = OracleSelectionSnapshot(
            origin: .contextBuilderUI,
            agentModelsProfile: profile,
            modelPresets: [],
            modelPresetsExposed: false,
            modelPresetsTemporarilyDisabled: false,
            chatPresets: chatPresetManager.allPresets,
            defaultChatPresets: [chatPresetMode: defaultChatPreset],
            contextBuilderUIModelStrings: [primaryModelRaw] + profile.additionalOracleModelRaws,
            contextBuilderUIChatPreset: defaultChatPreset
        )
        try await promptManager.apiSettingsViewModel?.awaitInitialCLIAvailability()
        let resolver = OracleExecutionResolver(promptViewModel: promptManager)
        let execution = try resolver.resolve(
            choice: .automatic,
            mode: mode.mcpModeName,
            snapshot: snapshot
        )
        return try await runFollowUpOracleStream(
            for: tabID,
            originWorkspaceID: originWorkspaceID,
            oracleViewModel: oracleViewModel,
            mode: mode,
            prompt: prompt,
            selection: selection,
            reviewGitContext: reviewGitContext,
            chatName: chatName ?? defaultChatName,
            execution: execution,
            onProgress: onProgress
        )
    }

    // MARK: - Clarifying Questions
}
