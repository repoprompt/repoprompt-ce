import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer

extension MCPPhysicalOracleToolService {
    func backgroundCaller(args: [String: Value], invocation: ToolInvocationContext, tool: String) async throws -> OracleBackgroundCaller? {
        guard let connectionID = invocation.connectionID, await liveRunPurpose(connectionID) == .agentModeRun else { return nil }
        guard let context = try? await requireCurrentTabContext(tool),
              let tabID = try? await resolveTabIDForAgentMode(args, connectionID),
              let window = try? requireTargetWindow()
        else { return nil }
        guard context.tabID == tabID, let workspaceID = context.workspaceID,
              window.workspaceManager.activeWorkspaceID == workspaceID,
              let sessionID = context.activeAgentSessionID, let runID = context.runID
        else { return nil }
        let resolvedSession: AgentTabSession? = if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: sessionID, expectedWorkspaceID: workspaceID
        ), writer.isCurrent, writer.session.tabID == tabID {
            writer.session
        } else {
            window.agentModeViewModel.session(for: tabID, createIfNeeded: false)
        }
        guard let session = resolvedSession,
              session.activeAgentSessionID == sessionID, session.runID == runID,
              session.permitsBoundOperationAndSave, !session.bindingTransitionInProgress,
              let binding = session.persistentSessionBindingIdentity,
              session.authoritativeHydratedBinding == binding,
              session.authoritativeHydratedBindingTransitionGeneration == session.bindingTransitionGeneration
        else { return nil }
        let owner = OracleBackgroundInvocationRegistry.Owner(workspaceID: workspaceID, binding: binding)
        return OracleBackgroundCaller(session: session, owner: owner, runID: runID, bindingTransitionGeneration: session.bindingTransitionGeneration, stopFence: .init(session: session)) {
            let liveSession: AgentTabSession? = if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                sessionID: owner.binding.sessionID, expectedWorkspaceID: owner.workspaceID
            ), writer.isCurrent, writer.session.tabID == owner.binding.tabID {
                writer.session
            } else {
                window.agentModeViewModel.session(for: owner.binding.tabID, createIfNeeded: false)
            }
            return !window.isClosing && !WindowStatesManager.shared.isTerminating && !window.workspaceManager.isSwitchingWorkspace
                && !session.bindingTransitionInProgress && !session.worktreeBindingTransitionInProgress && !session.isChangingExecutionLocation
                && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: owner.binding.sessionID)
                && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: owner.binding.sessionID)
                && window.workspaceManager.activeWorkspaceID == owner.workspaceID
                && liveSession === session
                && session.persistentSessionBindingIdentity == owner.binding
        }
    }
}

extension OracleBackgroundCaller {
    init(
        session: AgentTabSession,
        owner: OracleBackgroundInvocationRegistry.Owner,
        runID: UUID,
        bindingTransitionGeneration: UInt64,
        stopFence: AgentRunStartStopFence,
        settled: @escaping @MainActor @Sendable () -> Void = {},
        validate: @escaping @MainActor () -> Bool
    ) {
        let attempt = session.activeRunAttemptID
        let current: @MainActor () -> Bool = {
            validate() && session.runID == runID && session.activeRunAttemptID == attempt && stopFence.permitsStart(of: session)
        }
        self.init(owner: owner, runID: runID, validate: current, bindingIsCurrent: validate, admitsStart: {
            current() && session.bindingTransitionGeneration == bindingTransitionGeneration && session.runState.isActive
        }, installStopOwner: {
            session.installOracleBackgroundOwnerIfDrained(owner)
        }, settled: settled)
    }
}
