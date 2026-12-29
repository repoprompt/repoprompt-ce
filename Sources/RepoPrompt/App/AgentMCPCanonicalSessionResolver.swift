import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptMCPToolOutput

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

    /// An explicit panel destination can only narrow the caller's existing
    /// authority. Unscoped MCP clients can still reach a retained host after
    /// switching windows, even when the owner is in a different workspace.
    static func checkWorkspace(_ expected: Value?, active: UUID?, owner: UUID?) throws {
        guard let expected else { return }
        guard let value = expected.stringValue, let id = UUID(uuidString: value), id == active, id == owner else {
            throw MCPError.invalidParams("Cannot verify the session in the expected workspace.")
        }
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
        writer.hasDetachedCanonicalHost
    }

    /// Presentation determines initial physical-window routing. Once admitted, a command
    /// retains the exact execution host even when the same writer acquires a presenter.
    static func isCurrentCanonicalHost(
        _ writer: AgentSessionRuntimeStore.Writer, host: AgentSessionRuntimeHost
    ) -> Bool {
        writer.currentCanonicalHost === host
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
        let session = writer.session
        try AgentRunHostStartTransaction.requireWorkflow(
            workflow,
            on: host.effectiveWorkflowRouteToolSupport,
            sessionPolicy: session.workflowSessionPolicy
        )
        return try await AgentMCPActiveInput.submit(
            command: command, text: text, workflow: workflow, expectedInstructionID: expectedInstructionID,
            origin: host.canonicalInputEnvironment(for: session),
            isTargetCurrent: isTargetCurrent, revalidateTarget: revalidateTarget
        )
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
                guard delivery.confirmsRunAttempt(sessionState: session.runState) else {
                    throw MCPError.invalidParams(delivery.notStartedMessage(subject: "The instruction"))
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
        workflow: AgentWorkflowDefinition?,
        metadata: RequestMetadata,
        waitOptions: AgentRunPostActionWaitOptions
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
        let snapshot = await read.snapshot(sessionID)
        return try await completeRespond(
            waitOptions, metadata: metadata, snapshot: snapshot, workflow: workflow, delivery: dispatch, read: read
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
                    ? "Ignoring timeout_seconds because wait=false; the steering instruction was accepted without waiting." : nil,
                isDispatchReceipt: true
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
            WindowStatesManager.shared.sessionLinkHost.retainChildControl(command, host: host)
            installed = context
        }

        let originalControl = session.mcpControlContext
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
        let read = steerReceiptAccess(runtime: writer.scope.mcp, session: session, original: originalControl)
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

    /// A resumed turn can renew an expired registration on its existing
    /// activation. Capture that registration for the receipt and wait, but
    /// never follow a replacement writer or activation with the same UUID.
    func steerReceiptAccess(
        runtime: AgentSessionMCPRuntime, session: AgentTabSession, original: AgentMCPControlContext?,
        agentModeVM: AgentModeViewModel? = nil
    ) -> RunReadAccess {
        guard let original, let current = session.mcpControlContext,
              current.activationID == original.activationID, current.writerIdentity == original.writerIdentity,
              runtime.controlRead(sessionID: original.sessionID, registration: current.registration).session === session
        else {
            return capturedRunReadAccess([:])
        }
        return capturedRunReadAccess([original.sessionID: runtime], agentModeVM: agentModeVM)
    }

    func capturedCanonicalRunReadAccess(writer: AgentSessionRuntimeStore.Writer) -> RunReadAccess {
        capturedRunReadAccess([writer.identity.sessionID: writer.scope.mcp])
    }

    /// A multi-wait can suspend for each sibling. Neither a later read nor a wait cursor
    /// may adopt a replacement registration with the same session UUID.
    func capturedRunReadAccess(_ runtimes: [UUID: AgentSessionMCPRuntime], agentModeVM: AgentModeViewModel? = nil) -> RunReadAccess {
        let targets = runtimes.map { ($0.key, (runtime: $0.value, registration: $0.value.registration(sessionID: $0.key))) }
        let captured = Dictionary(uniqueKeysWithValues: targets)
        return RunReadAccess(
            waitCursor: { id in
                guard let target = captured[id], let cursor = target.runtime.waitCursor(sessionID: id),
                      cursor.registration == target.registration else { return nil }
                return cursor
            },
            snapshot: { id in
                guard let target = captured[id], target.runtime.registration(sessionID: id) == target.registration else {
                    return Self.agentRunExpiredSnapshot(sessionID: id)
                }
                let snapshot = await currentSnapshot(sessionID: id, registration: target.registration, runtime: target.runtime) {
                    guard let agentModeVM else { return nil }
                    return await currentSnapshotProvider?(id, agentModeVM)
                }
                guard target.runtime.registration(sessionID: id) == target.registration else {
                    return Self.agentRunExpiredSnapshot(sessionID: id)
                }
                return snapshot
            },
            unavailable: { id in
                guard let target = captured[id] else { return nil }
                return unavailableControlReadSnapshot(sessionID: id, runtime: target.runtime, registration: target.registration)
            }
        )
    }
}
