import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension AgentModeViewModel {
    /// Current tab ID from promptManager
    var currentTabID: UUID? {
        #if DEBUG
            if let test_currentTabIDOverride {
                return test_currentTabIDOverride
            }
        #endif
        return promptManager?.activeComposeTabID
    }

    #if DEBUG
        @discardableResult
        func debugBeginSidebarDeleteRequest(tabID: UUID, source: String, reason: String? = nil) -> UUID {
            let sessionID = boundSessionID(for: tabID)
            let wasRunning = sessions[tabID]?.runState.isActive == true
            return perfRecorder.beginSidebarDelete(
                AgentPerfSidebarDeleteBeginContext(
                    tabID: tabID,
                    sessionID: sessionID,
                    source: source,
                    reason: reason,
                    wasCurrentTab: currentTabID == tabID,
                    wasRunning: wasRunning,
                    isMCPControlled: mcpControlledTabIDs.contains(tabID)
                )
            )
        }
    #endif

    var sidebarContentFingerprintTabs: [ComposeTabState] {
        promptManager?.currentComposeTabs ?? workspaceManager?.activeWorkspace?.composeTabs ?? []
    }

    /// Active session for the current tab
    var activeSession: TabSession? {
        guard let tabID = currentTabID else { return nil }
        return sessions[tabID]
    }

    func scopedActiveTranscriptPresentation(for tabID: UUID?) -> AgentTranscriptPresentationSnapshot {
        guard let tabID,
              activeTranscriptPresentation.tabID == tabID
        else {
            return loadingTranscriptPresentationSnapshot(tabID: tabID, revision: 0)
        }
        return activeTranscriptPresentation
    }

    @MainActor
    func rawToolResultPayloadForRendering(tabID: UUID?, itemID: UUID) -> String? {
        let resolvedTabID = tabID
            ?? activeTranscriptPresentation.tabID
            ?? currentTabID
        guard let resolvedTabID,
              let payload = sessions[resolvedTabID]?.ephemeralToolResultPayloadByItemID[itemID],
              !payload.isEmpty
        else {
            return nil
        }
        return payload
    }

    func isActiveTranscriptPresentationHydrated(for tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return activeTranscriptPresentation.tabID == tabID
            && activeTranscriptPresentation.bindingsHydrated
    }

    func activeTranscriptPresentationRevision(for tabID: UUID?) -> Int {
        guard let tabID,
              activeTranscriptPresentation.tabID == tabID
        else {
            return 0
        }
        return activeTranscriptPresentation.revision
    }

    var activeTranscriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot {
        activeSession?.transcriptAnalyticsSnapshot ?? .init(selectedAgent: selectedAgent)
    }

    func modelMentionCandidates(selectedAgent: AgentProviderKind?) -> [AgentModelTagCandidate] {
        guard let settings = promptManager?.apiSettingsViewModel else { return [] }
        let availability = settings.agentAvailability
        return AgentModelTagSnapshotBuilder.buildCandidates(
            availableAgents: availableAgents, selectedAgent: selectedAgent,
            modelOptions: { agent, variants in
                guard AgentModelCatalog.isAgentAvailable(agent, availability: availability) else { return [] }
                return codexCoordinator.modelOptions(
                    for: agent, availability: availability, codexDynamicModels: codexDynamicModels,
                    includeClaudeEffortVariants: variants
                )
            },
            oracleModels: settings.availableModels,
            isOracleModelAvailable: settings.oracleModelIsAvailable
        )
    }

    func modelOptions(
        for agentKind: AgentProviderKind,
        includeClaudeEffortVariants: Bool = true
    ) -> [AgentModelOption] {
        guard AgentModelCatalog.isAgentAvailable(agentKind, availability: agentAvailabilityContext) else { return [] }
        return codexCoordinator.modelOptions(
            for: agentKind,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            includeClaudeEffortVariants: includeClaudeEffortVariants
        )
    }

    func selectModel(rawModel: String) {
        if rawModel == selectedModelRaw, selectedAgent.usesClaudeTooling,
           let session = activeSession, canSelectModel(rawModel, for: session),
           let effort = ClaudeModelSpecifier(raw: rawModel).explicitEffortLevel
        {
            setClaudeEffortLevel(effort)
        }
        selectedModelRaw = rawModel
    }

    func canMutateCursorComposerModel(expectedSession: TabSession?, expectedTabID: UUID?) -> Bool {
        guard let expectedSession, let session = activeSession,
              session === expectedSession, session.tabID == expectedTabID,
              !session.runState.isActive, !isMCPControlled(tabID: session.tabID)
        else { return false }
        return canSelectAgentInCurrentChat(.cursor)
    }

    func selectACPModelParameter(
        _ target: ACPModelParameterSelection,
        openCodeDiscoveryKey: OpenCodeACPModelParameterKey? = nil
    ) {
        guard let providerID = selectedAgent.acpProviderID,
              providerID == target.providerID,
              let session = activeSession,
              !session.runState.isActive,
              !isMCPControlled(tabID: session.tabID)
        else { return }

        // OpenCode selections must carry a live demand-scoped observation: the click is valid
        // only against the exact (workspace, model) the displayed metadata came from. A missing
        // or mismatched key rejects (never retargets). Cursor uses its static catalogue and
        // needs no such authority.
        let openCodeParameters: OpenCodeACPModelParameterSnapshot?
        let openCodeAuthorityWorkspace: String?
        if providerID == .openCode {
            let observation = openCodeModelParameterObservation
            guard let openCodeDiscoveryKey,
                  let currentObservation = observation,
                  openCodeDiscoveryKey == currentObservation.key,
                  // The click is valid only against the authority derived by the SAME single
                  // operation the projection used. A resolution that now fails returns nil and
                  // rejects; a resolved key (which may legitimately hold workspacePath: nil)
                  // must match the observation's key exactly.
                  openCodeDiscoveryKey == openCodeParameterDiscoveryKey(session: session, modelRaw: selectedModelRaw)
            else { return }
            openCodeParameters = currentObservation
            openCodeAuthorityWorkspace = currentObservation.key.workspacePath
        } else {
            openCodeParameters = nil
            openCodeAuthorityWorkspace = nil
        }

        guard let parameterSet = ACPModelParameterResolver.parameterSet(
            providerID: providerID,
            selectedModelRaw: selectedModelRaw,
            workspacePath: providerID == .openCode
                ? openCodeAuthorityWorkspace
                : (try? effectiveWorkspacePath(for: session)) ?? workspacePathProvider(),
            openCodeParameters: openCodeParameters
        )
        else { return }
        guard ACPModelParameterIdentity.canonicalBaseModelRaw(target.baseModelRaw, providerID: providerID)
            == ACPModelParameterIdentity.canonicalBaseModelRaw(selectedModelRaw, providerID: providerID)
        else { return }
        guard let definition = parameterSet.definition(configID: target.configID),
              let choice = definition.choice(matching: target.valueRaw)
        else { return }

        let selection = ACPModelParameterSelection(
            providerID: providerID,
            baseModelRaw: parameterSet.baseModelRaw,
            kind: definition.kind,
            configID: definition.configID,
            valueRaw: choice.rawValue
        )
        session.recordAcceptedACPModelParameterWrite([selection])
        let updatedSelections = ACPModelParameterSelection.normalized(
            session.acpModelParameterSelections + [selection]
        )
        guard updatedSelections != session.acpModelParameterSelections else { return }
        session.acpModelParameterSelections = updatedSelections
        session.isDirty = true
        persistenceRuntime.scheduleSave(for: session.tabID)
        syncComposerUIState()
        syncRunInteractionUIState()
    }

    func clearCursorModelParameter(_ identity: ACPModelParameterIdentity) {
        guard selectedAgent == .cursor, identity.providerID == .cursor,
              identity.canonicalBaseModelRaw == ACPModelParameterIdentity.canonicalBaseModelRaw(selectedModelRaw, providerID: .cursor),
              let session = activeSession, !session.runState.isActive,
              !isMCPControlled(tabID: session.tabID)
        else { return }
        var clearedModel: String?
        if let specifier = try? CursorAIModelCatalog.ModelSpecifier(raw: selectedModelRaw), !specifier.overrides.isEmpty,
           let definition = ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: selectedModelRaw)?.definition(kind: identity.kind)
        {
            clearedModel = specifier.replacing(configID: definition.configID, valueRaw: nil)
        }
        session.recordAcceptedACPModelParameterWrite(ACPModelParameterResolver.effectiveSelections(providerID: .cursor, selectedModelRaw: selectedModelRaw, persistedSelections: session.acpModelParameterSelections).filter { $0.identity == identity })
        let updated = session.acpModelParameterSelections.filter { $0.identity != identity }
        guard updated != session.acpModelParameterSelections || (clearedModel != nil && clearedModel != selectedModelRaw) else { return }
        if let clearedModel {
            // Removing an override is not a new model selection. Preserve the same base model
            // even if connectivity changed while this menu was open.
            isRestoringState = true
            selectedModelRaw = clearedModel
            isRestoringState = false
            session.selectedModelRaw = clearedModel
            persistLastUsedModelIfNeeded(agent: .cursor, modelRaw: clearedModel)
        }
        session.acpModelParameterSelections = updated
        session.isDirty = true
        persistenceRuntime.scheduleSave(for: session.tabID)
        syncComposerUIState()
        syncRunInteractionUIState()
    }

    /// Persist the last-used model for a given agent to UserDefaults.
    private static func persistModelForAgent(agentRaw: String, modelRaw: String) {
        var dict = UserDefaults.standard.dictionary(forKey: lastUsedModelsByAgentKey) as? [String: String] ?? [:]
        dict[agentRaw] = modelRaw
        UserDefaults.standard.set(dict, forKey: lastUsedModelsByAgentKey)
    }

    /// Read the last-used model for a given agent from UserDefaults.
    private static func lastUsedModelRaw(forAgentRaw agentRaw: String) -> String? {
        let dict = UserDefaults.standard.dictionary(forKey: lastUsedModelsByAgentKey) as? [String: String]
        return dict?[agentRaw]
    }

    func remoteDefaultSelection(
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]? = nil
    ) -> AgentSessionResolvedConfiguration {
        let savedAgentRaw = UserDefaults.standard.string(forKey: Self.lastUsedAgentKey)
        let savedModelRaw = savedAgentRaw.flatMap { Self.lastUsedModelRaw(forAgentRaw: $0) }
        let normalized = normalizedSelection(agentRaw: savedAgentRaw, modelRaw: savedModelRaw)
        let discoveryAgent = discoveryAgents?[normalized.agent] ?? remoteSelectableDiscoveryAgent(for: normalized.agent)
        let discoveryModel = discoveryAgent.flatMap {
            Self.discoveryModel(matching: normalized.modelRaw, in: $0)
        }
        let preferredEffort = normalized.agent == .codexExec
            ? CodexAgentToolPreferences.lastUsedReasoningEffort(forModelRaw: normalized.modelRaw)?.rawValue
            : nil
        return AgentSessionResolvedConfiguration(
            agentRaw: normalized.agent.rawValue,
            modelRaw: discoveryModel?.id ?? normalized.modelRaw,
            reasoningEffortRaw: discoveryModel.flatMap {
                try? Self.resolveRemoteReasoningEffort(for: $0, agent: normalized.agent, currentEffort: preferredEffort)
            }
        )
    }

    /// Read the defaults used by a fresh window without borrowing a historical foreground tab.
    /// Catalog inputs may come from a donor, but this function never changes its selection.
    static func freshComposerSelection(
        defaults: UserDefaults = .standard,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> AgentModelCatalog.NormalizedAgentSelection {
        let agent = defaults.string(forKey: lastUsedAgentKey) ?? AgentProviderKind.claudeCode.rawValue
        let models = defaults.dictionary(forKey: lastUsedModelsByAgentKey) as? [String: String]
        return AgentModelCatalog.normalizeSelection(
            agentRaw: agent, modelRaw: models?[agent], availability: availability,
            codexDynamicModels: codexDynamicModels, preserveUnavailableAgent: true
        )
    }

    func restoreLastUsedAgentSelectionIfNeeded() {
        guard let savedAgentRaw = UserDefaults.standard.string(forKey: Self.lastUsedAgentKey) else { return }
        let savedModelRaw = Self.lastUsedModelRaw(forAgentRaw: savedAgentRaw)
        let normalized = normalizedSelection(
            agentRaw: savedAgentRaw,
            modelRaw: savedModelRaw,
            preserveUnavailableAgent: true
        )
        isRestoringState = true
        selectedAgent = normalized.agent
        selectedModelRaw = normalized.modelRaw
        isRestoringState = false
    }

    func persistLastUsedModelIfNeeded(agent: AgentProviderKind, modelRaw: String) {
        guard usesProductionAgentDefaultsAndModelPolling else { return }
        guard shouldPersistLastUsedModel(agent: agent, modelRaw: modelRaw) else { return }
        Self.persistModelForAgent(agentRaw: agent.rawValue, modelRaw: modelRaw)
    }

    private func shouldPersistLastUsedModel(agent: AgentProviderKind, modelRaw: String) -> Bool {
        true
    }

    func selectReasoningEffort(_ effort: CodexReasoningEffort?) {
        selectedReasoningEffortRaw = effort?.rawValue
    }

    func reasoningEffortOptionsForCurrentSelection() -> [CodexReasoningEffort] {
        codexCoordinator.reasoningEffortOptions(
            forModelRaw: selectedModelRaw,
            agentKind: selectedAgent,
            precomputedOptions: cachedCollapsedCodexOptions.isEmpty ? nil : cachedCollapsedCodexOptions
        )
    }

    func updateCodexDynamicModels(_ models: [CodexAppServerClient.RemoteModel]) {
        if codexDynamicModels != models {
            codexDynamicModels = models
            // Rebuild the collapsed option cache eagerly (off the render path) so
            // that reasoningEffortOptionsForCurrentSelection() is cheap in SwiftUI bodies.
            cachedCollapsedCodexOptions = codexCoordinator.modelOptions(
                for: .codexExec,
                codexDynamicModels: models
            )
            syncComposerUIState()
        }
        // Note: Registry updates are owned exclusively by CodexModelPollingService.
        // Do NOT call AgentModelCatalogRuntime.shared.codexRegistry.updateLiveModels() here.
    }

    func applyCodexSelectionToBindings(modelRaw: String, reasoningEffortRaw: String?) {
        let wasRestoring = isRestoringState
        isRestoringState = true
        selectedModelRaw = modelRaw
        selectedReasoningEffortRaw = reasoningEffortRaw
        isRestoringState = wasRestoring
        syncComposerUIState()
    }

    func setAgentRunActive(_ tabID: UUID, isActive: Bool) {
        let session = session(for: tabID, createIfNeeded: false)
        if let session { AgentSessionPresentationRuntime.applyRunActivity(to: session, isActive: isActive) }
        publishAgentRunActivity(tabID: tabID, session: session, isActive: isActive)
    }

    fileprivate func publishAgentRunActivity(tabID: UUID, session: TabSession?, isActive: Bool) {
        if isActive {
            tabsWithActiveAgentRun.insert(tabID)
            // A new/resumed run clears any stale "completed in background"
            // badge the user hasn't acknowledged yet. The run-state transition
            // observer also handles this on .running, but some provider paths
            // call setAgentRunActive(true) before session.runState has been
            // observed by the sidebar — clearing here keeps the two in sync.
            acknowledgeSidebarRunAttention(tabID: tabID)
        } else {
            tabsWithActiveAgentRun.remove(tabID)
            // Intentionally do NOT clear/mark attention here. Provider paths
            // sometimes call setAgentRunActive(false) before session.runState
            // has been mutated to its terminal/waiting value — detection must
            // happen from the run-state transition observer instead, which
            // runs when the new runState is actually visible on the session.
        }
        publishActiveAgentRunStartedAt(for: tabID, session: session)
        syncComposerUIState()
    }

    /// Applies run-activity projection only to the exact supplied session.
    /// A recycled tab identifier must not let a predecessor update its successor.
    func setAgentRunActive(_ session: TabSession, isActive: Bool) {
        AgentSessionPresentationRuntime.applyRunActivity(to: session, isActive: isActive)
        guard sessions[session.tabID] === session else { return }
        publishAgentRunActivity(tabID: session.tabID, session: session, isActive: isActive)
    }

    func synchronizeRunPresentationAttachments(previous: [UUID: TabSession]) {
        for (tabID, session) in previous where sessions[tabID] !== session {
            let identity = ObjectIdentifier(session)
            if let attachment = runPresentationAttachments.removeValue(forKey: identity) {
                runtimeSessionStore.presentation.detach(attachment)
            }
            bannerObservationsBySessionID.removeValue(forKey: identity)?.cancel()
            if sessions[tabID] == nil {
                ui.sessionBanners.clear(tabID: tabID)
            }
        }
        for session in sessions.values {
            let identity = ObjectIdentifier(session)
            if bannerObservationsBySessionID[identity] == nil {
                bannerObservationsBySessionID[identity] = session.observeBannerStateChanges { [weak self, weak session] in
                    guard let self, let session, sessions[session.tabID] === session else { return }
                    syncSessionBannersUIState(for: session)
                }
            }
            syncSessionBannersUIState(for: session)
        }
        guard !hasPreparedForWindowClose, !hasDetachedClosingPresentation else { return }
        let host = runtimeHost
        host.scope.installDetachedNotificationSink(routeID: host.routeID)
        attachRunPresentations(sessions.values.lazy.filter { previous[$0.tabID] !== $0 }, host: host)
    }

    func syncSessionBannersUIState(for session: TabSession) {
        let restoration: AgentSessionBannerUIStore.RestorationBanner? = {
            let readiness = session.qualifiedRestorationReadiness
            guard !readiness.isAuthoritative else { return nil }
            if let terminalFailure = readiness.terminalFailure {
                return .init(
                    tabID: session.tabID,
                    kind: terminalFailure == .missingPayload ? .missingPayload : .restorationFailed
                )
            }
            if readiness.isInterrupted {
                return .init(tabID: session.tabID, kind: .restorationInterrupted)
            }
            guard let creation = session.creationState,
                  !session.isSavingInitialConfiguration,
                  session.composerStartCancellation == nil
            else { return nil }
            switch creation.phase {
            case .preparing:
                return nil
            case .readyToPersist:
                return .init(tabID: session.tabID, kind: .creationReadyToPersist)
            case let .failedBeforeConfiguration(message):
                return .init(tabID: session.tabID, kind: .creationFailed(message))
            }
        }()

        let providerSwitchHandover: AgentSessionBannerUIStore.ProviderSwitchHandover? = {
            guard session.pendingHandoff.providerSwitchDelivery != nil else { return nil }
            let unconfirmedName = AgentSessionLinkDeliveryReadiness.providerSwitchUnconfirmed(session)
                ? session.selectedAgent.displayName
                : nil
            return .init(
                unconfirmedProviderDisplayName: unconfirmedName,
                discardDisabled: providerSwitchDiscardBlocker(session) != nil
            )
        }()

        let claudeOverflow: AgentSessionBannerUIStore.ClaudeOverflowBanner? = {
            let bindingToken = session.currentRestorationBindingToken
            if session.pendingHandoff.awaitsLocalClaudeOverflowInput {
                return .init(tabID: session.tabID, bindingToken: bindingToken, kind: .awaitsLocalInput)
            }
            guard let hold = session.activeClaudeContextAutoWakeHold,
                  session.providerSessionID != nil
            else { return nil }
            if session.selfCompactState.active?.claudeOverflowHoldID == hold.id {
                return .init(tabID: session.tabID, bindingToken: bindingToken, kind: .recoveringSelfCompact)
            }
            return .init(
                tabID: session.tabID,
                bindingToken: bindingToken,
                kind: .readyToContinueFresh(
                    holdID: hold.id,
                    actionDisabled: session.runState.isActive || session.selfCompactState.active != nil
                )
            )
        }()

        ui.sessionBanners.update(
            for: session.tabID,
            banners: .init(
                tabID: session.tabID,
                restoration: restoration,
                providerSwitchHandover: providerSwitchHandover,
                claudeOverflow: claudeOverflow
            )
        )
    }

    /// A managed lane or saved writer can be installed directly in the host between
    /// workspace adoptions. Only a local visit to its own carrier may pick it up.
    func attachSelectedHostWriterIfNeeded(_ session: TabSession) {
        let host = runtimeHost
        guard runPresentationAttachments[ObjectIdentifier(session)] == nil,
              isAgentModeActive, currentTabID == session.tabID, sessions[session.tabID] === session,
              !hasPreparedForWindowClose, !hasDetachedClosingPresentation, !isAwaitingWorkspaceAdoption,
              !host.scope.isRetiring, let activation = host.workspaceActivation, activation.retainedCarrierSessionID == nil,
              session.parentSessionID == nil, let sessionID = session.activeAgentSessionID,
              let workspaceID = workspaceManager?.activeWorkspaceID, workspaceID == activation.key.owner.workspaceID,
              session.persistentSessionBindingIdentity?.workspaceID == workspaceID,
              let carrier = workspaceManager?.uniqueSessionCarrier(tabID: session.tabID, workspaceID: workspaceID),
              carrier.stashedTabID == nil, carrier.tab.activeAgentSessionID == sessionID,
              session.qualifiedRestorationReadiness.isAuthoritative,
              (try? host.scope.admit(session: session, expectedWorkspaceID: workspaceID)) != nil else { return }
        attachRunPresentations([session], host: host)
    }

    private func attachRunPresentations(_ candidates: some Sequence<TabSession>, host: AgentSessionRuntimeHost) {
        for session in candidates {
            let tabID = session.tabID
            let presenter = AgentModeSessionPresenter(
                viewModel: self,
                host: host,
                session: session,
                workspaceOwner: sessionIndexOwner
            )
            let identity = ObjectIdentifier(session)
            if let activation = host.workspaceActivation, let sessionID = session.activeAgentSessionID {
                guard let destination = sessionIndexOwner,
                      destination.workspaceID == activation.key.owner.workspaceID,
                      !host.scope.presentation.hasPresenter(for: session),
                      case let .unique(writer) = host.scope.resolveWriter(sessionID: sessionID),
                      writer.scope === host.scope, writer.session === session
                else { continue }
                let writerIdentity = writer.identity
                if let attachment = host.scope.presentation.attachCurrent(
                    session, presenter: presenter, isDestinationCurrent: { [weak self, weak host, weak session] in
                        guard let self, let host, let session, runtimeHost === host,
                              !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
                              sessions[tabID] === session, sessionIndexStore.isOwnerCurrent(destination),
                              host.workspaceActivation?.owns(scope: host.scope, route: host.route) == true,
                              host.scope.holdsPresentationIncarnation(of: writerIdentity, session: session)
                        else { return false }
                        return true
                    }, seed: { [weak self] session in
                        self?.seedAttachedRunPresentation(session)
                    }
                ) {
                    runPresentationAttachments[identity] = attachment
                }
            } else {
                runPresentationAttachments[identity] = host.scope.presentation.attach(session, presenter: presenter)
            }
        }
    }

    private func seedAttachedRunPresentation(_ session: TabSession) {
        let tabID = session.tabID
        if session.runState.isActive { tabsWithActiveAgentRun.insert(tabID) }
        else { tabsWithActiveAgentRun.remove(tabID) }
        if session.mcpControlContext != nil { mcpControlledTabIDs.insert(tabID) }
        else { mcpControlledTabIDs.remove(tabID) }
        publishActiveAgentRunStartedAt(for: tabID, session: session)
        publishDerivedTranscriptState(for: session)
    }

    func detachRunPresentation() {
        for attachment in runPresentationAttachments.values {
            runtimeSessionStore.presentation.detach(attachment)
        }
        runPresentationAttachments.removeAll()
        for observation in bannerObservationsBySessionID.values {
            observation.cancel()
        }
        bannerObservationsBySessionID.removeAll()
    }

    func publishActiveAgentRunStartedAt(for tabID: UUID, session: TabSession?) {
        let nextStartedAt = session?.activeAgentRunStartedAt
        if tabID == currentTabID, activeAgentRunStartedAt != nextStartedAt {
            activeAgentRunStartedAt = nextStartedAt
        }
    }

    func modelDisplayName(
        rawModel: String,
        agentKind: AgentProviderKind
    ) -> String {
        codexCoordinator.selectedModelDisplayName(
            rawModel: rawModel,
            agentKind: agentKind,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    func inputBarModelDisplayName(
        rawModel: String,
        agentKind: AgentProviderKind
    ) -> String {
        AgentModelCatalog.displayName(
            for: rawModel,
            agentKind: agentKind,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            includeEffortSuffix: false
        )
    }

    var agentAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        promptManager?.apiSettingsViewModel?.agentModeAvailabilityContext ?? .current
    }

    var modelRouterAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        promptManager?.apiSettingsViewModel?.modelRouterAvailabilityContext ?? .current
    }

    var hasAvailableAgentProviders: Bool {
        !availableAgents.isEmpty
    }

    var isSelectedAgentAvailable: Bool {
        AgentModelCatalog.isAgentAvailable(selectedAgent, availability: agentAvailabilityContext)
    }

    var canSendWithCurrentProvider: Bool {
        isSelectedAgentAvailable
            && !(selectedAgent == .codexExec && CodexManagedSessionFence.shared.isFenced)
    }

    var unavailableSelectedAgentMessage: String? {
        guard !isSelectedAgentAvailable else { return nil }
        return unavailableAgentMessage(for: selectedAgent)
    }

    func unavailableAgentMessage(for agent: AgentProviderKind) -> String {
        if hasAvailableAgentProviders {
            return "\(agent.displayName) is not connected. Fork or start a new chat to switch providers, or connect it in Settings."
        }
        return "Connect a CLI provider in Settings before starting Agent Mode."
    }

    func isModelRawValid(
        _ rawModel: String,
        for agent: AgentProviderKind
    ) -> Bool {
        AgentModelCatalog.isValid(
            rawModel: rawModel,
            for: agent,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    func defaultModelRaw(for agent: AgentProviderKind) -> String {
        AgentModelCatalog.defaultModelRaw(for: agent, availability: agentAvailabilityContext, codexDynamicModels: codexDynamicModels)
    }

    func normalizedSelection(
        agentRaw: String?,
        modelRaw: String?,
        preserveUnavailableAgent: Bool = false
    ) -> AgentModelCatalog.NormalizedAgentSelection {
        AgentModelCatalog.normalizeSelection(
            agentRaw: agentRaw,
            modelRaw: modelRaw,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            preserveUnavailableAgent: preserveUnavailableAgent
        )
    }

    func refreshAvailableAgents() {
        availableAgents = AgentModelCatalog.selectableAgents(availability: agentAvailabilityContext)
        syncComposerUIState()
    }

    func handleAgentProviderAvailabilityChanged() {
        refreshAvailableAgents()
        if let activeSession,
           activeSession.runState.isActive || activeSession.isProviderSelectionLocked
        {
            return
        }
        let normalized = normalizedSelection(agentRaw: selectedAgent.rawValue, modelRaw: selectedModelRaw)
        guard normalized.agent != selectedAgent || normalized.modelRaw.caseInsensitiveCompare(selectedModelRaw) != .orderedSame else {
            return
        }
        isRestoringState = true
        selectedAgent = normalized.agent
        selectedModelRaw = normalized.modelRaw
        isRestoringState = false
        if let session = activeSession {
            session.selectedAgent = normalized.agent
            session.selectedModelRaw = normalized.modelRaw
            codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: false)
            persistenceRuntime.scheduleSave(for: session.tabID)
        }
        updateDynamicModelPolling()
        syncAllActiveUIState()
    }

    func updateDynamicModelPolling(startCursorPolling: Bool = true) {
        guard usesProductionAgentDefaultsAndModelPolling else { return }
        updateCodexModelPolling()
        updateOpenCodeModelPolling()
        updateCursorModelPolling(startPolling: startCursorPolling)
        updateGrokBuildModelPolling(startPolling: startCursorPolling)
        updateAntigravityModelPolling(startPolling: startCursorPolling)
    }

    func updateCodexModelPolling() {
        guard usesProductionAgentDefaultsAndModelPolling, selectedAgent == .codexExec,
              !hasPreparedForWindowClose, !hasDetachedClosingPresentation
        else {
            stopCodexModelsSubscription()
            return
        }
        guard codexModelsSubscriptionTask == nil else { return }
        codexModelsSubscriptionTask = Task { [weak self] in
            let stream = await CodexModelPollingService.shared.subscribe()
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { return }
                guard snapshot.isAuthorizedForPublication, selectedAgent == .codexExec else { continue }
                updateCodexDynamicModels(snapshot.models)
                if let session = activeSession, session.selectedAgent == .codexExec {
                    codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: true) { model, effort in
                        guard self.activeSession === session else { return }
                        self.applyCodexSelectionToBindings(modelRaw: model, reasoningEffortRaw: effort)
                    }
                }
            }
        }
    }

    func stopCodexModelsSubscription() {
        codexModelsSubscriptionTask?.cancel()
        codexModelsSubscriptionTask = nil
    }

    private func updateOpenCodeModelPolling() {
        if selectedAgent == .openCode {
            startOpenCodeModelsSubscriptionIfNeeded()
        } else {
            stopOpenCodeModelsSubscription()
        }
    }

    private func makeACPModelsSubscription(
        for agent: AgentProviderKind,
        subscribe: @escaping @Sendable (String?) async -> AsyncStream<some Sendable>
    ) -> Task<Void, Never> {
        let workspacePath = workspacePathProvider()
        return Task { [weak self, workspacePath] in
            let stream = await subscribe(workspacePath)
            for await _ in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    acpDynamicModelRevision &+= 1
                    syncSelectedACPModelFromRegistryIfNeeded(for: agent)
                    syncComposerUIState()
                }
            }
        }
    }

    private func startOpenCodeModelsSubscriptionIfNeeded() {
        guard openCodeModelsSubscriptionTask == nil else { return }
        openCodeModelsSubscriptionTask = makeACPModelsSubscription(for: .openCode) { workspacePath in
            await OpenCodeACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    func stopOpenCodeModelsSubscription() {
        openCodeModelsSubscriptionTask?.cancel()
        openCodeModelsSubscriptionTask = nil
        cancelOpenCodeModelParameterObservation()
    }

    // MARK: - Demand-scoped OpenCode model-parameter observation

    //
    // The view model (not the polling actor) owns interest in the composer's displayed target.
    // Reconcile before publishing committed composer state, including restored bindings and
    // automatic model adoption. An unchanged tab + canonical discovery key keeps its subscription;
    // a changed target cancels + clears synchronously before acquisition. Deliveries must still
    // match the captured target and generation, so stale streams cannot overwrite newer state.
    //
    // The workspace key uses the same source that builds that tab's run request
    // (`effectiveWorkspacePath(for:)` — worktree bindings with the workspace fallback), not the
    // polling service's preferred workspace.
    //
    // Acquisition, the projection, and the setter all derive their authority through ONE
    // operation (`openCodeParameterDiscoveryKey`), so they can never disagree: a resolution
    // failure returns no key and every consumer withholds authority identically, while a
    // resolved key may legitimately carry `workspacePath: nil` (no binding, no fallback)
    // without being confused with "resolution failed".

    /// The single authority derivation for OpenCode model-parameter acquisition, rendering, and
    /// selection. Returns `nil` when the session's effective workspace fails to resolve —
    /// withholding authority rather than discovering from a fallback root — so a failed
    /// resolution is never collapsed into the (legitimate) nil-workspace key. A non-nil key is a
    /// successful resolution that may still hold `workspacePath: nil` as a distinct context.
    /// Internal (not `private`) so the `+ComposerUI` extension can project the same key.
    func openCodeParameterDiscoveryKey(session: TabSession?, modelRaw: String) -> OpenCodeACPModelParameterKey? {
        let workspacePath: String?
        if let session {
            do {
                workspacePath = try effectiveWorkspacePath(for: session)
            } catch {
                return nil
            }
        } else {
            workspacePath = workspacePathProvider()
        }
        return OpenCodeACPModelParameterKey(workspacePath: workspacePath, modelRaw: modelRaw)
    }

    func reconcileOpenCodeModelParameterObservation() {
        guard usesProductionAgentDefaultsAndModelPolling, !isRestoringState else { return }
        // The catalogue subscription owns the polling lifetime. Composer refreshes after a
        // stop (mode exit, workspace switch, window close) must not restart discovery.
        guard openCodeModelsSubscriptionTask != nil,
              selectedAgent == .openCode,
              let tabID = currentTabID,
              // Trim to agree with the probe view, which trims before building its key. A
              // whitespace-only model would otherwise pass here and fail inside discovery,
              // leaving the control silently absent rather than unavailable.
              !selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let key = openCodeParameterDiscoveryKey(session: sessions[tabID], modelRaw: selectedModelRaw)
        else {
            cancelOpenCodeModelParameterObservation()
            return
        }
        guard openCodeModelParameterObservationTarget?.tabID != tabID
            || openCodeModelParameterObservationTarget?.key != key
        else { return }

        cancelOpenCodeModelParameterObservation()
        openCodeModelParameterObservationTarget = (tabID, key)
        let generation = openCodeModelParameterObservationGeneration
        let modelRaw = selectedModelRaw
        let workspacePath = key.workspacePath
        let streamProvider = openCodeModelParameterStreamProvider
        openCodeModelParameterObservationTask = Task { [weak self, workspacePath, modelRaw] in
            let stream = await streamProvider(workspacePath, modelRaw)
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                let matches = await MainActor.run { [weak self] () -> Bool in
                    guard let self,
                          openCodeModelParameterObservationGeneration == generation,
                          currentTabID == tabID,
                          selectedAgent == .openCode,
                          openCodeModelParameterObservationTarget?.key == key
                    else { return false }
                    // Same construction as acquisition: a resolved key (possibly nil-workspace)
                    // matches; a resolution that would now fail yields no key and rejects.
                    guard snapshot.key == key,
                          key == openCodeParameterDiscoveryKey(session: sessions[tabID], modelRaw: selectedModelRaw)
                    else { return false }
                    openCodeModelParameterObservation = snapshot
                    return true
                }
                // A rejected delivery rejects only this snapshot, never the subscription. The
                // loop's exit conditions are cancellation and stream termination (checked
                // above); a stale task exits via `guard !Task.isCancelled` on the next event, so
                // `continue` leaks nothing. Using `return` here would let one stray or late
                // foreign snapshot permanently kill an otherwise unchanged subscription.
                guard matches else { continue }
                await MainActor.run { [weak self] in
                    self?.syncComposerUIState()
                }
            }
        }
    }

    private func cancelOpenCodeModelParameterObservation() {
        openCodeModelParameterObservationTarget = nil
        openCodeModelParameterObservationTask?.cancel()
        openCodeModelParameterObservationTask = nil
        openCodeModelParameterObservation = nil
        openCodeModelParameterObservationGeneration &+= 1
    }

    #if DEBUG
        /// Test support: install a demand-scoped OpenCode model-parameter observation directly,
        /// synchronously, bypassing the async subscription stream. Picker/selection tests use
        /// this to drive `acpModelParameterControls` and the setter without a live ACP process.
        /// `nil` clears any observation.
        func test_setOpenCodeModelParameterObservation(_ observation: OpenCodeACPModelParameterSnapshot?) {
            cancelOpenCodeModelParameterObservation()
            openCodeModelParameterObservation = observation
            // Stamp the observation's identity so a later composer publish reconciles to a no-op
            // instead of cancelling the injection. Without this the seam only survives while
            // production polling happens to be disabled — an invariant every test using it would
            // otherwise have to know and preserve.
            if let observation, let tabID = currentTabID {
                openCodeModelParameterObservationTarget = (tabID, observation.key)
            }
        }
    #endif

    private func updateCursorModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .cursor else {
            stopCursorModelsSubscription()
            return
        }
        guard startPolling,
              AgentModelCatalog.isAgentAvailable(.cursor, availability: agentAvailabilityContext)
        else {
            return
        }
        startCursorModelsSubscriptionIfNeeded()
    }

    private func startCursorModelsSubscriptionIfNeeded() {
        guard cursorModelsSubscriptionTask == nil else { return }
        cursorModelsSubscriptionTask = makeACPModelsSubscription(for: .cursor) { workspacePath in
            await CursorACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    func stopCursorModelsSubscription() {
        cursorModelsSubscriptionTask?.cancel()
        cursorModelsSubscriptionTask = nil
    }

    private func updateGrokBuildModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .grokBuild else {
            stopGrokBuildModelsSubscription()
            return
        }
        guard startPolling,
              AgentModelCatalog.isAgentAvailable(.grokBuild, availability: agentAvailabilityContext)
        else {
            return
        }
        startGrokBuildModelsSubscriptionIfNeeded()
    }

    private func startGrokBuildModelsSubscriptionIfNeeded() {
        guard grokBuildModelsSubscriptionTask == nil else { return }
        grokBuildModelsSubscriptionTask = makeACPModelsSubscription(for: .grokBuild) { workspacePath in
            await GrokBuildACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    private func stopGrokBuildModelsSubscription() {
        grokBuildModelsSubscriptionTask?.cancel()
        grokBuildModelsSubscriptionTask = nil
    }

    private func updateAntigravityModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .antigravity else { antigravityModelsSubscriptionTask?.cancel()
            antigravityModelsSubscriptionTask = nil
            return
        }
        guard startPolling, AgentModelCatalog.isAgentAvailable(.antigravity, availability: agentAvailabilityContext) else { return }
        guard antigravityModelsSubscriptionTask == nil else { return }
        antigravityModelsSubscriptionTask = makeACPModelsSubscription(for: .antigravity) { workspacePath in
            await AntigravityACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    private func syncSelectedACPModelFromRegistryIfNeeded(for agent: AgentProviderKind) {
        guard Self.shouldAdoptDiscoveredPreferredModel(for: agent) else { return }
        guard selectedAgent == agent,
              let providerID = agent.acpProviderID,
              let snapshot = AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: providerID),
              let preferredModelRaw = snapshot.preferredModelRaw
        else {
            return
        }

        let trimmedSelection = selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedIsDefault = trimmedSelection.isEmpty
            || trimmedSelection.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
        let selectedOption = snapshot.option(matching: selectedModelRaw)
        let selectedIsPlaceholder = selectedIsDefault || selectedOption?.isPlaceholderDefault == true
        guard selectedIsPlaceholder else { return }
        guard selectedModelRaw.caseInsensitiveCompare(preferredModelRaw) != .orderedSame else { return }

        isRestoringState = true
        selectedModelRaw = preferredModelRaw
        if let session = activeSession, session.selectedAgent == agent {
            session.selectedModelRaw = preferredModelRaw
            codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: true)
            persistenceRuntime.scheduleSave(for: session.tabID)
        }
        isRestoringState = false
        persistLastUsedModelIfNeeded(agent: agent, modelRaw: preferredModelRaw)
    }

    private nonisolated static func shouldAdoptDiscoveredPreferredModel(
        for agent: AgentProviderKind
    ) -> Bool {
        // Grok's default sends no model mutation. Cursor's release catalog is the
        // selection authority, while discovery only reconciles runtime capabilities.
        agent != .grokBuild && agent != .cursor
    }

    #if DEBUG
        @_spi(TestSupport)
        public nonisolated static func test_shouldAdoptDiscoveredPreferredModel(
            for agent: AgentProviderKind
        ) -> Bool {
            shouldAdoptDiscoveredPreferredModel(for: agent)
        }
    #endif
}

@MainActor
private final class AgentModeSessionPresenter: AgentSessionPresenter {
    private weak var viewModel: AgentModeViewModel?
    private weak var host: AgentSessionRuntimeHost?
    private weak var session: AgentTabSession?
    private let tabID: UUID
    private let workspaceOwner: AgentModeViewModel.SessionIndexOwner?

    init(
        viewModel: AgentModeViewModel,
        host: AgentSessionRuntimeHost,
        session: AgentTabSession,
        workspaceOwner: AgentModeViewModel.SessionIndexOwner?
    ) {
        self.viewModel = viewModel
        self.host = host
        self.session = session
        tabID = session.tabID
        self.workspaceOwner = workspaceOwner
    }

    private func owningViewModel(for session: AgentTabSession) -> AgentModeViewModel? {
        guard let viewModel, viewModel.sessions[session.tabID] === session else { return nil }
        return viewModel
    }

    func activityChanged(_ session: AgentTabSession, isActive: Bool) {
        owningViewModel(for: session)?.publishAgentRunActivity(tabID: session.tabID, session: session, isActive: isActive)
    }

    func refresh(_ session: AgentTabSession, urgent: Bool, scope: AgentSessionPresentationRefreshScope) {
        owningViewModel(for: session)?.requestUIRefresh(tabID: session.tabID, urgent: urgent, scope: scope)
    }

    func turnComplete(_ session: AgentTabSession) {
        owningViewModel(for: session)?.notifyAgentTurnComplete(for: session)
    }

    func turnFailed(_ session: AgentTabSession, error: String?) {
        owningViewModel(for: session)?.notifyAgentTurnFailed(for: session, errorText: error)
    }

    func assistantDelta(_ session: AgentTabSession, sourceItemsRevision: Int, flushGeneration: UInt64) {
        owningViewModel(for: session)?.requestAssistantPresentationRefresh(
            session: session,
            sourceItemsRevision: sourceItemsRevision,
            flushGeneration: flushGeneration
        )
    }

    func derivedTranscript(_ session: AgentTabSession) {
        owningViewModel(for: session)?.publishDerivedTranscriptState(for: session)
    }

    func prepareTerminal(_ session: AgentTabSession) {
        owningViewModel(for: session)?.removePendingUIRefresh(for: session.tabID)
    }

    func composerClaim(_ session: AgentTabSession) {
        guard let viewModel = owningViewModel(for: session), viewModel.currentTabID == session.tabID else { return }
        viewModel.syncComposerUIState(tabID: session.tabID)
    }

    func composerStartWithdrawal(_ session: AgentTabSession, attemptID: UUID) {
        owningViewModel(for: session)?.finishWithdrawnComposerSubmission(session: session, attemptID: attemptID)
    }

    func binding(_ session: AgentTabSession) {
        owningViewModel(for: session)?.updateBindingsFromSession(session)
    }

    func interaction(_ session: AgentTabSession) {
        guard let viewModel = owningViewModel(for: session), viewModel.currentTabID == session.tabID else { return }
        viewModel.syncRunInteractionUIState()
    }

    func elapsedTime(_ session: AgentTabSession) {
        owningViewModel(for: session)?.publishActiveAgentRunStartedAt(for: session.tabID, session: session)
    }

    func runState(_ session: AgentTabSession) {
        owningViewModel(for: session)?.republishTranscriptPresentationForRunStateChangeIfNeeded(session)
    }

    func oversightBinding(_ session: AgentTabSession) {
        viewModel?.agentSessionLinkRepaintCurrentPillIfOwned(session)
    }

    func oversightProjection(_ session: AgentTabSession) {
        owningViewModel(for: session)?.agentSessionLinkProjectionDidChange()
    }

    func oversightPolicy(_ session: AgentTabSession) {
        viewModel?.agentSessionLinkWakePolicyDidChange(session)
    }

    func permissions(_ session: AgentTabSession) {
        guard let viewModel = owningViewModel(for: session), viewModel.currentTabID == session.tabID else { return }
        viewModel.refreshAutoEditPermissionGuidanceForActiveSession()
    }

    func providerSwitchSummary(tabID: UUID) {
        guard let viewModel, let session = viewModel.sessions[tabID] else { return }
        viewModel.providerSwitchGenerationSettled(session)
    }

    func worktreeOperations(_ session: AgentTabSession) {
        owningViewModel(for: session)?.publishWorktreeMergeOperationsChange(in: session)
    }

    func draftChanged(_ session: AgentTabSession, previousText: String) {
        owningViewModel(for: session)?.publishDraftTextChange(tabID: session.tabID, previousText: previousText, session: session)
    }

    func draftRestored(_ session: AgentTabSession, event: AgentComposerDraftRestorationEvent) {
        owningViewModel(for: session)?.publishDraftRestoration(event)
    }

    func modelConfiguration(_ session: AgentTabSession, selection: AgentModelCatalogSelection) {
        viewModel?.publishSessionLinkModelConfiguration(session, selection: selection)
    }

    func reasoningEffort(_ session: AgentTabSession) {
        guard let viewModel = owningViewModel(for: session), viewModel.currentTabID == session.tabID else { return }
        let restoring = viewModel.isRestoringState
        viewModel.isRestoringState = true
        defer { viewModel.isRestoringState = restoring }
        viewModel.selectedReasoningEffortRaw = session.selectedReasoningEffortRaw
    }

    func mcpControl(_ session: AgentTabSession, controlled: Bool) {
        guard let viewModel = owningViewModel(for: session) else { return }
        if controlled { viewModel.mcpControlledTabIDs.insert(session.tabID) }
        else { viewModel.mcpControlledTabIDs.remove(session.tabID) }
        if session.tabID == viewModel.currentTabID { viewModel.updateBindingsFromSession(session) }
    }

    func hydration(_ session: AgentTabSession, event: AgentSessionHydrationProjection) {
        guard let viewModel = owningViewModel(for: session) else { return }
        switch event {
        case let .sortDate(date):
            if let date { viewModel.sessionIndexStore.setSortDate(date, forTabID: session.tabID) }
            else { viewModel.sessionIndexStore.removeSortDate(forTabID: session.tabID) }
        case let .restored(entry):
            if session.tabID == viewModel.currentTabID {
                viewModel.applyCodexSelectionToBindings(
                    modelRaw: session.selectedModelRaw,
                    reasoningEffortRaw: session.selectedReasoningEffortRaw
                )
            }
            viewModel.applyLocalSessionIndexUpsert(entry)
        }
    }

    func saveCommitted(_ session: AgentTabSession, receipt: AgentSessionSaveRuntime.Receipt, canonicalItemCount: Int) {
        guard let viewModel, let host, viewModel.runtimeHost === host, viewModel.sessions[session.tabID] === session,
              !viewModel.hasDetachedClosingPresentation, !viewModel.hasPreparedForWindowClose else { return }
        viewModel.publishSessionSave(session, receipt: receipt, canonicalItemCount: canonicalItemCount)
    }

    func isAvailable() -> Bool {
        guard let viewModel, let host, let session, viewModel.runtimeHost === host,
              !viewModel.hasDetachedClosingPresentation,
              host.scope.sessions[tabID] === session else { return false }
        guard let activation = host.workspaceActivation else { return true }
        guard let workspaceOwner, workspaceOwner.workspaceID == activation.key.owner.workspaceID else { return false }
        return !viewModel.hasPreparedForWindowClose && viewModel.sessionIndexStore.isOwnerCurrent(workspaceOwner)
            && activation.owns(scope: host.scope, route: host.route)
    }

    func admitsNewWork() -> Bool {
        guard let viewModel, let host, let session, !viewModel.hasPreparedForWindowClose else { return false }
        // A draining writer still receives terminal updates. It cannot start new work.
        guard let activation = host.workspaceActivation, session.activeAgentSessionID != nil else { return true }
        return (try? host.scope.admit(session: session, expectedWorkspaceID: activation.key.owner.workspaceID)) != nil
    }

    func isActivelyPresenting(_ session: AgentTabSession) -> Bool {
        viewModel?.currentTabID == session.tabID
    }

    func canPublishActiveTranscriptBindings(for session: AgentTabSession) -> Bool {
        viewModel?.canBuildOrPublishActiveTranscriptBindings(for: session) == true
    }

    func codexSelection(_ session: AgentTabSession) {
        guard let viewModel = owningViewModel(for: session), viewModel.currentTabID == session.tabID else { return }
        viewModel.applyCodexSelectionToBindings(
            modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedReasoningEffortRaw
        )
    }

    func sessionDisplayName(for session: AgentTabSession) -> String? {
        viewModel?.codexThreadDisplayName(for: session.tabID)
    }
}
