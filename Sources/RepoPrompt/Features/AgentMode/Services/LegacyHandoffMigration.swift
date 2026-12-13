import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// One-way compatibility import for legacy forks published before their first save.
/// An imported prefix is explicitly identified as such. It carries no provider connection or approval state.
enum LegacyHandoffMigration {
    struct Source: Hashable {
        let tabID: UUID
        let sessionID: UUID
    }

    struct Copy {
        let source: Source
        let copiedAt: Date
    }

    /// Only historical unowned copies retain the ordered message IDs of the source chats.
    /// Require independent copies and one unique owner for the entire destination.
    static func copies(_ headers: [ChatDataService.ChatSessionHeader], missing: Set<UUID>) -> [UUID: Copy] {
        let populated = headers.filter { !($0.messages ?? []).isEmpty }
        let originals = Dictionary(grouping: populated.filter { $0.agentModeSessionID != nil }) {
            $0.messages?.map(\.id) ?? []
        }
        let destinations = Dictionary(grouping: populated.filter { $0.composeTabID.map(missing.contains) == true }, by: \.composeTabID)
        var result: [UUID: Copy] = [:]
        for (tab, chats) in destinations {
            guard let tab, chats.count > 1, let date = chats.map(\.savedAt).min() else { continue }
            var messages = Set<UUID>()
            var owners = Set<Source>()
            guard chats.allSatisfy({ chat in
                guard chat.agentModeSessionID == nil, chat.agentModeRunID == nil,
                      let ids = chat.messages?.map(\.id), ids.allSatisfy({ messages.insert($0).inserted }),
                      let matches = originals[ids], matches.count == 1, let original = matches.first,
                      original.id != chat.id, original.savedAt <= date,
                      let sourceTab = original.composeTabID, sourceTab != tab,
                      let sessionID = original.agentModeSessionID else { return false }
                owners.insert(Source(tabID: sourceTab, sessionID: sessionID))
                return true
            }), owners.count == 1, let source = owners.first else { continue }
            result[tab] = Copy(source: source, copiedAt: date)
        }
        return result
    }

    static func reconstruct(
        source: AgentSession, copy: Copy, workspaceID: UUID, tabID: UUID, sessionID: UUID, name: String
    ) throws -> AgentSession? {
        guard source.workspaceID == workspaceID, source.id == copy.source.sessionID, source.composeTabID == copy.source.tabID,
              source.id != sessionID, !source.isMCPOriginated, !source.subscriptionAccountBinding.blocksProviderOperations,
              source.worktreeBindings.allSatisfy({ $0.boundAt <= copy.copiedAt }),
              let transcript = source.transcript,
              let request = transcript.turns.last(where: { $0.startedAt <= copy.copiedAt })?.request,
              request.timestamp <= copy.copiedAt,
              AgentTranscriptIO.isValidHandoffExportCutoffRowID(request.id, in: transcript)
        else { return nil }
        try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(source.worktreeBindings)
        // The clone proves a branch point in time, never the originally selected row.
        // A later completion may be in the very same compacted turn. Stop at the request.
        var items = AgentTranscriptIO.buildHandoffTranscriptItems(from: transcript, upToRowID: request.id)
        guard items.last?.id == request.id, items.allSatisfy({ $0.timestamp <= copy.copiedAt && $0.attachments.isEmpty }) else { return nil }
        let note = "CE reconstructed this handoff from source \(source.id.uuidString) through the last request before the chat copies. The original cutoff and file snapshot were not saved."
        items.append(AgentChatItem(timestamp: copy.copiedAt, kind: .system, text: note, sequenceIndex: items.count, isStreaming: false))
        let xml = AgentTranscriptIO.buildForkTranscriptXML(from: transcript, upToRowID: request.id)
        let payload = AgentSessionHandoffRuntime.forkedSessionEnvelope(
            sourceTabName: source.id.uuidString, deliveryID: UUID().uuidString, introduction: note, sections: [], transcriptXML: xml
        )
        return AgentSession(
            id: sessionID, workspaceID: workspaceID, composeTabID: tabID, name: name,
            transcript: AgentTranscriptIO.importLegacyItems(items), agentKind: source.agentKind,
            agentModel: source.agentModel, agentReasoningEffort: source.agentReasoningEffort, autoEditEnabled: false,
            pendingHandoffPayload: payload, pendingHandoffCreatedAt: copy.copiedAt,
            pendingHandoffSourceItemID: request.id, pendingHandoffDefersProviderLockUntilSend: true,
            worktreeBindings: source.worktreeBindings
        )
    }
}

extension AgentModeViewModel {
    /// Run only after activation indexing. Resolve exact saved conversations
    /// before considering legacy forks. Never hydrate background tabs here.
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
        let remaining = Set(absent.keys).subtracting(imported)
        guard !remaining.isEmpty, !Task.isCancelled else { return }
        do {
            let headers = try await ChatDataService().handoffHeaders(for: workspace)
            let copies = LegacyHandoffMigration.copies(headers, missing: remaining)
            for (tabID, copy) in copies {
                try Task.checkCancellation()
                guard let id = absent[tabID],
                      let name = workspace.composeTabs.first(where: { $0.id == tabID })?.name
                      ?? workspace.stashedTabs.first(where: { $0.tab.id == tabID })?.tab.name
                else { continue }
                do {
                    guard let source = try await service.readSavedConversation(id: copy.source.sessionID, for: workspace),
                          let child = try LegacyHandoffMigration.reconstruct(
                              source: source, copy: copy, workspaceID: workspace.id, tabID: tabID, sessionID: id, name: name
                          ), await permitsImport(
                              owner: owner, directory: directory, bindings: [tabID: id, copy.source.tabID: copy.source.sessionID], restoring: [tabID]
                          ) else { continue }
                    _ = try await service.saveAgentSession(child, for: workspace, durability: .createIfAbsent)
                    await reloadMigratedConversation(tabID: tabID, id: id, owner: owner)
                } catch is CancellationError { return }
                catch { print("[AgentMode] Handoff import skipped for \(id): \(error)") }
            }
        } catch is CancellationError { return }
        catch { print("[AgentMode] Handoff scan skipped: \(error)") }
    }

    private func refreshImportedSessions(_ owner: SessionIndexOwner) {
        guard sessionIndexStore.isOwnerCurrent(owner), let current = workspaceManager?.activeWorkspace, current.id == owner.workspaceID else { return }
        refreshSessionListCache(for: current)
    }

    func permitsImport(
        owner: SessionIndexOwner, directory: URL, bindings: [UUID: UUID], restoring: Set<UUID>, source: WorkspaceModel? = nil
    ) async -> Bool {
        guard let manager = workspaceManager, let workspaceID = owner.workspaceID,
              sessionIndexStore.isOwnerCurrent(owner),
              let stored = await manager.durableWorkspaceForMutationReadback(workspaceID: workspaceID),
              sessionIndexStore.isOwnerCurrent(owner), !Task.isCancelled,
              stored.consolidatedIntoWorkspaceID == nil, !stored.isEphemeral,
              WorkspaceSessionSidecarMigration.workspaceDirectory(
                  for: stored, root: AgentSessionDataService.defaultWorkspaceRootURL()
              ).standardizedFileURL.path == directory.standardizedFileURL.path
        else { return false }
        let tabs = stored.composeTabs + stored.stashedTabs.map(\.tab)
        let byTab = Dictionary(grouping: tabs, by: \.id)
        let bySession = Dictionary(grouping: tabs, by: \.activeAgentSessionID)
        if let source {
            guard manager.workspace(withID: source.id) == nil, stored.repoPaths == source.repoPaths,
                  (source.composeTabs + source.stashedTabs.map(\.tab)).allSatisfy({ byTab[$0.id]?.count == 1 }) else { return false }
        }
        for (tab, session) in bindings {
            guard AgentSessionDeletionRegistry.shared.deletionStatus(forSessionID: session) == .live,
                  let carrier = manager.uniqueSessionCarrier(tabID: tab), carrier.workspaceID == workspaceID,
                  carrier.tab.activeAgentSessionID == session, manager.sessionCarriers(sessionIDs: [session]).count == 1,
                  byTab[tab]?.count == 1, bySession[session]?.count == 1,
                  byTab[tab]?.first?.activeAgentSessionID == session else { return false }
            if restoring.contains(tab), let live = sessions[tab] {
                guard live.activeAgentSessionID == session, !live.isDirty, !live.runState.isActive,
                      !live.qualifiedRestorationReadiness.isCreating, !live.qualifiedRestorationReadiness.isAuthoritative else { return false }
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
