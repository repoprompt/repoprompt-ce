import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext

extension AgentRunMCPToolService {
    func executeWait(args: [String: Value], forcePoll: Bool = false) async throws -> Value {
        if args["session_ids"] != nil {
            if forcePoll {
                return try await executePollMany(args: args)
            }
            return try await executeWaitAny(args: args)
        }

        let targetWindow = try requireTargetWindow()
        let agentModeVM = resolvedAgentModeViewModel(targetWindow)
        let metadata = await captureRequestMetadata()
        let sessionID = try await resolveControlSessionID(
            args,
            operation: forcePoll ? .runPoll : .runWait,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            metadata: metadata
        )
        if forcePoll, let resident = try agentModeVM.mcpResidentTarget(sessionID: sessionID, requiringLoadedState: true) {
            let (snapshot, overseer) = try await residentPoll(
                resident, targetWindow: targetWindow, agentModeVM: agentModeVM, metadata: metadata
            )
            var object = snapshot.asObject()
            object["overseer"] = overseer
            return .object(object)
        }
        if forcePoll,
           let (writer, host) = AgentMCPCanonicalSessionResolver.detachedCanonicalWriter(
               sessionID: sessionID, agentModeVM: agentModeVM
           ),
           AgentModeViewModel.isMCPResidentAppOwned(writer.session)
        {
            let (snapshot, overseer) = try await detachedResidentPoll(
                writer: writer, host: host, targetWindow: targetWindow, agentModeVM: agentModeVM, metadata: metadata
            )
            var object = snapshot.asObject()
            object["overseer"] = overseer
            return .object(object)
        }
        try await requireWorkspaceAdoptionNotFailedIfUnregistered(
            sessionID: sessionID,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM
        )
        let capturedDefaultWaitSeconds = Self.capturedDefaultWaitTimeoutSeconds()
        let timeoutSeconds = try forcePoll
            ? 0
            : Self.resolvedWaitTimeoutSeconds(
                args["timeout"],
                capturedDefaultWaitSeconds: capturedDefaultWaitSeconds
            )
        let read = windowReadAccess(agentModeVM)
        return try await executeResolvedWait(sessionID: sessionID, read: read, metadata: metadata, timeoutSeconds: timeoutSeconds)
    }

    func executeResolvedWait(
        sessionID: UUID, read: RunReadAccess, metadata: RequestMetadata, timeoutSeconds: TimeInterval
    ) async throws -> Value {
        let initialSnapshot = await read.snapshot(sessionID)
        if initialSnapshot.isActionableForMCPWait || timeoutSeconds <= 0 {
            return decoratedRunValue(snapshot: initialSnapshot)
        }
        return try await waitForInterestingState(
            sessionID: sessionID,
            read: read,
            metadata: metadata,
            timeoutSeconds: timeoutSeconds,
            stage: "waiting",
            message: "Waiting for the agent run to finish or request input...",
            anchorToIngress: true
        )
    }

    func executeWaitAny(args: [String: Value]) async throws -> Value {
        let references = try Self.parseSessionIDArray(args)
        let targetWindow = try requireTargetWindow()
        let agentModeVM = resolvedAgentModeViewModel(targetWindow)
        let sessionIDs = try await resolveControlSessionIDs(references, targetWindow: targetWindow, agentModeVM: agentModeVM)
        let metadata = await captureRequestMetadata()
        // All-or-nothing: authorize every requested target before returning any snapshot.
        try await authorizeControlTargets(
            operation: .runWait,
            sessionIDs: sessionIDs,
            reference: nil,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            metadata: metadata
        )

        // Single-element waits should preserve the existing single-session response shape.
        if sessionIDs.count == 1 {
            var singleArgs = args
            singleArgs.removeValue(forKey: "session_ids")
            singleArgs["session_id"] = .string(sessionIDs[0].uuidString)
            return try await executeWait(args: singleArgs)
        }

        for sessionID in sessionIDs {
            try await requireWorkspaceAdoptionNotFailedIfUnregistered(
                sessionID: sessionID,
                targetWindow: targetWindow,
                agentModeVM: agentModeVM
            )
        }

        let capturedDefaultWaitSeconds = Self.capturedDefaultWaitTimeoutSeconds()
        let timeoutSeconds = try Self.resolvedWaitTimeoutSeconds(
            args["timeout"],
            capturedDefaultWaitSeconds: capturedDefaultWaitSeconds
        )
        return try await executeResolvedWaitAny(sessionIDs: sessionIDs, read: windowReadAccess(agentModeVM), metadata: metadata, timeoutSeconds: timeoutSeconds)
    }

    func executeResolvedWaitAny(
        sessionIDs: [UUID], read: RunReadAccess, metadata: RequestMetadata, timeoutSeconds: TimeInterval
    ) async throws -> Value {
        precondition(sessionIDs.count > 1, "Single-session waits must use the single-session response shape")
        let initialSnapshots = await collectCurrentSnapshots(sessionIDs: sessionIDs, read: read)

        if let ready = initialSnapshots.first(where: { isInterestingSnapshot($0) }) {
            return decoratedMultiWaitValue(
                snapshot: ready,
                sessionIDs: sessionIDs,
                result: ready.status == .expired ? "expired" : "snapshot_ready",
                snapshots: ready.status == .expired ? nil : initialSnapshots,
                pendingSessionIDs: pendingSessionIDs(from: initialSnapshots)
            )
        }

        if timeoutSeconds <= 0 {
            return decoratedMultiWaitValue(
                snapshot: initialSnapshots[0],
                sessionIDs: sessionIDs,
                result: "timed_out",
                snapshots: initialSnapshots,
                pendingSessionIDs: pendingSessionIDs(from: initialSnapshots)
            )
        }

        let waitBudget = MCPInvocationContextBridge.current?.budget
        let resolvedMultiWait: (deadline: ContinuousClock.Instant, cappedByClientBudget: Bool) = if let waitBudget {
            waitBudget.effectiveWaitDeadline(requestedWaitSeconds: timeoutSeconds, anchorToIngress: true)
        } else {
            (ContinuousClock().now.advanced(by: .seconds(timeoutSeconds)), false)
        }
        let effectiveScopeTimeoutSeconds = max(0, Self.timeInterval(from: ContinuousClock().now.duration(to: resolvedMultiWait.deadline)))
        let waitScopeRegistration = await beginAgentRunWait(metadata, Set(sessionIDs), effectiveScopeTimeoutSeconds)
        do {
            let value = try await withHeartbeat(
                metadata.connectionID,
                toolName,
                "waiting",
                "Waiting for the first agent run to finish or request input..."
            ) {
                try await waitForAnyInterestingState(
                    sessionIDs: sessionIDs,
                    read: read,
                    deadline: resolvedMultiWait.deadline,
                    cappedByClientBudget: resolvedMultiWait.cappedByClientBudget,
                    clientHardAbortSeconds: waitBudget?.clientHardAbortSeconds,
                    initialSnapshots: initialSnapshots,
                    waitConsumerParentRunID: waitScopeRegistration?.parentRunID
                )
            }
            let completion = waitScopeCompletion(from: value, fallbackSessionIDs: sessionIDs)
            if let waitScopeRegistration {
                await endAgentRunWait(waitScopeRegistration.token, completion)
            }
            return value
        } catch is CancellationError {
            if let value = await waitAnyCancellationValueIfActionable(
                sessionIDs: sessionIDs,
                read: read,
                fallbackSnapshots: initialSnapshots
            ) {
                let completion = waitScopeCompletion(from: value, fallbackSessionIDs: sessionIDs)
                if let waitScopeRegistration {
                    await endAgentRunWait(waitScopeRegistration.token, completion)
                }
                return value
            }
            let completion = AgentRunWaitScopeCompletion(reason: .cancelled, result: "cancelled", winnerSessionID: nil, pendingSessionIDs: Set(sessionIDs), errorDescription: nil)
            if let waitScopeRegistration {
                await endAgentRunWait(waitScopeRegistration.token, completion)
            }
            throw CancellationError()
        } catch {
            let completion = AgentRunWaitScopeCompletion(reason: .error, result: "error", winnerSessionID: nil, pendingSessionIDs: Set(sessionIDs), errorDescription: String(describing: error))
            if let waitScopeRegistration {
                await endAgentRunWait(waitScopeRegistration.token, completion)
            }
            throw error
        }
    }

    func resolvedAgentModeViewModel(_ targetWindow: WindowState) -> AgentModeViewModel {
        #if DEBUG
            if let testAgentModeViewModel {
                return testAgentModeViewModel
            }
        #endif
        return targetWindow.agentModeViewModel
    }

    func residentPoll(
        _ target: MCPResidentTarget, targetWindow: WindowState,
        agentModeVM: AgentModeViewModel, metadata: RequestMetadata
    ) async throws -> (AgentRunMCPSnapshot, Value) {
        let hasLinks = await agentModeVM.linkExecutionRuntime.agentSessionLinkHasActiveOutboundLink(target.endpoint)
        try await authorizeControlTargets(
            operation: .runPoll, sessionIDs: [target.endpoint.sessionID], reference: nil,
            targetWindow: targetWindow, agentModeVM: agentModeVM, metadata: metadata
        )
        guard !targetWindow.isClosing, !WindowStatesManager.shared.isTerminating,
              targetWindow === target.window,
              agentModeVM.mcpResidentTargetIsCurrent(target)
        else { throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError) }
        return try (
            agentModeVM.mcpResidentSnapshot(target),
            agentModeVM.mcpResidentOverseerValue(target, hasOutboundLinks: hasLinks)
        )
    }

    func executePollMany(args: [String: Value]) async throws -> Value {
        let references = try Self.parseSessionIDArray(args)
        let targetWindow = try requireTargetWindow()
        let agentModeVM = resolvedAgentModeViewModel(targetWindow)
        let sessionIDs = try await resolveControlSessionIDs(references, targetWindow: targetWindow, agentModeVM: agentModeVM)
        let metadata = await captureRequestMetadata()
        // All-or-nothing: authorize every requested target before returning any snapshot.
        try await authorizeControlTargets(
            operation: .runPoll,
            sessionIDs: sessionIDs,
            reference: nil,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            metadata: metadata
        )
        var snapshots: [AgentRunMCPSnapshot] = []
        var overseers: [UUID: Value] = [:]
        for sessionID in sessionIDs {
            if let resident = try agentModeVM.mcpResidentTarget(sessionID: sessionID, requiringLoadedState: true) {
                let (snapshot, overseer) = try await residentPoll(
                    resident, targetWindow: targetWindow, agentModeVM: agentModeVM, metadata: metadata
                )
                snapshots.append(snapshot)
                overseers[sessionID] = overseer
            } else if let (writer, host) = AgentMCPCanonicalSessionResolver.detachedCanonicalWriter(
                sessionID: sessionID, agentModeVM: agentModeVM
            ), AgentModeViewModel.isMCPResidentAppOwned(writer.session) {
                let (snapshot, overseer) = try await detachedResidentPoll(
                    writer: writer, host: host, targetWindow: targetWindow, agentModeVM: agentModeVM, metadata: metadata
                )
                snapshots.append(snapshot)
                overseers[sessionID] = overseer
            } else {
                try await requireWorkspaceAdoptionNotFailedIfUnregistered(
                    sessionID: sessionID,
                    targetWindow: targetWindow,
                    agentModeVM: agentModeVM
                )
                await snapshots.append(currentSnapshot(sessionID: sessionID, agentModeVM: agentModeVM))
            }
        }
        return decoratedMultiPollValue(sessionIDs: sessionIDs, snapshots: snapshots, overseers: overseers)
    }

    func executeResolvedPollMany(sessionIDs: [UUID], read: RunReadAccess, overseers: [UUID: Value] = [:]) async -> Value {
        let snapshots = await collectCurrentSnapshots(sessionIDs: sessionIDs, read: read)
        return decoratedMultiPollValue(sessionIDs: sessionIDs, snapshots: snapshots, overseers: overseers)
    }

    func executeCancel(args: [String: Value]) async throws -> Value {
        let targetWindow = try requireTargetWindow()
        let agentModeVM = targetWindow.agentModeViewModel
        let metadata = await captureRequestMetadata()
        guard let reference = normalizedString(args["session_id"]) else {
            throw MCPError.invalidParams("session_id is required for agent_run control operations.")
        }
        let sessionID = try await resolveControlSessionID(
            reference: reference, targetWindow: targetWindow, agentModeVM: agentModeVM
        )
        let caller = await AgentSessionTargetOperationGuard.resolveCaller(
            metadata: metadata, targetWindow: targetWindow,
            resolveSpawnParentSessionID: resolveSpawnParentSessionID
        )
        // Resolve the actual controlled object before authorizing. Raw metadata cannot rescue an
        // ambiguous binding or authorize a different object occupying the routed tab.
        let resolvedSession: AgentModeViewModel.TabSession?
        do { resolvedSession = try agentModeVM.authoritativeLiveSession(for: sessionID) } catch {
            throw AgentSessionTargetOperationGuard.denialError(reference: reference)
        }

        let target: AgentRunCapturedCancellation
        if let session = resolvedSession, let workspaceID = targetWindow.workspaceManager.activeWorkspaceID {
            let localWriter: AgentSessionRuntimeStore.Writer? =
                if case let .local(writer) = AgentMCPCanonicalSessionResolver.resolveLiveTarget(
                    sessionID: sessionID, agentModeVM: agentModeVM
                ), writer.session === session { writer } else { nil }
            guard let captured = AgentRunCapturedCancellation(
                sessionID: sessionID, session: session,
                runtime: agentModeVM.mcpRuntime, executor: agentModeVM.linkExecutionRuntime,
                requireOrigin: {
                    let stillLocal: Bool = {
                        guard (try? requireTargetWindow()) === targetWindow,
                              !targetWindow.isClosing, !WindowStatesManager.shared.isTerminating,
                              targetWindow.workspaceManager.activeWorkspaceID == workspaceID,
                              (try? agentModeVM.authoritativeLiveSession(for: sessionID)) === session
                        else { return false }
                        return true
                    }()
                    let retainedDetached = localWriter.map {
                        !WindowStatesManager.shared.isTerminating
                            && AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost($0)
                            && $0.session === session
                    } ?? false
                    guard stillLocal || retainedDetached else {
                        throw AgentSessionTargetOperationGuard.denialError(sessionID: sessionID)
                    }
                    try AgentSessionTargetOperationGuard.require(
                        operation: .runCancel, caller: caller,
                        provenance: session.hasLoadedPersistedState
                            ? .known(targetSessionID: sessionID, parentSessionID: session.parentSessionID)
                            : .unknown(targetSessionID: sessionID),
                        reference: sessionID.uuidString
                    )
                }
            ) else { throw AgentSessionTargetOperationGuard.denialError(reference: reference) }
            target = captured
        } else if let (writer, host) = AgentMCPCanonicalSessionResolver.detachedCanonicalWriter(
            sessionID: sessionID, agentModeVM: agentModeVM
        ), let executor = writer.scope.linkExecution,
        let captured = AgentRunCapturedCancellation(
            sessionID: sessionID, session: writer.session,
            runtime: writer.scope.mcp, executor: executor,
            requireOrigin: {
                guard !WindowStatesManager.shared.isTerminating,
                      AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer),
                      writer.scope.executableHost === host
                else {
                    throw AgentSessionTargetOperationGuard.denialError(sessionID: sessionID)
                }
                try AgentSessionTargetOperationGuard.require(
                    operation: .runCancel, caller: caller,
                    provenance: writer.session.hasLoadedPersistedState
                        ? .known(targetSessionID: sessionID, parentSessionID: writer.session.parentSessionID)
                        : .unknown(targetSessionID: sessionID),
                    reference: sessionID.uuidString
                )
            }
        ) {
            target = captured
        } else {
            throw AgentSessionTargetOperationGuard.denialError(reference: reference)
        }
        return try await executeResolvedCancellation(target, metadata: metadata, snapshot: {
            await currentSnapshot(sessionID: sessionID, registration: target.control.registration, agentModeVM: agentModeVM)
        }, revalidateOrigin: {
            let currentCaller = await AgentSessionTargetOperationGuard.resolveCaller(
                metadata: metadata, targetWindow: targetWindow,
                resolveSpawnParentSessionID: resolveSpawnParentSessionID
            )
            guard currentCaller == caller else {
                throw AgentSessionTargetOperationGuard.denialError(sessionID: sessionID)
            }
        })
    }

    func executeResolvedCancellation(
        _ target: AgentRunCapturedCancellation, metadata: RequestMetadata,
        snapshot readSnapshot: () async -> AgentRunMCPSnapshot,
        revalidateOrigin: @escaping @MainActor () async throws -> Void
    ) async throws -> Value {
        try target.requireCurrent()
        let initialSnapshot = await readSnapshot()
        if initialSnapshot.status == .expired {
            throw MCPError.invalidParams(agentRunExpiredHandleRecoveryNote)
        }
        if initialSnapshot.status.isTerminal {
            throw MCPError.invalidParams("The run is not currently active (status: \(initialSnapshot.status.rawValue)) and cannot be cancelled.")
        }
        let cancelResult = try await withHeartbeat(
            metadata.connectionID, toolName, "cancelling", "Cancelling the agent run..."
        ) {
            try await revalidateOrigin()
            return try await target.cancel()
        }
        if let object = cancelResult.objectValue {
            var result = try decoratedRunValue(snapshot: snapshot(from: object)).objectValue ?? object
            result["cancellation"] = object["cancellation"]
            return .object(result)
        }
        return cancelResult
    }

    func executeSteer(args: [String: Value]) async throws -> Value {
        let targetWindow = try requireTargetWindow()
        let agentModeVM = resolvedAgentModeViewModel(targetWindow)
        let expectedWorkspaceID = targetWindow.workspaceManager.activeWorkspaceID
        let metadata = await captureRequestMetadata()
        let sessionID = try await resolveControlSessionID(
            args,
            operation: .runSteer,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            metadata: metadata
        )
        let text = try resolveMessage(args["message"], name: "message")
        let workflow = try AgentWorkflowReference.resolve(args: args)
        if let (writer, host) = AgentMCPCanonicalSessionResolver.detachedCanonicalWriter(
            sessionID: sessionID, agentModeVM: agentModeVM
        ) {
            return try await executeDetachedSteer(
                args: args,
                writer: writer,
                host: host,
                text: text,
                workflow: workflow,
                metadata: metadata
            )
        }
        if let resident = try agentModeVM.mcpResidentTarget(sessionID: sessionID) {
            let shouldWait = parseBool(args["wait"]) ?? (args["timeout_seconds"] != nil)
            guard !shouldWait else { throw MCPError.invalidParams(AgentModeViewModel.mcpResidentWaitError) }
            let delivery = try await agentModeVM.mcpSubmitResidentTask(
                resident, text: text, workflow: workflow,
                windowIsAvailable: {
                    targetWindow === resident.window
                        && !targetWindow.isClosing && !WindowStatesManager.shared.isTerminating
                }
            )
            guard agentModeVM.mcpResidentTargetIsCurrent(resident) else {
                throw MCPError.invalidParams(AgentModeViewModel.mcpResidentUnconfirmedError)
            }
            let snapshot = try agentModeVM.mcpResidentSnapshot(resident)
            return decoratedRunValue(
                snapshot: snapshot, workflow: workflow, delivery: delivery,
                warning: args["timeout_seconds"] != nil
                    ? "Ignoring timeout_seconds because wait=false; the steering instruction was accepted without waiting." : nil
            )
        }
        let resolution = try await ensureSteerControlContext(
            sessionID: sessionID,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            metadata: metadata,
            expectedWorkspaceID: expectedWorkspaceID
        )
        let delivery: AgentModeViewModel.MCPInstructionDispatch
        let snapshot: AgentRunMCPSnapshot
        do {
            if let reactivatedTarget = resolution.reactivatedTarget {
                guard let expectedWorkspaceID else {
                    throw MCPError.invalidParams(
                        "The active workspace changed before the reconstructed Agent session could be steered."
                    )
                }
                try agentModeVM.requireCurrentMCPWorkspaceTarget(
                    reactivatedTarget,
                    expectedWorkspaceID: expectedWorkspaceID
                )
            }
            if resolution.session.runState.isActive {
                delivery = try await dispatchSteerInstruction(
                    sessionID: sessionID,
                    text: text,
                    workflow: workflow,
                    agentModeVM: agentModeVM
                )
                if let reactivatedTarget = resolution.reactivatedTarget {
                    agentModeVM.mcpAcceptSessionTarget(reactivatedTarget)
                }
                #if DEBUG
                    try await testAfterSteerDispatchBeforeBookkeeping?(resolution.reactivatedTarget)
                #endif
                await Task.yield()
                snapshot = await currentSnapshot(sessionID: sessionID, agentModeVM: agentModeVM)
            } else {
                // Inactive steering starts a new epoch without replacing the session activation.
                agentModeVM.mcpRuntime.setFollowUpRunPending(sessionID: sessionID, true)
                do {
                    delivery = try await agentModeVM.withMCPRunEpochTransition(
                        sessionID: sessionID,
                        kind: .steering
                    ) {
                        #if DEBUG
                            await testBeforeSteerDispatch?()
                        #endif
                        if let reactivatedTarget = resolution.reactivatedTarget {
                            guard let expectedWorkspaceID else {
                                throw MCPError.invalidParams(
                                    "The active workspace changed before the reconstructed Agent session could be steered."
                                )
                            }
                            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                                reactivatedTarget,
                                expectedWorkspaceID: expectedWorkspaceID
                            )
                        }
                        let confirmedDelivery = try await dispatchSteerInstruction(
                            sessionID: sessionID,
                            text: text,
                            workflow: workflow,
                            agentModeVM: agentModeVM
                        )
                        if let reactivatedTarget = resolution.reactivatedTarget {
                            agentModeVM.mcpAcceptSessionTarget(reactivatedTarget)
                        }
                        #if DEBUG
                            try await testAfterSteerDispatchBeforeBookkeeping?(resolution.reactivatedTarget)
                        #endif
                        return confirmedDelivery
                    }
                } catch {
                    clearFollowUpPendingAfterSteerFailure(
                        sessionID: sessionID,
                        resolution: resolution,
                        agentModeVM: agentModeVM
                    )
                    throw error
                }
                await Task.yield()
                snapshot = await currentSnapshot(sessionID: sessionID, agentModeVM: agentModeVM)
            }
        } catch {
            if let identity = resolution.reactivatedControlIdentity {
                await agentModeVM.mcpCleanupReactivatedControlContextIfCurrent(
                    sessionID: identity.sessionID,
                    activationID: identity.activationID,
                    registration: identity.registration,
                    reactivatedTarget: resolution.reactivatedTarget
                )
            }
            throw error
        }
        await Task.yield()

        return try await completeSteer(
            args,
            metadata: metadata,
            snapshot: snapshot,
            workflow: workflow,
            delivery: delivery,
            read: windowReadAccess(agentModeVM)
        )
    }

    func completeSteer(
        _ args: [String: Value], metadata: RequestMetadata, snapshot: AgentRunMCPSnapshot,
        workflow: AgentWorkflowDefinition?, delivery: AgentMCPInstructionDispatch, read: RunReadAccess
    ) async throws -> Value {
        let waitOptions = try AgentRunPostActionWaitOptions.parse(
            args,
            defaultWaitSeconds: Self.capturedDefaultWaitTimeoutSeconds(),
            acceptedWithoutWaitingDescription: "the steering instruction"
        )
        let shouldBlock = delivery.isActiveRunDispatch
            ? snapshot.interaction == nil
            : (!snapshot.status.isTerminal && snapshot.interaction == nil)
        return try await completePostActionWait(
            waitOptions, shouldBlock: shouldBlock, stage: "steering",
            message: "Waiting for the steered run to finish or request input...",
            metadata: metadata, snapshot: snapshot, workflow: workflow, delivery: delivery, read: read
        )
    }

    func completeRespond(
        _ waitOptions: AgentRunPostActionWaitOptions, metadata: RequestMetadata, snapshot: AgentRunMCPSnapshot,
        workflow: AgentWorkflowDefinition?, delivery: AgentMCPInstructionDispatch?, read: RunReadAccess
    ) async throws -> Value {
        let shouldBlock = !snapshot.status.isTerminal && snapshot.interaction == nil
        return try await completePostActionWait(
            waitOptions, shouldBlock: shouldBlock, stage: "responding",
            message: "Waiting for the agent run to finish or request input...",
            metadata: metadata, snapshot: snapshot, workflow: workflow, delivery: delivery, read: read
        )
    }

    private func completePostActionWait(
        _ waitOptions: AgentRunPostActionWaitOptions, shouldBlock: Bool, stage: String, message: String,
        metadata: RequestMetadata, snapshot: AgentRunMCPSnapshot,
        workflow: AgentWorkflowDefinition?, delivery: AgentMCPInstructionDispatch?, read: RunReadAccess
    ) async throws -> Value {
        if waitOptions.shouldWait, shouldBlock, let timeout = waitOptions.timeoutSeconds, timeout > 0 {
            return try await waitForInterestingState(
                sessionID: snapshot.sessionID, read: read, metadata: metadata, timeoutSeconds: timeout,
                stage: stage, message: message, workflow: workflow, initialDelivery: delivery, anchorToIngress: false
            )
        }
        return decoratedRunValue(
            snapshot: snapshot, workflow: workflow, delivery: delivery, warning: waitOptions.ignoredTimeoutWarning
        )
    }

    func clearFollowUpPendingAfterSteerFailure(
        sessionID: UUID,
        resolution: SteerControlResolution,
        agentModeVM: AgentModeViewModel
    ) {
        // The pending running mask is session-scoped rather than activation-scoped. A failed
        // inactive steer must always drop it so MCP snapshots stop reporting a queued run,
        // even if a concurrent replacement means destructive context cleanup must be skipped.
        agentModeVM.mcpRuntime.setFollowUpRunPending(sessionID: sessionID, false)

        if let identity = resolution.reactivatedControlIdentity {
            guard let session = agentModeVM.mcpRuntime.controlledWriter(sessionID: identity.sessionID)?.session,
                  let context = session.mcpControlContext,
                  context.sessionID == identity.sessionID,
                  context.activationID == identity.activationID,
                  context.registration == identity.registration
            else {
                return
            }
        }
    }

    func ensureSteerControlContext(
        sessionID: UUID,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel,
        metadata: RequestMetadata,
        expectedWorkspaceID: UUID?
    ) async throws -> SteerControlResolution {
        if let controlledSession = agentModeVM.mcpRuntime.controlledWriter(sessionID: sessionID)?.session {
            return SteerControlResolution(
                session: controlledSession,
                reactivatedTarget: nil,
                reactivatedControlIdentity: nil
            )
        }
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available to resolve session_id '\(sessionID.uuidString)'.")
        }
        guard workspace.id == expectedWorkspaceID else {
            throw MCPError.invalidParams(
                "The active workspace changed before session_id '\(sessionID.uuidString)' could be reconstructed."
            )
        }
        guard let resolvedSessionID = try await agentModeVM.mcpResolveSessionID(
            reference: sessionID.uuidString,
            workspace: workspace
        ), resolvedSessionID == sessionID else {
            throw MCPError.invalidParams("Session '\(sessionID.uuidString)' was not found in the active workspace.")
        }

        if try agentModeVM.mcpResidentTarget(sessionID: sessionID) != nil {
            throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
        }
        let target = try await agentModeVM.mcpResolveOrCreateSessionTarget(
            tabID: nil,
            sessionID: sessionID,
            createIfNeeded: true,
            sessionName: nil,
            inheritWorktreeBindings: false,
            expectedWorkspaceID: workspace.id
        )
        let session = await agentModeVM.ensureSessionReady(tabID: target.tabID)
        guard session.activeAgentSessionID == sessionID else {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw MCPError.invalidParams("The requested agent session is not currently available.")
        }
        guard !session.runState.isActive else {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw MCPError.invalidParams(
                "The requested agent run is active but is not controlled by this MCP handle."
            )
        }

        do {
            try await agentModeVM.mcpActivateControlContext(
                forTabID: target.tabID,
                sessionID: sessionID,
                originatingConnectionID: metadata.connectionID,
                startPending: true,
                markSessionAsMCPOriginated: false,
                requireInactiveRunState: true
            )
        } catch {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw error
        }
        guard let reactivatedSession = agentModeVM.mcpRuntime.controlledWriter(sessionID: sessionID)?.session,
              let context = reactivatedSession.mcpControlContext,
              context.sessionID == sessionID
        else {
            await agentModeVM.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw MCPError.internalError("Failed to reactivate MCP control for the requested agent session.")
        }
        let identity = SteerControlIdentity(
            sessionID: context.sessionID,
            activationID: context.activationID,
            registration: context.registration
        )
        return SteerControlResolution(
            session: reactivatedSession,
            reactivatedTarget: target,
            reactivatedControlIdentity: identity
        )
    }

    func dispatchSteerInstruction(
        sessionID: UUID,
        text: String,
        workflow: AgentWorkflowDefinition?,
        agentModeVM: AgentModeViewModel
    ) async throws -> AgentModeViewModel.MCPInstructionDispatch {
        #if DEBUG
            if let testDispatchSteerInstruction {
                return try await testDispatchSteerInstruction(sessionID, text, workflow, agentModeVM)
            }
        #endif
        return try await agentModeVM.mcpDispatchInstruction(
            sessionID: sessionID,
            text: text,
            allowStartingRun: true,
            workflow: workflow
        )
    }

    func executeRespond(args: [String: Value]) async throws -> Value {
        let targetWindow = try requireTargetWindow()
        let agentModeVM = targetWindow.agentModeViewModel
        // `respond` answers a pending interaction, so it must prove caller authority like every other
        // target-bearing operation. Without this an agent could answer its own `ask_user` prompt by
        // issuing a parallel tool call against its own session ID.
        let metadata = await captureRequestMetadata()
        let sessionID = try await resolveControlSessionID(
            args,
            operation: .runRespond,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            metadata: metadata
        )
        let interactionID = try requireUUID(args["interaction_id"], name: "interaction_id")
        let workflow = try AgentWorkflowReference.resolve(args: args)
        let payload = try Self.parseResponsePayload(args: args)
        let waitOptions = try AgentRunPostActionWaitOptions.parse(
            args,
            defaultWaitSeconds: Self.capturedDefaultWaitTimeoutSeconds(),
            acceptedWithoutWaitingDescription: "the response"
        )
        if let (writer, host) = AgentMCPCanonicalSessionResolver.detachedCanonicalWriter(
            sessionID: sessionID, agentModeVM: agentModeVM
        ) {
            return try await executeDetachedRespond(
                writer: writer,
                host: host,
                interactionID: interactionID,
                payload: payload,
                workflow: workflow,
                metadata: metadata,
                waitOptions: waitOptions
            )
        }
        let dispatch = try await agentModeVM.mcpResolvePendingInteraction(
            sessionID: sessionID,
            interactionID: interactionID,
            payload: payload,
            workflow: workflow
        )
        await Task.yield()
        let read = windowReadAccess(agentModeVM)
        let snapshot = await read.snapshot(sessionID)
        return try await completeRespond(
            waitOptions,
            metadata: metadata,
            snapshot: snapshot,
            workflow: workflow,
            delivery: dispatch,
            read: read
        )
    }

    /// An ambiguous read receipt is not evidence that a run terminated. Do not elect a
    /// context or invent progress; return a non-terminal retry result without enrolling a
    /// waiter against an arbitrary registration.
    func unavailableControlReadSnapshot(sessionID: UUID, agentModeVM: AgentModeViewModel) -> AgentRunMCPSnapshot? {
        let runtime = AgentMCPCanonicalSessionResolver.readMCPRuntime(sessionID: sessionID, agentModeVM: agentModeVM)
        return unavailableControlReadSnapshot(sessionID: sessionID, runtime: runtime)
    }

    func unavailableControlReadSnapshot(
        sessionID: UUID, runtime: AgentSessionMCPRuntime, registration: AgentRunSessionStore.Registration? = nil
    ) -> AgentRunMCPSnapshot? {
        guard case .unavailable = runtime.controlRead(sessionID: sessionID, registration: registration) else { return nil }
        return AgentRunMCPSnapshot(
            sessionID: sessionID, tabID: nil, sessionName: nil, agentRaw: nil,
            agentDisplayName: nil, modelRaw: nil, reasoningEffortRaw: nil,
            status: .running, statusText: "Control read identity is ambiguous. Retry agent_run.wait after the binding is settled.",
            latestAssistantPreview: nil, interaction: nil, transcriptItemCount: 0,
            updatedAt: Date(), parentSessionID: nil, failureReason: nil,
            worktreeBindings: [], activeWorktreeMerges: [], worktreeBindingState: .unknown
        )
    }

    struct RunReadAccess {
        let waitCursor: @MainActor @Sendable (UUID) -> AgentRunSessionStore.WaitCursor?
        let snapshot: @MainActor @Sendable (UUID) async -> AgentRunMCPSnapshot
        let unavailable: @MainActor @Sendable (UUID) -> AgentRunMCPSnapshot?
    }

    func windowReadAccess(_ agentModeVM: AgentModeViewModel) -> RunReadAccess {
        RunReadAccess(
            waitCursor: {
                AgentMCPCanonicalSessionResolver.readMCPRuntime(sessionID: $0, agentModeVM: agentModeVM)
                    .waitCursor(sessionID: $0)
            },
            snapshot: { await currentSnapshot(sessionID: $0, agentModeVM: agentModeVM) },
            unavailable: { unavailableControlReadSnapshot(sessionID: $0, agentModeVM: agentModeVM) }
        )
    }

    func waitForInterestingState(
        sessionID: UUID,
        read: RunReadAccess,
        metadata: RequestMetadata,
        timeoutSeconds: TimeInterval,
        stage: String,
        message: String,
        workflow: AgentWorkflowDefinition? = nil,
        initialDelivery: AgentModeViewModel.MCPInstructionDispatch? = nil,
        anchorToIngress: Bool = false,
        budget: MCPToolCallBudget? = MCPInvocationContextBridge.current?.budget
    ) async throws -> Value {
        guard let initialCursor = read.waitCursor(sessionID) else {
            if let unavailable = read.unavailable(sessionID) {
                var object = unavailable.asObject()
                object["_meta"] = .object(["wait_result": .string("unavailable")])
                return .object(object)
            }
            throw MCPError.invalidParams(agentRunExpiredHandleRecoveryNote)
        }
        let clock = ContinuousClock()
        let resolvedWait: (deadline: ContinuousClock.Instant, cappedByClientBudget: Bool) = if let budget {
            budget.effectiveWaitDeadline(
                requestedWaitSeconds: timeoutSeconds,
                anchorToIngress: anchorToIngress,
                now: clock.now
            )
        } else {
            (clock.now.advanced(by: .seconds(timeoutSeconds)), false)
        }
        let deadline = resolvedWait.deadline
        let cappedByClientBudget = resolvedWait.cappedByClientBudget
        let clientHardAbortSeconds = budget?.clientHardAbortSeconds
        let effectiveTimeoutSeconds = max(0, Self.timeInterval(from: clock.now.duration(to: deadline)))
        let waitScopeRegistration = await beginAgentRunWait(metadata, [sessionID], effectiveTimeoutSeconds)
        let completionBox = WaitScopeCompletionBox()
        let snapshot: Value
        do {
            snapshot = try await withHeartbeat(
                metadata.connectionID,
                toolName,
                stage,
                message
            ) {
                var cursor = initialCursor
                while true {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    let remaining = Self.timeInterval(from: clock.now.duration(to: deadline))
                    guard remaining > 0 else {
                        let value = await timedOutWaitValue(
                            sessionID: sessionID,
                            read: read,
                            cappedByClientBudget: cappedByClientBudget,
                            clientHardAbortSeconds: clientHardAbortSeconds
                        )
                        let result = Self.waitResult(from: value) ?? "timed_out"
                        completionBox.set(AgentRunWaitScopeCompletion(
                            reason: result == "startup_pending" ? .startupPending : .timedOut,
                            result: result,
                            winnerSessionID: nil,
                            pendingSessionIDs: [sessionID],
                            errorDescription: nil
                        ))
                        return value
                    }
                    let disposition = await AgentRunSessionStore.waitUntilInteresting(
                        cursor: cursor,
                        timeoutSeconds: remaining
                    )
                    switch disposition {
                    case let .snapshotReady(triggeringSnapshot):
                        completionBox.set(AgentRunWaitScopeCompletion(
                            reason: triggeringSnapshot.status == .expired ? .expired : .snapshotReady,
                            result: triggeringSnapshot.status == .expired ? "expired" : "snapshot_ready",
                            winnerSessionID: triggeringSnapshot.status == .expired ? nil : sessionID,
                            pendingSessionIDs: triggeringSnapshot.status == .expired ? [sessionID] : [],
                            errorDescription: nil
                        ))
                        return triggeringSnapshot.toValue()
                    case let .noteworthySnapshot(wake):
                        let triggeringSnapshot = wake.snapshot
                        if triggeringSnapshot.isActionableForMCPWait {
                            completionBox.set(AgentRunWaitScopeCompletion(
                                reason: .snapshotReady,
                                result: "snapshot_ready",
                                winnerSessionID: sessionID,
                                pendingSessionIDs: [],
                                errorDescription: nil
                            ))
                            return triggeringSnapshot.toValue()
                        }
                        if wake.reason == .steeringRequested {
                            completionBox.set(AgentRunWaitScopeCompletion(
                                reason: .cancelled,
                                result: "interrupted_by_steering",
                                winnerSessionID: nil,
                                pendingSessionIDs: [sessionID],
                                errorDescription: nil
                            ))
                            return Self.steeringInterruptedSingleWaitValue(
                                wake,
                                waitConsumerParentRunID: waitScopeRegistration?.parentRunID
                            )
                        }
                        continue
                    case let .epochAdvanced(epoch, transitionKind):
                        if transitionKind == .unrelated {
                            completionBox.set(AgentRunWaitScopeCompletion(
                                reason: .superseded,
                                result: "superseded",
                                winnerSessionID: nil,
                                pendingSessionIDs: [sessionID],
                                errorDescription: nil
                            ))
                            return await supersededWaitValue(sessionID: sessionID, read: read)
                        }
                        cursor = .init(registration: cursor.registration, epoch: epoch)
                    case let .terminalPublicationRejected(_, reason):
                        throw MCPError.internalError("The agent run terminal state could not be published: \(reason)")
                    case .timedOut:
                        let value = await timedOutWaitValue(
                            sessionID: sessionID,
                            read: read,
                            cappedByClientBudget: cappedByClientBudget,
                            clientHardAbortSeconds: clientHardAbortSeconds
                        )
                        let result = Self.waitResult(from: value) ?? "timed_out"
                        completionBox.set(AgentRunWaitScopeCompletion(
                            reason: result == "startup_pending" ? .startupPending : .timedOut,
                            result: result,
                            winnerSessionID: nil,
                            pendingSessionIDs: [sessionID],
                            errorDescription: nil
                        ))
                        return value
                    case .expired:
                        completionBox.set(AgentRunWaitScopeCompletion(
                            reason: .expired,
                            result: "expired",
                            winnerSessionID: nil,
                            pendingSessionIDs: [sessionID],
                            errorDescription: nil
                        ))
                        return Self.expiredWaitValue(sessionID: sessionID)
                    case .cancelled:
                        throw CancellationError()
                    }
                }
            }
        } catch {
            if error is CancellationError,
               let resolution = await cancelledSingleWaitResolutionIfActionable(
                   sessionID: sessionID,
                   read: read
               )
            {
                if let waitScopeRegistration {
                    await endAgentRunWait(waitScopeRegistration.token, resolution.completion)
                }
                return try await finalDecoratedSingleWaitValue(
                    from: resolution.rawValue,
                    sessionID: sessionID,
                    read: read,
                    workflow: workflow,
                    initialDelivery: initialDelivery
                )
            }
            if let waitScopeRegistration {
                let completion = AgentRunWaitScopeCompletion(
                    reason: error is CancellationError ? .cancelled : .error,
                    result: error is CancellationError ? "cancelled" : "error",
                    winnerSessionID: nil,
                    pendingSessionIDs: [sessionID],
                    errorDescription: String(describing: error)
                )
                await endAgentRunWait(waitScopeRegistration.token, completion)
            }
            throw error
        }
        if let waitScopeRegistration {
            let completion = completionBox.get() ?? singleWaitScopeCompletion(from: snapshot, sessionID: sessionID)
            await endAgentRunWait(waitScopeRegistration.token, completion)
        }
        return try await finalDecoratedSingleWaitValue(
            from: snapshot,
            sessionID: sessionID,
            read: read,
            workflow: workflow,
            initialDelivery: initialDelivery
        )
    }

    func timedOutWaitValue(
        sessionID: UUID,
        read: RunReadAccess,
        cappedByClientBudget: Bool = false,
        clientHardAbortSeconds: TimeInterval? = nil
    ) async -> Value {
        let snapshot = await read.snapshot(sessionID)
        var object = snapshot.asObject()
        var meta: [String: Value] = [
            "wait_result": .string(snapshot.isStartupPendingForMCPWait ? "startup_pending" : "timed_out")
        ]
        if cappedByClientBudget {
            meta["budget_capped"] = .bool(true)
            if let clientHardAbortSeconds {
                meta["client_abort_seconds"] = .int(Int(clientHardAbortSeconds.rounded()))
            }
        }
        object["_meta"] = .object(meta)
        return .object(object)
    }

    nonisolated static func waitResult(from value: Value) -> String? {
        value.objectValue?["_meta"]?.objectValue?["wait_result"]?.stringValue
    }

    func supersededWaitValue(
        sessionID: UUID,
        read: RunReadAccess
    ) async -> Value {
        let snapshot = await read.snapshot(sessionID)
        var object = snapshot.asObject()
        object["_meta"] = .object([
            "wake_reason": .string("superseded_turn"),
            "wait_result": .string("superseded")
        ])
        return .object(object)
    }

    nonisolated static func expiredWaitValue(sessionID: UUID) -> Value {
        var object = agentRunExpiredSnapshot(sessionID: sessionID).asObject()
        object["_meta"] = .object(["wait_result": .string("expired")])
        return .object(object)
    }

    nonisolated static func steeringInterruptedSingleWaitValue(
        _ wake: AgentRunSessionStore.NoteworthyWake,
        waitConsumerParentRunID: UUID?
    ) -> Value {
        var object = wake.snapshot.asObject()
        object["_meta"] = .object([
            "wake_reason": .string(AgentRunSessionStore.WakeReason.steeringRequested.rawValue)
        ])
        if let steeringMessage = projectedSteeringMessage(
            wake,
            waitConsumerParentRunID: waitConsumerParentRunID
        ) {
            object["wait"] = .object(["steering_message": .string(steeringMessage)])
        }
        return .object(object)
    }

    func cancelledSingleWaitResolutionIfActionable(
        sessionID: UUID,
        read: RunReadAccess
    ) async -> CancelledSingleWaitResolution? {
        let snapshot = await read.snapshot(sessionID)
        guard snapshot.status != .expired, snapshot.isActionableForMCPWait else { return nil }
        let value = snapshot.toValue()
        return CancelledSingleWaitResolution(
            rawValue: value,
            completion: singleWaitScopeCompletion(from: value, sessionID: sessionID)
        )
    }

    func finalDecoratedSingleWaitValue(
        from rawValue: Value,
        sessionID: UUID,
        read: RunReadAccess,
        workflow: AgentWorkflowDefinition?,
        initialDelivery: AgentModeViewModel.MCPInstructionDispatch?
    ) async throws -> Value {
        let resolvedSnapshot: AgentRunMCPSnapshot
        let wakeReason = rawValue.objectValue.flatMap(wakeReason(from:))
        let steeringMessage = rawValue.objectValue.flatMap(steeringMessage(from:))
        if let object = rawValue.objectValue {
            resolvedSnapshot = try snapshot(from: object)
        } else {
            resolvedSnapshot = await read.snapshot(sessionID)
        }
        let decorated = decoratedRunValue(
            snapshot: resolvedSnapshot,
            workflow: workflow,
            delivery: initialDelivery,
            wakeReason: wakeReason,
            steeringMessage: steeringMessage
        )
        guard var object = decorated.objectValue,
              let rawMeta = rawValue.objectValue?["_meta"]?.objectValue
        else {
            return decorated
        }
        var meta = object["_meta"]?.objectValue ?? [:]
        for (key, value) in rawMeta {
            meta[key] = value
        }
        object["_meta"] = .object(meta)
        return .object(object)
    }

    func waitAnyCancellationValueIfActionable(
        sessionIDs: [UUID],
        read: RunReadAccess,
        fallbackSnapshots: [AgentRunMCPSnapshot]
    ) async -> Value? {
        let freshSnapshots = await collectCurrentSnapshots(sessionIDs: sessionIDs, read: read)
        let snapshots = freshSnapshots.isEmpty ? fallbackSnapshots : freshSnapshots
        guard !snapshots.isEmpty else { return nil }

        if let ready = snapshots.first(where: { isInterestingSnapshot($0) && $0.status != .expired }) {
            return decoratedMultiWaitValue(
                snapshot: ready,
                sessionIDs: sessionIDs,
                result: "snapshot_ready",
                snapshots: snapshots,
                pendingSessionIDs: pendingSessionIDs(from: snapshots).filter { $0 != ready.sessionID }
            )
        }

        return nil
    }

    func waitAnySteeringInterruptValue(
        sessionIDs: [UUID],
        read: RunReadAccess,
        wake: AgentRunSessionStore.NoteworthyWake,
        latestSnapshots: [AgentRunMCPSnapshot],
        waitConsumerParentRunID: UUID?
    ) async -> Value {
        let triggeringSnapshot = wake.snapshot
        let freshSnapshots = await collectCurrentSnapshots(sessionIDs: sessionIDs, read: read)
        var snapshots = freshSnapshots.isEmpty ? latestSnapshots : freshSnapshots
        if snapshots.isEmpty {
            snapshots = [triggeringSnapshot]
        } else if snapshots.contains(where: { $0.sessionID == triggeringSnapshot.sessionID }) == false {
            snapshots.append(triggeringSnapshot)
        }
        let pendingIDs = pendingSessionIDs(from: snapshots)
        let runningIDs = snapshots.filter { $0.status == .running }.map(\.sessionID)
        return Self.decoratedMultiWaitInterruptValue(
            sessionIDs: sessionIDs,
            representativeSnapshot: triggeringSnapshot,
            snapshots: snapshots,
            pendingSessionIDs: pendingIDs.isEmpty && !runningIDs.isEmpty ? runningIDs : pendingIDs,
            interruptedSessionID: triggeringSnapshot.sessionID,
            steeringMessage: Self.projectedSteeringMessage(
                wake,
                waitConsumerParentRunID: waitConsumerParentRunID
            )
        )
    }

    nonisolated static func projectedSteeringMessage(
        _ wake: AgentRunSessionStore.NoteworthyWake,
        waitConsumerParentRunID: UUID?
    ) -> String? {
        guard wake.reason == .steeringRequested,
              let steeringMessage = wake.steeringMessage
        else {
            return nil
        }
        guard let waitConsumerParentRunID,
              let steeringOriginRunID = wake.steeringOriginRunID,
              waitConsumerParentRunID == steeringOriginRunID
        else {
            return steeringMessage
        }
        return nil
    }

    nonisolated static func decoratedMultiWaitInterruptValue(
        sessionIDs: [UUID],
        representativeSnapshot: AgentRunMCPSnapshot,
        snapshots: [AgentRunMCPSnapshot],
        pendingSessionIDs: [UUID],
        interruptedSessionID: UUID,
        steeringMessage: String? = nil
    ) -> Value {
        var object = representativeSnapshot.asObject()
        AgentRunMCPSnapshot.removeAssistantText(from: &object)
        object["status_text"] = .string("Wait interrupted by a new steering instruction; the agent run is still running.")
        object["_meta"] = .object([
            "wake_reason": .string(AgentRunSessionStore.WakeReason.steeringRequested.rawValue),
            "note": .string(agentRunSteeringWakeNote)
        ])
        var wait: [String: Value] = [
            "mode": .string("any"),
            "result": .string("interrupted_by_steering"),
            "winner_session_id": .null,
            "interrupted_session_id": .string(interruptedSessionID.uuidString),
            "session_ids": .array(sessionIDs.map { .string($0.uuidString) }),
            "waited_count": .int(sessionIDs.count),
            "pending_session_ids": .array(pendingSessionIDs.map { .string($0.uuidString) }),
            "instruction": .string(agentRunSteeringWakeNote)
        ]
        if let steeringMessage {
            wait["steering_message"] = .string(steeringMessage)
        }
        object["wait"] = .object(wait)
        object["snapshots"] = .array(snapshots.map { snapshot in
            var snapshotObject = snapshot.asObject()
            if !snapshot.status.isTerminal {
                AgentRunMCPSnapshot.removeAssistantText(from: &snapshotObject)
            }
            return .object(snapshotObject)
        })
        return .object(object)
    }

    nonisolated func waitForAnyInterestingState(
        sessionIDs: [UUID],
        read: RunReadAccess,
        deadline: ContinuousClock.Instant,
        cappedByClientBudget: Bool = false,
        clientHardAbortSeconds: TimeInterval? = nil,
        initialSnapshots: [AgentRunMCPSnapshot],
        waitConsumerParentRunID: UUID?
    ) async throws -> Value {
        let cursors = await MainActor.run {
            sessionIDs.compactMap { read.waitCursor($0) }
        }
        guard !cursors.isEmpty else {
            for sessionID in sessionIDs {
                if let unavailable = await read.unavailable(sessionID) {
                    return decoratedMultiWaitValue(
                        snapshot: unavailable, sessionIDs: sessionIDs, result: "unavailable",
                        pendingSessionIDs: sessionIDs
                    )
                }
            }
            return decoratedMultiWaitValue(
                snapshot: Self.agentRunExpiredSnapshot(sessionID: sessionIDs[0]),
                sessionIDs: sessionIDs,
                result: "expired",
                pendingSessionIDs: sessionIDs
            )
        }
        let result = await Self.waitUntilFirstActionable(
            cursors: cursors,
            fallbackSessionID: sessionIDs[0],
            deadline: deadline
        )
        let snapshots = await collectCurrentSnapshots(sessionIDs: sessionIDs, read: read)
        switch result.disposition {
        case let .actionable(snapshot):
            return decoratedMultiWaitValue(
                snapshot: snapshot,
                sessionIDs: sessionIDs,
                result: snapshot.status == .expired ? "expired" : "snapshot_ready",
                snapshots: snapshots,
                pendingSessionIDs: pendingSessionIDs(from: snapshots).filter { $0 != snapshot.sessionID }
            )
        case let .steeringInterrupted(wake):
            return await waitAnySteeringInterruptValue(
                sessionIDs: sessionIDs,
                read: read,
                wake: wake,
                latestSnapshots: snapshots,
                waitConsumerParentRunID: waitConsumerParentRunID
            )
        case let .superseded(snapshot):
            return decoratedMultiWaitSupersededValue(
                snapshot: snapshot,
                sessionIDs: sessionIDs,
                snapshots: snapshots,
                pendingSessionIDs: pendingSessionIDs(from: snapshots)
            )
        case let .terminalPublicationRejected(reason):
            throw MCPError.internalError("An agent run terminal state could not be published: \(reason)")
        case .timedOut:
            let representative = snapshots.first(where: \.isStartupPendingForMCPWait) ?? snapshots.first ?? initialSnapshots[0]
            var value = decoratedMultiWaitValue(
                snapshot: representative,
                sessionIDs: sessionIDs,
                result: representative.isStartupPendingForMCPWait ? "startup_pending" : "timed_out",
                snapshots: snapshots,
                pendingSessionIDs: pendingSessionIDs(from: snapshots)
            )
            if cappedByClientBudget, var object = value.objectValue {
                var meta = object["_meta"]?.objectValue ?? [:]
                meta["budget_capped"] = .bool(true)
                if let clientHardAbortSeconds {
                    meta["client_abort_seconds"] = .int(Int(clientHardAbortSeconds.rounded()))
                }
                object["_meta"] = .object(meta)
                value = .object(object)
            }
            return value
        case .expired:
            return decoratedMultiWaitValue(
                snapshot: Self.agentRunExpiredSnapshot(sessionID: result.sessionID),
                sessionIDs: sessionIDs,
                result: "expired",
                snapshots: snapshots,
                pendingSessionIDs: pendingSessionIDs(from: snapshots)
            )
        case .cancelled:
            if let value = await waitAnyCancellationValueIfActionable(
                sessionIDs: sessionIDs,
                read: read,
                fallbackSnapshots: snapshots
            ) {
                return value
            }
            throw CancellationError()
        }
    }

    nonisolated static func waitUntilFirstActionable(
        cursors: [AgentRunSessionStore.WaitCursor],
        fallbackSessionID: UUID,
        timeoutSeconds: TimeInterval
    ) async -> WaitAnyResult {
        await waitUntilFirstActionable(
            cursors: cursors,
            fallbackSessionID: fallbackSessionID,
            deadline: ContinuousClock().now.advanced(by: .seconds(timeoutSeconds))
        )
    }

    nonisolated static func waitUntilFirstActionable(
        cursors: [AgentRunSessionStore.WaitCursor],
        fallbackSessionID: UUID,
        deadline: ContinuousClock.Instant
    ) async -> WaitAnyResult {
        let operations: [@Sendable () async -> WaitAnyResult] = cursors.map { cursor in
            { await Self.waitUntilActionable(cursor: cursor, deadline: deadline) }
        }
        return await resolveFirstWaitAny(
            operations: operations,
            sessionOrder: cursors.map(\.registration.sessionID),
            fallbackSessionID: fallbackSessionID
        )
    }

    nonisolated static func resolveFirstWaitAny(
        operations: [@Sendable () async -> WaitAnyResult],
        sessionOrder: [UUID],
        fallbackSessionID: UUID,
        afterCancelAll: (@Sendable () async -> Void)? = nil
    ) async -> WaitAnyResult {
        let clock = ContinuousClock()
        return await withTaskGroup(of: TimestampedWaitAnyResult.self) { group in
            for operation in operations {
                group.addTask {
                    let result = await operation()
                    return TimestampedWaitAnyResult(result: result, completedAt: clock.now)
                }
            }
            guard let first = await group.next() else {
                return WaitAnyResult(sessionID: fallbackSessionID, disposition: .expired)
            }
            let cutoff = clock.now
            var resolvedResults = [first.result]
            group.cancelAll()
            await afterCancelAll?()
            while let candidate = await group.next() {
                guard candidate.completedAt <= cutoff else { continue }
                resolvedResults.append(candidate.result)
            }
            return Self.arbitrateWaitAnyResults(
                resolvedResults,
                sessionOrder: sessionOrder,
                fallbackSessionID: fallbackSessionID
            )
        }
    }

    nonisolated static func waitUntilActionable(
        cursor initialCursor: AgentRunSessionStore.WaitCursor,
        timeoutSeconds: TimeInterval
    ) async -> WaitAnyResult {
        await waitUntilActionable(
            cursor: initialCursor,
            deadline: ContinuousClock().now.advanced(by: .seconds(timeoutSeconds))
        )
    }

    nonisolated static func waitUntilActionable(
        cursor initialCursor: AgentRunSessionStore.WaitCursor,
        deadline: ContinuousClock.Instant
    ) async -> WaitAnyResult {
        let sessionID = initialCursor.registration.sessionID
        let clock = ContinuousClock()
        var cursor = initialCursor
        while true {
            if Task.isCancelled {
                return WaitAnyResult(sessionID: sessionID, disposition: .cancelled)
            }
            let remaining = timeInterval(from: clock.now.duration(to: deadline))
            guard remaining > 0 else {
                return WaitAnyResult(sessionID: sessionID, disposition: .timedOut)
            }
            let disposition = await AgentRunSessionStore.waitUntilInteresting(
                cursor: cursor,
                timeoutSeconds: remaining
            )
            switch disposition {
            case let .snapshotReady(snapshot):
                if snapshot.isActionableForMCPWait {
                    return WaitAnyResult(sessionID: sessionID, disposition: .actionable(snapshot))
                }
            case let .noteworthySnapshot(wake):
                if wake.snapshot.isActionableForMCPWait {
                    return WaitAnyResult(sessionID: sessionID, disposition: .actionable(wake.snapshot))
                }
                if wake.reason == .steeringRequested {
                    return WaitAnyResult(sessionID: sessionID, disposition: .steeringInterrupted(wake))
                }
            case let .epochAdvanced(epoch, transitionKind):
                if transitionKind == .unrelated {
                    let snapshot = await AgentRunSessionStore.snapshot(
                        for: .init(registration: cursor.registration, epoch: epoch)
                    ) ?? Self.agentRunExpiredSnapshot(sessionID: sessionID)
                    return WaitAnyResult(sessionID: sessionID, disposition: .superseded(snapshot))
                }
                cursor = .init(registration: cursor.registration, epoch: epoch)
            case let .terminalPublicationRejected(_, reason):
                return WaitAnyResult(sessionID: sessionID, disposition: .terminalPublicationRejected(reason))
            case .timedOut:
                return WaitAnyResult(sessionID: sessionID, disposition: .timedOut)
            case .expired:
                return WaitAnyResult(sessionID: sessionID, disposition: .expired)
            case .cancelled:
                return WaitAnyResult(sessionID: sessionID, disposition: .cancelled)
            }
        }
    }

    nonisolated static func arbitrateWaitAnyResults(
        _ results: [WaitAnyResult],
        sessionOrder: [UUID],
        fallbackSessionID: UUID
    ) -> WaitAnyResult {
        guard !results.isEmpty else {
            return WaitAnyResult(sessionID: fallbackSessionID, disposition: .expired)
        }
        let order = Dictionary(uniqueKeysWithValues: sessionOrder.enumerated().map { ($1, $0) })
        return results.min { lhs, rhs in
            let lhsPriority = arbitrationPriority(lhs.disposition)
            let rhsPriority = arbitrationPriority(rhs.disposition)
            if lhsPriority != rhsPriority {
                return lhsPriority < rhsPriority
            }
            return order[lhs.sessionID, default: Int.max] < order[rhs.sessionID, default: Int.max]
        } ?? results[0]
    }

    nonisolated static func arbitrationPriority(_ disposition: MultiWaitDisposition) -> Int {
        switch disposition {
        case .terminalPublicationRejected:
            0
        case .steeringInterrupted:
            1
        case .actionable:
            2
        case .superseded:
            3
        case .expired:
            4
        case .timedOut:
            5
        case .cancelled:
            6
        }
    }

    #if DEBUG
        func test_decodeSnapshot(from value: Value) throws -> AgentRunMCPSnapshot {
            guard let object = value.objectValue else {
                throw MCPError.internalError("Agent run snapshot was not an object.")
            }
            return try snapshot(from: object)
        }

        /// Runs the real single-wait finalization (decode, decorate, `_meta` merge) over an
        /// already published wait value.
        func test_finalDecoratedSingleWaitValue(
            from rawValue: Value,
            agentModeVM: AgentModeViewModel
        ) async throws -> Value {
            let sessionID = rawValue.objectValue?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID()
            return try await finalDecoratedSingleWaitValue(
                from: rawValue,
                sessionID: sessionID,
                read: windowReadAccess(agentModeVM),
                workflow: nil,
                initialDelivery: nil
            )
        }

        static func test_decoratedMultiWaitInterruptValue(
            sessionIDs: [UUID],
            representativeSnapshot: AgentRunMCPSnapshot? = nil,
            snapshots: [AgentRunMCPSnapshot],
            pendingSessionIDs: [UUID],
            interruptedSessionID: UUID,
            steeringMessage: String? = nil,
            steeringOriginRunID: UUID? = nil,
            waitConsumerParentRunID: UUID? = nil
        ) -> Value {
            let representativeSnapshot = representativeSnapshot
                ?? snapshots.first { $0.sessionID == interruptedSessionID }
                ?? agentRunExpiredSnapshot(sessionID: interruptedSessionID)
            let wake = AgentRunSessionStore.NoteworthyWake(
                snapshot: representativeSnapshot,
                reason: .steeringRequested,
                steeringMessage: steeringMessage,
                steeringOriginRunID: steeringOriginRunID
            )
            return decoratedMultiWaitInterruptValue(
                sessionIDs: sessionIDs,
                representativeSnapshot: representativeSnapshot,
                snapshots: snapshots,
                pendingSessionIDs: pendingSessionIDs,
                interruptedSessionID: interruptedSessionID,
                steeringMessage: projectedSteeringMessage(
                    wake,
                    waitConsumerParentRunID: waitConsumerParentRunID
                )
            )
        }

        static func test_waitAnyCutoffExcludesPostCancellationSteering(
            actionableSessionID: UUID,
            steeringSessionID: UUID
        ) async -> (sessionID: UUID, disposition: String) {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            let operations: [@Sendable () async -> WaitAnyResult] = [
                {
                    WaitAnyResult(
                        sessionID: actionableSessionID,
                        disposition: .actionable(Self.agentRunExpiredSnapshot(sessionID: actionableSessionID))
                    )
                },
                {
                    for await _ in stream {
                        break
                    }
                    return WaitAnyResult(
                        sessionID: steeringSessionID,
                        disposition: .steeringInterrupted(.init(
                            snapshot: Self.agentRunExpiredSnapshot(sessionID: steeringSessionID),
                            reason: .steeringRequested,
                            steeringMessage: "post-cancellation steering"
                        ))
                    )
                }
            ]
            let result = await resolveFirstWaitAny(
                operations: operations,
                sessionOrder: [actionableSessionID, steeringSessionID],
                fallbackSessionID: actionableSessionID,
                afterCancelAll: {
                    continuation.yield()
                    continuation.finish()
                }
            )
            let disposition = switch result.disposition {
            case .actionable: "actionable"
            case .steeringInterrupted: "steering_interrupted"
            default: "other"
            }
            return (result.sessionID, disposition)
        }

        static func test_expiredWaitValue(sessionID: UUID) -> Value {
            expiredWaitValue(sessionID: sessionID)
        }

        static func test_waitUntilActionableDisposition(
            sessionID: UUID,
            timeoutSeconds: TimeInterval
        ) async -> (
            disposition: String,
            wakeReason: String?,
            steeringMessage: String?,
            sessionID: UUID,
            snapshotStatus: String?
        ) {
            guard let registration = await AgentRunSessionStore.currentRegistration(for: sessionID),
                  let cursor = await AgentRunSessionStore.currentCursor(for: registration)
            else {
                return ("expired", nil, nil, sessionID, nil)
            }
            let result = await waitUntilActionable(cursor: cursor, timeoutSeconds: timeoutSeconds)
            switch result.disposition {
            case let .actionable(snapshot):
                return ("actionable", nil, nil, result.sessionID, snapshot.status.rawValue)
            case let .steeringInterrupted(wake):
                return (
                    "steering_interrupted",
                    AgentRunSessionStore.WakeReason.steeringRequested.rawValue,
                    wake.steeringMessage,
                    result.sessionID,
                    wake.snapshot.status.rawValue
                )
            case let .superseded(snapshot):
                return ("superseded", "superseded_turn", nil, result.sessionID, snapshot.status.rawValue)
            case .terminalPublicationRejected:
                return ("publication_rejected", nil, nil, result.sessionID, nil)
            case .timedOut:
                return ("timed_out", nil, nil, result.sessionID, nil)
            case .expired:
                return ("expired", nil, nil, result.sessionID, nil)
            case .cancelled:
                return ("cancelled", nil, nil, result.sessionID, nil)
            }
        }

        static func test_waitUntilFirstActionableDisposition(
            sessionIDs: [UUID],
            timeoutSeconds: TimeInterval
        ) async -> (sessionID: UUID, disposition: String, steeringMessage: String?) {
            var cursors: [AgentRunSessionStore.WaitCursor] = []
            for sessionID in sessionIDs {
                guard let registration = await AgentRunSessionStore.currentRegistration(for: sessionID),
                      let cursor = await AgentRunSessionStore.currentCursor(for: registration)
                else { continue }
                cursors.append(cursor)
            }
            let result = await waitUntilFirstActionable(
                cursors: cursors,
                fallbackSessionID: sessionIDs[0],
                timeoutSeconds: timeoutSeconds
            )
            let disposition = switch result.disposition {
            case .terminalPublicationRejected: "publication_rejected"
            case .steeringInterrupted: "steering_interrupted"
            case .actionable: "actionable"
            case .superseded: "superseded"
            case .expired: "expired"
            case .timedOut: "timed_out"
            case .cancelled: "cancelled"
            }
            let steeringMessage: String? = if case let .steeringInterrupted(wake) = result.disposition {
                wake.steeringMessage
            } else {
                nil
            }
            return (result.sessionID, disposition, steeringMessage)
        }

        static func test_arbitrateWaitAnyDisposition(
            sessionIDs: [UUID],
            candidates: [(sessionID: UUID, disposition: String)]
        ) -> (sessionID: UUID, disposition: String) {
            let results = candidates.compactMap { candidate -> WaitAnyResult? in
                let snapshot = Self.agentRunExpiredSnapshot(sessionID: candidate.sessionID)
                let disposition: MultiWaitDisposition
                switch candidate.disposition {
                case "publication_rejected":
                    disposition = .terminalPublicationRejected("test")
                case "steering_interrupted":
                    disposition = .steeringInterrupted(.init(
                        snapshot: snapshot,
                        reason: .steeringRequested,
                        steeringMessage: nil
                    ))
                case "actionable":
                    disposition = .actionable(snapshot)
                case "superseded":
                    disposition = .superseded(snapshot)
                case "expired":
                    disposition = .expired
                case "timed_out":
                    disposition = .timedOut
                case "cancelled":
                    disposition = .cancelled
                default:
                    return nil
                }
                return WaitAnyResult(sessionID: candidate.sessionID, disposition: disposition)
            }
            let fallbackSessionID = sessionIDs.first ?? candidates.first?.sessionID ?? UUID()
            let result = arbitrateWaitAnyResults(
                results,
                sessionOrder: sessionIDs,
                fallbackSessionID: fallbackSessionID
            )
            let disposition = switch result.disposition {
            case .terminalPublicationRejected: "publication_rejected"
            case .steeringInterrupted: "steering_interrupted"
            case .actionable: "actionable"
            case .superseded: "superseded"
            case .expired: "expired"
            case .timedOut: "timed_out"
            case .cancelled: "cancelled"
            }
            return (result.sessionID, disposition)
        }
    #endif

    nonisolated static func timeInterval(from duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }

    nonisolated func waitScopeCompletion(from value: Value, fallbackSessionIDs: [UUID]) -> AgentRunWaitScopeCompletion {
        let object = value.objectValue
        let wait = object?["wait"]?.objectValue
        let result = wait?["result"]?.stringValue
        let winnerSessionID = wait?["winner_session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
        let pendingSessionIDs = Set(wait?["pending_session_ids"]?.arrayValue?.compactMap { $0.stringValue.flatMap(UUID.init(uuidString:)) } ?? fallbackSessionIDs)
        let reason: AgentRunWaitScopeCompletion.Reason = switch result {
        case "timed_out": .timedOut
        case "startup_pending": .startupPending
        case "expired": .expired
        case "superseded": .superseded
        case "cancelled", "interrupted_by_steering": .cancelled
        case "error": .error
        default: .snapshotReady
        }
        return AgentRunWaitScopeCompletion(
            reason: reason,
            result: result,
            winnerSessionID: winnerSessionID,
            pendingSessionIDs: pendingSessionIDs,
            errorDescription: nil
        )
    }

    nonisolated func singleWaitScopeCompletion(from value: Value, sessionID: UUID) -> AgentRunWaitScopeCompletion {
        let status = value.objectValue?["status"]?.stringValue.flatMap(AgentRunMCPSnapshot.Status.init(rawValue:))
        let waitResult = Self.waitResult(from: value)
        let reason: AgentRunWaitScopeCompletion.Reason = if waitResult == "startup_pending" {
            .startupPending
        } else if waitResult == "timed_out" {
            .timedOut
        } else if status == .expired {
            .expired
        } else {
            .snapshotReady
        }
        return AgentRunWaitScopeCompletion(
            reason: reason,
            result: waitResult ?? reason.rawValue,
            winnerSessionID: status == .expired || reason == .timedOut || reason == .startupPending ? nil : sessionID,
            pendingSessionIDs: reason == .timedOut || reason == .startupPending ? [sessionID] : [],
            errorDescription: nil
        )
    }
}
