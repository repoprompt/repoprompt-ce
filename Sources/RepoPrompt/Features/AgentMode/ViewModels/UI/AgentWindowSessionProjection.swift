import Combine
import Foundation
import RepoPromptAgentRuntime

/// App composition resolves these actions for a fresh writer identity on each
/// invocation. The reader never caches a window or keeps its presenter alive.
@MainActor
struct AgentWindowSessionActions {
    typealias Resolver = @MainActor (AgentSessionRuntimeStore.WriterIdentity, UUID) -> AgentWindowSessionActions?
    let submit: @MainActor (String) async -> AgentModeViewModel.UserTurnSubmissionResult
    let reveal: @MainActor () async -> Void
}

/// A window can follow an exact writer without acquiring its mutable session,
/// registering another endpoint or replacing its interactive presentation.
@MainActor
final class AgentWindowSessionProjection: Identifiable {
    let id = UUID()
    let tabID: UUID
    let draft: AgentWindowSessionDraft
    let transcript: AgentRunningSessionTranscript
    private let identity: AgentSessionRuntimeStore.WriterIdentity
    private weak var destination: AgentModeViewModel?
    private let activation: AgentModeViewModel.SessionIndexOwner
    private let readerScopeID: UUID

    init?(_ destination: AgentModeViewModel, tabID: UUID, sessionID: UUID) {
        guard let activation = destination.sessionIndexOwner,
              let workspaceID = activation.workspaceID,
              case let .unique(writer) = destination.runtimeSessionStore.resolveWriter(
                  sessionID: sessionID, expectedWorkspaceID: workspaceID
              ), writer.scope !== destination.runtimeSessionStore, writer.binding.tabID == tabID,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID),
              let host = writer.currentCanonicalHost,
              host.workspaceActivation?.retainedCarrierSessionID == nil
        else { return nil }
        self.destination = destination
        self.activation = activation
        self.tabID = tabID
        draft = destination.ui.sharedSession.draft(for: writer.identity)
        identity = writer.identity
        readerScopeID = destination.runtimeSessionStore.id
        transcript = AgentRunningSessionTranscript(
            writer: writer, title: destination.workspaceManager?.composeTab(with: tabID)?.name ?? "Agent Session"
        )
    }

    private var currentWriter: AgentSessionRuntimeStore.Writer? {
        guard let destination, !destination.hasPreparedForWindowClose, !destination.hasDetachedClosingPresentation,
              destination.ui.sharedSession.current === self,
              destination.runtimeSessionStore.id == readerScopeID,
              destination.sessionIndexStore.isOwnerCurrent(activation),
              !destination.isAwaitingWorkspaceAdoption,
              let manager = destination.workspaceManager, !manager.isSwitchingWorkspace,
              manager.activeWorkspaceID == identity.workspaceID,
              manager.activeAgentSessionID(forTabID: tabID) == identity.sessionID,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: identity.sessionID),
              case let .unique(writer) = destination.runtimeSessionStore.resolveWriter(
                  sessionID: identity.sessionID, expectedWorkspaceID: identity.workspaceID
              ), writer.identity == identity, writer.currentCanonicalHost != nil
        else { return nil }
        return writer
    }

    func isCurrent() -> Bool {
        currentWriter != nil
    }

    func send(_ text: String) async -> AgentModeViewModel.UserTurnSubmissionResult {
        guard let writer = currentWriter, writer.session.hasLoadedPersistedState,
              !writer.session.terminalCommitInProgress,
              let actions = destination?.ui.sharedSession.resolveActions?(identity, tabID)
        else {
            return .blocked(message: "Session ownership changed. Reopen the chat before sending.")
        }
        return await actions.submit(text)
    }

    func reveal() async {
        guard currentWriter != nil, let actions = destination?.ui.sharedSession.resolveActions?(identity, tabID) else { return }
        await actions.reveal()
    }

    /// An explicit visit to a detached writer reuses the adoption transaction.
    /// It validates the owner again after every suspension before installing the host.
    func resumeHere() async {
        guard let writer = currentWriter, writer.hasDetachedCanonicalHost,
              let destination, var workspace = destination.workspaceManager?.activeWorkspace,
              workspace.composeTabs.contains(where: { $0.id == tabID && $0.activeAgentSessionID == identity.sessionID })
        else { return }
        workspace.activeComposeTabID = tabID
        await destination.handleWorkspaceSwitch(workspace)
        // Only the exact writer may receive this window's unsent input.
        guard !draft.text.isEmpty, writer.isCurrent, destination.runtimeSessionStore === writer.scope,
              destination.sessions[tabID] === writer.session, !destination.isAwaitingWorkspaceAdoption,
              !destination.hasPreparedForWindowClose, !destination.hasDetachedClosingPresentation else { return }
        if destination.draftRuntime.text(for: tabID) != draft.text {
            destination.restoreComposerDraft(
                tabID: tabID, text: draft.text, message: "Your window’s draft was restored.", strategy: .prependAlways
            )
        }
        draft.text = ""
    }
}

@MainActor
final class AgentWindowSessionDraft: ObservableObject {
    @Published var text = ""
}

@MainActor
final class AgentWindowSessionStore: ObservableObject {
    var resolveActions: AgentWindowSessionActions.Resolver?
    private var drafts: [UUID: (AgentSessionRuntimeStore.WriterIdentity, AgentWindowSessionDraft)] = [:]

    func draft(for identity: AgentSessionRuntimeStore.WriterIdentity) -> AgentWindowSessionDraft {
        if let (binding, draft) = drafts[identity.sessionID], binding == identity { return draft }
        let draft = AgentWindowSessionDraft()
        drafts[identity.sessionID] = (identity, draft)
        return draft
    }

    @Published private(set) var current: AgentWindowSessionProjection?
    @Published var readOnly: (tabID: UUID, transcript: AgentRunningSessionTranscript?)?
    var releaseObservation: AnyCancellable?

    func detach() {
        if current != nil { current = nil }
        releaseObservation = nil
        if readOnly != nil { readOnly = nil }
        drafts = drafts.filter { !$0.value.1.text.isEmpty }
    }

    func attach(_ projection: AgentWindowSessionProjection) {
        current = projection
    }

    /// An exact retained writer can supply rows without granting any interactive actions.
    /// Only absence permits the ordinary disk restoration path to acquire a local writer.
    func presentRetainedTranscriptIfNeeded(tabID: UUID, in viewModel: AgentModeViewModel) -> Bool {
        guard viewModel.canonicalWorkspaceHostPreparation != nil, viewModel.sessions[tabID] == nil,
              let sessionID = viewModel.explicitActiveSessionID(for: tabID) else { return false }
        let resolution = viewModel.runtimeSessionStore.resolveWriter(sessionID: sessionID)
        let blocked = AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID)
        if case .unavailable(.absent) = resolution, !blocked { return false }
        guard let owner = viewModel.sessionIndexOwner, let manager = viewModel.workspaceManager
        else {
            readOnly = (tabID, nil)
            return true
        }
        let readerScope = viewModel.runtimeSessionStore.id
        let generation = viewModel.sessionActivationGeneration
        let isCurrent: @MainActor () -> Bool = { [weak viewModel, weak manager] in
            guard let viewModel, let manager, !viewModel.hasPreparedForWindowClose, !viewModel.hasDetachedClosingPresentation,
                  viewModel.sessionActivationGeneration == generation, viewModel.runtimeSessionStore.id == readerScope,
                  viewModel.sessionIndexStore.isOwnerCurrent(owner),
                  manager.activeWorkspaceID == owner.workspaceID, viewModel.currentTabID == tabID else { return false }
            let carriers = manager.sessionCarriers(sessionIDs: [sessionID], tabIDs: [tabID])
            guard carriers.count == 1, let carrier = carriers.first else { return false }
            return carrier.workspaceID == owner.workspaceID && carrier.stashedTabID == nil
                && carrier.tab.id == tabID && carrier.tab.activeAgentSessionID == sessionID
        }
        guard isCurrent() else {
            readOnly = (tabID, nil)
            return true
        }
        if blocked {
            readOnly = (tabID, nil)
            guard AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID) else { return true }
            Task { [weak viewModel] in
                guard await AgentSessionDeletionRegistry.shared.waitForDeletionAttemptToSettle(sessionID: sessionID) == nil,
                      isCurrent() else { return }
                viewModel?.onTabChanged(tabID)
            }
            return true
        }
        guard case let .unique(writer) = resolution, writer.scope !== viewModel.runtimeSessionStore,
              writer.binding.tabID == tabID, writer.session.tabID == tabID, owner.workspaceID == writer.identity.workspaceID,
              writer.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID == sessionID
        else {
            readOnly = (tabID, nil)
            return true
        }
        // Retirement can release the claim while this tab remains selected. Only confirmed
        // absence permits re-entry into normal disk hydration, never another live incarnation.
        releaseObservation = viewModel.runtimeSessionStore.store.writerRunStateChanges.sink { [weak viewModel, weak scope = writer.scope] ids in
            guard ids.contains(sessionID), scope?.isRetiring != false, let viewModel, isCurrent(),
                  !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID),
                  case .unavailable(.absent) = viewModel.runtimeSessionStore.resolveWriter(sessionID: sessionID) else { return }
            viewModel.onTabChanged(tabID)
        }
        let transcript = writer.isRetainedTranscriptSource ? AgentRunningSessionTranscript(
            writer: writer, title: manager.composeTab(with: tabID)?.name ?? "Agent Session",
            carrierChanges: manager.$workspaces.dropFirst().map { _ in () }.eraseToAnyPublisher(), selectionIsCurrent: isCurrent
        ) : nil
        readOnly = (tabID, transcript)
        return true
    }
}

extension AgentModeViewModel {
    func presentSharedSessionIfNeeded(tabID: UUID) -> Bool {
        guard canonicalWorkspaceHostPreparation != nil, sessions[tabID] == nil,
              let sessionID = explicitActiveSessionID(for: tabID),
              let projection = AgentWindowSessionProjection(self, tabID: tabID, sessionID: sessionID)
        else { return false }
        ui.sharedSession.attach(projection)
        return true
    }
}
