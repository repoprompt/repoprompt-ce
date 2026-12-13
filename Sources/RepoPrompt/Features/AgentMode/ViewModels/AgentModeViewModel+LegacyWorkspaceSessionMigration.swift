import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    /// Resolve only exact saved conversations after activation indexing. Copied
    /// chat headers cannot establish a fork's session ID or selected cutoff.
    nonisolated func migrateMissingConversations(
        workspace: WorkspaceModel, owner: SessionIndexOwner, missing: [UUID: UUID]
    ) async {
        guard !missing.isEmpty, !workspace.isEphemeral, workspace.consolidatedIntoWorkspaceID == nil,
              !Task.isCancelled else { return }
        let service = AgentSessionDataService.shared
        let directory = WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()
        )
        let absent = missing.filter { service.confirmsMissingSavedConversation(id: $0.value, directory: directory) }
        guard !absent.isEmpty else { return }
        let imported = await importMergedWorkspaces(workspace, owner: owner, directory: directory, absent: absent)
        if !imported.isEmpty { await refreshImportedSessions(owner) }
    }

    private func refreshImportedSessions(_ owner: SessionIndexOwner) {
        guard sessionIndexStore.isOwnerCurrent(owner), let current = workspaceManager?.activeWorkspace, current.id == owner.workspaceID else { return }
        refreshSessionListCache(for: current)
    }

    func permitsImport(
        owner: SessionIndexOwner, directory: URL, bindings: [UUID: UUID], restoring: Set<UUID>, source: WorkspaceModel
    ) async -> Bool {
        guard let manager = workspaceManager, let workspaceID = owner.workspaceID,
              sessionIndexStore.isOwnerCurrent(owner),
              let stored = await manager.durableWorkspaceForMutationReadback(workspaceID: workspaceID),
              sessionIndexStore.isOwnerCurrent(owner), !Task.isCancelled,
              manager.activeWorkspaceID == workspaceID, manager.activeWorkspace?.composeTabsDecodeWasLossy == false,
              !stored.composeTabsDecodeWasLossy, stored.consolidatedIntoWorkspaceID == nil, !stored.isEphemeral,
              WorkspaceSessionSidecarMigration.workspaceDirectory(
                  for: stored, root: AgentSessionDataService.defaultWorkspaceRootURL()
              ).standardizedFileURL.path == directory.standardizedFileURL.path
        else { return false }
        let tabs = stored.composeTabs + stored.stashedTabs.map(\.tab)
        let byTab = Dictionary(grouping: tabs, by: \.id)
        let bySession = Dictionary(grouping: tabs, by: \.activeAgentSessionID)
        guard manager.workspace(withID: source.id) == nil, stored.repoPaths == source.repoPaths,
              (source.composeTabs + source.stashedTabs.map(\.tab)).allSatisfy({ byTab[$0.id]?.count == 1 }) else { return false }
        for (tab, session) in bindings {
            guard AgentSessionDeletionRegistry.shared.deletionStatus(forSessionID: session) == .live,
                  let carrier = manager.uniqueSessionCarrier(tabID: tab), carrier.workspaceID == workspaceID,
                  carrier.tab.activeAgentSessionID == session, manager.sessionCarriers(sessionIDs: [session]).count == 1,
                  byTab[tab]?.count == 1, bySession[session]?.count == 1,
                  byTab[tab]?.first?.activeAgentSessionID == session else { return false }
            if restoring.contains(tab) {
                guard LegacyWorkspaceSessionMigration.permitsRestore(
                    tabID: tab, sessionID: session, workspaceID: workspaceID, in: runtimeSessionStore
                ) else { return false }
            }
        }
        return true
    }

    func reloadMigratedConversation(tabID: UUID, id: UUID, owner: SessionIndexOwner) async {
        guard sessionIndexStore.isOwnerCurrent(owner), let session = sessions[tabID], session.activeAgentSessionID == id else { return }
        // An earlier read can observe ENOENT and still be returning to the main actor.
        let binding = session.currentRestorationBindingToken
        await session.persistedLoadTask?.value
        guard sessionIndexStore.isOwnerCurrent(owner), sessions[tabID] === session,
              session.currentRestorationBindingToken == binding,
              session.qualifiedRestorationReadiness.terminalFailure == .missingPayload else { return }
        await retrySessionRestoration(tabID: tabID, expectedSession: session)
    }
}
