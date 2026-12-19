import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared

extension AgentSessionMCPRuntime {
    nonisolated static func externalClientMessageFrame(_ text: String, context: String?) -> String {
        let body = AgentSessionLinkMessageEnvelope.escaped(AgentSessionLinkMessageEnvelope.sanitizedBody(text))
        let contextFrame = if let context, !context.isEmpty {
            "<context>\n\(AgentSessionLinkMessageEnvelope.escaped(AgentSessionLinkMessageEnvelope.sanitizedBody(context)))\n</context>\n"
        } else { "" }
        return "<client_message source=\"local_client\" verified=\"false\">\n\(contextFrame)<message>\n\(body)\n</message>\n</client_message>"
    }

    func hasProtectedResidentPrompt(_ session: AgentTabSession) -> Bool {
        session.pendingApplyEditsReview != nil || session.pendingWorktreeMergeReview != nil
            || mcpPendingInteraction(for: session).map { $0.kind != .instruction } == true
    }

    func hasAgentsMapProtectedPrompt(_ session: AgentTabSession, includesHookGateOperation: Bool = true) -> Bool {
        hasProtectedResidentPrompt(session)
            || (includesHookGateOperation && session.hasActiveCodexHookGateOperation)
            || !session.queuedUserInputRequests.isEmpty
            || !session.queuedMCPElicitationRequests.isEmpty
            || (session.runState == .waitingForUser && session.instructionContinuation == nil)
    }

    func directDispatchFence(
        for session: AgentTabSession, targetIsCurrent: @escaping AgentDispatchCondition
    ) -> AgentDispatchCondition {
        { [weak self, weak session] in
            guard let self, let session else { return false }
            // A first-turn launch installs its own hook gate. Actual reviews stay protected.
            return targetIsCurrent() && !hasAgentsMapProtectedPrompt(session, includesHookGateOperation: false)
        }
    }

    /// The original window may revoke a pending request, but only its admitted writer can
    /// claim and launch the next turn. No composer or presentation state is borrowed.
    func submitDirectFollowUp(
        _ input: AgentDirectSendQueue.Input, to session: AgentTabSession, using execution: AgentSessionLinkExecutionRuntime
    ) async {
        guard session.permitsDirectSend(input), !session.isAwaitingWorkspaceAdoption,
              session.restorationAdmissionFailureMessage == nil, !session.subscriptionAccountBinding.blocksProviderOperations,
              !hasAgentsMapProtectedPrompt(session), session.selectedAgent.acpProviderID != nil,
              let command = execution.admit(endpoint: input.endpoint), command.writer.session === session,
              let host = command.writer.scope.executableHost,
              case .idleTurn = session.directSendAdmission(
                  route: execution.agentSessionLinkManagedSteerRoute(for: session), direct: true, draining: true
              ),
              let target = command.writer.scope.submissions.programmaticTarget(command),
              let claim = execution.claimComposerSubmitAttempt(AgentComposerSubmitAttempt(
                  id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
              )) else { return }
        let isCurrent: AgentDispatchCondition = { [weak session] in
            guard let session else { return false }
            return session.permitsDirectSend(input)
        }
        _ = await persistResidentTurn(
            using: execution, session: session, endpoint: input.endpoint, claim: claim, displayText: input.text,
            frame: Self.externalClientMessageFrame(input.text, context: input.metadata.context),
            workflow: nil, routeSupport: host.effectiveWorkflowRouteToolSupport,
            externalInputMetadata: input.metadata, attachments: [], targetIsCurrent: isCurrent,
            mapFence: directDispatchFence(for: session, targetIsCurrent: isCurrent), drainingDirectSend: true
        )
    }

    func persistResidentTurn(
        using linkExecutionRuntime: AgentSessionLinkExecutionRuntime, session: AgentTabSession,
        endpoint: DomainAgentSessionLinkEndpointIdentity, claim: AgentSessionComposerSubmitClaim,
        displayText: String, frame: String, workflow: AgentWorkflowDefinition?, routeSupport: MCPRouteToolSupport,
        externalInputMetadata: AgentExternalInputMetadata?, attachments: [AgentFileAttachment],
        targetIsCurrent: @escaping AgentDispatchCondition, mapFence: AgentDispatchCondition?,
        drainingDirectSend: Bool = false
    ) async -> (AgentSessionLinkSendTransactionOutcome, UUID?) {
        let stopFence = AgentRunStartStopFence(session: session)
        let payload = AgentSessionLinkMessageEnvelope.providerPayload(
            envelope: frame, workflow: workflow,
            housekeeping: routeSupport.workflowHousekeeping(enabled: GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance())
        )
        var itemID: UUID?
        let outcome = await linkExecutionRuntime.persistAndStartNoncomposerTurn(
            session: session, tabID: session.tabID, workspaceID: endpoint.workspaceID,
            claim: claim, displayText: displayText, providerMessage: payload, workflow: workflow,
            attribution: nil, externalInputMetadata: externalInputMetadata, stopFence: stopFence,
            attachments: attachments, prePersistIsCurrent: mapFence,
            noteAppended: { itemID = $0 }
        ) {
            guard targetIsCurrent(), mapFence?() ?? true,
                  linkExecutionRuntime.composerSubmitClaimIsCurrent(claim), stopFence.permitsStart(of: session) else { return false }
            let readiness = AgentSessionLinkDeliveryReadiness.snapshot(
                session: session, endpointMatchesGrant: true, isClosing: false,
                ignoresComposerSubmissionInFlight: true,
                ignoresProviderSwitchStalenessAfterAcceptance: true,
                drainingDirectSend: drainingDirectSend
            )
            return AgentSessionLinkDeliveryReadiness.failure(snapshot: readiness) == nil
        }
        return (outcome, itemID)
    }
}
