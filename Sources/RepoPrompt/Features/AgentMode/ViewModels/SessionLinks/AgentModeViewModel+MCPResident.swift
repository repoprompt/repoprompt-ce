import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared

/// An exact resident binding, not a control registration or a session-link grant.
struct MCPResidentTarget {
    let session: AgentTabSession
    let endpoint: DomainAgentSessionLinkEndpointIdentity
    /// Strong, action-scoped incarnation anchor. Absence at admission is not window loss.
    let window: WindowState?
}

extension AgentModeViewModel {
    static let mcpResidentWaitError = "App-owned sessions do not support message-and-wait. Use agent_run.steer with wait=false, agent_run.poll for status, and agent_manage.get_log for replies."
    static let mcpResidentTargetError = "The session target changed or is not ready. Resolve it again before retrying."
    static let mcpResidentBusyError = "Client task input was not submitted because the session is busy or changing. Use agent_run.poll before retrying."
    static let mcpResidentProtectedError = "Client task input was not submitted. Resolve the protected prompt in the app, then retry agent_run.steer."
    static let mcpResidentUnconfirmedError = "Client task input was recorded, but delivery was not confirmed. Check agent_manage.get_log and agent_run.poll; do not resend automatically."

    static func isMCPResidentAppOwned(_ session: TabSession) -> Bool {
        session.parentSessionID == nil && !session.isMCPOriginated && session.mcpControlContext == nil
    }

    func mcpResidentTarget(
        sessionID: UUID,
        requiringLoadedState: Bool = false,
        exactVisualWindow: WindowState? = nil,
        knownSession: TabSession? = nil
    ) throws -> MCPResidentTarget? {
        guard let session = try knownSession ?? authoritativeLiveSession(for: sessionID),
              Self.isMCPResidentAppOwned(session)
        else {
            return nil
        }
        if session.qualifiedRestorationReadiness.terminalFailure != nil
            || session.qualifiedRestorationReadiness.isCreating
            || session.qualifiedRestorationReadiness.isInterrupted
        {
            throw MCPError.invalidParams(session.restorationAdmissionFailureMessage ?? Self.mcpResidentTargetError)
        }
        if requiringLoadedState, !session.permitsBoundOperationAndSave { return nil }
        guard let endpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              endpoint.sessionID == sessionID, !session.bindingTransitionInProgress,
              !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
              !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
              workspaceManager?.activeWorkspaceID == endpoint.workspaceID
        else { throw MCPError.invalidParams(Self.mcpResidentTargetError) }
        return MCPResidentTarget(
            session: session,
            endpoint: endpoint,
            window: exactVisualWindow ?? WindowStatesManager.shared.window(withID: windowID)
        )
    }

    func mcpResidentTargetIsCurrent(_ target: MCPResidentTarget) -> Bool {
        // External resident access always requires an actual registered app window.
        target.window != nil && mcpActivationTargetIsCurrent(target)
    }

    typealias MCPActivationOwnership = AgentSessionMCPRuntime.ControlActivationOwnership

    private func mcpActivationTargetIsCurrent(
        _ target: MCPResidentTarget, ownership: MCPActivationOwnership = .resident
    ) -> Bool {
        // The execution endpoint names the retained host route. Resident entry points also
        // require their own physical presentation witness; neither ID can substitute for the other.
        guard !WindowStatesManager.shared.isTerminating,
              target.endpoint.windowID == runtimeHost.routeID,
              let current = try? authoritativeLiveSession(for: target.endpoint.sessionID)
        else { return false }
        let registered = WindowStatesManager.shared.window(withID: windowID)
        if let admittedWindow = target.window {
            guard registered === admittedWindow, !admittedWindow.isClosing,
                  admittedWindow.agentModeViewModel === self else { return false }
        } else if registered != nil {
            // Internal admission may start before UI registration, never against its successor.
            return false
        }
        return current === target.session && ownership.matches(current)
            && current.permitsBoundOperationAndSave
            && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: target.endpoint.sessionID)
            && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: target.endpoint.sessionID)
            && linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: current.tabID) == target.endpoint
            && workspaceManager?.activeWorkspaceID == target.endpoint.workspaceID
    }

    /// Mutation preflight only. A negative result is carried with the exact incarnation, never cached.
    func mcpPreflightResidentActivation(sessionID: UUID) async throws -> MCPResidentTarget? {
        try await mcpPreflightResidentActivation(
            sessionID: sessionID, admittedWindow: WindowStatesManager.shared.window(withID: windowID)
        )
    }

    func mcpPreflightResidentActivation(sessionID: UUID, admittedWindow: WindowState?) async throws -> MCPResidentTarget? {
        // An unloaded runtime has not established persisted origin yet. Explicit adoption may
        // hydrate it; the shared preparation/activation fences requalify before any control action.
        guard let resolved = try mcpResidentTarget(sessionID: sessionID) else { return nil }
        guard !resolved.session.isAwaitingWorkspaceAdoption else {
            throw MCPError.invalidParams(TabSession.loadingAdmissionFailureMessage)
        }
        guard resolved.session.permitsBoundOperationAndSave else { return nil }
        let target = MCPResidentTarget(session: resolved.session, endpoint: resolved.endpoint, window: admittedWindow)
        let hasLinks = await linkExecutionRuntime.agentSessionLinkHasActiveOutboundLink(target.endpoint)
        try mcpRequireResidentActivationFence(target, authoritativeHasLinks: hasLinks)
        return target
    }

    /// Membership writers withhold inventory before their authority hop. Re-reading that existing
    /// fence immediately before acting prevents a previously negative query admitting a new grant.
    func mcpRequireResidentActivationFence(
        _ target: MCPResidentTarget, authoritativeHasLinks: Bool = false,
        ownership: MCPActivationOwnership = .resident
    ) throws {
        if let failure = target.session.restorationAdmissionFailureMessage {
            throw MCPError.invalidParams(failure)
        }
        guard mcpActivationTargetIsCurrent(target, ownership: ownership) else {
            throw MCPError.invalidParams(Self.mcpResidentTargetError)
        }
        try AgentSessionMCPRuntime.requireSubscriptionAccountAdmission(target.session)
        try linkExecutionRuntime.mcpRequireResidentLinkFence(target.endpoint, authoritativeHasLinks: authoritativeHasLinks)
    }

    func mcpRequireActivationOwnerFence(
        _ target: MCPResidentTarget?, session: TabSession, ownership: MCPActivationOwnership = .resident
    ) throws {
        if let target {
            guard target.session === session else { throw MCPError.invalidParams(Self.mcpResidentTargetError) }
            try mcpRequireResidentActivationFence(target, ownership: ownership)
        } else if case .installed = ownership {
            guard ownership.matches(session) else { throw MCPError.invalidParams(Self.mcpResidentTargetError) }
        } else if Self.isMCPResidentAppOwned(session) {
            // A previously non-app-owned admission cannot silently capture its new owner.
            throw MCPError.invalidParams(Self.mcpResidentTargetError)
        }
    }

    /// Pure in-memory projection. Never acquires control, hydrates, clears masks or scans transcripts.
    func mcpResidentSnapshot(_ target: MCPResidentTarget) throws -> AgentRunMCPSnapshot {
        if let failure = target.session.restorationAdmissionFailureMessage {
            throw MCPError.invalidParams(failure)
        }
        guard mcpResidentTargetIsCurrent(target), target.session.permitsBoundOperationAndSave else {
            throw MCPError.invalidParams("Live status is not ready for this session binding. Retry agent_run.poll.")
        }
        return Self.mcpResidentStatusSnapshot(
            target.session, sessionID: target.endpoint.sessionID,
            title: workspaceManager?.composeTabName(with: target.session.tabID) ?? "Agent Session"
        )
    }

    /// Sanitized value-only snapshot. The exact owner is authorized by the calling surface;
    /// source text and protected interaction payloads are never projected here.
    static func mcpResidentStatusSnapshot(_ session: AgentTabSession, sessionID: UUID, title: String) -> AgentRunMCPSnapshot {
        let state = Self.statusProjection(for: session).status
        let status: AgentRunMCPSnapshot.Status = if state == .awaitingUser {
            .waitingForInput
        } else if state == .running {
            .running
        } else {
            switch session.runState == .idle ? session.transcript.turns.last?.terminalState : session.runState {
            case .failed: .failed
            case .cancelled: .cancelled
            default: .completed
            }
        }
        return AgentRunMCPSnapshot(
            sessionID: sessionID, runID: session.runID, tabID: session.tabID,
            sessionName: title,
            agentRaw: session.selectedAgent.rawValue, agentDisplayName: session.selectedAgent.displayName,
            modelRaw: session.selectedModelRaw, reasoningEffortRaw: session.selectedReasoningEffortRaw,
            modelParameterSelections: AgentSessionMCPRuntime.snapshotModelParameterSelections(for: session),
            status: status, statusText: session.runningStatusText,
            latestAssistantPreview: nil, interaction: nil,
            hookGate: session.codexHookGateAudit.map { AgentRunMCPSnapshot.HookGate(audit: $0) },
            transcriptItemCount: max(session.transcriptProjectionCounts.canonicalVisibleRowCount, session.items.count),
            updatedAt: Date(), parentSessionID: nil,
            failureReason: session.lastTerminalCommitRevision.flatMap {
                $0.expectedRunID == session.runID && $0.terminalState.mcpTerminalSnapshotStatus == status ? $0.failureReason : nil
            },
            // Availability is not published in resident memory; do not stat paths or invent it.
            worktreeBindings: [],
            appActiveWorktreeMerges: session.worktreeMergeOperations.activeWorktreeMergeSummaries,
            worktreeBindingState: .unknown
        )
    }

    func mcpResidentOverseerValue(_ target: MCPResidentTarget, hasOutboundLinks: Bool) throws -> Value {
        guard mcpResidentTargetIsCurrent(target) else { throw MCPError.invalidParams(Self.mcpResidentTargetError) }
        let counts = try linkExecutionRuntime.mcpResidentLaneStateCounts(
            for: target.endpoint, hasOutboundLinks: hasOutboundLinks, props: monitorPillProps(for: target.endpoint)
        )
        return Self.mcpResidentOverseerValue(session: target.session, endpoint: target.endpoint, counts: counts)
    }

    static func mcpResidentOverseerValue(
        session: AgentTabSession, endpoint: DomainAgentSessionLinkEndpointIdentity,
        counts: (idle: Int, running: Int, awaitingUser: Int, unavailable: Int)
    ) -> Value {
        .object([
            "status": .string(statusProjection(for: session).status.rawValue),
            "context": AgentSessionLinkResponseRenderer.contextLoadValue(observationContextLoad(for: session)),
            "lane_count": .int(counts.idle + counts.running + counts.awaitingUser + counts.unavailable),
            "lane_states": .object([
                "idle": .int(counts.idle), "running": .int(counts.running),
                "awaiting_user": .int(counts.awaitingUser), "unavailable": .int(counts.unavailable)
            ]),
            "pending_attention": .int(AgentSessionLinkRuntimeBridge.shared.pendingAttentionOccurrenceCount(for: endpoint))
        ])
    }

    nonisolated static func mcpResidentTaskFrame(_ text: String) -> String {
        AgentMCPResidentTaskEnvelope.frame(text)
    }

    /// Render a retained client task as the sender wrote it. The stored and dispatched frame
    /// continues to carry its original authority boundary.
    nonisolated static func mcpResidentTaskDisplayText(
        _ text: String,
        origin: AgentUserInputOrigin?,
        attribution: AgentCrossSessionAttribution?
    ) -> String {
        AgentMCPResidentTaskEnvelope.displayText(text, origin: origin, attribution: attribution)
    }

    nonisolated static func externalClientMessageFrame(_ text: String, context: String?) -> String {
        let body = AgentSessionLinkMessageEnvelope.escaped(AgentSessionLinkMessageEnvelope.sanitizedBody(text))
        let contextFrame = if let context, !context.isEmpty {
            "<context>\n\(AgentSessionLinkMessageEnvelope.escaped(AgentSessionLinkMessageEnvelope.sanitizedBody(context)))\n</context>\n"
        } else { "" }
        return "<client_message source=\"local_client\" verified=\"false\">\n\(contextFrame)<message>\n\(body)\n</message>\n</client_message>"
    }

    func agentsMapResidentWriter(_ target: MCPResidentTarget) -> AgentSessionRuntimeStore.Command? {
        guard let command = linkExecutionRuntime.admit(endpoint: target.endpoint),
              command.writer.session === target.session, command.isCurrent else { return nil }
        return command
    }

    private enum ResidentTaskOutcome {
        case refused(AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code, legacy: String)
        case active(AgentSessionLinkManagedSteerRoute, AgentSessionLinkManagedSteerOutcome, itemID: UUID?)
        case idle(AgentSessionLinkSendTransactionOutcome, itemID: UUID?)
    }

    private static let residentPersistenceError = "Client task input was not dispatched because its transcript could not be saved. Check the session in the app before retrying."

    private func hasProtectedResidentPrompt(_ session: TabSession) -> Bool {
        session.pendingApplyEditsReview != nil || session.pendingWorktreeMergeReview != nil
            || mcpRuntime.mcpPendingInteraction(for: session).map { $0.kind != .instruction } == true
    }

    private func hasAgentsMapProtectedPrompt(_ session: TabSession, includesHookGateOperation: Bool = true) -> Bool {
        hasProtectedResidentPrompt(session)
            || (includesHookGateOperation && session.hasActiveCodexHookGateOperation)
            || !session.queuedUserInputRequests.isEmpty
            || !session.queuedMCPElicitationRequests.isEmpty
            || (session.runState == .waitingForUser && session.instructionContinuation == nil)
    }

    static func agentsMapProviderRefusal(
        _ provider: AgentProviderKind?
    ) -> (AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code)? {
        guard let provider,
              provider == .codexExec || provider.usesClaudeNativeRuntime || provider.acpProviderID != nil
        else { return (.busy, .notSendable) }
        return nil
    }

    func agentsMapResidentRefusal(
        _ target: MCPResidentTarget
    ) -> (AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code)? {
        let session = target.session
        if hasAgentsMapProtectedPrompt(session) {
            return (.needsApproval, .protectedPrompt)
        }
        if session.isAwaitingWorkspaceAdoption {
            return (.closedOrMissing, .targetUnavailable)
        }
        if session.subscriptionAccountBinding.blocksProviderOperations {
            return (.busy, .notSendable)
        }
        if let refusal = Self.agentsMapProviderRefusal(session.selectedAgent) { return refusal }
        switch MCPResidentDirectSendQueue.admission(
            for: session, route: agentSessionLinkManagedSteerRoute(for: session), direct: true
        ) {
        case .blocked(.providerSwitchUnconfirmed), .blocked(.providerHandoverNeedsReview):
            return (.needsApproval, .providerReview)
        case .blocked:
            return (.busy, .notSendable)
        default:
            return nil
        }
    }

    /// No capture or borrowed link authority. Existing submission paths retain their save ordering.
    func mcpSubmitResidentTask(
        _ target: MCPResidentTarget, text: String, workflow: AgentWorkflowDefinition?,
        remoteAttachments: [AgentFileAttachment] = [],
        windowIsAvailable: @escaping @MainActor () -> Bool
    ) async throws -> MCPInstructionDispatch {
        try await submitBoundTaskInput(
            session: target.session, endpoint: target.endpoint, displayText: text,
            frame: AgentMCPResidentTaskEnvelope.frame(text), workflow: workflow,
            attachments: remoteAttachments,
            externalInputMetadata: .init(origin: .mcpResident, clientLabel: "MCP client")
        ) {
            windowIsAvailable() && self.mcpResidentTargetIsCurrent(target)
        }
    }

    /// Paired Remote can send to the exact writer even when the session has no MCP registration.
    func submitRemoteSessionMessage(
        to session: TabSession, sessionID: UUID, workspaceID: UUID, text: String,
        attachments: [AgentFileAttachment], validateDispatch: @escaping @MainActor () throws -> Void
    ) async throws -> MCPInstructionDispatch {
        try validateDispatch()
        guard let endpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              endpoint.sessionID == sessionID, endpoint.workspaceID == workspaceID
        else { throw MCPError.invalidParams(Self.mcpResidentTargetError) }
        let frame = AgentMCPResidentTaskEnvelope.frame(text)
        return try await submitBoundTaskInput(
            session: session, endpoint: endpoint, displayText: frame, frame: frame,
            workflow: nil, attachments: attachments, externalInputMetadata: nil
        ) {
            (try? validateDispatch()) != nil && self.linkExecutionRuntime.admit(endpoint: endpoint)?.writer.session === session
        }
    }

    func agentsMapSubmitResidentTask(
        _ target: MCPResidentTarget, incarnation: AgentsMapDirectSend.Target, requestID: UUID, text: String,
        writer: AgentSessionRuntimeStore.Command,
        externalInputMetadata: AgentExternalInputMetadata = .init(origin: .agentsMap, clientLabel: "Agents Map"),
        windowIsCurrent: @escaping @MainActor () -> Bool
    ) async -> AgentsMapDirectSend.Response {
        let frame = Self.externalClientMessageFrame(text, context: externalInputMetadata.context)
        guard let receipt = AgentSessionRuntimeStore.WriterReceipt(writer) else {
            return AgentsMapDirectSendService.refusal(
                .submit(id: requestID, target: incarnation, text: text), status: .closedOrMissing, code: .targetChanged
            )
        }
        let outcome = await submitResidentTask(
            session: target.session, endpoint: target.endpoint, displayText: text, frame: frame,
            workflow: nil, attachments: [], externalInputMetadata: externalInputMetadata,
            originatingCommand: writer,
            targetIsCurrent: { [weak session = target.session] in
                guard let session else { return false }
                return windowIsCurrent() && receipt.disposition(for: session) == .current
            }
        )

        func result(
            _ status: AgentsMapDirectSend.Status, reason: AgentsMapDirectSend.Reason? = nil,
            itemID: UUID? = nil, admitted: Bool = false, accepted: Bool = false, persisted: Bool = false, dispatched: Bool = false
        ) -> AgentsMapDirectSend.Response {
            .receipt(
                id: requestID, status: status, accepted: accepted, persisted: persisted, dispatched: dispatched,
                transcriptItemID: itemID?.uuidString, target: admitted ? incarnation : nil, reason: reason
            )
        }

        switch outcome {
        case let .refused(status, code, _):
            return result(status, reason: .init(code))
        case let .active(_, .delivered(state), itemID):
            switch state {
            case .queuedFollowUp, .queuedInterrupt:
                return result(.queued, itemID: itemID, admitted: true, accepted: true)
            case .steered, .runStarted, .deliveredToWaitingInstruction:
                return result(.sent, itemID: itemID, admitted: true, accepted: true, dispatched: true)
            case .providerPromptWritten, .persisted, .runStartFailed:
                return result(.error, reason: .init(.outcomeUnknown, acceptanceUnknown: true), itemID: itemID, admitted: true)
            }
        case .active(_, .notAccepted, nil):
            return result(.busy, reason: .init(.notSendable))
        case let .active(_, _, itemID):
            // A steer with an appended row schedules the initial save. A withdrawal that only schedules
            // its compensating save cannot prove the row never became durable.
            return result(.error, reason: .init(.outcomeUnknown, acceptanceUnknown: true), itemID: itemID, admitted: true)
        case let .idle(.delivered(delivery), _):
            let status: AgentsMapDirectSend.Status
            let reason: AgentsMapDirectSend.Reason?
            switch delivery.physicalDispatch {
            case .dispatched: (status, reason) = (.sent, nil)
            case .queued: (status, reason) = (.queued, nil)
            case .unconfirmed: (status, reason) = (.error, .init(.outcomeUnknown, acceptanceUnknown: true))
            case .notAttempted, nil: (status, reason) = (.error, .init(.dispatchFailed))
            }
            return result(
                status, reason: reason, itemID: delivery.targetItemID, admitted: true, accepted: true,
                persisted: true, dispatched: status == .sent
            )
        case let .idle(.blocked(failure), itemID):
            switch failure {
            case .persistenceFailed: return result(.error, reason: .init(.persistenceFailed), admitted: true)
            case .persistenceIndeterminate:
                return result(.error, reason: .init(.outcomeUnknown, acceptanceUnknown: true), itemID: itemID, admitted: true)
            case .providerSwitchUnconfirmed, .providerHandoverDoesNotFit, .providerHandoverNeedsReview:
                return result(.needsApproval, reason: .init(.providerReview))
            default:
                if !windowIsCurrent() || !writer.isCurrent {
                    return result(.closedOrMissing, reason: .init(.targetChanged))
                }
                if hasAgentsMapProtectedPrompt(target.session) {
                    return result(.needsApproval, reason: .init(.protectedPrompt))
                }
                return result(.busy, reason: .init(.notSendable))
            }
        }
    }

    private func submitBoundTaskInput(
        session: TabSession, endpoint: DomainAgentSessionLinkEndpointIdentity, displayText: String,
        frame: String, workflow: AgentWorkflowDefinition?, attachments: [AgentFileAttachment],
        externalInputMetadata: AgentExternalInputMetadata?,
        targetIsCurrent: @escaping @MainActor () -> Bool
    ) async throws -> MCPInstructionDispatch {
        try Task.checkCancellation()
        let result = await submitResidentTask(
            session: session, endpoint: endpoint, displayText: displayText, frame: frame,
            workflow: workflow, attachments: attachments, externalInputMetadata: externalInputMetadata,
            originatingCommand: nil, targetIsCurrent: targetIsCurrent
        )
        switch result {
        case let .refused(_, _, message):
            throw MCPError.invalidParams(message)
        case let .active(route, outcome, _):
            switch outcome {
            case let .delivered(state):
                switch state {
                case .deliveredToWaitingInstruction: return .deliveredIntoWaitingContinuation
                case .queuedFollowUp: return .queuedFollowUp
                case .queuedInterrupt: return route == .claudeInterrupt ? .queuedClaudeInterrupt : .queuedACPInterrupt
                default: return .dispatchedCodexTurn
                }
            case .notAccepted: throw MCPError.invalidParams(Self.mcpResidentBusyError)
            case .unconfirmed: throw MCPError.invalidParams(Self.mcpResidentUnconfirmedError)
            }
        case let .idle(outcome, _):
            switch outcome {
            case let .delivered(delivery) where delivery.deliveryState == .runStarted: return .startedRun
            case .blocked(.persistenceFailed): throw MCPError.invalidParams(Self.residentPersistenceError)
            case let .blocked(failure) where failure == .providerSwitchUnconfirmed
                || failure == .providerHandoverDoesNotFit || failure == .providerHandoverNeedsReview:
                throw MCPError.invalidParams("Task input not submitted: provider switch pending. \(failure.message)")
            default: throw MCPError.invalidParams(Self.mcpResidentUnconfirmedError)
            }
        }
    }

    private func submitResidentTask(
        session: TabSession, endpoint: DomainAgentSessionLinkEndpointIdentity, displayText: String,
        frame: String, workflow: AgentWorkflowDefinition?, attachments: [AgentFileAttachment],
        externalInputMetadata: AgentExternalInputMetadata?,
        originatingCommand: AgentSessionRuntimeStore.Command?,
        drainingDirectSend: Bool = false,
        targetIsCurrent: @escaping @MainActor () -> Bool
    ) async -> ResidentTaskOutcome {
        let busy = ResidentTaskOutcome.refused(.busy, .notSendable, legacy: Self.mcpResidentBusyError)
        guard !session.isAwaitingWorkspaceAdoption else { return busy }
        if let failure = session.restorationAdmissionFailureMessage {
            return .refused(.closedOrMissing, .targetUnavailable, legacy: failure)
        }
        guard targetIsCurrent() else {
            return .refused(.closedOrMissing, .targetChanged, legacy: Self.mcpResidentTargetError)
        }
        do {
            try AgentSessionMCPRuntime.requireSubscriptionAccountAdmission(session)
        } catch let error as MCPError {
            return .refused(.busy, .notSendable, legacy: error.localizedDescription)
        } catch {
            return busy
        }
        let protectedPrompt = originatingCommand == nil
            ? hasProtectedResidentPrompt(session) : hasAgentsMapProtectedPrompt(session)
        guard !protectedPrompt else {
            return .refused(.needsApproval, .protectedPrompt, legacy: Self.mcpResidentProtectedError)
        }
        if originatingCommand != nil, let (status, code) = Self.agentsMapProviderRefusal(session.selectedAgent) {
            return .refused(status, code, legacy: Self.mcpResidentBusyError)
        }
        let admission = MCPResidentDirectSendQueue.admission(
            for: session, route: agentSessionLinkManagedSteerRoute(for: session),
            direct: originatingCommand != nil, draining: drainingDirectSend
        )
        if !attachments.isEmpty {
            guard case .idleTurn = admission else {
                return .refused(.busy, .notSendable, legacy: "Wait for the current run to finish before sending attachments.")
            }
            _ = attachmentRuntime
        }
        let mapFence: (@MainActor () -> Bool)? = if originatingCommand != nil {
            { @MainActor [weak self, weak session] in
                guard let self, let session else { return false }
                // A first-turn launch installs its own hook gate even when there is no review.
                // Actual pending reviews are always protected, including this launch's own review.
                return targetIsCurrent() && !hasAgentsMapProtectedPrompt(session, includesHookGateOperation: false)
            }
        } else {
            nil
        }
        if drainingDirectSend {
            guard case .idleTurn = admission else { return busy }
        } else if let originatingCommand, session.selectedAgent.acpProviderID != nil, admission == .steer(.acpQueued) {
            let queued = MCPResidentDirectSendQueue.enqueue(
                on: session, endpoint: endpoint, originatingCommand: originatingCommand,
                in: self, targetIsCurrent: targetIsCurrent
            ) { viewModel, session, command in
                _ = await viewModel.submitResidentTask(
                    session: session, endpoint: endpoint, displayText: displayText, frame: frame,
                    workflow: workflow, attachments: attachments, externalInputMetadata: externalInputMetadata,
                    originatingCommand: command, drainingDirectSend: true, targetIsCurrent: targetIsCurrent
                )
            }
            return queued ? .active(.acpQueued, .delivered(.queuedFollowUp), itemID: nil) : busy
        }
        switch admission {
        case let .blocked(failure):
            switch failure {
            case .providerSwitchUnconfirmed, .providerHandoverNeedsReview:
                return .refused(
                    .needsApproval, .providerReview,
                    legacy: "Task input not submitted: provider switch pending. \(failure.message)"
                )
            default: return busy
            }
        case let .steer(route):
            let sink = AgentSessionLinkManagedSteerSink()
            let turn = AgentNoncomposerTurn(
                endpoint: endpoint, providerText: frame, externalInputMetadata: externalInputMetadata, sink: sink
            )
            guard submitNoncomposerSteer(
                tabID: session.tabID, session: session, displayText: displayText,
                turn: turn, route: route, workflow: workflow,
                originatingCommand: originatingCommand, routeIsCurrent: mapFence
            ) else { return busy }
            // A CLI timeout ends response waiting, not the app's in-flight reservation.
            let outcome = await sink.awaitOutcome(
                timeoutSeconds: originatingCommand == nil
                    ? AgentSessionLinkExecutionRuntime.agentSessionLinkManagedSteerOutcomeTimeoutSeconds : nil
            )
            return .active(route, outcome, itemID: sink.appendedItemID)
        case .idleTurn:
            guard let submitTarget = makeComposerSubmitTarget(tabID: session.tabID, session: session),
                  submitTarget.route == .existingAgentSession,
                  submitTarget.expectedSourceAgentSessionID == endpoint.sessionID
            else { return busy }
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: submitTarget, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
            )
            guard case let .claimed(claim) = claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
                return busy
            }
            let stopFence = AgentRunStartStopFence(session: session)
            let payload = AgentSessionLinkMessageEnvelope.providerPayload(
                envelope: frame, workflow: workflow,
                housekeeping: runtimeHost.effectiveWorkflowRouteToolSupport.workflowHousekeeping(enabled: GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance())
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
                      self.composerSubmitRuntime.isCurrent(claim), stopFence.permitsStart(of: session) else { return false }
                let readiness = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
                    session: session, endpointMatchesGrant: true, isClosing: false,
                    ignoresComposerSubmissionInFlight: true,
                    ignoresProviderSwitchStalenessAfterAcceptance: true
                )
                return AgentSessionLinkDeliveryReadiness.failure(snapshot: drainingDirectSend ? readiness.forDirectFollowUp : readiness) == nil
            }
            return .idle(outcome, itemID: itemID)
        }
    }
}

@MainActor
private enum MCPResidentDirectSendQueue {
    static func admission(
        for session: AgentTabSession,
        route: AgentSessionLinkManagedSteerRoute?,
        direct: Bool,
        draining: Bool = false
    ) -> AgentSessionLinkSteerAdmission {
        let readiness = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )
        let admission = AgentSessionLinkSteerAdmission.evaluate(
            readiness: draining ? readiness.forDirectFollowUp : readiness,
            runStateIsActive: session.runState.isActive, pendingPromptExists: false,
            route: route
        )
        guard direct, !draining, session.hasDirectFollowUps, session.selectedAgent.acpProviderID != nil else {
            return admission
        }
        // A queued answer cannot run until the instruction wait ends.
        if session.runState == .waitingForUser || session.directFollowUpQueueIsFull { return .blocked(.targetBusy) }
        // The queue itself and the head's composer claim are expected while saving.
        guard admission == .blocked(.targetBusy), !readiness.stopInProgress,
              !readiness.isChangingExecutionLocation, !readiness.isPreparingInitialWorktree else { return admission }
        return .steer(.acpQueued)
    }

    static func enqueue(
        on session: AgentTabSession,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        originatingCommand: AgentSessionRuntimeStore.Command,
        in viewModel: AgentModeViewModel,
        targetIsCurrent: @escaping @MainActor () -> Bool,
        drain: @escaping @MainActor (AgentModeViewModel, AgentTabSession, AgentSessionRuntimeStore.Command) async -> Void
    ) -> Bool {
        guard let writer = AgentSessionRuntimeStore.WriterReceipt(originatingCommand) else { return false }
        let stop = AgentRunStartStopFence(session: session)
        let provider = session.selectedAgent
        return session.enqueueDirectFollowUp { @MainActor [weak viewModel, weak session] in
            guard let viewModel, let session, session.selectedAgent == provider,
                  stop.permitsQueuedDelivery(to: session), targetIsCurrent(),
                  writer.disposition(for: session) == .current,
                  let command = viewModel.linkExecutionRuntime.admit(endpoint: endpoint),
                  command.writer.session === session else { return }
            await drain(viewModel, session, command)
        }
    }
}
