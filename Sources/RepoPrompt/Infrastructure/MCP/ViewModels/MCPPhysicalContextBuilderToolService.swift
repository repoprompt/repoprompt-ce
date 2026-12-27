import Foundation
import JSONSchema
import MCP
import Ontology
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Carries existing non-Sendable UI snapshot/DTO values through the provider's @Sendable timeline
/// wrappers without broadening their conformances. Each operation stores once and is fully awaited
/// before the owning task loads once; the lock makes that narrow handoff explicit and race-safe.
private final class ContextBuilderTimelinePhaseValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    func store(_ value: Value) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func load() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@MainActor
enum MCPPhysicalContextBuilderToolService {
    typealias Dependencies = (
        execution: MCPAppPhysicalCapabilityAdapters.Execution,
        context: MCPAppPhysicalCapabilityAdapters.Context,
        files: MCPAppPhysicalCapabilityAdapters.Files
    )

    static func handler(_ dependencies: Dependencies) -> MCPContextBuilderToolProvider.Execute {
        { request, args, invocationContext in
            do {
                let result = try await Self.executeContextBuilder(
                    request: request, args: args,
                    invocationContext: invocationContext,
                    dependencies: dependencies
                )
                return result.toMCPValue()
            } catch let error as ContextBuilderWorkspaceContextError {
                throw MCPError.invalidParams(error.localizedDescription)
            } catch let reason as ContextBuilderReviewTargetUnavailableReason {
                throw MCPError.invalidParams(reason.localizedDescription)
            }
        }
    }

    private static func executeContextBuilder(
        request: MCPContextBuilderRequest, args: [String: Value],
        invocationContext: ToolInvocationContext,
        dependencies: Dependencies
    ) async throws -> ContextBuilderToolResult {
        let instructions = request.instructions
        let responseType = request.responseType
        let oraclePreset = request.oraclePreset
        let exportResponse = request.exportResponse
        let metadata = invocationContext.metadata
        let connectionID = invocationContext.connectionID
        let targetWindow = try dependencies.execution.requireTargetWindow()
        #if DEBUG
            let invokingBinding = connectionID.map { targetWindow.mcpServer.connectionBindingSnapshot(route: targetWindow.mcpServer.routeResources, forConnection: $0) }
            let startupObservation = targetWindow.contextBuilderAgentViewModel.startupObservationForTesting(
                workspaceID: invokingBinding?.workspaceID, tabID: invokingBinding?.tabID,
                invokingRunID: invokingBinding?.runID
            )
            defer { startupObservation?.recordRequestTerminal() }
        #endif
        let tabResolution = try await dependencies.execution.resolveContextBuilderTab(
            args,
            targetWindow,
            connectionID
        )
        let resolvedIdentity = tabResolution.identity
        let finalTabID = resolvedIdentity.tabID
        guard let workspace = targetWindow.workspaceManager.workspaces.first(where: { $0.id == resolvedIdentity.workspaceID }) else {
            throw MCPError.invalidParams("The resolved Context Builder workspace is no longer available.")
        }
        let workspaceContext = tabResolution.workspaceContext
        let lookupContext = workspaceContext?.lookupContext ?? tabResolution.lookupContext
        if workspaceContext == nil {
            let scopedRoots = try await (dependencies.context.requirePromptVM()).workspaceFileContextStore.rootRefs(
                scope: lookupContext.rootScope
            )
            try Self.validateInactiveWorkspaceProjection(
                workspace: workspace,
                scopedRoots: scopedRoots,
                lookupContext: lookupContext
            )
        }
        guard let initialResultTab = targetWindow.workspaceManager.composeTab(for: resolvedIdentity) else {
            throw MCPError.internalError("Resolved Context Builder tab is unavailable in its workspace")
        }
        try await workspaceContext?.validateReviewTargetAvailability(
            store: (dependencies.context.requirePromptVM()).workspaceFileContextStore
        )
        let contextBuilderVM = targetWindow.contextBuilderAgentViewModel

        if tabResolution.bindCaller, let connectionID {
            let clientName = metadata.clientName
            try dependencies.execution.bindTabForConnection(
                connectionID,
                clientName,
                finalTabID,
                resolvedIdentity.workspaceID,
                targetWindow.windowID
            )
        }

        let targetMetadata = MCPRequestMetadata(
            connectionID: connectionID ?? metadata.connectionID,
            clientName: metadata.clientName,
            windowID: targetWindow.windowID,
            runPurpose: metadata.runPurpose,
            tabContextHint: MCPTabContextHint(
                tabID: resolvedIdentity.tabID,
                workspaceID: resolvedIdentity.workspaceID,
                windowID: targetWindow.windowID
            ),
            explicitWindowRoutingHint: metadata.explicitWindowRoutingHint,
            invocationID: metadata.invocationID,
            requestID: metadata.requestID
        )
        let selectionPrerequisite = try await dependencies.files.drainReadFileAutoSelection(
            targetMetadata,
            .mirroredSelectionAndMetrics
        )
        try Task.checkCancellation()
        switch selectionPrerequisite {
        case .completed:
            break
        case .cancelled:
            throw CancellationError()
        case .deferred:
            throw MCPContextBuilderSelectionPrerequisiteError.deferred
        case .invalidated:
            throw MCPContextBuilderSelectionPrerequisiteError.invalidated
        }
        let runAuthority: ContextBuilderResolvedRunAuthority
        do {
            runAuthority = try await contextBuilderVM.resolveMCPRunAuthority(
                identity: resolvedIdentity,
                nestedTabContext: tabResolution.nestedTabContext,
                workspaceContext: workspaceContext,
                responseType: responseType?.rawValue,
                oraclePreset: oraclePreset
            )
        } catch OracleExecutionResolutionError.missingConfiguredOracleModel {
            throw MCPError.invalidParams(ContextBuilderExecutionService.missingConfiguredOracleModelMessage)
        } catch let error as OracleExecutionResolutionError {
            throw MCPError.invalidParams(error.localizedDescription)
        }

        try await workspaceContext?.validateStartupAvailability(workspaceManager: targetWindow.workspaceManager)
        try Task.checkCancellation()

        // swiftformat:disable conditionalAssignment
        let capturedOracleExportDestination: OracleExportDestination?
        if exportResponse {
            // Export into the exact root scope selected by Context Builder's final tab resolution.
            // Ambient request metadata may still describe a different active tab.
            capturedOracleExportDestination = try dependencies.execution.makeOracleExportDestination(
                workspace,
                targetWindow.windowID,
                finalTabID,
                lookupContext
            )
        } else {
            capturedOracleExportDestination = nil
        }
        // swiftformat:enable conditionalAssignment

        let tabIDForCleanup = finalTabID
        let mcpControlToken = try await MainActor.run {
            try contextBuilderVM.beginMCPControlledRun(
                forTabID: finalTabID,
                workspaceID: resolvedIdentity.workspaceID,
                responseType: responseType?.rawValue,
                planModelName: nil
            )
        }

        return try await AsyncScope.withCleanup({}, cleanup: {
            await MainActor.run {
                contextBuilderVM.clearMCPControlledRun(
                    forTabID: tabIDForCleanup,
                    controlToken: mcpControlToken
                )
            }
        }) {
            let contextBuilderTokenBudget = runAuthority.configuration.effectiveTokenBudget
            let planModelName = runAuthority.configuration.generatedResponseAuthority.planningModelName

            let sendStageProgress = dependencies.execution.sendStageProgress
            let progressTimeline = ContextBuilderMCPProgressTimeline { event in
                await sendStageProgress(
                    connectionID,
                    MCPWindowToolName.contextBuilder,
                    event.stage,
                    event.message
                )
            }
            let progressReporter: ContextBuilderMCPProgressReporter = { phase in
                await progressTimeline.transition(to: phase)
            }
            let activityReporter: ContextBuilderMCPActivityReporter = { phase, message in
                await progressTimeline.reportActivity(phase: phase, message: message)
            }

            func runContextBuilderAndPlan() async throws -> ContextBuilderToolResult {
                await dependencies.execution.sendStageProgress(
                    connectionID,
                    MCPWindowToolName.contextBuilder,
                    "starting",
                    "Starting context builder..."
                )

                await dependencies.execution.sendStageProgress(
                    connectionID,
                    MCPWindowToolName.contextBuilder,
                    "discovering",
                    "Running Context Builder agent..."
                )
                let snapshot = try await withTimelinePhaseCompletion(progressTimeline) {
                    try await withHeartbeat(
                        invocationContext: invocationContext,
                        execution: dependencies.execution,
                        tool: MCPWindowToolName.contextBuilder,
                        stage: "discovering",
                        message: "Still building context...",
                        timeline: progressTimeline
                    ) {
                        try await contextBuilderVM.runContextBuilderForMCP(
                            authority: runAuthority,
                            instructionsOverride: instructions.isEmpty ? nil : instructions,
                            workspaceContext: workspaceContext,
                            mcpControlToken: mcpControlToken,
                            discoveryDeadline: invocationContext.budget?.discoveryDeadline,
                            progressReporter: progressReporter,
                            activityReporter: activityReporter
                        )
                    }
                }

                await dependencies.execution.sendStageProgress(
                    connectionID,
                    MCPWindowToolName.contextBuilder,
                    "discovered",
                    "Context Builder run complete, building selection..."
                )

                await progressTimeline.transition(to: .selectionReplyRendering)
                let renderedSelection = ContextBuilderTimelinePhaseValue<(
                    resultTab: ComposeTabState,
                    effectivePrompt: String,
                    status: String,
                    selection: StoredSelection,
                    fileCount: Int,
                    reply: ToolResultDTOs.SelectionReply,
                    formatted: String
                )>()
                try await withTimelinePhaseCompletion(progressTimeline) {
                    try await withHeartbeat(
                        invocationContext: invocationContext,
                        execution: dependencies.execution,
                        tool: MCPWindowToolName.contextBuilder,
                        stage: "processing",
                        message: "Still rendering Context Builder selection...",
                        timeline: progressTimeline
                    ) {
                        let committedResultTab: ComposeTabState?
                        if let committedTab = snapshot.committedTab {
                            guard committedTab.nestedRunID == snapshot.runID,
                                  committedTab.identity == resolvedIdentity,
                                  committedTab.tab.id == finalTabID
                            else {
                                throw MCPError.internalError(
                                    "Context Builder committed tab identity does not match the completed run"
                                )
                            }
                            if snapshot.terminalDisposition == .completed {
                                let canonicalState = await MainActor.run { () -> (ComposeTabState?, UInt64) in
                                    let manager = targetWindow.workspaceManager
                                    return (
                                        manager.composeTab(for: committedTab.identity),
                                        manager.selectionRevisionForMCP(
                                            workspaceID: committedTab.identity.workspaceID,
                                            tabID: committedTab.identity.tabID
                                        )
                                    )
                                }
                                let committedSnapshotIsCurrent: Bool = if responseType == .review {
                                    canonicalState.1 == committedTab.selectionRevision
                                        && canonicalState.0?.selection == committedTab.tab.selection
                                } else {
                                    canonicalState.1 >= committedTab.selectionRevision
                                        && (
                                            canonicalState.1 != committedTab.selectionRevision
                                                || canonicalState.0?.selection == committedTab.tab.selection
                                        )
                                }
                                guard committedSnapshotIsCurrent else {
                                    throw MCPError.internalError(
                                        "Context Builder committed tab snapshot is no longer valid"
                                    )
                                }
                            }
                            committedResultTab = committedTab.tab
                        } else {
                            committedResultTab = nil
                        }

                        let resultTab: ComposeTabState
                        switch snapshot.terminalDisposition {
                        case .completed:
                            guard let committedResultTab else {
                                throw MCPError.internalError(
                                    "Context Builder completed without an exact committed tab snapshot"
                                )
                            }
                            resultTab = committedResultTab
                        case .cancelled, .failed:
                            // Cancellation or failure after a successful commit must report the exact
                            // committed prompt and selection. Pre-commit outcomes retain the immutable
                            // initial tab instead of consulting mutable active-tab state.
                            resultTab = committedResultTab ?? initialResultTab
                        }

                        let overrides = resultTab.contextOverrides
                        let effectivePrompt = overrides.useOverridePrompt
                            ? overrides.overridePromptText
                            : resultTab.promptText
                        let status = switch snapshot.terminalDisposition {
                        case .completed: snapshot.discoveryBudgetReached ? "completed_partial_budget" : "completed"
                        case .cancelled: "cancelled"
                        case let .failed(message): "failed: \(message)"
                        }

                        try await workspaceContext?.validateStartupAvailability(workspaceManager: targetWindow.workspaceManager)
                        try Task.checkCancellation()
                        let selection = resultTab.selection
                        let reply = try await dependencies.execution.buildTabSelectionReply(
                            resultTab,
                            resolvedIdentity.workspaceID,
                            false,
                            .relative,
                            .auto,
                            lookupContext,
                            tabResolution.reviewGitContext
                        )
                        renderedSelection.store((
                            resultTab: resultTab,
                            effectivePrompt: effectivePrompt,
                            status: status,
                            selection: selection,
                            fileCount: selection.selectedPaths.count,
                            reply: reply,
                            formatted: ToolOutputFormatter.formatSelectionReplyToString(reply)
                        ))
                    }
                }
                guard let renderedSelection = renderedSelection.load() else {
                    throw MCPError.internalError(
                        "Context Builder selection reply rendering completed without a result"
                    )
                }
                let resultTab = renderedSelection.resultTab
                let effectivePrompt = renderedSelection.effectivePrompt
                let status = renderedSelection.status
                let sel = renderedSelection.selection
                let fileCount = renderedSelection.fileCount
                let selectionReply = renderedSelection.reply
                let formattedSelection = renderedSelection.formatted

                var planReply: ChatSendReply? = nil
                var reviewReply: ChatSendReply? = nil
                var followUpHint: String? = nil
                var oracleExportFile: OracleExportFile? = nil

                let responseDisposition = ContextBuilderExecutionService.responseDisposition(
                    responseType: responseType,
                    terminalDisposition: snapshot.terminalDisposition,
                    usedAgentOutputAsPrompt: snapshot.usedAgentOutputAsPrompt,
                    effectivePrompt: effectivePrompt,
                    callerInstructions: instructions
                )
                var resultPrompt = effectivePrompt

                if snapshot.discoveryBudgetReached {
                    followUpHint = ContextBuilderExecutionService.budgetHandoffFollowUpHint(
                        modeLabel: responseType?.generationLabel,
                        modeName: responseType?.headlessMode?.mcpModeName,
                        discoveryBudgetReached: true
                    )
                }
                switch snapshot.discoveryBudgetReached ? .contextOnly : responseDisposition {
                case .contextOnly:
                    break
                case let .failed(message):
                    throw MCPError.internalError(message)
                case let .generate(mode, prompt):
                    resultPrompt = prompt
                    try Task.checkCancellation()
                    let finalReviewAuthorization: ContextBuilderFinalReviewAuthorization?
                    if mode == .review, let workspaceContext {
                        guard case .completed = snapshot.terminalDisposition,
                              let committedTab = snapshot.committedTab
                        else {
                            throw MCPError.internalError(
                                "Context Builder review requires an exact completed selection snapshot"
                            )
                        }

                        await progressTimeline.transition(to: .reviewSelectionAuthorization)
                        let retainedAuthorization =
                            ContextBuilderTimelinePhaseValue<ContextBuilderFinalReviewAuthorization>()
                        try await withTimelinePhaseCompletion(progressTimeline) {
                            try await withHeartbeat(
                                invocationContext: invocationContext,
                                execution: dependencies.execution,
                                tool: MCPWindowToolName.contextBuilder,
                                stage: "generating",
                                message: "Still authorizing Context Builder review selection...",
                                timeline: progressTimeline
                            ) {
                                await dependencies.execution.beforeContextBuilderFinalReviewAuthorization()
                                let preAuthorizationCanonical = await MainActor.run {
                                    () -> (ComposeTabState?, UInt64) in
                                    let manager = targetWindow.workspaceManager
                                    return (
                                        manager.composeTab(for: committedTab.identity),
                                        manager.selectionRevisionForMCP(
                                            workspaceID: committedTab.identity.workspaceID,
                                            tabID: committedTab.identity.tabID
                                        )
                                    )
                                }
                                guard preAuthorizationCanonical.1 == committedTab.selectionRevision,
                                      preAuthorizationCanonical.0?.selection == sel
                                else {
                                    throw MCPError.invalidParams(
                                        "Context Builder review selection changed before final repository authorization."
                                    )
                                }

                                let authorization = try await workspaceContext.authorizeFinalReviewSelection(
                                    sel,
                                    workspaceID: committedTab.identity.workspaceID,
                                    tabID: committedTab.identity.tabID,
                                    selectionRevision: committedTab.selectionRevision,
                                    store: (dependencies.context.requirePromptVM()).workspaceFileContextStore
                                )
                                await dependencies.execution.didFinalizeContextBuilderReview(authorization)

                                let finalCanonical = await MainActor.run {
                                    () -> (ComposeTabState?, UInt64) in
                                    let manager = targetWindow.workspaceManager
                                    return (
                                        manager.composeTab(for: committedTab.identity),
                                        manager.selectionRevisionForMCP(
                                            workspaceID: committedTab.identity.workspaceID,
                                            tabID: committedTab.identity.tabID
                                        )
                                    )
                                }
                                guard finalCanonical.1 == committedTab.selectionRevision,
                                      finalCanonical.0?.selection == sel
                                else {
                                    throw MCPError.invalidParams(
                                        "Context Builder review selection changed after final repository authorization."
                                    )
                                }
                                retainedAuthorization.store(authorization)
                            }
                        }
                        guard let authorization = retainedAuthorization.load() else {
                            throw MCPError.internalError(
                                "Context Builder review authorization completed without retained authority"
                            )
                        }
                        finalReviewAuthorization = authorization
                    } else {
                        finalReviewAuthorization = nil
                    }

                    if mode == .review, workspaceContext != nil, finalReviewAuthorization == nil {
                        throw MCPError.internalError(
                            "Context Builder review final authorization was not retained"
                        )
                    }

                    guard case let .generate(capturedMode, execution) =
                        runAuthority.configuration.generatedResponseAuthority,
                        capturedMode == mode
                    else {
                        throw MCPError.internalError(
                            "Context Builder generated-response authority does not match the requested mode"
                        )
                    }

                    let modeLabel = responseType?.generationLabel ?? "question"
                    if let remainingSafe = invocationContext.budget?.remainingSafeSeconds(),
                       remainingSafe < TimeInterval(MCPTimeoutPolicy.contextBuilderMinimumOracleGenerationBudgetSeconds)
                    {
                        followUpHint = ContextBuilderExecutionService.budgetHandoffFollowUpHint(
                            modeLabel: modeLabel,
                            modeName: mode.mcpModeName,
                            discoveryBudgetReached: false
                        )
                    } else {
                        await dependencies.execution.sendStageProgress(
                            connectionID,
                            MCPWindowToolName.contextBuilder,
                            "generating",
                            "Generating \(modeLabel)..."
                        )

                        let reply = try await withTimelinePhaseCompletion(progressTimeline) {
                            try await withHeartbeat(
                                invocationContext: invocationContext,
                                execution: dependencies.execution,
                                tool: MCPWindowToolName.contextBuilder,
                                stage: "generating",
                                message: "Still generating \(modeLabel)...",
                                timeline: progressTimeline
                            ) {
                                try await dependencies.execution.runMCPPlanOrQuestion(
                                    contextBuilderVM,
                                    resolvedIdentity,
                                    tabResolution.agentModeSessionID,
                                    tabResolution.agentModeRunID,
                                    mode,
                                    execution,
                                    prompt,
                                    sel,
                                    lookupContext,
                                    tabResolution.reviewGitContext,
                                    finalReviewAuthorization,
                                    progressReporter,
                                    activityReporter
                                )
                            }
                        }

                        if mode == .review {
                            reviewReply = reply
                        } else {
                            planReply = reply
                        }
                        followUpHint = ContextBuilderExecutionService.generatedResponseFollowUpHint(
                            modeLabel: modeLabel,
                            chatID: reply.shortId,
                            oracleCount: reply.oracleGroup?.result.oracleCount
                        )
                    }
                }

                await dependencies.execution.sendStageProgress(
                    connectionID,
                    MCPWindowToolName.contextBuilder,
                    "complete",
                    "Context builder complete"
                )

                let normalizedTokens = selectionReply.totalTokens ?? 0
                let userTokens = selectionReply.userCopyTokens
                let userTotalTokens: Int?
                let tokenNote: String?
                if let ut = userTokens, ut != normalizedTokens {
                    userTotalTokens = ut
                    let codemapDelta = normalizedTokens - ut
                    tokenNote = "Difference: \(codemapDelta) codemap tokens (API signatures). Your preset excludes these, so exports use \(ut) file tokens, not \(normalizedTokens)."
                } else {
                    userTotalTokens = nil
                    tokenNote = nil
                }

                func makeResult(oracleExportPath: String?, oracleExportInstruction: String? = nil) -> ContextBuilderToolResult {
                    ContextBuilderToolResult(
                        tabID: resultTab.id.uuidString,
                        status: status,
                        prompt: resultPrompt,
                        fileCount: fileCount,
                        totalTokens: normalizedTokens,
                        userTotalTokens: userTotalTokens,
                        tokenNote: tokenNote,
                        tokenBudget: contextBuilderTokenBudget,
                        promptMode: "rewrite",
                        agent: snapshot.agentKind?.rawValue ?? runAuthority.agentKind.rawValue,
                        model: snapshot.modelRaw ?? runAuthority.modelRaw,
                        planningModel: planModelName,
                        selection: formattedSelection,
                        responseType: responseType?.rawValue,
                        plan: planReply,
                        review: reviewReply,
                        followUpHint: followUpHint,
                        oracleExportPath: oracleExportPath,
                        oracleExportInstruction: oracleExportInstruction
                    )
                }

                if exportResponse,
                   planReply != nil || reviewReply != nil
                {
                    let resultForExport = makeResult(oracleExportPath: nil)
                    let markdown = await Self.formatExportMarkdown(resultForExport)
                    try Task.checkCancellation()
                    let exportMode = responseType?.rawValue ?? planReply?.mode ?? reviewReply?.mode ?? "response"
                    let chatID = planReply?.shortId ?? reviewReply?.shortId
                    guard let capturedOracleExportDestination else {
                        throw MCPError.internalError("Missing captured Oracle export destination for context_builder export.")
                    }
                    let exportPath = try await dependencies.execution.resolveDefaultOracleExportPath(
                        exportMode,
                        chatID,
                        capturedOracleExportDestination
                    )
                    try Task.checkCancellation()
                    let resolvedPath = try await dependencies.execution.writeGeneratedOracleExportFile(
                        exportPath,
                        markdown,
                        capturedOracleExportDestination
                    )
                    let exportedLaneCount = [planReply, reviewReply]
                        .compactMap { $0?.oracleGroup?.result.oracleResults.count }
                        .max()
                    oracleExportFile = OracleExportFile(
                        path: resolvedPath,
                        instruction: AgentOracleExport.instruction(path: resolvedPath, oracleLaneCount: exportedLaneCount)
                    )
                }

                return makeResult(
                    oracleExportPath: oracleExportFile?.path,
                    oracleExportInstruction: oracleExportFile?.instruction
                )
            }
            return try await runContextBuilderAndPlan()
        }
    }

    @concurrent
    private static func formatExportMarkdown(_ result: ContextBuilderToolResult) async -> String {
        ToolOutputFormatter.formatDiscoverContext(value: result.toMCPValue())
            .compactMap { block -> String? in
                switch block {
                case let .text(text: text, annotations: _, _meta: _):
                    text
                default:
                    nil
                }
            }
            .joined(separator: "\n")
    }

    private static func withHeartbeat<T: Sendable>(
        invocationContext: ToolInvocationContext,
        execution: MCPAppPhysicalCapabilityAdapters.Execution,
        tool: String,
        stage: String,
        message: String,
        timeline: ContextBuilderMCPProgressTimeline? = nil,
        interval: Duration = .seconds(30),
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let connectionID = invocationContext.connectionID else {
            return try await operation()
        }
        let shouldSendProgress = await execution.supportsProgressNotifications(connectionID)
        guard shouldSendProgress else {
            return try await operation()
        }

        return try await MCPToolHeartbeat.run(interval: interval, drainGrace: .seconds(2)) {
            if let remainingSafe = invocationContext.budget?.remainingSafeSeconds(), remainingSafe <= 5 {
                return
            }
            let heartbeat: (stage: String, message: String) = if let timeline {
                await timeline.heartbeat(
                    fallbackStage: stage,
                    fallbackMessage: message
                )
            } else {
                (stage, message)
            }
            await execution.sendHeartbeatProgress(
                connectionID,
                tool,
                heartbeat.stage,
                heartbeat.message
            )
        } operation: {
            try await operation()
        }
    }

    private static func withTimelinePhaseCompletion<T: Sendable>(
        _ timeline: ContextBuilderMCPProgressTimeline,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        do {
            let result = try await operation()
            await timeline.finishCurrentPhase()
            await timeline.flush()
            return result
        } catch {
            await timeline.finishCurrentPhase()
            await timeline.flush()
            throw error
        }
    }

    static func validateInactiveWorkspaceProjection(
        workspace: WorkspaceModel,
        scopedRoots: [WorkspaceRootRef],
        lookupContext: WorkspaceLookupContext
    ) throws {
        let scopedPaths = Set(scopedRoots.compactMap {
            StandardizedPath.canonicalWorkspaceRootPath($0.fullPath)
        })
        let canonicalRepoPaths = StandardizedPath.canonicalWorkspaceRootPaths(
            workspace.isSystemWorkspace ? [] : workspace.repoPaths
        )
        let translatedPaths = canonicalRepoPaths.map { lookupContext.translateInputPath($0) }
        let canonicalTargetPaths = translatedPaths.compactMap {
            StandardizedPath.canonicalWorkspaceRootPath($0)
        }
        let targetPaths = Set(canonicalTargetPaths)
        guard !canonicalRepoPaths.isEmpty,
              canonicalTargetPaths.count == translatedPaths.count,
              targetPaths.isSubset(of: scopedPaths)
        else {
            throw MCPError.invalidParams(
                "The resolved Context Builder workspace projection is unavailable. Reload the target workspace before retrying."
            )
        }
    }
}
