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

    func resolve(in model: AgentModeViewModel, tabID: UUID, sessionID: UUID) -> Status? {
        guard model.sessions[tabID] == nil, let workspaceID = model.sidebarRuntimeWorkspaceID,
              let manager = model.workspaceManager, manager.activeWorkspaceID == workspaceID, !model.isSidebarOwnerPending,
              let writer = model.runtimeSessionStore.store.writerRunState(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
        else { return nil }
        // The index includes hidden workspaces and stashes. Check uniqueness before filtering.
        let carriers = manager.sessionCarriers(sessionIDs: [sessionID], tabIDs: [tabID])
        guard carriers.count == 1, let carrier = carriers.first, carrier.workspaceID == workspaceID,
              carrier.tab.id == tabID, carrier.tab.activeAgentSessionID == sessionID else { return nil }
        return writer
    }

    /// Resolve every active foreign writer for `model`'s active workspace in O(live writers)
    /// rather than probing every persisted compose/stashed tab.
    func resolvedForeignWriters(in model: AgentModeViewModel) -> [ForeignWriterKey: Status] {
        guard let workspaceID = model.sidebarRuntimeWorkspaceID,
              let manager = model.workspaceManager,
              manager.activeWorkspaceID == workspaceID,
              !model.isSidebarOwnerPending
        else { return [:] }
        let activeWriters = model.runtimeSessionStore.store.writerRunStatesBySessionID(workspaceID: workspaceID)
        guard !activeWriters.isEmpty else { return [:] }

        var foreign: [ForeignWriterKey: Status] = [:]
        for (sessionID, entry) in activeWriters where model.sessions[entry.tabID] == nil {
            let carriers = manager.sessionCarriers(sessionIDs: [sessionID], tabIDs: [entry.tabID])
            guard carriers.count == 1, let carrier = carriers.first, carrier.workspaceID == workspaceID,
                  carrier.tab.id == entry.tabID, carrier.tab.activeAgentSessionID == sessionID
            else { continue }
            foreign[ForeignWriterKey(tabID: entry.tabID, sessionID: sessionID)] = entry.status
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
