import Combine
import Foundation
import RepoPromptAgentRuntime

/// Delivers committed retained-child session index entries to peer windows
/// through their existing local overlay. Live lineage belongs to the writer.
@MainActor
final class AgentPeerSessionIndexObserver {
    private var peerIndexObservation: AgentRuntimeSubscription?
    var pendingPeerBindings: [UUID: AnyCancellable] = [:]

    func observe(owner: AgentModeViewModel.SessionIndexOwner, in viewModel: AgentModeViewModel) {
        peerIndexObservation = nil
        pendingPeerBindings.removeAll()
        guard owner.workspaceID != nil else { return }
        peerIndexObservation = viewModel.runtimeSessionStore.store.observeIndexCommits { [weak self, weak viewModel] identity, entry in
            guard let self, let viewModel else { return }
            receivePeerIndexEntry(entry, from: identity, owner: owner, in: viewModel)
        }
    }

    private func receivePeerIndexEntry(
        _ entry: AgentSessionIndexEntry,
        from identity: AgentSessionRuntimeStore.WriterIdentity,
        owner: AgentModeViewModel.SessionIndexOwner,
        in viewModel: AgentModeViewModel
    ) {
        guard identity.workspaceID == owner.workspaceID, identity.scopeID != viewModel.runtimeSessionStore.id,
              !viewModel.hasDetachedClosingPresentation, !viewModel.hasPreparedForWindowClose,
              viewModel.sessionIndexStore.isOwnerCurrent(owner),
              let manager = viewModel.workspaceManager, manager.activeWorkspaceID == owner.workspaceID,
              !viewModel.sessionIndexStore.sessionIndexLocalRemovals.contains(entry.id),
              viewModel.runtimeSessionStore.store.deletionStatus(entry.id) == .live,
              viewModel.ownerValidatedSessionIndex[entry.id].map({ $0.tabID == entry.tabID }) != false else { return }
        pendingPeerBindings[entry.tabID] = nil
        let carriers = manager.sessionCarriers(sessionIDs: [entry.id], tabIDs: [entry.tabID])
        guard carriers.count <= 1 else { return }
        if let carrier = carriers.first {
            guard carrier.workspaceID == owner.workspaceID, carrier.tab.id == entry.tabID else { return }
            if carrier.tab.activeAgentSessionID == nil, entry.parentSessionID != nil {
                // A new carrier may be absent, but an existing empty tab must first confirm its
                // binding. Keep only its latest receipt and wait for the indexed publication.
                pendingPeerBindings[entry.tabID] = manager.events.workspacesChanges.dropFirst().map { _ in () }
                    .receive(on: DispatchQueue.main)
                    .filter { [weak manager] in
                        guard let tab = manager?.uniqueSessionCarrier(tabID: entry.tabID)?.tab else { return true }
                        return tab.activeAgentSessionID != nil
                    }
                    .prefix(1).sink { [weak self, weak viewModel] in
                        guard let self, let viewModel, viewModel.sessionIndexStore.isOwnerCurrent(owner) else { return }
                        pendingPeerBindings[entry.tabID] = nil
                        guard viewModel.workspaceManager?.uniqueSessionCarrier(tabID: entry.tabID)?.tab.activeAgentSessionID == entry.id else { return }
                        switch viewModel.runtimeSessionStore.resolveWriter(sessionID: entry.id) {
                        case .unavailable(.absent): break
                        case let .unique(writer) where writer.identity == identity: break
                        default: return
                        }
                        receivePeerIndexEntry(entry, from: identity, owner: owner, in: viewModel)
                    }
                return
            }
            guard carrier.tab.activeAgentSessionID == entry.id else { return }
        }
        guard viewModel.sessions[entry.tabID] == nil else { return }
        viewModel.sessionIndexStore.applyLocalUpsert(entry)
    }
}
