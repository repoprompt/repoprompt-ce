import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

extension AgentSessionRuntimeHost {
    func executeHostOracle(name: String, args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let ticket: OracleHistoryAdmission.Ticket? = if name == MCPWindowToolName.askOracle, try OracleBackgroundContract.operation(args, read: false) == "send",
                                                        let workspaceID = workspaceActivation?.key.owner.workspaceID
        {
            try OracleHistoryAdmission.shared.capture(workspaceID: workspaceID)
        } else { nil }
        let origin = try await captureHostFileInvocation(invocation)
        guard let settings = workspaceActivation?.providerSettings,
              let runID = origin.connection.runID,
              await ServerNetworkManager.shared.runPurpose(for: origin.connection.connectionID) == .agentModeRun
        else { throw MCPFileToolAuthorityFailure.unavailable }
        if let explicit = args["_tabID"], explicit.stringValue.flatMap(UUID.init(uuidString:)) != origin.tab.id {
            throw MCPError.invalidParams("Oracle requires the tab bound to the originating Agent connection")
        }
        let workspace = try WorkspaceModel.sessionWorkspace(from: origin.lease.snapshot.document)
        let session = origin.command.writer.session
        let history = OracleConversationHistory(
            workspace: workspace,
            data: ChatDataService(workspaceStorageDirectory: route.workspaceStorageDirectory),
            tabID: origin.tab.id,
            sessionID: origin.command.identity.sessionID,
            runID: runID
        )
        let control = history.backgroundControl(store: AppDomainRuntimeComposition.shared.oracleConversationStore)
        let caller: OracleBackgroundCaller? = session.persistentSessionBindingIdentity.map { binding in
            .init(
                session: session,
                owner: .init(workspaceID: workspace.id, binding: binding),
                runID: runID,
                bindingTransitionGeneration: session.bindingTransitionGeneration,
                stopFence: .init(session: session), settled: { [weak scope] in
                    scope?.noteSettlementChanged()
                    WindowStatesManager.shared.sessionLinkHost.schedulePreparedOversightCleanup()
                }
            ) { [weak self] in
                !WindowStatesManager.shared.isTerminating
                    && !session.bindingTransitionInProgress && !session.worktreeBindingTransitionInProgress
                    && !session.isChangingExecutionLocation
                    && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: binding.sessionID)
                    && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: binding.sessionID)
                    && session.persistentSessionBindingIdentity == binding
                    && self?.hostFileCommand(origin.connection)?.identity == origin.command.identity
                    && origin.lease.rootsAreCurrent
            }
        }
        try await origin.requireCurrent()
        if name == MCPWindowToolName.oracleChatLog {
            let result: Value
            if try OracleBackgroundContract.operation(args, read: true) == "collect" {
                result = try await control.executeBackgroundOracleControl(args: args, caller: caller, cancel: false)
            } else {
                var logArgs = args
                logArgs.removeValue(forKey: "op")
                try MCPOracleToolService.validateChatLog(logArgs)
                result = try await .object(history.readLog(
                    args: logArgs,
                    store: AppDomainRuntimeComposition.shared.oracleConversationStore,
                    revalidate: { try await origin.requireCurrent() }
                ))
            }
            try await origin.requireCurrent()
            return result
        }

        let chatSelection: [UUID]? = if let chatID = origin.tab.activeChatSessionID, try OracleBackgroundContract.operation(args, read: false) == "send" {
            try await history.data.activeOraclePromptSelection(chatID: chatID, tabID: origin.tab.id, workspace: workspace)
        } else {
            nil
        }
        let resolver = OracleExecutionResolver(
            resolveModel: AIModel.fromModelName,
            isModelAvailable: settings.oracleModelIsAvailable,
            capturePromptConfiguration: { preset, mode in
                try OraclePromptPackaging.configuration(preset: preset, mode: mode, workspace: workspace, chatSelection: chatSelection)
            }
        )
        let runtime = OracleHeadlessRuntime(aiQueriesService: settings.aiQueriesService)
        func execution(_ validate: @escaping @MainActor @Sendable () async throws -> Void) -> OracleConversationExecution {
            .init(store: AppDomainRuntimeComposition.shared.oracleConversationStore, groupRuntime: AppDomainRuntimeComposition.shared.oracleGroupRuntime, history: history, resolver: resolver, runtime: runtime, files: origin.lease.resources.files, requireCurrent: validate)
        }
        let foreground = execution(origin.requireCurrent)
        let retained = execution { _ = try await origin.requireRetainedWorkspace() }
        let tool = MCPAgentOracleTool(
            capture: { [self] request in
                try await settings.awaitInitialCLIAvailability()
                try await origin.requireCurrent()
                var context = try await captureHostOracleContext(origin: origin, workspace: workspace, runID: runID, mode: request.mode, requests: request.attachments, invocation: request.invocation)
                context.historyTicket = ticket
                let destination = try request.exportResponse ? GeneratedOracleExportFileWriter.makeOracleExportDestination(
                    workspaceID: workspace.id, repoPaths: origin.lease.snapshot.document.metadata.canonicalLoadableRepoPaths, windowID: routeID, tabID: origin.tab.id, lookupContext: origin.lookup
                ) : nil
                return (context, destination)
            },
            sendChat: { try await foreground.send($0, context: $1) },
            unsupportedBackground: { OracleBackgroundControl.backgroundEnvelope(.unsupported, reason: $0) },
            backgroundCaller: { _, _, _ in caller }, admitsStart: { $0.admitsStart() },
            backgroundControl: { args, _, cancel in
                try await control.executeBackgroundOracleControl(args: args, caller: caller, cancel: cancel)
            },
            startBackground: { args, context, caller, id, publicationHandoff in
                try await control.start(args: args, caller: caller, invocationID: id, publicationHandoff: publicationHandoff, prepare: {
                    try await foreground.prepareBackground(args, context: context, worker: retained)
                })
            },
            busyContinuation: control.backgroundBusyContinuation,
            busyAfterClaim: control.backgroundBusyAfterClaim,
            sendStageProgress: { connection, tool, stage, message in
                guard let connection else { return }
                await ServerNetworkManager.shared.sendProgress(for: connection, tool: tool, kind: .stage, stage: stage, message: message)
            },
            withHeartbeat: { connection, tool, stage, message, operation in
                try await MCPToolHeartbeat.runProgress(connectionID: connection, tool: tool, stage: stage, message: message, invocation: invocation, operation: operation)
            },
            export: { request in
                try await origin.requireCurrent()
                return try await GeneratedOracleExportFileWriter(store: origin.lease.resources.files, requireCreateAuthority: origin.requireCurrent).exportOracleResponse(request)
            }
        )
        let result = try await tool.executeAskOracle(args: args, invocationContext: invocation)
        try await origin.requireCurrent()
        return result
    }

    private func captureHostOracleContext(
        origin: HostFileInvocation,
        workspace: WorkspaceModel,
        runID: UUID,
        mode: String,
        requests: [OracleAttachmentRequest],
        invocation: ToolInvocationContext
    ) async throws -> OracleSendTabContext {
        let tab = origin.tab
        let sessionID = origin.command.identity.sessionID
        let session = origin.command.writer.session
        let source: OracleSendPackagingContext
        if mode == "review", let delegated = try scope.mcp.mcpDelegatedAgentRunOracleReviewContext(
            tabID: tab.id, workspaceID: workspace.id, sessionID: sessionID, runID: runID
        ) {
            source = try .init(delegated: delegated)
        } else {
            let snapshot = try await origin.freezeOracleReviewSource(workspace: workspace, storageDirectory: route.workspaceStorageDirectory)
            source = .init(
                sourceTabID: snapshot.sourceTabID,
                sourceWorkspaceID: snapshot.workspaceID,
                sourceSelectionRevision: snapshot.sourceSelectionRevision,
                sourceAgentSessionID: snapshot.sourceAgentSessionID,
                sourceAgentRunID: snapshot.sourceAgentRunID,
                promptText: snapshot.promptText,
                selection: snapshot.selection,
                lookupContext: snapshot.lookupContext,
                reviewGitContext: snapshot.reviewGitContext,
                provenance: .direct
            )
        }
        var paths: [String] = []
        if !requests.isEmpty, let configuration = scope.attachments.configuration, let location = configuration.location(session),
           await configuration.locationIsCurrent(location, session)
        {
            paths = AgentModeViewModel.oracleAuthorizedAttachmentPaths(session: session, agentSessionID: sessionID, location: location)
        }
        let attachments = try await MCPOracleToolService.loadOracleImages(requests, store: origin.lease.resources.files, lookupContext: origin.lookup, sessionAttachmentPaths: paths)
        try await origin.requireCurrent()
        var context = OracleSendTabContext(
            tabID: tab.id,
            workspaceID: workspace.id,
            origin: .askOracle,
            agentModeSessionID: sessionID,
            agentModeRunID: runID,
            activationPolicy: .background,
            packaging: source,
            attachments: attachments
        )
        context.toolSettlement = scope.execution?.oracleToolSettlementCallbacks(session: session, invocationID: invocation.invocationID, toolName: MCPWindowToolName.askOracle, isOwnerCurrent: {
            origin.command.isCurrent
        })
        context.worktreeScopeIsCurrent = origin.worktreeScopeIsCurrent
        return context
    }
}

extension AgentSessionRuntimeHost.HostFileInvocation {
    func freezeOracleReviewSource(workspace: WorkspaceModel, storageDirectory: URL) async throws -> AgentRunOracleReviewSource.Captured {
        let directory = WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: storageDirectory)
        let sessionID = command.identity.sessionID
        let bindings = connection.lookupSource.worktreeBindings
        let gitContext = await FrozenPromptGitReviewContext.make(
            workspaceID: workspace.id,
            workspaceDirectoryPath: directory.path,
            workspaceRootPaths: workspace.repoPaths,
            tabID: tab.id,
            sessionID: sessionID,
            bindings: bindings,
            base: "HEAD",
            selectedRootPath: workspace.repoPaths.first,
            store: lease.resources.files
        )
        try await requireCurrent()
        return .init(
            sourceTabID: tab.id,
            workspaceID: workspace.id,
            sourceSelectionRevision: lease.snapshot.contexts.first(where: { $0.metadata.identity.contextID == tab.id })?.revisions.workingRevision ?? lease.snapshot.revisions.workingRevision,
            promptText: tab.promptText,
            selection: tab.selection,
            lookupContext: lookup,
            reviewGitContext: gitContext,
            sourceAgentSessionID: sessionID,
            sourceAgentRunID: connection.runID,
            sourceWorktreeBindings: bindings
        )
    }
}
