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
    // MARK: - Workspace coordination

    func handleWorkspaceSwitch(_ workspace: WorkspaceModel?) {
        stopCodexModelsSubscription()
        stopOpenCodeModelsSubscription()
        stopCursorModelsSubscription()
        stopGrokBuildModelsSubscription()

        let activeRecords = sessions.keys.compactMap { runRegistry.activeRecord(tabID: $0) }
        for record in activeRecords where !record.origin.isMCP {
            cancelRun(
                record,
                waiterResolution: record.origin.isMCP ? .cancellationError : .snapshot,
                saveHistory: false
            )
        }

        for session in sessions.values where !session.isMCPControlledRun {
            cancelPendingQuestion(for: session)
            session.backgroundPlanTask?.cancel()
            session.backgroundPlanGenerationID = nil
            session.backgroundPlanTask = nil
            if let oracleVM = oracleViewModel,
               let followUpSessionID = session.followUpOracleSessionID
            {
                Task { @MainActor in
                    await oracleVM.cancelStreaming(in: followUpSessionID)
                }
            }
            session.followUpOracleSessionID = nil
        }
        setSessions(sessions.filter(\.value.isMCPControlledRun))
        lastProcessedTabID = nil
        clearBindings()
        let retainedMCPRunTabs = Set(activeRecords.filter(\.origin.isMCP).map(\.tabID))
        intersectActiveContextBuilderRunTabs(retainedMCPRunTabs)

        guard workspace != nil else { return }
        applyEffectiveAgentModel()
        // Manually trigger tab reload since $activeComposeTabID uses .removeDuplicates()
        // and won't emit if the tab ID hasn't changed. Since we just set lastProcessedTabID = nil,
        // onTabChanged will reload the current tab's state.
        onTabChanged(promptManager.activeComposeTabID)
    }

    func cancelMCPRunsWhoseTargetWasRemoved(_ workspaces: [WorkspaceModel]) {
        let workspaceIDs = Set(workspaces.map(\.id))
        for tabID in sessions.keys {
            guard let record = runRegistry.activeRecord(tabID: tabID),
                  let identity = record.mcpConfiguration?.identity
            else { continue }
            // Tab removal is handled by the stable compose-tabs-will-close signal below.
            // A wholesale workspace reload can transiently publish tabs before their
            // memory-only state is flushed, so this broad collection observer only owns
            // true workspace disappearance.
            guard !workspaceIDs.contains(identity.workspaceID) else { continue }
            cancelRun(
                record,
                waiterResolution: .cancellationError,
                saveHistory: false
            )
        }
    }

    // MARK: - Tab Close Cleanup

    func hasActiveWork(forTabID tabID: UUID) -> Bool {
        let session = sessions[tabID]
        return session?.isMCPControlledRun == true
            || session?.isBackgroundPlanGenerating == true
            || runRegistry.records(tabID: tabID).contains { !$0.isTerminal }
    }

    /// Called before compose tabs are closed. Cancels all running tasks for those tabs.
    @MainActor
    func handleComposeTabsWillClose(_ tabIDs: Set<UUID>) async {
        for tabID in tabIDs {
            guard PromptViewModel.permitsPostStashCleanup(tabID: tabID), let session = sessions[tabID] else { continue }

            debugLog("handleComposeTabsWillClose: cleaning up tab \(tabID)")

            // 1. Cancel any pending clarifying question
            cancelPendingQuestion(for: session)

            // 2. Cancel background plan generation for this tab
            if session.isBackgroundPlanGenerating {
                debugLog("handleComposeTabsWillClose: cancelling background plan for tab \(tabID)")
                session.backgroundPlanTask?.cancel()
                session.backgroundPlanGenerationID = nil
                session.backgroundPlanTask = nil
                session.isBackgroundPlanGenerating = false
                let cleanupOwnerIsCurrent: (@MainActor () -> Bool)? = if PromptViewModel.hasExactPostStashCleanup {
                    { PromptViewModel.permitsPostStashCleanup(tabID: tabID) && self.sessions[tabID] === session }
                } else {
                    nil
                }
                if let followUpSessionID = session.followUpOracleSessionID {
                    await oracleViewModel?.cancelAIResponse(
                        in: followUpSessionID, skipPartialParseAndSave: cleanupOwnerIsCurrent != nil,
                        cleanupOwnerIsCurrent: cleanupOwnerIsCurrent, preserveGlobalRetryTask: cleanupOwnerIsCurrent != nil
                    )
                }
                guard cleanupOwnerIsCurrent?() != false else { continue }
                session.followUpOracleSessionID = nil
            }

            // 3. Logically cancel every registered run for the tab without waiting for teardown.
            // A superseded record may no longer own the active slot but still owns a provider,
            // execution task, waiter, and launch-config lease that tab close must retire.
            for record in runRegistry.records(tabID: tabID) where !record.isTerminal {
                debugLog("handleComposeTabsWillClose: cancelling run \(record.runID) for tab \(tabID)")
                cancelRun(
                    record,
                    waiterResolution: record.origin.isMCP ? .cancellationError : .snapshot,
                    saveHistory: false
                )
            }

            // 4. Remove session and tracking state
            removeSession(forTabID: tabID)
            removeActiveContextBuilderRunTab(tabID)

            // 6. If this was the current tab, bindings will be updated by the tab-change observer
        }
    }

    /// Load agent/model defaults from the effective Agent Models profile.
    /// Used during workspace switch to initialize defaults before tab-specific settings are loaded.
    func applyEffectiveAgentModel(workspaceID: UUID? = nil) {
        guard let normalized = resolvedPersistedContextBuilderSelection(workspaceID: workspaceID) else {
            refreshAvailableAgents()
            return
        }

        isRestoringState = true
        selectedAgent = normalized.agent
        selectedModelRaw = normalized.modelRaw
        selectedModel = AgentModel.resolvedModel(forRaw: normalized.modelRaw, agentKind: normalized.agent) ?? .defaultModel
        isRestoringState = false
        refreshAvailableAgents()
        updateDynamicModelPolling(startCursorPolling: false)
    }

    /// The scope a Context Builder pin write lands in. Surfaces capture this at render time and
    /// hand it back, so a menu opened against one scope cannot write into another after an
    /// inheritance change — provider/model can stay identical across that switch, because a new
    /// workspace override profile starts as a copy of the global one.
    var contextBuilderEditingScope: AgentModelsEditingScope {
        if let workspaceID = currentWorkspaceID,
           settingsManager.workspaceAgentModelsSettings(for: workspaceID).inheritanceMode == .useWorkspaceOverrides
        {
            .workspace(workspaceID)
        } else {
            .global
        }
    }

    /// Set or clear the Context Builder agent's ACP parameter pin, persisting the displayed
    /// agent+model choice atomically so the pin stays eligible. Resolve the write target from the
    /// current settings authority rather than the cached `@Published` selection. Cross-surface
    /// notifications arrive on a later runloop turn, so the
    /// cache can still describe the menu's old model when another surface has already committed a
    /// newer one. Re-running the normal display resolution also preserves intentional availability
    /// fallback pinning instead of comparing directly against the persisted raw value.
    func setContextBuilderModelParameter(
        _ selections: [ACPModelParameterSelection]?,
        expectedProviderID: ACPProviderID,
        expectedModelRaw: String,
        expectedScope: AgentModelsEditingScope
    ) {
        let scope = contextBuilderEditingScope
        guard scope == expectedScope,
              let liveSelection = Self.contextBuilderPinWriteSelection(
                  resolvedPersistedContextBuilderSelection(),
                  expectedProviderID: expectedProviderID,
                  expectedModelRaw: expectedModelRaw
              )
        else { return }
        settingsManager.setAgentModelsContextBuilderModelParameter(
            selections,
            agentRaw: liveSelection.agent.rawValue,
            modelRaw: liveSelection.modelRaw,
            scope: scope
        )
    }

    static func contextBuilderPinWriteSelection(
        _ liveSelection: AgentModelCatalog.NormalizedAgentSelection?,
        expectedProviderID: ACPProviderID,
        expectedModelRaw: String
    ) -> AgentModelCatalog.NormalizedAgentSelection? {
        guard let liveSelection,
              let liveProviderID = liveSelection.agent.acpProviderID,
              liveProviderID == expectedProviderID,
              ACPModelParameterIdentity.canonicalBaseModelRaw(
                  liveSelection.modelRaw,
                  providerID: liveProviderID
              ) == ACPModelParameterIdentity.canonicalBaseModelRaw(
                  expectedModelRaw,
                  providerID: liveProviderID
              )
        else { return nil }
        return liveSelection
    }

    #if DEBUG
        static func test_contextBuilderPinWriteSelection(
            liveAgent: AgentProviderKind,
            liveModelRaw: String,
            expectedProviderID: ACPProviderID,
            expectedModelRaw: String
        ) -> AgentModelCatalog.NormalizedAgentSelection? {
            contextBuilderPinWriteSelection(
                .init(agent: liveAgent, modelRaw: liveModelRaw),
                expectedProviderID: expectedProviderID,
                expectedModelRaw: expectedModelRaw
            )
        }
    #endif

    /// The saved `.thinking` pin value for the current Context Builder selection, if any. The
    /// chip's saved-state input.
    var contextBuilderThinkingParameterValueRaw: String? {
        contextBuilderModelParameters.last { $0.kind == .thinking }?.valueRaw
    }

    /// The saved OpenCode effort pin for the **displayed** Context Builder selection. Display
    /// and probe must agree with the model the chip is mounted for (`selectedModelRaw`), which
    /// availability fallback can make differ from the persisted choice without writing back.
    var contextBuilderModelParameters: [ACPModelParameterSelection] {
        settingsManager
            .effectiveAgentModelsProfile(workspaceID: currentWorkspaceID)
            .contextBuilderModelParameterSelections(for: selectedAgent, modelRaw: selectedModelRaw)
    }

    /// Update the effective Agent Models profile's Context Builder selection.
    func persistAgentModelToEffectiveProfile() {
        guard !isRestoringState else { return }

        var profile = settingsManager.effectiveAgentModelsProfile(workspaceID: currentWorkspaceID)
        profile.contextBuilderAgentRaw = selectedAgent.rawValue
        profile = profile.replacingContextBuilderModel(selectedModelRaw, for: selectedAgent.rawValue)

        let wroteWorkspaceID: UUID? = if let workspaceID = currentWorkspaceID,
                                         settingsManager.workspaceAgentModelsSettings(for: workspaceID).inheritanceMode == .useWorkspaceOverrides
        {
            workspaceID
        } else {
            nil
        }
        if let wroteWorkspaceID {
            settingsManager.setWorkspaceAgentModelsProfile(workspaceID: wroteWorkspaceID, profile: profile)
        } else {
            settingsManager.setGlobalAgentModelsProfile(
                profile,
                contextBuilderWriteIntent: .userInitiated
            )
        }

        // Notify recommendation system that inputs have changed.
        var userInfo: [String: Any] = ["reason": "discoverAgentChanged"]
        if let wroteWorkspaceID {
            userInfo["workspaceID"] = wroteWorkspaceID
        }
        NotificationCenter.default.post(
            name: .recommendationsShouldRefresh,
            object: nil,
            userInfo: userInfo
        )
    }

    @MainActor
    func resolveMCPRunAuthority(
        identity: WorkspaceSelectionIdentity,
        nestedTabContext: MCPTabContextSnapshot,
        workspaceContext: ContextBuilderWorkspaceContext?,
        responseType: String?,
        oraclePreset: String?
    ) async throws -> ContextBuilderResolvedRunAuthority {
        guard nestedTabContext.workspaceID == identity.workspaceID,
              nestedTabContext.tabID == identity.tabID,
              nestedTabContext.frozenLookupContext != nil,
              let manager = workspaceManager,
              let workspace = manager.workspaces.first(where: { $0.id == identity.workspaceID }),
              manager.composeTab(for: identity) != nil
        else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "The resolved Context Builder workspace or tab is no longer available."]
            )
        }

        guard let apiSettingsViewModel = promptManager.apiSettingsViewModel else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Context Builder provider validation is not ready. Retry after Models settings finish loading."]
            )
        }
        // Freeze only caller-facing policy here. Keep discovery model/effort and
        // Oracle roster resolution at their existing post-validation boundary.
        let reconciliationGuidance = settingsManager.effectiveAgentModelsProfile(workspaceID: identity.workspaceID).oracleReconciliationGuidance
        #if DEBUG
            if let validationOverride = runTestHooks?.validateContextBuilderProviders {
                await validationOverride()
            } else {
                await apiSettingsViewModel.validateCachedContextBuilderProvidersIfNeeded()
            }
        #else
            await apiSettingsViewModel.validateCachedContextBuilderProvidersIfNeeded()
        #endif
        if apiSettingsViewModel.isContextBuilderProviderValidationComplete {
            try await apiSettingsViewModel.awaitInitialCLIAvailability()
        }
        let authority = try await ContextBuilderExecutionService.resolveAuthority(
            identity: identity, nestedTabContext: nestedTabContext, workspaceContext: workspaceContext,
            workspace: workspace, settingsManager: settingsManager, validationComplete: apiSettingsViewModel.isContextBuilderProviderValidationComplete, availability: apiSettingsViewModel.contextBuilderRestorationAvailabilityContext,
            reconciliationGuidance: reconciliationGuidance, targetIsActive: manager.activeWorkspaceID == identity.workspaceID,
            responseType: responseType, oraclePreset: oraclePreset, resolver: OracleExecutionResolver(promptViewModel: promptManager)
        )
        try Task.checkCancellation()
        // Bound runs have their own projection checks. A context-free probe also suspends,
        // so its original root must still belong to the same live workspace and tab.
        if workspaceContext == nil {
            guard workspaceManager === manager, !hasPreparedForWindowClose,
                  let current = manager.workspaces.first(where: { $0.id == identity.workspaceID }),
                  current.repoPaths == workspace.repoPaths,
                  current.isSystemWorkspace == workspace.isSystemWorkspace,
                  manager.composeTab(for: identity) != nil
            else { throw ContextBuilderWorkspaceContextError.unavailableWorkspaceProjection }
        }
        return authority
    }

    // MARK: - Persistence

    func persistSessionConfig(_ session: TabSession, markWorkspaceDirty: Bool = true) {
        guard !isRestoringState,
              let manager = workspaceManager,
              let workspaceID = manager.activeWorkspaceID,
              var tab = manager.modelRoutingTab(workspaceID: workspaceID, tabID: session.tabID) else { return }

        // Loading treats an absent/invalid follow-up as plan and prompt IDs as a set.
        // Compare the same effective values so an unchanged save does not republish the tab.
        let selectedPromptIDs = session.selectedContextBuilderPromptIDs.sorted { $0.uuidString < $1.uuidString }
        let proposed = ContextBuilderTabConfig(
            instructions: session.contextBuilderInstructions,
            followUpTypeRaw: session.selectedFollowUpType.rawValue,
            selectedContextBuilderPromptIDs: selectedPromptIDs
        )
        var current = tab.contextBuilder
        current.followUpTypeRaw = current.followUpTypeRaw.flatMap(ContextBuilderFollowUpType.init(rawValue:))?.rawValue
            ?? ContextBuilderFollowUpType.plan.rawValue
        current.selectedContextBuilderPromptIDs = Set(current.selectedContextBuilderPromptIDs).sorted { $0.uuidString < $1.uuidString }
        guard current != proposed else { return }

        tab.contextBuilder = proposed
        manager.updateComposeTab(tab, workspaceID: workspaceID, markDirty: markWorkspaceDirty)
    }

    func persistCurrentSession() {
        guard let session = activeSession else { return }
        persistSessionConfig(session, markWorkspaceDirty: false)
    }

    // MARK: - Run lifecycle

    /// MCP-specific entry point to run Context Builder and await completion.
    /// Returns a snapshot of the final tab state after the run completes.
    /// Note: Sets `isMCPControlledRun = true` to suppress UI auto-generate.
    /// Caller (executeContextBuilder) is responsible for clearing the flag after follow-up generation.
    @MainActor
    func runContextBuilderForMCP(
        authority: ContextBuilderResolvedRunAuthority,
        instructionsOverride: String? = nil,
        workspaceContext: ContextBuilderWorkspaceContext? = nil,
        mcpControlToken: UUID,
        discoveryDeadline: ContinuousClock.Instant? = nil,
        progressReporter: ContextBuilderMCPProgressReporter? = nil,
        activityReporter: ContextBuilderMCPActivityReporter? = nil
    ) async throws -> MCPContextBuilderRunCompletion {
        guard !hasPreparedForWindowClose else { throw CancellationError() }
        if let discoveryDeadline, discoveryDeadline <= .now {
            throw MCPError.invalidRequest("Context Builder has no client call budget left for discovery. Retry context_builder.")
        }
        let configuration = authority.configuration
        let identity = configuration.identity
        let tabID = identity.tabID
        if let workspaceContext {
            guard workspaceContext.tabID == tabID else {
                throw ContextBuilderWorkspaceContextError.missingWorkspace
            }
            try await validateStartupContext(workspaceContext)
        }
        try Task.checkCancellation()
        let session = session(for: tabID)

        guard session.mcpControlToken == mcpControlToken else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Context Builder MCP control ownership changed before launch"]
            )
        }
        session.mcpWorkspaceID = identity.workspaceID
        session.mcpResponseType = configuration.responseType
        session.mcpPlanModel = configuration.generatedResponseAuthority.planningModelName
        updateRuntimeBindings(from: session)

        guard runRegistry.activeRecord(tabID: tabID) == nil,
              !session.agentRunState.isRunning,
              !session.isAgentBusy
        else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Context Builder is already running for this tab"]
            )
        }

        guard !configuration.isSystemWorkspace,
              workspaceManager?.composeTab(for: identity) != nil
        else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "The target Context Builder workspace is unavailable or cannot run agents."]
            )
        }

        let savedSessionInstructions = session.contextBuilderInstructions
        if let override = instructionsOverride {
            session.contextBuilderInstructions = override
        }

        let restoreConfiguration: () -> Void = { [weak self, weak session] in
            guard let self, !hasPreparedForWindowClose,
                  let session, sessions[tabID] === session else { return }
            session.contextBuilderInstructions = savedSessionInstructions
            updateRuntimeBindings(from: session)
        }

        let runAgent = authority.agentKind
        let runModelRaw = authority.modelRaw
        let runID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !hasPreparedForWindowClose,
                      runRegistry.activeRecord(tabID: tabID) == nil,
                      !session.agentRunState.isRunning,
                      !session.isAgentBusy
                else {
                    restoreConfiguration()
                    continuation.resume(
                        throwing: NSError(
                            domain: "DiscoverAgent",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Context Builder is already running for this tab"]
                        )
                    )
                    return
                }

                let ownership = session.beginRunAttempt(source: "contextBuilder.mcp")
                let record = ContextBuilderRunRecord(
                    runID: runID,
                    tabID: tabID,
                    session: session,
                    ownership: ownership,
                    origin: .mcp(controlToken: mcpControlToken),
                    agentKind: runAgent,
                    modelRaw: runModelRaw,
                    modelParameterSelections: authority.modelParameterSelections,
                    workspaceContext: workspaceContext,
                    mcpConfiguration: configuration,
                    discoveryDeadline: discoveryDeadline,
                    continuation: continuation,
                    restoreConfiguration: restoreConfiguration,
                    progressReporter: progressReporter,
                    activityReporter: activityReporter
                )

                guard runRegistry.register(record) else {
                    session.endRunAttempt(ifCurrent: ownership, source: "contextBuilder.mcp.registrationRejected")
                    restoreConfiguration()
                    continuation.resume(
                        throwing: NSError(
                            domain: "DiscoverAgent",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Context Builder is already running for this tab"]
                        )
                    )
                    return
                }

                captureRunStartState(
                    for: session,
                    workspaceContext: workspaceContext,
                    mcpConfiguration: configuration
                )
                session.resetLog()
                session.lastRunAgentKind = runAgent
                session.lastRunModelRaw = runModelRaw
                configureSessionForRegisteredRun(
                    record,
                    startMessage: "Starting \(runAgent.displayName) agent (MCP-initiated)..."
                )

                if Task.isCancelled {
                    finalizeContextBuilderRun(
                        record,
                        outcome: .cancelled,
                        waiterResolution: .cancellationError,
                        cancelExecution: true,
                        saveHistory: true,
                        source: "contextBuilder.mcp.cancelledBeforeLaunch"
                    )
                    return
                }

                launchContextBuilderRun(record)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                await self?.cancelMCPContextBuilderRun(runID: runID)
            }
        }
    }

    #if DEBUG
        @MainActor
        func runContextBuilderForMCP(
            tabID: UUID,
            instructionsOverride: String? = nil,
            tokenBudgetOverride: Int? = nil,
            enhancementModeOverride: PromptEnhancementMode? = nil,
            agentOverride: AgentProviderKind? = nil,
            modelOverrideRaw: String? = nil,
            responseType: String? = nil,
            workspaceContext: ContextBuilderWorkspaceContext? = nil,
            mcpControlToken: UUID,
            progressReporter: ContextBuilderMCPProgressReporter? = nil,
            activityReporter: ContextBuilderMCPActivityReporter? = nil
        ) async throws -> MCPContextBuilderRunCompletion {
            guard let manager = workspaceManager,
                  let workspace = manager.activeWorkspace,
                  let tab = manager.composeTab(with: tabID)
            else { throw ContextBuilderWorkspaceContextError.missingWorkspace }
            let identity = WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: tabID)
            var nested = MCPTabContextSnapshot(
                tabID: tabID,
                windowID: mcpServer.windowID,
                workspaceID: workspace.id,
                promptText: tab.promptText,
                selection: tab.selection,
                selectedMetaPromptIDs: tab.selectedMetaPromptIDs,
                selectedContextBuilderPromptIDs: tab.contextBuilder.selectedContextBuilderPromptIDs,
                tabName: tab.name,
                runID: nil,
                explicitlyBound: true
            )
            nested.frozenLookupContext = .visibleWorkspace
            let resolved = try await resolveMCPRunAuthority(
                identity: identity,
                nestedTabContext: nested,
                workspaceContext: workspaceContext,
                responseType: responseType,
                oraclePreset: nil
            )
            let base = resolved.configuration
            let runBehavior = ContextBuilderRunBehavior(
                tokenBudget: tokenBudgetOverride ?? base.runBehavior.tokenBudget,
                enhancementMode: enhancementModeOverride ?? base.runBehavior.enhancementMode,
                questionTimeoutSeconds: base.runBehavior.questionTimeoutSeconds,
                allowClarifyingQuestions: base.runBehavior.allowClarifyingQuestions,
                automaticFollowUp: nil
            )
            let configuration = ContextBuilderMCPRunConfiguration(
                identity: identity,
                nestedTabContext: nested,
                providerWorkspacePath: base.providerWorkspacePath,
                runBehavior: runBehavior,
                responseType: responseType,
                generatedResponseAuthority: base.generatedResponseAuthority,
                isSystemWorkspace: base.isSystemWorkspace
            )
            let overrideAgentKind = agentOverride ?? resolved.agentKind
            let overrideModelRaw = modelOverrideRaw ?? resolved.modelRaw
            let overrideSelections = (agentOverride == nil && modelOverrideRaw == nil)
                ? resolved.modelParameterSelections
                : settingsManager
                .effectiveAgentModelsProfile(workspaceID: identity.workspaceID)
                .contextBuilderModelParameterSelections(
                    for: overrideAgentKind,
                    modelRaw: overrideModelRaw
                )
            return try await runContextBuilderForMCP(
                authority: ContextBuilderResolvedRunAuthority(
                    configuration: configuration,
                    agentKind: overrideAgentKind,
                    modelRaw: overrideModelRaw,
                    modelParameterSelections: overrideSelections
                ),
                instructionsOverride: instructionsOverride,
                workspaceContext: workspaceContext,
                mcpControlToken: mcpControlToken,
                progressReporter: progressReporter,
                activityReporter: activityReporter
            )
        }
    #endif

    func configureSessionForRegisteredRun(
        _ record: ContextBuilderRunRecord,
        startMessage: String
    ) {
        let session = record.session
        session.recordRunProgress(
            ownership: record.ownership,
            kind: .stageTransition,
            stage: .preparingRuntime
        )
        insertActiveContextBuilderRunTab(record.tabID)
        session.agentRunState = .running(record.runID)
        session.isCancelling = false
        session.didUserCancelActiveContextBuilderRun = false
        session.isAgentBusy = true
        session.appendLogEntry(
            AgentLogEntry(timestamp: Date(), type: .system, message: startMessage)
        )
        updateRuntimeBindings(from: session)
    }

    func launchContextBuilderRun(_ record: ContextBuilderRunRecord) {
        let task = Task { @MainActor [weak self, weak record] in
            guard let self, let record else { return }
            var outcome = await performContextBuilderAgentRun(record: record)
            await record.reportProgress(.runFinalization)
            let deferredCancellationPolicy = record.consumeDeferredCancellationAtSafeBoundary()
            if deferredCancellationPolicy != nil {
                outcome = .cancelled
            }
            finalizeContextBuilderRun(
                record,
                outcome: outcome,
                waiterResolution: deferredCancellationPolicy?.waiterResolution ?? .snapshot,
                cancelExecution: false,
                saveHistory: deferredCancellationPolicy?.saveHistory ?? true,
                source: "contextBuilder.execution"
            )
            await restoreToolRestrictions(agent: record.agentKind, runID: record.runID)
        }
        record.executionTask = task
    }

    func acceptsEvents(from record: ContextBuilderRunRecord) -> Bool {
        let accepted = runRegistry.acceptsEvents(
            from: record,
            currentSession: sessions[record.tabID]
        )
        #if DEBUG
            if !accepted {
                perfRecorder.increment(
                    "contextBuilder.run.lifecycle.event.rejected",
                    tabID: record.tabID
                )
            }
        #endif
        return accepted
    }

    func noteAssistantPreviewChanged(for record: ContextBuilderRunRecord) {
        let preview = record.output.preview
        guard preview != record.lastPublishedPreview else { return }

        if record.lastPublishedPreview == nil {
            publishAssistantPreview(for: record)
            return
        }

        guard record.previewPublicationTask == nil else { return }
        record.previewPublicationTask = Task { @MainActor [weak self, weak record] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, let record else { return }
            record.previewPublicationTask = nil
            guard acceptsEvents(from: record) else { return }
            publishAssistantPreview(for: record)
        }
    }

    func publishAssistantPreview(for record: ContextBuilderRunRecord) {
        let preview = record.output.preview
        guard preview != record.lastPublishedPreview else { return }
        record.lastPublishedPreview = preview
        if record.session.applyAssistantOutputPreview(preview) {
            updateAgentLogBinding(from: record.session)
        }
    }

    func flushAssistantPreview(for record: ContextBuilderRunRecord) {
        record.previewPublicationTask?.cancel()
        record.previewPublicationTask = nil
        publishAssistantPreview(for: record)
    }

    @discardableResult
    func finalizeContextBuilderRun(
        _ record: ContextBuilderRunRecord,
        outcome: ContextBuilderRunTerminalOutcome,
        waiterResolution: ContextBuilderRunWaiterResolution,
        cancelExecution: Bool,
        saveHistory: Bool,
        source: String
    ) -> Bool {
        guard acceptsEvents(from: record) else {
            retireContextBuilderRunRecordWithoutPublishing(
                record,
                waiterResolution: waiterResolution,
                cancelExecution: cancelExecution,
                source: source
            )
            return false
        }
        flushAssistantPreview(for: record)
        guard record.claimTerminal(outcome) else {
            scheduleRunTeardown(record, cancelExecution: cancelExecution)
            return false
        }

        #if DEBUG
            observeStartupBoundary(.runTerminal, record: record)
        #endif
        let session = record.session
        session.lastAgentOutput = record.output.fullOutput()

        switch outcome {
        case .completed:
            if !record.origin.isMCP {
                copyAgentOutputToPromptIfEmpty(session: session)
            }
            session.appendLogEntry(
                AgentLogEntry(
                    timestamp: Date(),
                    type: .system,
                    message: "✓ Context Builder complete! Selection and prompt updated."
                )
            )
        case .cancelled:
            session.appendLogEntry(
                AgentLogEntry(timestamp: Date(), type: .system, message: "Cancelled by user")
            )
        case let .failed(message):
            session.appendLogEntry(
                AgentLogEntry(timestamp: Date(), type: .error, message: message)
            )
        }

        session.agentRunState = outcome.runState
        session.isAgentBusy = false
        session.isCancelling = false
        if outcome == .cancelled {
            session.didUserCancelActiveContextBuilderRun = true
        }
        cancelPendingQuestion(for: session, expectedRunID: record.runID)
        let automaticFollowUp = session.runStartBehavior?.automaticFollowUp
        clearRunStartState(for: session)
        record.takeConfigurationRestoration()?()
        if outcome != .completed,
           case let .mcp(controlToken) = record.origin,
           session.mcpControlToken == controlToken
        {
            session.mcpControlToken = nil
            session.mcpWorkspaceID = nil
            session.mcpResponseType = nil
            session.mcpPlanModel = nil
        }
        session.endRunAttempt(ifCurrent: record.ownership, source: source)
        runRegistry.releaseActiveSlot(for: record)
        removeActiveContextBuilderRunTab(record.tabID)

        if saveHistory {
            saveRunToHistory(for: session)
        }

        if outcome == .completed, !session.usedAgentOutputAsPrompt, let automaticFollowUp {
            maybeGenerateAutomaticFollowUp(automaticFollowUp, for: session)
        }

        updateRuntimeBindings(from: session)

        let continuation = record.takeContinuation()
        let completion = MCPContextBuilderRunCompletion(
            runID: record.runID,
            tabID: record.tabID,
            identity: record.mcpConfiguration?.identity,
            agentKind: record.agentKind,
            modelRaw: record.modelRaw,
            terminalDisposition: outcome,
            agentOutput: session.lastAgentOutput,
            usedAgentOutputAsPrompt: session.usedAgentOutputAsPrompt,
            committedTab: record.committedTabSnapshot,
            discoveryBudgetReached: outcome == .completed && record.discoveryBudgetReached
        )

        scheduleRunTeardown(record, cancelExecution: cancelExecution)

        switch waiterResolution {
        case .snapshot:
            continuation?.resume(returning: completion)
        case .cancellationError:
            continuation?.resume(throwing: CancellationError())
        }
        return true
    }

    /// Retires records that have lost active ownership before their terminal path runs.
    ///
    /// Superseded/stale records must not publish previews, mutate current tab state, or
    /// restore run-start configuration over a newer run. They still own provider/process
    /// resources, continuations, and possibly a registry record, so retirement must always
    /// schedule teardown and resolve any waiter exactly once.
    func retireContextBuilderRunRecordWithoutPublishing(
        _ record: ContextBuilderRunRecord,
        waiterResolution: ContextBuilderRunWaiterResolution,
        cancelExecution: Bool,
        source: String
    ) {
        record.previewPublicationTask?.cancel()
        record.previewPublicationTask = nil

        let didClaimTerminal = record.claimTerminal(.cancelled)
        #if DEBUG
            if didClaimTerminal { observeStartupBoundary(.runTerminal, record: record) }
        #endif
        record.session.endRunAttempt(ifCurrent: record.ownership, source: "\(source).staleRetirement")
        if runRegistry.releaseActiveSlot(for: record) {
            removeActiveContextBuilderRunTab(record.tabID)
        }

        let continuation = didClaimTerminal ? record.takeContinuation() : nil
        let completion = MCPContextBuilderRunCompletion(
            runID: record.runID,
            tabID: record.tabID,
            identity: record.mcpConfiguration?.identity,
            agentKind: record.agentKind,
            modelRaw: record.modelRaw,
            terminalDisposition: .cancelled,
            agentOutput: record.output.fullOutput(),
            usedAgentOutputAsPrompt: false,
            committedTab: nil
        )

        scheduleRunTeardown(record, cancelExecution: cancelExecution)

        switch waiterResolution {
        case .snapshot:
            continuation?.resume(returning: completion)
        case .cancellationError:
            continuation?.resume(throwing: CancellationError())
        }
    }

    func scheduleRunTeardown(
        _ record: ContextBuilderRunRecord,
        cancelExecution: Bool
    ) {
        guard let payload = record.beginTeardown() else { return }
        if cancelExecution {
            payload.executionTask?.cancel()
        }

        #if DEBUG
            perfRecorder.increment("contextBuilder.run.teardown.started", tabID: record.tabID)
        #endif

        let disposalTask = Task { @MainActor [record] in
            defer { record.markProviderDisposalFinished() }
            await payload.provider?.dispose()
        }
        let executionJoinTask = Task { @MainActor [record] in
            defer { record.markExecutionTaskFinished() }
            await payload.executionTask?.value
        }

        Task { @MainActor [weak self, record] in
            await disposalTask.value
            await executionJoinTask.value
            guard let self else { return }
            if runRegistry.removeAfterTeardown(record) {
                #if DEBUG
                    perfRecorder.increment("contextBuilder.run.teardown.completed", tabID: record.tabID)
                    observeStartupBoundary(.teardown, record: record)
                    runTestHooks?.teardownCompleted?(record.runID)
                #endif
            }
        }
    }

    /// If the main prompt area is empty but we have agent output,
    /// copy the agent output to the prompt area so the user can see it.
    /// Sets `session.usedAgentOutputAsPrompt` and returns the extracted agent output.
    @discardableResult
    func copyAgentOutputToPromptIfEmpty(session: TabSession) -> String? {
        // Preserve the exact accumulated output for MCP/result semantics. The bounded preview
        // is only a fallback for legacy providers that emitted no content chunks.
        let exactOutput = session.lastAgentOutput
        let logPreviewFallback = session.agentLog
            .first { $0.type == .assistant }?
            .message
        let agentOutput = exactOutput ?? logPreviewFallback
        let promptCandidate = exactOutput?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? exactOutput
            : logPreviewFallback

        debugLog("copyAgentOutputToPromptIfEmpty: logCount=\(session.agentLog.count), agentOutput length=\(agentOutput?.count ?? 0)")

        // Store on session for MCP snapshot
        session.lastAgentOutput = agentOutput

        // Reset flag at start
        session.usedAgentOutputAsPrompt = false

        guard let manager = workspaceManager else {
            debugLog("copyAgentOutputToPromptIfEmpty: workspaceManager is nil")
            return agentOutput
        }

        guard var tab = manager.composeTab(with: session.tabID) else {
            debugLog("copyAgentOutputToPromptIfEmpty: tab not found for \(session.tabID)")
            return agentOutput
        }

        let promptEmpty = tab.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        debugLog("copyAgentOutputToPromptIfEmpty: promptText length=\(tab.promptText.count), empty=\(promptEmpty)")

        guard promptEmpty else {
            debugLog("copyAgentOutputToPromptIfEmpty: prompt not empty, skipping")
            return agentOutput
        }

        guard let output = promptCandidate, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            debugLog("copyAgentOutputToPromptIfEmpty: no agent output to copy")
            return agentOutput
        }

        debugLog("copyAgentOutputToPromptIfEmpty: copying agent output to prompt (\(output.count) chars)")
        tab.promptText = output
        // Clear any override since we're putting content directly in the prompt
        tab.contextOverrides.useOverridePrompt = false
        tab.contextOverrides.overridePromptText = ""
        manager.updateComposeTab(tab, markDirty: true)
        session.usedAgentOutputAsPrompt = true

        return agentOutput
    }

    func runContextBuilderAgent() {
        guard !hasPreparedForWindowClose,
              let tabID = currentTabID else { return }
        let session = session(for: tabID)

        guard session.mcpControlToken == nil,
              runRegistry.activeRecord(tabID: tabID) == nil,
              !session.agentRunState.isRunning,
              !session.isAgentBusy
        else {
            debugLog("Run ignored (busy or already running)")
            return
        }

        guard workspaceManager?.activeWorkspace != nil else {
            debugLog("Run blocked: no active workspace")
            session.appendLogEntry(
                AgentLogEntry(
                    timestamp: Date(),
                    type: .system,
                    message: "Open a workspace before running Context Builder."
                )
            )
            session.agentRunState = .failed("No workspace open")
            updateRuntimeBindings(from: session)
            return
        }

        session.resetLog()
        session.generatedAnswerRoute = nil
        session.backgroundPlanError = nil
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        applyPlanPreview(to: session)
        clearBackgroundPlanState(forTabID: tabID)
        captureRunStartState(for: session)

        let runAgent = selectedAgent
        let runModelRaw = selectedModelRaw
        session.lastRunAgentKind = runAgent
        session.lastRunModelRaw = runModelRaw

        let runID = UUID()
        let ownership = session.beginRunAttempt(source: "contextBuilder.ui")
        let record = ContextBuilderRunRecord(
            runID: runID,
            tabID: tabID,
            session: session,
            ownership: ownership,
            origin: .ui,
            agentKind: runAgent,
            modelRaw: runModelRaw,
            modelParameterSelections: settingsManager
                .effectiveAgentModelsProfile(workspaceID: currentWorkspaceID)
                .contextBuilderModelParameterSelections(
                    for: runAgent,
                    modelRaw: runModelRaw
                )
        )

        guard runRegistry.register(record) else {
            session.endRunAttempt(ifCurrent: ownership, source: "contextBuilder.ui.registrationRejected")
            clearRunStartState(for: session)
            debugLog("Run registration rejected for tab \(tabID)")
            return
        }

        configureSessionForRegisteredRun(
            record,
            startMessage: "Starting \(runAgent.displayName) agent..."
        )
        debugLog("Starting run with ID: \(runID)")
        launchContextBuilderRun(record)
    }

    func validateStartupContext(
        _ context: ContextBuilderWorkspaceContext?,
        phase: ContextBuilderWorkspaceReadinessDiagnosticEvent.Phase = .startupRevalidation
    ) async throws {
        guard let context else { return }
        guard let workspaceManager else { throw ContextBuilderWorkspaceContextError.missingWorkspace }
        try await context.validateStartupAvailability(workspaceManager: workspaceManager, phase: phase)
    }

    /// This interactive path applies events to live UI state. The host run accumulates its stream off-actor.
    func performContextBuilderAgentRun(
        record: ContextBuilderRunRecord
    ) async -> ContextBuilderRunTerminalOutcome {
        var discoveryLease: MCPBootstrapLease?
        var finishedDiscovery = false
        return await AsyncScope.withCleanup({}, cleanup: { [weak self, weak record] in
            if finishedDiscovery {
                await discoveryLease?.finishOwnedProviderRouting()
            } else {
                await discoveryLease?.failAndCleanup()
            }
            if let self, let record {
                discardDiscoveryContext(agent: record.agentKind, runID: record.runID)
            }
        }) { [weak self, weak record] in
            guard let self, let record, acceptsEvents(from: record) else { return .cancelled }
            let session = record.session
            let runID = record.runID

            debugLog("Starting MCP server for window")
            await mcpServer.startServer()
            guard acceptsEvents(from: record) else { return .cancelled }

            guard mcpServer.windowToolsEnabled else {
                debugLog("MCP server failed to start")
                return .failed("Failed to start MCP server. Check Local Network permission in System Settings.")
            }

            do {
                try await validateStartupContext(record.workspaceContext)
                try Task.checkCancellation()
            } catch is CancellationError {
                return .cancelled
            } catch {
                guard acceptsEvents(from: record) else { return .cancelled }
                return .failed(error.localizedDescription)
            }
            guard acceptsEvents(from: record) else { return .cancelled }

            let mcpPreparedMessage: AgentMessage?
            if record.origin.isMCP {
                debugLog("Building MCP-initiated agent message before acquiring the one-shot routing policy")
                do {
                    mcpPreparedMessage = try await buildAgentMessage(
                        for: session,
                        runID: runID,
                        workspaceContext: record.workspaceContext,
                        mcpConfiguration: record.mcpConfiguration,
                        agentKind: record.agentKind
                    )
                } catch {
                    return .failed(error.localizedDescription)
                }
                guard acceptsEvents(from: record) else { return .cancelled }
            } else {
                mcpPreparedMessage = nil
            }

            debugLog("Acquiring headless run lease (gate + policy)...")
            guard let runBehavior = session.runStartBehavior else {
                return .failed(ContextBuilderRunError.missingRunBehavior.localizedDescription)
            }
            let lease: MCPBootstrapLease
            do {
                lease = try await ContextBuilderExecutionService.startDiscovery(
                    runID: runID, agent: record.agentKind, routeID: mcpServer.windowID,
                    tabID: record.workspaceContext == nil && record.mcpConfiguration == nil ? record.tabID : nil,
                    behavior: runBehavior, routingOwner: mcpServer.routeResources, discoveryDeadline: record.discoveryDeadline
                )
                discoveryLease = lease
            } catch is CancellationError {
                return .cancelled
            } catch {
                guard acceptsEvents(from: record) else { return .cancelled }
                return .failed("Failed to prepare MCP connection policy: \(error.localizedDescription)")
            }

            guard acceptsEvents(from: record) else {
                return .cancelled
            }

            activeAgentRuns.insert(runID)
            if let workspaceContext = record.workspaceContext {
                guard let clientName = record.agentKind.mcpClientNameHint else {
                    return .failed("Failed to identify the nested Context Builder MCP client.")
                }
                _ = mcpServer.installFrozenTabContext(
                    route: mcpServer.routeResources,
                    clientID: nil,
                    clientName: clientName,
                    context: workspaceContext.nestedDiscoveryTabContext(runID: runID)
                )
            } else if let configuration = record.mcpConfiguration {
                guard let clientName = record.agentKind.mcpClientNameHint else {
                    return .failed("Failed to identify the nested Context Builder MCP client.")
                }
                var nestedContext = configuration.nestedTabContext
                nestedContext.runID = runID
                nestedContext.frozenLookupContext = configuration.nestedTabContext.frozenLookupContext
                _ = mcpServer.installFrozenTabContext(
                    route: mcpServer.routeResources,
                    clientID: nil,
                    clientName: clientName,
                    context: nestedContext
                )
            }

            do {
                try await validateStartupContext(record.workspaceContext)
                try Task.checkCancellation()
            } catch is CancellationError {
                return .cancelled
            } catch {
                guard acceptsEvents(from: record) else { return .cancelled }
                return .failed(error.localizedDescription)
            }
            guard acceptsEvents(from: record) else {
                return .cancelled
            }

            let providerWorkspacePath = record.mcpConfiguration?.providerWorkspacePath
                ?? record.workspaceContext?.providerWorkspacePath
                ?? currentWorkspacePath
            let provider: HeadlessAgentProvider
            if let providerFactory {
                provider = providerFactory(
                    record.agentKind, record.providerModelOverride, providerWorkspacePath, record.modelParameterSelections
                )
            } else {
                let route = mcpServer.routeResources
                guard let registration = await lease.originatingRoutingCleanupReceipts()?.last,
                      registration.routeOwner === route, registration.runID == runID,
                      acceptsEvents(from: record)
                else { return .cancelled }
                provider = AgentRuntimeProviderService.shared.makeProvider(
                    for: record.agentKind, modelString: record.providerModelOverride,
                    workspacePath: providerWorkspacePath, modelParameterSelections: record.modelParameterSelections,
                    discoveryRegistration: registration,
                    replacementRegistration: { [weak self, weak record] in
                        guard let self, let record, acceptsEvents(from: record),
                              await lease.reinstallPolicyForReplacementProcess(),
                              let next = await lease.originatingRoutingCleanupReceipts()?.last,
                              next.routeOwner === route, next.runID == runID, acceptsEvents(from: record)
                        else { throw CancellationError() }
                        return next
                    }
                )
            }
            guard record.installProvider(provider) else {
                await provider.dispose()
                return .cancelled
            }

            do {
                let message: AgentMessage
                if let mcpPreparedMessage {
                    message = mcpPreparedMessage
                } else {
                    debugLog("Building agent message")
                    message = try await buildAgentMessage(
                        for: session,
                        runID: runID,
                        workspaceContext: record.workspaceContext,
                        mcpConfiguration: record.mcpConfiguration,
                        agentKind: record.agentKind
                    )
                    guard acceptsEvents(from: record) else {
                        return .cancelled
                    }
                }

                debugLog("System prompt length: \(message.systemPrompt.count)")
                debugLog("User message length: \(message.userMessage.count)")
                await record.reportProgress(.providerProcessStarting)
                try await validateStartupContext(record.workspaceContext, phase: .launchRevalidation)
                try Task.checkCancellation()
                guard acceptsEvents(from: record) else {
                    return .cancelled
                }
                #if DEBUG
                    observeStartupBoundary(.streamStart, record: record)
                #endif
                let streamOutcome = try await record.runDiscoveryStream(routeIsCurrent: {
                    if await lease.currentRoutingTerminalOutcome()?.routed == true { return true }
                    return await lease.resolveRouteAuthorityAtProviderCompletion() == .committed
                }) { [owner = self] in
                    guard owner.acceptsEvents(from: record) else { return .cancelled }
                    let stream = try await provider.streamAgentMessage(message, runID: runID)
                    try Task.checkCancellation()
                    guard owner.acceptsEvents(from: record) else { return .cancelled }
                    session.recordRunProgress(
                        ownership: record.ownership,
                        kind: .stageTransition,
                        stage: .running
                    )
                    return await owner.consumeContextBuilderProviderStreamWhileAwaitingRoute(
                        stream, record: record, lease: lease
                    )
                }
                guard streamOutcome == .completed else { return streamOutcome }
                guard await lease.confirmDiscoveryCompletion() else {
                    return .failed(ContextBuilderMCPRoutingError.completedWithoutRoute(
                        agentDisplayName: record.agentKind.displayName,
                        clientName: record.agentKind.mcpClientNameHint ?? record.agentKind.displayName
                    ).localizedDescription)
                }
                finishedDiscovery = true
            } catch is CancellationError {
                return .cancelled
            } catch {
                guard acceptsEvents(from: record) else { return .cancelled }
                if let readinessError = error as? ContextBuilderWorkspaceContextError {
                    return .failed(readinessError.localizedDescription)
                }
                return .failed(extractVerboseErrorMessage(from: error))
            }

            guard !Task.isCancelled, acceptsEvents(from: record) else { return .cancelled }
            record.session.lastAgentOutput = record.output.fullOutput()
            let commitResult = await commitTabContextForAgent(record: record)
            let terminalOutcome: ContextBuilderRunTerminalOutcome = if commitResult.outcome == .committed,
                                                                       !acceptsEvents(from: record)
            {
                .cancelled
            } else {
                Self.terminalOutcome(forContextCommitResult: commitResult)
            }
            #if DEBUG
                await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                    runID: runID,
                    event: "context_builder.final_terminal_classification",
                    connectionID: record.finalContextConnectionIDForDiagnostics,
                    fields: [
                        "commit_outcome": String(describing: commitResult.outcome),
                        "terminal_outcome": String(describing: terminalOutcome)
                    ]
                )
            #endif
            return terminalOutcome
        }
    }
}
