import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

struct AgentUnavailableTabClose {
    let target: AgentUnavailableTabRemovalTarget
    let chatProof: ChatDataService.SavedChatAbsenceProof
}

struct AgentUnavailableTabRemovalTarget: Equatable {
    let archiving: Bool
    let carrier: ComposeTabState
    let attempt: AgentPersistedLoadAttempt
    let origin: AgentMissingPayloadOrigin
    let activationGeneration: Int
}

@MainActor
extension AgentModeViewModel {
    enum SidebarDeleteAdmission {
        case ordinary
        case missing(TabSession)
        case refused(String)
    }

    /// Explicit deletion only: point-read untouched saved payloads without materializing healthy
    /// runtimes. Only a missing candidate goes through the qualified restoration attempt.
    func prepareSidebarDeleteSession(tabID: UUID, sessionID: UUID, workspace: WorkspaceModel) async -> SidebarDeleteAdmission {
        let changed = "The requested chat changed before removal."
        let unavailable = "This session could not be restored. Retry loading it or create a new session; its saved data has not been replaced."
        func contextIsCurrent() -> Bool {
            guard !Task.isCancelled, !isAwaitingWorkspaceAdoption,
                  let current = workspaceManager?.activeWorkspace,
                  current.id == workspace.id, AgentSavedSessionTargetLoader.sameStorage(current, workspace),
                  workspaceManager?.composeTab(with: tabID)?.activeAgentSessionID == sessionID
            else { return false }
            return true
        }
        guard contextIsCurrent() else { return .refused(changed) }
        let resident = sessions[tabID]
        if let resident {
            guard resident.activeAgentSessionID == sessionID else { return .refused(changed) }
            if resident.qualifiedRestorationReadiness.isAuthoritative {
                return .ordinary
            }
            if resident.qualifiedRestorationReadiness.terminalFailure == .missingPayload {
                return .missing(resident)
            }
            guard case .notStarted? = transcriptRestoration.record(for: tabID)?.phase,
                  resident.persistedLoadTask == nil, transcriptRestoration.producer(for: tabID) == nil
            else { return .refused(resident.operationAdmissionFailureMessage ?? unavailable) }
        }
        let saved: AgentSession?
        do {
            saved = try await AgentSessionDataService.shared.readSavedConversation(id: sessionID, for: workspace)
        } catch {
            return .refused(unavailable)
        }
        guard contextIsCurrent(), sessions[tabID] === resident else { return .refused(changed) }
        if let resident {
            guard case .notStarted? = transcriptRestoration.record(for: tabID)?.phase,
                  resident.persistedLoadTask == nil, transcriptRestoration.producer(for: tabID) == nil
            else { return .refused(changed) }
        }
        // A valid payload stays on the established ordinary preflight, including clean replicas
        // and prepared owners. Do not hydrate it merely to classify a delete command.
        if saved != nil {
            return .ordinary
        }
        guard preparedSessionRuntimes?.hasPreparedRuntime(sessionID) != true else { return .refused(unavailable) }
        let loaded = await ensureSessionReady(tabID: tabID)
        guard contextIsCurrent(), sessions[tabID] === loaded, loaded.activeAgentSessionID == sessionID else { return .refused(changed) }
        if loaded.qualifiedRestorationReadiness.terminalFailure == .missingPayload {
            return .missing(loaded)
        }
        if loaded.qualifiedRestorationReadiness.isAuthoritative {
            return .ordinary
        }
        return .refused(loaded.operationAdmissionFailureMessage ?? unavailable)
    }

    /// Only the interactive recovery action may offer an archive instead of removal.
    /// Sidebar deletion and bulk operations still require absence of all Chat history.
    func prepareUnavailableTabClose(for session: TabSession, retry: AgentTranscriptRetryTarget? = nil) async -> AgentUnavailableTabClose? {
        guard let workspace = workspaceManager?.activeWorkspace,
              currentTabID == session.tabID,
              let candidate = captureUnavailableTabRemoval(for: session, archiving: true)
        else { return nil }
        if let retry {
            guard retry.attemptID == candidate.attempt.attemptID,
                  retry.target == transcriptPaneInput(tabID: session.tabID, session: session).target
            else { return nil }
        }
        guard let proof = await ChatDataService.savedChatAbsenceProof(workspace: workspace),
              !Task.isCancelled, currentTabID == session.tabID,
              captureUnavailableTabRemoval(for: session, archiving: true) == candidate,
              ChatDataService.isSavedChatAbsenceProofCurrent(proof, workspace: workspace)
        else { return nil }
        guard let target = proof.containsChat(for: candidate.carrier) ? candidate : captureUnavailableTabRemoval(for: session)
        else { return nil }
        return .init(target: target, chatProof: proof)
    }

    func captureUnavailableTabRemoval(for session: TabSession, archiving: Bool = false) -> AgentUnavailableTabRemovalTarget? {
        let tabID = session.tabID
        guard let manager = workspaceManager, let promptManager,
              let workspace = manager.activeWorkspace,
              !manager.isSwitchingWorkspace, !hasPreparedForWindowClose,
              currentTabID == workspace.activeComposeTabID,
              promptManager.activeComposeTabID == workspace.activeComposeTabID,
              sessions[tabID] === session,
              let carrier = manager.modelRoutingTab(workspaceID: workspace.id, tabID: tabID),
              !promptManager.dirtyTabIDs.contains(tabID),
              currentTabID != tabID || promptManager.promptText.isEmpty,
              carrier.promptText.isEmpty,
              let oracleViewModel,
              oracleViewModel.canDetachChatTab(carrier, workspaceID: workspace.id, archiving: archiving),
              let record = transcriptRestoration.record(for: tabID),
              case let .settled(attempt, .missingPayload) = record.phase,
              attempt.scope == transcriptPresentationScope(for: session),
              let origin = record.missingOrigin, carrier.activeAgentSessionID == origin.writer.sessionID,
              unavailableTabRuntimeIsCurrent(session, attempt: attempt, origin: origin, workspace: workspace)
        else { return nil }

        guard !OpenWindowsAgentSessionOrganizer.hasOtherWindowClaim(
            carrier: carrier, workspace: workspace, excludingWindowID: windowID
        ) else { return nil }
        return .init(archiving: archiving, carrier: carrier, attempt: attempt, origin: origin, activationGeneration: sessionActivationGeneration)
    }

    private func unavailableTabRuntimeIsCurrent(
        _ session: TabSession, attempt: AgentPersistedLoadAttempt, origin: AgentMissingPayloadOrigin,
        workspace: WorkspaceModel
    ) -> Bool {
        let tabID = session.tabID
        guard sessions[tabID] === session,
              session.qualifiedRestorationReadiness == .terminal(origin.writer.restoration, .missingPayload),
              transcriptRestoration.record(for: tabID)?.attempt == attempt,
              session.sourceItemsRevision == attempt.sourceItemsRevision,
              case let .unique(writer) = runtimeSessionStore.resolveWriter(
                  workspaceID: workspace.id, sessionID: origin.writer.sessionID
              ),
              writer.scope === runtimeSessionStore, writer.session === session, writer.identity == origin.writer,
              let document = workspaceManager?.qualifiedUnavailableTabDocument(for: workspace),
              AgentMissingPayloadOrigin(writer: writer.identity, workspace: workspace, document: document) == origin,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: origin.writer.sessionID),
              !session.bindingTransitionInProgress, !session.isAwaitingWorkspaceAdoption,
              !session.blocksOwnedSubagentCleanup, !session.isInstallingHandoffWorktreeBindings,
              session.mcpControlContext == nil, session.runID == nil, !session.runState.isActive,
              session.worktreeBindings.isEmpty,
              let binding = session.persistentSessionBindingIdentity,
              !OracleBackgroundInvocationRegistry.shared.hasLiveOwner(.init(workspaceID: workspace.id, binding: binding)),
              !session.isDirty, session.items.isEmpty, session.transcript.turns.isEmpty,
              session.draftText.isEmpty, tabDraftText[tabID, default: ""].isEmpty,
              draftRestorationLedger.tabs[tabID]?.pendingFragments.isEmpty != false,
              session.pendingFileAttachments.isEmpty, session.pendingTaggedFileAttachments.isEmpty,
              session.attachmentsPendingProviderConsumptionCleanup.isEmpty, session.attachmentTurnState == .idle,
              session.saveDebounceTask == nil, session.saveDebounceRequestID == nil,
              !runtimeSessionStore.saveQueue.hasPendingSave(sessionID: origin.writer.sessionID),
              session.persistedLoadTask == nil, transcriptRestoration.producer(for: tabID) == nil
        else { return false }
        return true
    }

    func removeUnavailableTab(
        _ target: AgentUnavailableTabRemovalTarget,
        savedChatProof: ChatDataService.SavedChatAbsenceProof? = nil,
        isMutationContextCurrent: @escaping @MainActor () -> Bool = { true },
        onProjectionRemovalCommitted: PromptViewModel.ComposeTabsProjectionRemovalCallback? = nil
    ) async -> PromptViewModel.UnavailableTabRemovalOutcome {
        let tabID = target.carrier.id
        let workspaceID = target.origin.writer.workspaceID
        guard let session = sessions[tabID], let promptManager,
              let workspace = workspaceManager?.activeWorkspace, workspace.id == workspaceID,
              let membership = runtimeSessionStore.membership(of: session)?.identity
        else { return .refused }
        let proof: ChatDataService.SavedChatAbsenceProof? = if let savedChatProof,
                                                               ChatDataService.isSavedChatAbsenceProofCurrent(savedChatProof, workspace: workspace)
        {
            savedChatProof
        } else {
            await ChatDataService.savedChatAbsenceProof(workspace: workspace)
        }
        guard let proof, isMutationContextCurrent() else { return .refused }
        return await promptManager.removeUnavailableComposeTab(
            target.carrier, workspaceID: workspaceID, archiving: target.archiving,
            isMutationContextCurrent: isMutationContextCurrent,
            onProjectionRemovalCommitted: onProjectionRemovalCommitted,
            validate: {
                // Deliver will-change before the final admission check, not after carrier commit.
                self.events.sendSessionsWillChange()
                guard self.captureUnavailableTabRemoval(for: session, archiving: target.archiving) == target,
                      let workspace = self.workspaceManager?.activeWorkspace
                else { return false }
                let location = WorkspaceSessionLocation(workspace, root: AgentSessionDataService.defaultWorkspaceRootURL())
                return proof.containsChat(for: target.carrier) == target.archiving
                    && ChatDataService.isSavedChatAbsenceProofCurrent(proof, workspace: workspace)
                    && AgentSessionDataService.shared.confirmsMissingSavedConversation(
                        id: target.origin.writer.sessionID, location: location
                    )
            },
            detach: {
                guard self.sessions[tabID] === session else { return true }
                guard self.runtimeSessionStore.holds(membership, for: session),
                      session.currentRestorationBindingToken == target.origin.writer.restoration
                else { return false }
                let workspace = self.workspaceManager?.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace
                if let workspace {
                    guard !workspace.composeTabs.contains(where: { $0.id == tabID }),
                          workspace.stashedTabs.filter({ $0.tab.id == tabID }).map(\.tab) == (target.archiving ? [target.carrier] : [])
                    else { return false }
                }
                // The carrier is gone. Finish detaching this object rather than leaving it
                // behind an absent tab if a publication observer changed its local state.
                self.transcriptRestoration.removeTab(tabID)
                self.detachUnavailableRuntimeSession(tabID: tabID)
                // Presentation can synchronously reacquire this object under a fresh membership.
                guard self.sessions[tabID] !== session else { return false }
                self.cancelPersistedLoad(for: session)
                if self.sessions[tabID] !== session {
                    session.cancelEphemeralRuntimeState()
                }
                if self.sessions[tabID] == nil {
                    self.removePendingUIRefresh(for: tabID)
                    self.tabDraftText.removeValue(forKey: tabID)
                    self.draftRestorationLedger.remove(tabID: tabID)
                }
                return self.sessions[tabID] !== session
            }
        )
    }
}
