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

    private nonisolated func importMergedWorkspaces(
        _ workspace: WorkspaceModel, owner: SessionIndexOwner, directory: URL, absent: [UUID: UUID]
    ) async -> Set<UUID> {
        let root = AgentSessionDataService.defaultWorkspaceRootURL()
        guard workspace.customStoragePath == nil || directory.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path, !workspace.isSystemWorkspace, !workspace.repoPaths.isEmpty,
              let authority = await workspaceManager?.domainWorkspaceAuthorityClient?.store,
              let folders = try? LegacyWorkspaceSessionMigration.folders(for: workspace.id, in: root), !folders.isEmpty else { return [] }
        let eligible = await authority.legacyWorkspaceCandidates(Set(folders.keys))
        let sources = LegacyWorkspaceSessionMigration.sources(
            folders: folders, eligible: eligible, target: workspace, missing: Set(absent.values)
        )
        let service = AgentSessionDataService.shared
        var restored = Set<UUID>()
        for source in sources {
            guard !Task.isCancelled else { break }
            do {
                let id = source.workspace.id
                guard let batch = try await service.prepareWorkspaceSessionRehome(from: source.workspace, to: workspace),
                      try LegacyWorkspaceSessionMigration.validate(batch, source: source, absent: absent),
                      await authority.legacyWorkspaceCandidates([id]).contains(id),
                      await permitsImport(
                          owner: owner,
                          directory: directory,
                          restoring: Set(absent.keys),
                          source: source
                      )
                else { continue }
                try Task.checkCancellation()
                try await service.commitWorkspaceSessionRehome(batch)
                for (tab, session) in source.bindings where absent[tab] == session {
                    restored.insert(tab)
                    await reloadMigratedConversation(tabID: tab, id: session, owner: owner)
                }
            } catch is CancellationError { break }
            catch { print("[AgentMode] Could not import legacy workspace \(source.workspace.id): \(error)") }
        }
        return restored
    }

    private func refreshImportedSessions(_ owner: SessionIndexOwner) {
        guard sessionIndexStore.isOwnerCurrent(owner), let current = workspaceManager?.activeWorkspace, current.id == owner.workspaceID else { return }
        refreshSessionListCache(for: current)
    }

    private func permitsImport(
        owner: SessionIndexOwner, directory: URL, restoring: Set<UUID>, source: LegacyWorkspaceSessionMigration.Source
    ) async -> Bool {
        guard let manager = workspaceManager, let workspaceID = owner.workspaceID,
              sessionIndexStore.isOwnerCurrent(owner),
              let stored = await manager.durableWorkspaceForMutationReadback(workspaceID: workspaceID),
              sessionIndexStore.isOwnerCurrent(owner), !Task.isCancelled, workspaceManager === manager,
              manager.activeWorkspaceID == workspaceID, stored.id == workspaceID,
              let live = manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace,
              manager.workspace(withID: source.workspace.id) == nil
        else { return false }
        let root = AgentSessionDataService.defaultWorkspaceRootURL()
        guard LegacyWorkspaceSessionMigration.acceptsDestination(stored, for: source, directory: directory, root: root),
              LegacyWorkspaceSessionMigration.acceptsDestination(live, for: source, directory: directory, root: root)
        else { return false }
        for (tab, session) in source.bindings {
            guard AgentSessionDeletionRegistry.shared.deletionStatus(forSessionID: session) == .live,
                  let carrier = manager.uniqueSessionCarrier(tabID: tab), carrier.workspaceID == workspaceID,
                  carrier.tab.activeAgentSessionID == session, manager.sessionCarriers(sessionIDs: [session]).count == 1
            else { return false }
            if restoring.contains(tab) {
                guard LegacyWorkspaceSessionMigration.permitsRestore(
                    tabID: tab, sessionID: session, workspaceID: workspaceID, in: runtimeSessionStore
                ) else { return false }
            }
        }
        return true
    }

    private func reloadMigratedConversation(tabID: UUID, id: UUID, owner: SessionIndexOwner) async {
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
