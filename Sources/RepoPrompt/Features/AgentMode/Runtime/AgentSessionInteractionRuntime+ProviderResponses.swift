import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

@MainActor
extension AgentSessionInteractionRuntime {
    static func allowsApprovalAmendment(for request: AgentApprovalRequest, session: AgentTabSession) -> Bool {
        guard request.supportsExecpolicyAmendment else { return false }
        switch request.requestID {
        case .codex:
            return CodexAgentModeCoordinator.computerUseAllowsDecision(.acceptForSession, session: session)
        case .claudeControl:
            return false
        case .acp:
            return session.permissionProfile != .mcpSafeDefaults
        }
    }

    static func allowsApprovalDecision(
        _ decision: AgentApprovalDecision,
        request: AgentApprovalRequest,
        session: AgentTabSession,
        rememberExplicitSessionApproval: Bool = false
    ) -> Bool {
        guard CodexAgentModeCoordinator.allowsApprovalDecision(decision, request: request, session: session) else { return false }
        switch (request.requestID, decision) {
        case (_, .acceptWithExecpolicyAmendment):
            return allowsApprovalAmendment(for: request, session: session)
        case (.claudeControl, .acceptForSession):
            return rememberExplicitSessionApproval && session.permissionProfile != .mcpSafeDefaults && request.sessionApprovalScope == .toolSession
        case (.acp, .acceptForSession):
            return session.permissionProfile != .mcpSafeDefaults
        default:
            return true
        }
    }

    /// Consume consent synchronously from the captured writer. A true result acknowledges local
    /// consumption and tracked dispatch, not provider delivery. Each response carries its ingress
    /// receipt; the client refuses a replacement transport at the physical write.
    @discardableResult
    func submitApprovalDecision(
        command: AgentSessionRuntimeStore.Command,
        requestID: UUID,
        decision: AgentApprovalDecision,
        rememberExplicitSessionApproval: Bool = false
    ) -> Bool {
        let session = command.writer.session
        guard command.writer.scope === scope, command.isCurrent,
              let request = session.pendingApproval(matching: requestID),
              Self.allowsApprovalDecision(decision, request: request, session: session, rememberExplicitSessionApproval: rememberExplicitSessionApproval)
        else { return false }
        switch request.requestID {
        case let .codex(receipt):
            guard let controller = session.codexController,
                  let result = CodexAgentModeCoordinator.buildApprovalResult(decision: decision, request: request) else { return false }
            session.removePendingApproval(id: request.id)
            Self.reconcileInteractiveRunState(session)
            publishRunInteractionStateChange(for: session, reason: .approvalResponseSubmitted)
            performEffect(for: session) {
                await controller.respondToServerRequest(receipt: receipt, result: result)
            }
        case let .claudeControl(providerRequestID):
            guard let controller = session.claudeController else { return false }
            session.removePendingApproval(id: request.id)
            Self.reconcileInteractiveRunState(session)
            if session.runState == .running {
                session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
                session.setRunningStatus("Thinking…", source: .transport)
            }
            publishRunInteractionStateChange(for: session, reason: .approvalResponseSubmitted)
            performEffect(for: session) {
                let rememberApproval = rememberExplicitSessionApproval && session.permissionProfile != .mcpSafeDefaults
                await controller.respondToPermissionRequest(id: providerRequestID, decision: decision, rememberExplicitSessionApproval: rememberApproval)
            }
        case let .acp(providerRequestID):
            let controller = session.acpController
            session.removePendingApproval(id: request.id)
            Self.reconcileInteractiveRunState(session)
            publishRunInteractionStateChange(for: session, reason: .approvalResponseSubmitted)
            performEffect(for: session) {
                let currentDecision = Self.allowsApprovalDecision(decision, request: request, session: session) ? decision : .cancel
                await controller?.respondToPermissionRequest(id: providerRequestID, decision: currentDecision)
            }
        }
        scope?.presentation.makeRunHooks().requestUIRefresh(session, true)
        return true
    }

    /// Match the existing authoritative turn tuple before capturing a cancel follow-up. The
    /// controller's expected-turn API remains the final fence after the response suspension.
    private func responseTurn(for session: AgentTabSession) -> (threadID: String, turnID: String)? {
        guard let controller = session.codexController,
              let identity = session.codexAuthoritativeActiveTurn,
              identity.controllerInstanceID == ObjectIdentifier(controller),
              identity.controllerGeneration == session.codexControllerGeneration,
              identity.threadID == session.codexConversationID,
              identity.runID == session.runID,
              identity.runAttemptID == session.activeRunAttemptID else { return nil }
        return (identity.threadID, identity.turnID)
    }

    @discardableResult
    func submitPermissionsDecision(command: AgentSessionRuntimeStore.Command, requestID: UUID, decision: AgentApprovalDecision) -> Bool {
        let session = command.writer.session
        guard command.writer.scope === scope, command.isCurrent,
              let request = session.pendingPermissionsRequest, request.id == requestID,
              let controller = session.codexController,
              CodexAgentModeCoordinator.computerUseAllowsDecision(decision, session: session) else { return false }
        let result = CodexAgentModeCoordinator.buildPermissionsResult(decision: decision, request: request)
        let turn = responseTurn(for: session)
        session.pendingPermissionsRequest = nil
        Self.reconcileInteractiveRunState(session)
        publishRunInteractionStateChange(for: session, reason: .permissionsResponseSubmitted)
        scope?.presentation.makeRunHooks().requestUIRefresh(session, true)
        performEffect(for: session) {
            let delivery = await controller.respondToServerRequest(receipt: request.receipt, result: result)
            // Never discover a new current turn after the response suspension. Without an
            // originating authoritative turn, cancellation only settles the permission request.
            if case .cancel = decision, delivery == .written, let turn {
                _ = try? await controller.interruptUserTurn(expectedThreadID: turn.threadID, expectedTurnID: turn.turnID, answering: request.receipt)
            }
        }
        return true
    }

    @discardableResult
    func submitMCPElicitationResponse(command: AgentSessionRuntimeStore.Command, requestID: UUID, response: AgentMCPElicitationResponse) -> Bool {
        let session = command.writer.session
        guard command.writer.scope === scope, command.isCurrent,
              let request = session.pendingMCPElicitationRequest, request.id == requestID,
              let controller = session.codexController else { return false }
        let turn = responseTurn(for: session)
        session.pendingMCPElicitationRequest = nil
        if !session.queuedMCPElicitationRequests.isEmpty {
            session.pendingMCPElicitationRequest = session.queuedMCPElicitationRequests.removeFirst()
        }
        Self.reconcileInteractiveRunState(session)
        publishRunInteractionStateChange(for: session, reason: .mcpElicitationResponseSubmitted)
        scope?.presentation.makeRunHooks().requestUIRefresh(session, true)
        scope?.mcp.handleObservedMCPStateChange(for: session)
        performEffect(for: session) {
            let delivery = await controller.respondToServerRequest(receipt: request.receipt, result: response.jsonObject)
            if response.action == .cancel, delivery == .written, let turn {
                _ = try? await controller.interruptUserTurn(expectedThreadID: turn.threadID, expectedTurnID: turn.turnID, answering: request.receipt)
            }
        }
        return true
    }

    @discardableResult
    func submitUserInputResponse(command: AgentSessionRuntimeStore.Command, requestID: UUID, response: AgentRequestUserInputResponse) -> Bool {
        let session = command.writer.session
        guard command.writer.scope === scope, command.isCurrent,
              let request = session.pendingUserInputRequest, request.id == requestID else { return false }
        if session.codexControllerFeatureState?.computerUseEnabled == true,
           !request.allowsComputerUseResponse(response) { return false }
        // Preserve ordinary callers' existing local settlement even without a controller.
        let controller = session.codexController
        session.pendingUserInputRequest = nil
        if !session.queuedUserInputRequests.isEmpty { session.pendingUserInputRequest = session.queuedUserInputRequests.removeFirst() }
        Self.reconcileInteractiveRunState(session)
        publishRunInteractionStateChange(for: session, reason: .userInputResponseSubmitted)
        scope?.presentation.bindingChanged(session)
        scope?.presentation.makeRunHooks().requestUIRefresh(session, true)
        performEffect(for: session) {
            await controller?.respondToServerRequest(receipt: request.receipt, result: response.jsonObject)
        }
        return true
    }
}
