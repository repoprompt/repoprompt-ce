import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// App composition resolves these actions for a fresh writer identity on each
/// invocation. The reader never caches a window or keeps its presenter alive.
@MainActor
struct AgentWindowSessionActions {
    typealias Resolver = @MainActor (AgentSessionRuntimeStore.WriterIdentity, UUID) -> AgentWindowSessionActions?
    let submit: @MainActor (String) async -> AgentModeViewModel.UserTurnSubmissionResult
    let stop: @MainActor () async -> Bool
    let reveal: (@MainActor () async -> Void)?

    init(
        submit: @escaping @MainActor (String) async -> AgentModeViewModel.UserTurnSubmissionResult,
        stop: @escaping @MainActor () async -> Bool = { false },
        reveal: (@MainActor () async -> Void)? = nil
    ) {
        self.submit = submit
        self.stop = stop
        self.reveal = reveal
    }
}

/// A window can follow an exact writer without acquiring its mutable session,
/// registering another endpoint or replacing its interactive presentation.
@MainActor
final class AgentWindowSessionProjection: Identifiable {
    let id = UUID()
    let tabID: UUID
    let sessionID: UUID
    let isRetainedSession: Bool
    let isSubagent: Bool
    let draft: AgentWindowSessionDraft
    let transcript: AgentRunningSessionTranscript
    private let identity: AgentSessionRuntimeStore.WriterIdentity
    private weak var destination: AgentModeViewModel?
    private let activation: AgentModeViewModel.SessionIndexOwner
    private let readerScopeID: UUID
    private var handoffTask: Task<Void, Never>?

    init?(_ destination: AgentModeViewModel, tabID: UUID, sessionID: UUID) {
        guard let activation = destination.sessionIndexOwner,
              let workspaceID = activation.workspaceID,
              case let .unique(writer) = destination.runtimeSessionStore.resolveWriter(
                  sessionID: sessionID, expectedWorkspaceID: workspaceID
              ), writer.scope !== destination.runtimeSessionStore, writer.binding.tabID == tabID,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID),
              let host = writer.currentCanonicalHost
        else { return nil }
        let retainedID = host.workspaceActivation?.retainedCarrierSessionID
        let isRetained = retainedID == sessionID
        guard retainedID == nil || isRetained else { return nil }
        if isRetained {
            guard destination.workspaceManager?.activeWorkspace?.composeTabs.contains(where: {
                $0.id == tabID && $0.activeAgentSessionID == sessionID
            }) == true else { return nil }
        }
        self.destination = destination
        self.activation = activation
        self.tabID = tabID
        self.sessionID = sessionID
        isRetainedSession = isRetained
        isSubagent = isRetained && host.workspaceActivation?.savedCarrierSessionID == nil
        draft = destination.ui.sharedSession.draft(for: writer.identity)
        identity = writer.identity
        readerScopeID = destination.runtimeSessionStore.id
        transcript = AgentRunningSessionTranscript(
            writer: writer,
            title: destination.workspaceManager?.composeTab(with: tabID)?.name ?? "Agent Session"
        )
        transcript.onSnapshotUpdated = { [weak self] snapshot in
            self?.handleSnapshotUpdated(snapshot)
        }
        transcript.onWriterReleased = { [weak self] in
            self?.handleWriterReleased()
        }
    }

    func cancelPendingHandoff() {
        handoffTask?.cancel()
        handoffTask = nil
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

    private func currentInteractionContext() -> (
        command: AgentSessionRuntimeStore.Command,
        runtime: AgentSessionInteractionRuntime
    )? {
        guard let writer = currentWriter,
              let runtime = writer.scope.installedInteractions,
              let command = try? writer.admitCommand().get()
        else { return nil }
        return (command, runtime)
    }

    func isCurrent() -> Bool {
        currentWriter != nil
    }

    var canSend: Bool {
        guard transcript.snapshot != nil else { return false }
        return isRetainedSession || !transcript.isDetached
    }

    func send(_ text: String) async -> AgentModeViewModel.UserTurnSubmissionResult {
        guard let writer = currentWriter, writer.session.hasLoadedPersistedState,
              !writer.session.terminalCommitInProgress
        else {
            return .blocked(message: "Session ownership changed. Reopen the chat before sending.")
        }
        if let actions = destination?.ui.sharedSession.resolveActions?(identity, tabID) {
            return await actions.submit(text)
        }
        if isRetainedSession, let host = writer.currentCanonicalHost {
            switch await AgentHeadlessHumanTurnRunner.submit(text: text, writer: writer, host: host) {
            case .submitted:
                return .submitted
            case let .blocked(message):
                return .blocked(message: message)
            }
        }
        return .blocked(message: "Session ownership changed. Reopen the chat before sending.")
    }

    @discardableResult
    func stop() async -> Bool {
        guard let writer = currentWriter else { return false }
        if let actions = destination?.ui.sharedSession.resolveActions?(identity, tabID) {
            return await actions.stop()
        }
        if isRetainedSession, let host = writer.currentCanonicalHost {
            return await AgentHeadlessHumanTurnRunner.cancelRun(writer: writer, host: host)
        }
        return false
    }

    func reveal() async {
        guard !isRetainedSession, currentWriter != nil,
              let actions = destination?.ui.sharedSession.resolveActions?(identity, tabID)
        else { return }
        await actions.reveal?()
    }

    // MARK: - Pending Interaction Resolution

    func isCodexHookApprovalStrictModeEnabled() -> Bool {
        guard let context = currentInteractionContext() else { return true }
        return context.runtime.isCodexHookApprovalStrictModeEnabled(for: context.command.writer.session)
    }

    func submitCodexHookReviewDecision(
        requestID: UUID,
        decision: AgentCodexHookReviewDecision
    ) async throws {
        guard let context = currentInteractionContext() else {
            throw AgentCodexHookReviewResolutionError.staleWriter
        }
        try await context.runtime.submitCodexHookReviewDecision(
            command: context.command,
            requestID: requestID,
            decision: decision
        )
    }

    func submitApplyEditsReviewDecision(reviewID: UUID, decision: ApplyEditsReviewDecision) async {
        guard let context = currentInteractionContext() else { return }
        await context.runtime.submitApplyEditsReviewDecision(
            command: context.command,
            reviewID: reviewID,
            decision: decision
        )
    }

    func submitWorktreeMergeReviewDecision(reviewID: UUID, decision: WorktreeMergeReviewDecision) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.submitWorktreeMergeReviewDecision(
            command: context.command,
            reviewID: reviewID,
            decision: decision
        )
    }

    func submitApprovalDecision(requestID: UUID, decision: AgentApprovalDecision) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.submitApprovalDecision(
            command: context.command,
            requestID: requestID,
            decision: decision,
            rememberExplicitSessionApproval: true
        )
    }

    func submitPermissionsDecision(requestID: UUID, decision: AgentApprovalDecision) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.submitPermissionsDecision(
            command: context.command,
            requestID: requestID,
            decision: decision
        )
    }

    func submitMCPElicitationResponse(requestID: UUID, response: AgentMCPElicitationResponse) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.submitMCPElicitationResponse(
            command: context.command,
            requestID: requestID,
            response: response
        )
    }

    func submitUserInputResponse(requestID: UUID, response: AgentRequestUserInputResponse) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.submitUserInputResponse(
            command: context.command,
            requestID: requestID,
            response: response
        )
    }

    func updateAskUserDraft(interactionID: UUID, questionID: String, draft: AgentAskUserDraft) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.updateAskUserDraft(
            command: context.command,
            interactionID: interactionID,
            questionID: questionID,
            draft: draft
        )
    }

    func updateAskUserQuestionIndex(interactionID: UUID, index: Int) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.updateAskUserQuestionIndex(
            command: context.command,
            interactionID: interactionID,
            index: index
        )
    }

    func resolveAskUserResponse(interactionID: UUID, skipAll: Bool) {
        guard let context = currentInteractionContext() else { return }
        if skipAll {
            context.runtime.skipAskUser(command: context.command, interactionID: interactionID)
        } else {
            _ = try? context.runtime.resolveAskUserResponse(
                command: context.command,
                interactionID: interactionID,
                skipAll: false
            )
        }
    }

    func noteAskUserCardActivity(interactionID: UUID) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.noteAskUserCardActivity(command: context.command, interactionID: interactionID)
    }

    // MARK: - Handoff & Continuation

    /// An explicit visit to a detached writer reuses the adoption transaction (for peer workspace hosts)
    /// or gracefully retires a settled retained child/saved host so this window loads the tab locally.
    func resumeHere() async {
        if isRetainedSession {
            await handoffRetainedSessionToLocalTab()
            return
        }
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

    private func handleSnapshotUpdated(_ snapshot: AgentRunningSessionTranscript.Snapshot) {
        guard isRetainedSession, !snapshot.runState.isActive, snapshot.canHandOffToLocalTab else { return }
        scheduleAutomaticHandoffIfNeeded()
    }

    private func handleWriterReleased() {
        guard isRetainedSession else { return }
        scheduleAutomaticHandoffIfNeeded()
    }

    fileprivate func scheduleAutomaticHandoffIfNeeded() {
        guard isRetainedSession, handoffTask == nil else { return }
        handoffTask = Task { @MainActor [weak self] in
            defer { self?.handoffTask = nil }
            await self?.handoffRetainedSessionToLocalTab()
        }
    }

    private func handoffRetainedSessionToLocalTab() async {
        guard isRetainedSession,
              let destination,
              !destination.hasPreparedForWindowClose,
              !destination.hasDetachedClosingPresentation,
              destination.ui.sharedSession.current === self,
              destination.currentTabID == tabID,
              destination.runtimeSessionStore.id == readerScopeID,
              destination.sessionIndexStore.isOwnerCurrent(activation),
              !destination.isAwaitingWorkspaceAdoption,
              let manager = destination.workspaceManager,
              !manager.isSwitchingWorkspace,
              manager.activeWorkspaceID == identity.workspaceID,
              manager.activeAgentSessionID(forTabID: tabID) == identity.sessionID,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: identity.sessionID)
        else { return }

        switch destination.runtimeSessionStore.resolveWriter(
            sessionID: identity.sessionID, expectedWorkspaceID: identity.workspaceID
        ) {
        case let .unique(writer):
            guard writer.identity == identity,
                  let host = writer.currentCanonicalHost,
                  host.retainedControlRegistration == nil,
                  writer.session.mcpControlContext == nil,
                  writer.scope.settlement(for: writer.session).canJoinHostDrain,
                  let owners = destination.preparedSessionRuntimes,
                  owners.claimPreparedRuntimeVisit(identity.sessionID)
            else { return }
            defer { owners.finishPreparedRuntimeVisit(identity.sessionID) }
            let released = await owners.releasePreparedOversightOwnerForVisit(
                sessionID: identity.sessionID,
                preparingReplacement: false
            )
            guard released else { return }
        case .unavailable(.absent):
            break
        case .unavailable, .conflicting:
            return
        }

        guard !Task.isCancelled,
              !destination.hasPreparedForWindowClose,
              !destination.hasDetachedClosingPresentation,
              destination.ui.sharedSession.current === self,
              destination.currentTabID == tabID,
              destination.runtimeSessionStore.id == readerScopeID,
              destination.sessionIndexStore.isOwnerCurrent(activation),
              !destination.isAwaitingWorkspaceAdoption,
              let manager = destination.workspaceManager,
              !manager.isSwitchingWorkspace,
              manager.activeWorkspaceID == identity.workspaceID,
              manager.activeAgentSessionID(forTabID: tabID) == identity.sessionID,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: identity.sessionID),
              case .unavailable(.absent) = destination.runtimeSessionStore.resolveWriter(
                  sessionID: identity.sessionID, expectedWorkspaceID: identity.workspaceID
              )
        else { return }

        let unsentDraft = draft.text
        destination.onTabChanged(tabID)
        guard !unsentDraft.isEmpty,
              destination.currentTabID == tabID,
              destination.ui.sharedSession.current == nil,
              let localSession = destination.sessions[tabID],
              localSession.activeAgentSessionID == identity.sessionID
        else { return }
        if destination.draftRuntime.text(for: tabID) != unsentDraft {
            destination.restoreComposerDraft(
                tabID: tabID,
                text: unsentDraft,
                message: "Your draft was restored.",
                strategy: .prependAlways
            )
        }
        draft.text = ""
    }

    static func canPresent(_ destination: AgentModeViewModel, tabID: UUID, expectedSessionID: UUID?) -> Bool {
        guard destination.canonicalWorkspaceHostPreparation != nil,
              destination.sessions[tabID] == nil,
              let activation = destination.sessionIndexOwner,
              let workspaceID = activation.workspaceID,
              let workspace = destination.workspaceManager?.activeWorkspace,
              workspace.id == workspaceID,
              let tab = workspace.composeTabs.first(where: { $0.id == tabID }),
              let sessionID = expectedSessionID ?? tab.activeAgentSessionID,
              tab.activeAgentSessionID == sessionID,
              case let .unique(writer) = destination.runtimeSessionStore.resolveWriter(
                  sessionID: sessionID, expectedWorkspaceID: workspaceID
              ),
              writer.scope !== destination.runtimeSessionStore,
              writer.binding.tabID == tabID,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID),
              let host = writer.currentCanonicalHost
        else { return false }
        let retainedID = host.workspaceActivation?.retainedCarrierSessionID
        return retainedID == nil || retainedID == sessionID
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

    func detach() {
        current?.cancelPendingHandoff()
        if current != nil { current = nil }
        drafts = drafts.filter { !$0.value.1.text.isEmpty }
    }

    func attach(_ projection: AgentWindowSessionProjection) {
        current?.cancelPendingHandoff()
        current = projection
        if projection.isRetainedSession,
           let snapshot = projection.transcript.snapshot,
           !snapshot.runState.isActive,
           snapshot.canHandOffToLocalTab
        {
            projection.scheduleAutomaticHandoffIfNeeded()
        }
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
