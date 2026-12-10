import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer

/// Resolves whether a physical-window MCP request targets the window's local scope,
/// a detached-retained canonical `.independent` host (e.g. after `A -> B` switch or
/// window close), or another open window's live presenter (which remains strictly isolated).
@MainActor
enum AgentMCPCanonicalSessionResolver {
    enum LiveTarget {
        case local(AgentSessionRuntimeStore.Writer)
        case detachedCanonical(AgentSessionRuntimeStore.Writer, AgentSessionRuntimeHost)
        case otherWindowPresented(AgentSessionRuntimeStore.Writer)
        case conflicting
        case unavailable(AgentSessionRuntimeStore.Unavailable)
    }

    static func resolveLiveTarget(
        sessionID: UUID,
        agentModeVM: AgentModeViewModel
    ) -> LiveTarget {
        switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID) {
        case let .unique(writer):
            if writer.scope === agentModeVM.runtimeSessionStore {
                return .local(writer)
            }
            if isDetachedCanonicalHost(writer), let host = writer.scope.executableHost {
                return .detachedCanonical(writer, host)
            }
            return .otherWindowPresented(writer)
        case .conflicting:
            return .conflicting
        case let .unavailable(reason):
            return .unavailable(reason)
        }
    }

    static func isDetachedCanonicalHost(_ writer: AgentSessionRuntimeStore.Writer) -> Bool {
        guard let host = writer.scope.executableHost,
              isCurrentCanonicalHost(writer, host: host) else { return false }
        return !writer.scope.sessions.values.contains { writer.scope.presentation.hasPresenter(for: $0) }
    }

    /// Presentation determines initial physical-window routing. Once admitted, a command
    /// retains the exact execution host even when the same writer acquires a presenter.
    static func isCurrentCanonicalHost(
        _ writer: AgentSessionRuntimeStore.Writer, host: AgentSessionRuntimeHost
    ) -> Bool {
        guard writer.isCurrent, !writer.scope.isRetiring,
              writer.scope.executableHost === host,
              host.route.identity.kind == .independent, !host.route.isClosing,
              let activation = host.workspaceActivation, activation.isCurrent
        else { return false }
        return activation.owns(scope: writer.scope, route: host.route)
    }

    static func detachedCanonicalWriter(
        sessionID: UUID,
        agentModeVM: AgentModeViewModel
    ) -> (writer: AgentSessionRuntimeStore.Writer, host: AgentSessionRuntimeHost)? {
        guard case let .detachedCanonical(writer, host) = resolveLiveTarget(
            sessionID: sessionID,
            agentModeVM: agentModeVM
        ) else { return nil }
        return (writer, host)
    }

    /// Returns the canonical `AgentSessionMCPRuntime` for read operations on a physical-window route.
    /// Peer-window presenters and conflicting writers never cross-route into another window's scope.
    static func readMCPRuntime(
        sessionID: UUID,
        agentModeVM: AgentModeViewModel
    ) -> AgentSessionMCPRuntime {
        switch resolveLiveTarget(sessionID: sessionID, agentModeVM: agentModeVM) {
        case let .local(writer), let .detachedCanonical(writer, _):
            writer.scope.mcp
        case .otherWindowPresented, .conflicting, .unavailable:
            agentModeVM.mcpRuntime
        }
    }

    static func displayName(for writer: AgentSessionRuntimeStore.Writer, fallback: String = "Agent Session") -> String {
        let tabID = writer.session.tabID
        if let host = writer.scope.executableHost, isCurrentCanonicalHost(writer, host: host),
           let endpoint = writer.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID),
           let title = host.workspaceActivation?.executionSessionTitle(for: endpoint), !title.isEmpty
        {
            return title
        }
        guard let composition = writer.scope.persistence.composition else { return fallback }
        let title: String = if let workspace = composition.workspace() {
            composition.displayName(for: tabID, in: workspace)
        } else {
            composition.displayName(tabID)
        }
        return title.isEmpty ? fallback : title
    }

    static func submitDetachedActiveInput(
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost,
        command: AgentSessionRuntimeStore.Command,
        text: String,
        workflow: AgentWorkflowDefinition?,
        expectedInstructionID: UUID? = nil,
        isTargetCurrent: @escaping @MainActor () -> Bool,
        revalidateTarget: @escaping @MainActor () async throws -> Void
    ) async throws -> AgentMCPInstructionDispatch {
        try await revalidateTarget()
        let scope = writer.scope
        let session = writer.session
        let sessionID = writer.identity.sessionID
        guard let executor = scope.linkExecution,
              let endpoint = executor.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              endpoint.sessionID == sessionID
        else {
            throw MCPError.invalidParams("The requested agent run cannot receive active input.")
        }
        try AgentRunHostStartTransaction.requireWorkflow(
            workflow,
            on: host.effectiveWorkflowRouteToolSupport,
            sessionPolicy: session.workflowSessionPolicy
        )
        let currentInteraction = scope.mcp.mcpPendingInteraction(for: session)
        if let currentInteraction, currentInteraction.kind != .instruction {
            throw MCPError.invalidParams("The run is waiting on \(currentInteraction.kind.rawValue). Use agent_run.respond instead.")
        }
        guard session.pendingApplyEditsReview == nil, session.pendingWorktreeMergeReview == nil else {
            throw MCPError.invalidParams("Resolve the protected review before submitting task input.")
        }
        guard let route = executor.agentSessionLinkManagedSteerRoute(for: session) else {
            throw MCPError.invalidParams("The requested agent run cannot receive active input.")
        }
        if let expectedInstructionID {
            guard currentInteraction?.id == expectedInstructionID, route == .waitingInstruction else {
                throw MCPError.invalidParams("The pending instruction prompt no longer matches interaction_id.")
            }
        }
        let origin = host.canonicalInputEnvironment(for: session)
        func inputIsCurrent() -> Bool {
            guard origin.resourcesAreCurrent(),
                  isTargetCurrent(),
                  session.pendingApplyEditsReview == nil,
                  session.pendingWorktreeMergeReview == nil
            else { return false }
            let pending = scope.mcp.mcpPendingInteraction(for: session)
            if let expectedInstructionID {
                return pending?.kind == .instruction
                    && pending?.id == expectedInstructionID
                    && executor.agentSessionLinkManagedSteerRoute(for: session) == .waitingInstruction
            }
            return pending == nil || pending?.kind == .instruction
        }
        let environment = AgentSessionLinkExecutionRuntime.ManagedInputEnvironment(
            workspaceID: origin.workspaceID,
            resourcesAreCurrent: inputIsCurrent,
            settings: origin.settings,
            tools: origin.tools,
            validateResources: { validatedCommand in
                guard await origin.validateResources(validatedCommand),
                      await (try? revalidateTarget()) != nil
                else { return false }
                return inputIsCurrent()
            },
            captureProviderLaunchInput: origin.captureProviderLaunchInput
        )
        let sink = AgentSessionLinkManagedSteerSink()
        let turn = AgentNoncomposerTurn(endpoint: endpoint, providerText: text, sink: sink)
        guard executor.submitNoncomposerSteer(
            tabID: session.tabID,
            session: session,
            displayText: text,
            turn: turn,
            route: route,
            workflow: workflow,
            environment: environment,
            originatingCommand: command
        ) else {
            throw MCPError.invalidParams("The requested agent run changed before input could be submitted.")
        }
        let result = await sink.awaitOutcome(
            timeoutSeconds: AgentSessionLinkExecutionRuntime.agentSessionLinkManagedSteerOutcomeTimeoutSeconds
        )
        switch result {
        case let .delivered(state):
            switch state {
            case .deliveredToWaitingInstruction: return .deliveredIntoWaitingContinuation
            case .queuedFollowUp: return .queuedFollowUp
            case .queuedInterrupt: return route == .claudeInterrupt ? .queuedClaudeInterrupt : .queuedACPInterrupt
            default: return .dispatchedCodexTurn
            }
        case let .notAccepted(message), let .unconfirmed(message):
            throw MCPError.invalidParams(message)
        }
    }

    static func submitDetachedIdleInput(
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost,
        command: AgentSessionRuntimeStore.Command,
        text: String,
        workflow: AgentWorkflowDefinition?,
        attachments: [AgentFileAttachment] = [],
        resident: Bool,
        ownsPendingStart: Bool,
        isTargetCurrent: @escaping @MainActor () -> Bool,
        revalidateTarget: @escaping @MainActor () async throws -> Void
    ) async throws -> AgentMCPInstructionDispatch {
        let scope = writer.scope
        let session = writer.session
        let sessionID = writer.identity.sessionID
        func requireAdmission() async throws {
            try await revalidateTarget()
            try AgentSessionMCPRuntime.requireSubscriptionAccountAdmission(session)
            try AgentRunHostStartTransaction.requireWorkflow(
                workflow,
                on: host.effectiveWorkflowRouteToolSupport,
                sessionPolicy: session.workflowSessionPolicy
            )
        }
        try await requireAdmission()
        guard let executor = scope.linkExecution,
              let programmatic = scope.submissions.programmaticTarget(command),
              resident || session.mcpControlContext?.registration != nil,
              !session.runState.isActive,
              !session.mcpFollowUpRunPending || ownsPendingStart,
              scope.mcp.mcpPendingInteraction(for: session) == nil,
              session.pendingApplyEditsReview == nil,
              session.pendingWorktreeMergeReview == nil
        else {
            throw MCPError.invalidParams("The requested Agent session is not ready for a new turn.")
        }
        let stopFence = AgentRunStartStopFence(session: session)
        func deliver() async throws -> AgentMCPInstructionDispatch {
            try await requireAdmission()
            guard session.autoEffortJudgmentID == nil else {
                throw MCPError.invalidParams("Auto effort is already choosing effort for this session. Retry after that turn starts.")
            }
            let policy = AgentAutoEffortTurnPolicy(
                modelRouterSettingsStore: host.modelRouterSettingsStore,
                modelRouterRuntime: WindowStatesManager.shared.modelRouterRuntime,
                codexCoordinator: host.codexCoordinator,
                claudeCoordinator: host.claudeCoordinator,
                ownsSession: { $0 === session && command.isCurrent }
            )
            let judgesEffort = AutoEffortModelPolicy.shouldJudgeMCPUserTurn(
                isEnabled: host.modelRouterSettingsStore.autoEffortEnabled(),
                startsNewRun: !session.runState.isActive,
                hasPriorUserTurn: session.hasSentFirstMessage,
                isNativePreparedTurn: false,
                preserveRoutedInitialEffort: false
            )
            let effort = judgesEffort ? await policy.chooseAutoEffortForUserTurn(
                text: text,
                session: session,
                workflow: workflow,
                isCurrent: {
                    isTargetCurrent()
                        && stopFence.permitsStart(of: session)
                        && !session.subscriptionAccountBinding.blocksProviderOperations
                }
            ) : nil
            try await requireAdmission()
            guard stopFence.permitsStart(of: session),
                  !session.runState.isActive,
                  let claim = executor.claimComposerSubmitAttempt(.init(
                      id: UUID(),
                      target: programmatic,
                      inputRevision: 0,
                      noticeRevision: 0,
                      rawDraftSnapshot: ""
                  ))
            else {
                throw MCPFileToolAuthorityFailure.superseded
            }
            let providerText = workflow?.wrapUserText(
                text,
                housekeeping: host.effectiveWorkflowRouteToolSupport.workflowHousekeeping(
                    enabled: host.modelRouterSettingsStore.showBuiltInWorkflowCleanupGuidance()
                )
            ) ?? text
            let outcome = await executor.persistAndStartNoncomposerTurn(
                session: session,
                tabID: session.tabID,
                workspaceID: command.identity.workspaceID,
                claim: claim,
                displayText: text,
                providerMessage: providerText,
                workflow: workflow,
                attribution: nil,
                stopFence: stopFence,
                attachments: attachments,
                directStartOptions: .init(autoEffortSelection: effort?.selection),
                audit: effort.map { choice in
                    { policy.auditForSubmittedTurn($0, session: session, autoEffort: choice.audit) }
                },
                revalidateBeforeDispatch: { try await requireAdmission() },
                startupIsCurrent: isTargetCurrent,
                dispatchIsCurrent: {
                    isTargetCurrent()
                        && stopFence.permitsStart(of: session)
                        && !session.subscriptionAccountBinding.blocksProviderOperations
                        && session.pendingApplyEditsReview == nil
                        && session.pendingWorktreeMergeReview == nil
                }
            )
            switch outcome {
            case let .blocked(failure):
                throw MCPError.invalidParams(failure.message)
            case let .delivered(delivery):
                guard delivery.deliveryState == .runStarted || session.runState == .failed else {
                    throw MCPError.invalidParams("The instruction was saved, but the originating run did not start.")
                }
                if delivery.deliveryState == .runStarted, let selection = effort?.selection {
                    policy.recordSubmittedAutoEffort(selection, for: session)
                }
                return .startedRun
            }
        }
        if resident { return try await deliver() }
        let control = session.mcpControlContext
        scope.mcp.setFollowUpRunPending(sessionID: sessionID, true)
        let openedAt = session.mcpFollowUpRunPendingUpdatedAt
        do {
            return try await scope.mcp.withEpochTransition(command: command, kind: .steering, operation: deliver)
        } catch {
            // Revocation ends dispatch authority, but the originating writer still owns this
            // pending indication until a successor context or operation replaces it.
            if writer.isCurrent, let control,
               session.mcpControlContext?.activationID == control.activationID,
               session.mcpControlContext?.registration == control.registration,
               session.mcpFollowUpRunPendingUpdatedAt == openedAt, !session.runState.isActive
            {
                scope.mcp.setFollowUpRunPending(sessionID: sessionID, false)
            }
            throw error
        }
    }
}

extension AgentRunMCPToolService {
    func detachedResidentPoll(
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel,
        metadata: RequestMetadata
    ) async throws -> (AgentRunMCPSnapshot, Value) {
        let session = writer.session
        let sessionID = writer.identity.sessionID
        guard session.hasLoadedPersistedState,
              let executor = writer.scope.linkExecution,
              let endpoint = executor.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              endpoint.sessionID == sessionID
        else {
            throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
        }
        let hasLinks = await executor.agentSessionLinkHasActiveOutboundLink(endpoint)
        try await authorizeControlTargets(
            operation: .runPoll,
            sessionIDs: [sessionID],
            reference: nil,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            metadata: metadata
        )
        guard !WindowStatesManager.shared.isTerminating,
              AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer),
              writer.scope.executableHost === host,
              AgentModeViewModel.isMCPResidentAppOwned(session),
              executor.agentSessionLinkObserverEndpoint(tabID: session.tabID) == endpoint
        else {
            throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
        }
        let counts = try executor.mcpResidentLaneStateCounts(
            for: endpoint,
            hasOutboundLinks: hasLinks,
            props: writer.scope.presentation.monitorProps(for: endpoint)
        )
        let snapshot = AgentModeViewModel.mcpResidentStatusSnapshot(
            session,
            sessionID: sessionID,
            title: AgentMCPCanonicalSessionResolver.displayName(for: writer)
        )
        return (snapshot, AgentModeViewModel.mcpResidentOverseerValue(session: session, endpoint: endpoint, counts: counts))
    }

    func executeDetachedRespond(
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost,
        interactionID: UUID,
        payload: AgentModeViewModel.MCPInteractionResponsePayload,
        workflow: AgentWorkflowDefinition?
    ) async throws -> Value {
        let sessionID = writer.identity.sessionID
        let command = try writer.admitCommand().get()
        guard let interactions = writer.scope.installedInteractions else {
            throw AgentSessionTargetOperationGuard.denialError(sessionID: sessionID)
        }
        let isCurrent: @MainActor () -> Bool = {
            !WindowStatesManager.shared.isTerminating
                && command.isCurrent
                && AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(writer, host: host)
        }
        let revalidate: @MainActor () async throws -> Void = {
            guard isCurrent() else {
                throw AgentSessionTargetOperationGuard.denialError(sessionID: sessionID)
            }
        }
        try await revalidate()
        let read = capturedCanonicalRunReadAccess(writer: writer)
        let dispatch = try await interactions.resolveMCPResponse(
            command: command,
            interactionID: interactionID,
            payload: payload
        ) { text in
            try await AgentMCPCanonicalSessionResolver.submitDetachedActiveInput(
                writer: writer,
                host: host,
                command: command,
                text: text,
                workflow: workflow,
                expectedInstructionID: interactionID,
                isTargetCurrent: isCurrent,
                revalidateTarget: revalidate
            )
        }
        await Task.yield()
        return await decoratedRunValue(
            snapshot: read.snapshot(sessionID),
            workflow: workflow,
            delivery: dispatch
        )
    }

    func executeDetachedSteer(
        args: [String: Value],
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost,
        text: String,
        workflow: AgentWorkflowDefinition?,
        metadata: RequestMetadata
    ) async throws -> Value {
        let sessionID = writer.identity.sessionID
        let session = writer.session
        let command = try writer.admitCommand().get()
        try AgentSessionMCPRuntime.requireSubscriptionAccountAdmission(session)
        try AgentRunHostStartTransaction.requireWorkflow(
            workflow,
            on: host.effectiveWorkflowRouteToolSupport,
            sessionPolicy: session.workflowSessionPolicy
        )
        let isCurrent: @MainActor () -> Bool = {
            !WindowStatesManager.shared.isTerminating
                && command.isCurrent
                && AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(writer, host: host)
        }
        let revalidate: @MainActor () async throws -> Void = {
            guard isCurrent() else {
                throw AgentSessionTargetOperationGuard.denialError(sessionID: sessionID)
            }
        }
        if AgentModeViewModel.isMCPResidentAppOwned(session) {
            let shouldWait = parseBool(args["wait"]) ?? (args["timeout_seconds"] != nil)
            guard !shouldWait else { throw MCPError.invalidParams(AgentModeViewModel.mcpResidentWaitError) }
            let frame = AgentMCPResidentTaskEnvelope.frame(text)
            let delivery: AgentMCPInstructionDispatch = if session.runState.isActive || session.instructionContinuation != nil {
                try await AgentMCPCanonicalSessionResolver.submitDetachedActiveInput(
                    writer: writer,
                    host: host,
                    command: command,
                    text: frame,
                    workflow: workflow,
                    isTargetCurrent: isCurrent,
                    revalidateTarget: revalidate
                )
            } else {
                try await AgentMCPCanonicalSessionResolver.submitDetachedIdleInput(
                    writer: writer,
                    host: host,
                    command: command,
                    text: frame,
                    workflow: workflow,
                    resident: true,
                    ownsPendingStart: false,
                    isTargetCurrent: isCurrent,
                    revalidateTarget: revalidate
                )
            }
            guard isCurrent() else {
                throw MCPError.invalidParams(AgentModeViewModel.mcpResidentUnconfirmedError)
            }
            let snapshot = AgentModeViewModel.mcpResidentStatusSnapshot(
                session,
                sessionID: sessionID,
                title: AgentMCPCanonicalSessionResolver.displayName(for: writer)
            )
            return decoratedRunValue(
                snapshot: snapshot,
                workflow: workflow,
                delivery: delivery,
                warning: args["timeout_seconds"] != nil
                    ? "Ignoring timeout_seconds because wait=false; the steering instruction was accepted without waiting." : nil
            )
        }

        var installed: AgentMCPControlContext?
        if session.mcpControlContext == nil {
            guard !session.runState.isActive, let interactions = writer.scope.installedInteractions else {
                throw MCPError.invalidParams("The requested agent run is active but is not controlled by this MCP handle.")
            }
            let context = try await writer.scope.mcp.activateControlContext(
                command: command,
                activationID: UUID(),
                originatingConnectionID: metadata.connectionID,
                taskLabelKind: nil,
                startPending: true,
                markSessionAsMCPOriginated: false,
                requireInactiveRunState: true,
                resources: .init(
                    approvalStore: interactions.approvalStore,
                    approvalScope: interactions.approvalScope(for: session),
                    providerBindings: host.providerBindingService,
                    perfRecorder: session.perfRecorder
                ),
                revalidateAdmission: { _ in
                    guard isCurrent() else { throw MCPFileToolAuthorityFailure.superseded }
                }
            )
            WindowStatesManager.shared.retainChildControl(command, host: host)
            installed = context
        }

        let read = capturedCanonicalRunReadAccess(writer: writer)
        let delivery: AgentMCPInstructionDispatch
        do {
            if session.runState.isActive || session.instructionContinuation != nil {
                delivery = try await AgentMCPCanonicalSessionResolver.submitDetachedActiveInput(
                    writer: writer,
                    host: host,
                    command: command,
                    text: text,
                    workflow: workflow,
                    isTargetCurrent: isCurrent,
                    revalidateTarget: revalidate
                )
            } else {
                delivery = try await AgentMCPCanonicalSessionResolver.submitDetachedIdleInput(
                    writer: writer,
                    host: host,
                    command: command,
                    text: text,
                    workflow: workflow,
                    resident: false,
                    ownsPendingStart: installed != nil,
                    isTargetCurrent: isCurrent,
                    revalidateTarget: revalidate
                )
            }
        } catch {
            if let installed,
               let live = session.mcpControlContext,
               live.activationID == installed.activationID,
               live.registration == installed.registration,
               !session.runState.isActive,
               let interactions = writer.scope.installedInteractions
            {
                _ = await writer.scope.mcp.deactivateControlContext(
                    session: session,
                    expectedContext: live,
                    approvalStore: interactions.approvalStore,
                    cleanupRegistration: true
                )
            }
            throw error
        }
        await Task.yield()
        let snapshot = await read.snapshot(sessionID)
        return try await completeSteer(
            args,
            metadata: metadata,
            snapshot: snapshot,
            workflow: workflow,
            delivery: delivery,
            read: read
        )
    }

    private func capturedCanonicalRunReadAccess(writer: AgentSessionRuntimeStore.Writer) -> RunReadAccess {
        let sessionID = writer.identity.sessionID
        let runtime = writer.scope.mcp
        let registration = runtime.registration(sessionID: sessionID)
        return RunReadAccess(
            waitCursor: { targetID in
                guard targetID == sessionID, let registration,
                      let cursor = runtime.waitCursor(sessionID: sessionID),
                      cursor.registration == registration else { return nil }
                return cursor
            },
            snapshot: { targetID in
                guard targetID == sessionID, let registration else {
                    return Self.agentRunExpiredSnapshot(sessionID: targetID)
                }
                return await currentSnapshot(
                    sessionID: sessionID, registration: registration, runtime: runtime
                )
            },
            unavailable: { targetID in
                guard targetID == sessionID else { return nil }
                return unavailableControlReadSnapshot(sessionID: sessionID, runtime: runtime, registration: registration)
            }
        )
    }
}
