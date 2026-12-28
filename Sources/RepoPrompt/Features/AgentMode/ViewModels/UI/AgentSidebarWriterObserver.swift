import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Tracks the last status shown by this sidebar. Live values always come from the runtime writer.
@MainActor
final class AgentSidebarWriterObserver {
    typealias Status = AgentSessionRuntimeStore.WriterRunState

    struct ForeignWriterKey: Hashable {
        let tabID: UUID
        let sessionID: UUID
    }

    private(set) var observed: [UUID: Status] = [:]

    private func activeOwner(in model: AgentModeViewModel) -> (UUID, WorkspaceManagerViewModel)? {
        guard let id = model.sidebarRuntimeWorkspaceID, let manager = model.workspaceManager,
              manager.activeWorkspaceID == id, !model.isSidebarOwnerPending else { return nil }
        return (id, manager)
    }

    private func hasUniqueCarrier(_ key: ForeignWriterKey, workspaceID: UUID, in manager: WorkspaceManagerViewModel) -> Bool {
        // Hidden workspaces and stashes count toward uniqueness.
        let carriers = manager.sessionCarriers(sessionIDs: [key.sessionID], tabIDs: [key.tabID])
        guard carriers.count == 1, let carrier = carriers.first else { return false }
        return carrier.workspaceID == workspaceID && carrier.tab.id == key.tabID && carrier.tab.activeAgentSessionID == key.sessionID
    }

    func resolve(in model: AgentModeViewModel, tabID: UUID, sessionID: UUID) -> Status? {
        guard model.sessions[tabID] == nil, let (workspaceID, manager) = activeOwner(in: model),
              let writer = model.runtimeSessionStore.store.writerRunState(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID),
              hasUniqueCarrier(.init(tabID: tabID, sessionID: sessionID), workspaceID: workspaceID, in: manager)
        else { return nil }
        return writer
    }

    func resolvedForeignWriters(in model: AgentModeViewModel, matching sessionIDs: Set<UUID>) -> [ForeignWriterKey: Status] {
        guard !sessionIDs.isEmpty, let (workspaceID, manager) = activeOwner(in: model) else { return [:] }
        let activeWriters = model.runtimeSessionStore.store.writerRunStatesBySessionID(
            workspaceID: workspaceID, matching: sessionIDs, includingTab: { model.sessions[$0] == nil }
        )
        var foreign: [ForeignWriterKey: Status] = [:]
        for (sessionID, entry) in activeWriters {
            let key = ForeignWriterKey(tabID: entry.tabID, sessionID: sessionID)
            guard hasUniqueCarrier(key, workspaceID: workspaceID, in: manager) else { continue }
            foreign[key] = entry.status
        }
        return foreign
    }

    func archivedState(for tab: ComposeTabState, entry: AgentSessionIndexEntry?, in model: AgentModeViewModel) -> AgentSessionRunState? {
        if let id = tab.activeAgentSessionID, let writer = resolve(in: model, tabID: tab.id, sessionID: id) {
            return writer.state
        }
        let saved = entry.flatMap { AgentSessionRunState(rawValue: $0.lastRunStateRaw ?? "") }
        return saved?.isActive == true ? nil : saved
    }

    static func projection(
        for signatures: [AgentModeViewModel.AgentSessionSidebarTabMetadataSignature], workspaceID: UUID?
    ) -> [UUID: AgentSessionRuntimeStore.WriterRunState] {
        var writers: [UUID: AgentSessionRuntimeStore.WriterRunState] = [:]
        for tab in signatures {
            guard let writer = tab.foreignWriter, writer.identity.workspaceID == workspaceID else { continue }
            writers[tab.tabID] = writer
        }
        return writers
    }

    func reconcile(_ tabs: [AgentModeViewModel.AgentSessionSidebarTabMetadataSignature], in model: AgentModeViewModel) {
        var removed = Set(observed.keys)
        for tab in tabs where tab.foreignWriter != nil {
            removed.remove(tab.tabID)
            observe(tab.tabID, writer: tab.foreignWriter, in: model)
        }
        for tabID in removed {
            observe(tabID, writer: nil, in: model)
        }
    }

    func updateAttention(tabID: UUID, state: AgentSessionRunState, in model: AgentModeViewModel) {
        if tabID != model.currentTabID, AgentSessionSidebarUIStore.isAttentionEligible(state) {
            _ = model.ui.sessionSidebar.markRunStateAttention(tabID: tabID, state: state)
        } else {
            model.acknowledgeSidebarRunAttention(tabID: tabID)
        }
    }

    private func observe(_ tabID: UUID, writer: Status?, in model: AgentModeViewModel) {
        let old = observed[tabID]
        guard old != writer else { return }
        observed[tabID] = writer
        guard let writer, old?.identity == writer.identity else {
            model.acknowledgeSidebarRunAttention(tabID: tabID)
            return
        }
        if old?.state != writer.state, model.ui.runningSessionTranscript.transcript?.writerIdentity != writer.identity {
            updateAttention(tabID: tabID, state: writer.state, in: model)
        }
    }

    func refresh(_ changed: Set<UUID>, in model: AgentModeViewModel?) {
        guard let model, let manager = model.workspaceManager, let workspaceID = model.sidebarRuntimeWorkspaceID,
              manager.activeWorkspaceID == workspaceID else { return }
        var refresh = false
        for carrier in manager.sessionCarriers(sessionIDs: changed) where carrier.workspaceID == workspaceID {
            let tabID = carrier.tab.id
            guard model.sessions[tabID] == nil, let id = carrier.tab.activeAgentSessionID else { continue }
            // Stashed rows have searchable status but no unseen badge.
            if carrier.stashedTabID != nil {
                refresh = true
                continue
            }
            let writer = resolve(in: model, tabID: tabID, sessionID: id)
            guard writer != observed[tabID] else { continue }
            observe(tabID, writer: writer, in: model)
            refresh = true
        }
        if refresh { model.ui.sessionSidebar.refresh() }
    }
}
