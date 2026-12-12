import Combine
import Foundation
import RepoPromptAgentRuntime

extension AgentSessionCarrierResolver.RuntimeOwner {
    /// Entry shared by Command Center and sibling windows. The existing composer
    /// transaction performs admission and owns the claim through acknowledgement.
    func submitHumanTurn(_ text: String) async -> AgentModeViewModel.UserTurnSubmissionResult {
        let vm = location.window.agentModeViewModel
        guard !Task.isCancelled, SessionAdminWindows.isCurrent(self),
              let target = vm.makeComposerSubmitTarget(tabID: session.tabID, session: session),
              target.route == .existingAgentSession
        else {
            return .blocked(message: "The session changed before Send.")
        }
        return await vm.submitUserTurnCreatingSessionIfNeeded(
            text: text, target: target, draftOrigin: .separateEditor, createAndActivateSessionTab: { nil }
        )
    }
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
              writer.isCurrent,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID),
              let host = writer.scope.executableHost,
              AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(writer, host: host),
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
              ), writer.identity == identity, writer.isCurrent,
              let host = writer.scope.executableHost,
              AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(writer, host: host)
        else { return nil }
        return writer
    }

    func isCurrent() -> Bool {
        currentWriter != nil
    }

    private func presenter() -> AgentSessionCarrierResolver.RuntimeOwner? {
        guard currentWriter != nil else { return nil }
        let evidence = AgentSessionCarrierResolver.capture(
            windows: WindowStatesManager.shared.allWindows, sessionIDs: [identity.sessionID], includeRuntimeOwners: true
        )
        guard let owner = evidence.presenter(
            sessionID: identity.sessionID, workspaceID: identity.workspaceID, tabID: tabID
        ), owner.writer.identity == identity else { return nil }
        return owner
    }

    func send(_ text: String) async -> AgentModeViewModel.UserTurnSubmissionResult {
        guard let owner = presenter(), owner.session.hasLoadedPersistedState,
              !owner.session.terminalCommitInProgress
        else {
            return .blocked(message: "Session ownership changed. Reopen the chat before sending.")
        }
        return await owner.submitHumanTurn(text)
    }

    func reveal() async {
        guard let owner = presenter() else { return }
        _ = await AppDeepLinkRouter.shared.route(agentSession: .init(
            windowID: owner.location.window.windowID, workspaceID: identity.workspaceID,
            tabID: tabID, sessionID: identity.sessionID
        ))
    }

    /// An explicit visit to a detached writer reuses the adoption transaction.
    /// It validates the owner again after every suspension before installing the host.
    func resumeHere() async {
        guard let writer = currentWriter, AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer),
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
    private var drafts: [UUID: (AgentSessionRuntimeStore.WriterIdentity, AgentWindowSessionDraft)] = [:]

    func draft(for identity: AgentSessionRuntimeStore.WriterIdentity) -> AgentWindowSessionDraft {
        if let (binding, draft) = drafts[identity.sessionID], binding == identity { return draft }
        let draft = AgentWindowSessionDraft()
        drafts[identity.sessionID] = (identity, draft)
        return draft
    }

    @Published private(set) var current: AgentWindowSessionProjection?

    func detach() {
        if current != nil { current = nil }
        drafts = drafts.filter { !$0.value.1.text.isEmpty }
    }

    func attach(_ projection: AgentWindowSessionProjection) {
        current = projection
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
