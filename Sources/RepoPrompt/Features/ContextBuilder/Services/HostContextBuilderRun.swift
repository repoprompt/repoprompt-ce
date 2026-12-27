import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptWorkspaceContext

/// The discovery child stages its prompt and selection here. Its parent connection and writer
/// remain the authority for the final commit, Oracle turn, and export after child teardown.
@MainActor
class HostContextBuilderRun {
    let id = UUID()
    private(set) var policyID: UUID?
    let route: MCPHostRouteResources
    let copyContext: CapturedSelectionContext
    let files: WorkspaceFileContextStore
    let lookup: WorkspaceLookupContext
    let parentConnectionID: UUID
    let originIsCurrent: @MainActor () -> Bool
    let requireCurrent: @MainActor @Sendable () async throws -> Void
    var workspaceContext: ContextBuilderWorkspaceContext
    let authority: ContextBuilderResolvedRunAuthority
    let gitArtifactAdvertisements = MCPGitArtifactAdvertisementRegistry()
    var tab: ComposeTabState
    private(set) var closedDiscovery = false
    private(set) var admittedConnectionID: UUID?
    private(set) var detachedConnectionID: UUID?
    private(set) var routeSession: MCPRunRouteSession?
    let teardown = ContextBuilderTeardownPublicationCoordinator()
    private(set) var usedOutput = false

    init(
        copyContext: CapturedSelectionContext, route: MCPHostRouteResources, tab: ComposeTabState, files: WorkspaceFileContextStore,
        lookup: WorkspaceLookupContext, parentConnectionID: UUID,
        originIsCurrent: @escaping @MainActor () -> Bool,
        requireCurrent: @escaping @MainActor @Sendable () async throws -> Void,
        workspaceContext: ContextBuilderWorkspaceContext, authority: ContextBuilderResolvedRunAuthority
    ) {
        self.copyContext = copyContext
        self.route = route
        self.tab = tab
        self.files = files
        self.lookup = lookup
        self.parentConnectionID = parentConnectionID
        self.originIsCurrent = originIsCurrent
        self.requireCurrent = requireCurrent
        self.workspaceContext = workspaceContext
        self.authority = authority
    }

    var current: Bool {
        !Task.isCancelled && route.contextBuilderRuns[id] === self && originIsCurrent()
    }

    func accepts(_ connectionID: UUID) -> Bool {
        route.discoveryRun(.init(connectionID: connectionID, clientName: nil, windowID: route.identity.routeID)) === self
    }

    var toolSupport: MCPRouteToolSupport {
        guard current, !closedDiscovery, detachedConnectionID == nil else { return .none }
        var names = MCPIndependentHostCapabilities.fileTools.union([
            MCPWindowToolName.manageSelection, MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext, MCPWindowToolName.git
        ])
        if authority.configuration.runBehavior.allowClarifyingQuestions { names.insert(MCPWindowToolName.askUser) }
        return .restricted(supportedToolNames: names.subtracting(DiscoverMCPToolPolicy.restrictedTools), projections: [
            MCPWindowToolName.prompt: .init(operations: ["get", "set", "append", "clear"], allowedParameters: ["op", "text"]),
            MCPWindowToolName.workspaceContext: .init(operations: ["snapshot"], allowedParameters: ["op", "include", "path_display"])
        ])
    }

    func didCommit(connectionID: UUID, receipt: MCPRunRoutingCleanupReceipt) {
        guard current, !closedDiscovery, receipt.routeOwner === route, receipt.policyID == policyID,
              !receipt.isConsumed, route.runRouteBindings.connectionID(forRunID: id) == connectionID else { return }
        admittedConnectionID = connectionID
        detachedConnectionID = nil
        routeSession?.recordAdmitted(connectionID: connectionID)
    }

    func detach(connectionID: UUID, close: MCPConnectionCloseContext, delivery: MCPResponseDeliverySnapshot?) -> Bool {
        guard accepts(connectionID) else {
            teardown.publish(.resolvedWithoutPeerEOFDetachment(reason: close.reason), runID: id, connectionID: connectionID)
            return false
        }
        detachedConnectionID = connectionID
        routeSession?.recordDetached(connectionID: connectionID)
        let outcome: ContextBuilderTeardownPublicationOutcome = if close.initiator == .peer, close.reason == MCPTransportTerminalCause.peerEOF.rawValue { .peerEOFDetached }
        else if delivery?.acceptedRequestsFullyResponded == true { .detachedAfterResponseDeliveryDrained(reason: close.reason) }
        else { .detachedWithoutOrderlyPeerEOF(reason: close.reason) }
        teardown.publish(outcome, runID: id, connectionID: connectionID)
        return true
    }

    func commit(output: String?, persist: @MainActor () async throws -> Void) async throws {
        closedDiscovery = true
        if tab.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tab.promptText = output
            tab.contextOverrides.useOverridePrompt = false
            tab.contextOverrides.overridePromptText = ""
            usedOutput = true
        }
        try await persist()
    }
}

extension HostContextBuilderRun {
    func perform(
        _ request: MCPContextBuilderRequest,
        destination: OracleExportDestination?, contextSource: @escaping MCPHostRouteResources.ProviderContextSource,
        callBudget: MCPToolCallBudget? = nil,
        makeProvider: @MainActor (MCPRunRoutingCleanupReceipt, @escaping @MainActor @Sendable () async throws -> MCPRunRoutingCleanupReceipt) -> HeadlessAgentProvider,
        commitCarrier: @MainActor () async throws -> Void,
        validateCommit: @escaping @MainActor @Sendable (Bool) async throws -> Void,
        generate: @MainActor (ResolvedOracleExecution, HeadlessMode, String) async throws -> ChatSendReply
    ) async throws -> Value {
        let behavior = authority.configuration.runBehavior
        let budget = max(0, behavior.tokenBudget - 1500)
        let discoveryInstructions = request.instructions.isEmpty ? tab.contextBuilder.instructions : request.instructions
        let tree = await AgentProviderContextBuilder.initialFileTree(selection: tab.selection, store: files, lookupContext: lookup)
        let metaPromptText = ContextBuilderPromptStorage.shared.promptText(
            for: Set(tab.contextBuilder.selectedContextBuilderPromptIDs)
        )
        let userMessage = await Self.assembleUserMessageOffMain(
            fileTree: tree,
            userPrompt: tab.promptText,
            discoverInstructions: discoveryInstructions,
            adjustedBudget: budget,
            metaPromptText: metaPromptText
        )
        try Task.checkCancellation()
        let message = AgentMessage(
            systemPrompt: SystemPromptService.discoverPrompt(
                tokenBudget: budget,
                agentKind: authority.agentKind,
                enhancementMode: behavior.enhancementMode,
                allowClarifyingQuestions: behavior.allowClarifyingQuestions,
                responseType: request.responseType?.rawValue,
                instructions: discoveryInstructions,
                questionTimeoutSeconds: behavior.questionTimeoutSeconds,
                restrictsReviewGitToExplicitReadOnly: workspaceContext.reviewTargetResolution.restrictsGitToExplicitReadOnly,
                reviewRootNames: workspaceContext.reviewGitContext.displayContext.roots.map(\.logicalRootName)
            ),
            userMessage: userMessage
        )
        try await requireCurrent()
        if let deadline = callBudget?.discoveryDeadline, deadline <= .now {
            throw MCPError.invalidRequest("Context Builder has no client call budget left for discovery. Retry context_builder.")
        }
        await progress("discovering", "Starting Context Builder discovery")
        let lease = try await ContextBuilderExecutionService.startDiscovery(
            runID: id, agent: authority.agentKind, routeID: route.identity.routeID, tabID: tab.id,
            behavior: behavior, routingOwner: route, contextSource: contextSource, discoveryDeadline: callBudget?.discoveryDeadline
        )
        guard let receipt = await lease.originatingRoutingCleanupReceipts()?.last, receipt.routeOwner === route, receipt.runID == id else {
            await lease.failAndCleanup()
            throw MCPFileToolAuthorityFailure.superseded
        }
        policyID = receipt.policyID
        routeSession = MCPRunRouteSession(
            runID: id,
            policyID: receipt.policyID,
            runBindingTicket: receipt.runBindingTicket
        )
        defer { routeSession?.close() }
        let initialTab = tab
        let provider = makeProvider(receipt) { [self] in
            try await requireCurrent()
            guard !closedDiscovery, await lease.reinstallPolicyForReplacementProcess(),
                  let next = await lease.originatingRoutingCleanupReceipts()?.last, next.routeOwner === route, next.runID == id
            else {
                throw MCPFileToolAuthorityFailure.superseded
            }
            try await requireCurrent()
            policyID = next.policyID
            admittedConnectionID = nil
            detachedConnectionID = nil
            routeSession = MCPRunRouteSession(
                runID: id,
                policyID: next.policyID,
                runBindingTicket: next.runBindingTicket
            )
            return next
        }
        let disposal = ProviderDisposal(provider)
        var failure: String?
        var discoveryBudgetReached = false
        do {
            try await withTaskCancellationHandler {
                try await requireCurrent()
                let consumed = try await consume(
                    provider,
                    message: message,
                    lease: lease,
                    disposal: disposal,
                    callBudget: callBudget
                )
                discoveryBudgetReached = consumed.budgetReached
                try Task.checkCancellation()
                try await finalize(output: consumed.output, commitCarrier: commitCarrier)
            } onCancel: { Task { @MainActor in await disposal.join() } }
        } catch {
            await lease.failAndCleanup()
            await disposal.join()
            try Task.checkCancellation()
            try await requireCurrent()
            guard case let ProviderStreamFailure.failed(message) = error else { throw error }
            closedDiscovery = true
            tab = initialTab
            failure = message
        }
        await lease.finishOwnedProviderRouting()
        await disposal.join()
        let exact = request.responseType == .review
        func validateResult() async throws {
            if failure != nil { try await requireCurrent() }
            else { try await validateCommit(exact) }
        }
        try await validateResult()
        let rendered = try await render(selection: tab.selection, include: ["selection", "tokens"], display: .relative)
        let effectivePrompt = tab.contextOverrides.useOverridePrompt ? tab.contextOverrides.overridePromptText : tab.promptText
        let disposition = ContextBuilderExecutionService.responseDisposition(
            responseType: request.responseType,
            terminalDisposition: failure.map(ContextBuilderRunTerminalOutcome.failed) ?? .completed,
            usedAgentOutputAsPrompt: usedOutput,
            effectivePrompt: effectivePrompt,
            callerInstructions: request.instructions
        )
        var reply: ChatSendReply?
        var prompt = effectivePrompt
        var budgetHandoffHint: String?
        if discoveryBudgetReached {
            budgetHandoffHint = ContextBuilderExecutionService.budgetHandoffFollowUpHint(
                modeLabel: request.responseType?.generationLabel,
                modeName: request.responseType?.headlessMode?.mcpModeName,
                discoveryBudgetReached: true
            )
        } else {
            switch disposition {
            case .contextOnly: break
            case let .failed(message): throw MCPError.invalidParams(message)
            case let .generate(mode, resolvedPrompt):
                prompt = resolvedPrompt
                guard let execution = authority.configuration.generatedResponseAuthority.execution else {
                    throw MCPError.invalidParams(ContextBuilderExecutionService.missingConfiguredOracleModelMessage)
                }
                if let remainingSafe = callBudget?.remainingSafeSeconds(),
                   remainingSafe < TimeInterval(MCPTimeoutPolicy.contextBuilderMinimumOracleGenerationBudgetSeconds)
                {
                    budgetHandoffHint = ContextBuilderExecutionService.budgetHandoffFollowUpHint(
                        modeLabel: request.responseType?.generationLabel ?? "response",
                        modeName: mode.mcpModeName,
                        discoveryBudgetReached: false
                    )
                } else {
                    await progress("generating", "Generating " + (request.responseType?.generationLabel ?? "response"))
                    reply = try await generate(execution, mode, prompt)
                }
            }
        }
        try await validateResult()
        let selectionReply = rendered.selectionReply(status: "ok", invalid: [], autoEnabled: tab.selection.codemapAutoEnabled)
        let formatted = await Self.formatSelectionSummaryOffMain(selectionReply: selectionReply, tokenStatsNote: rendered.tokenStatsNote)
        func result(_ export: OracleExportFile?) -> ContextBuilderToolResult {
            ContextBuilderToolResult(
                tabID: tab.id.uuidString,
                status: failure.map { "failed: " + $0 } ?? (discoveryBudgetReached ? "completed_partial_budget" : "completed"),
                prompt: prompt,
                fileCount: tab.selection.selectedPaths.count,
                totalTokens: rendered.tokenAccounting?.status == "incomplete" ? nil : rendered.selection?.totalTokens,
                userTotalTokens: rendered.tokenAccounting?.status == "incomplete" ? nil : rendered.userTokenStats?.files,
                tokenNote: rendered.tokenStatsNote,
                tokenBudget: behavior.tokenBudget,
                promptMode: "rewrite",
                agent: authority.agentKind.rawValue,
                model: authority.modelRaw,
                planningModel: authority.configuration.generatedResponseAuthority.planningModelName,
                selection: formatted,
                responseType: request.responseType?.rawValue,
                plan: exact ? nil : reply,
                review: exact ? reply : nil,
                followUpHint: reply.map { ContextBuilderExecutionService.generatedResponseFollowUpHint(
                    modeLabel: request.responseType?.generationLabel ?? "response",
                    chatID: $0.shortId,
                    oracleCount: $0.oracleGroup?.result.oracleCount
                ) } ?? budgetHandoffHint,
                oracleExportPath: export?.path,
                oracleExportInstruction: export?.instruction
            )
        }
        var export: OracleExportFile?
        if let destination, let reply {
            let writer = GeneratedOracleExportFileWriter(store: files, requireCreateAuthority: { try await validateCommit(exact) })
            let path = try writer.resolvedDefaultOracleExportPath(mode: request.responseType?.rawValue ?? reply.mode, chatID: reply.shortId, destination: destination)
            let markdown = await Self.formatExportMarkdownOffMain(result(nil))
            try Task.checkCancellation()
            try await validateResult()
            let output = try await writer.write(path: path, content: markdown, destination: destination)
            export = .init(path: output, instruction: AgentOracleExport.instruction(path: output, oracleLaneCount: reply.oracleGroup?.result.oracleCount))
        }
        try await validateResult()
        await progress("complete", "Context Builder complete")
        return result(export).toMCPValue()
    }

    private func progress(_ stage: String, _ message: String) async {
        await ServerNetworkManager.shared.sendProgress(for: parentConnectionID, tool: MCPWindowToolName.contextBuilder, kind: .stage, stage: stage, message: message)
    }

    @MainActor
    private final class ProviderDisposal {
        let provider: HeadlessAgentProvider
        var task: Task<Void, Never>?
        init(_ provider: HeadlessAgentProvider) {
            self.provider = provider
        }

        func join() async {
            if let task { await task.value
                return
            }
            let task = Task { await provider.dispose() }
            self.task = task
            await task.value
        }
    }

    private enum ProviderStreamFailure: Error { case failed(String) }

    private enum ConsumeRaceOutcome {
        case completed(String?)
        case budgetReached
    }

    private func consume(
        _ provider: HeadlessAgentProvider,
        message: AgentMessage,
        lease: MCPBootstrapLease,
        disposal: ProviderDisposal,
        callBudget: MCPToolCallBudget? = nil
    ) async throws -> (output: String?, budgetReached: Bool) {
        // PID-owned discovery releases the global gate during acquisition. Keep this lease
        // available for one-shot policy replacement until the provider finishes its last attempt.
        try await withThrowingTaskGroup(of: ConsumeRaceOutcome.self) { group in
            group.addTask { [self] in
                while true {
                    try await Task.sleep(for: .seconds(2))
                    try await requireCurrent()
                }
            }
            if let safeDeadline = callBudget?.discoveryDeadline {
                guard safeDeadline > .now else {
                    throw MCPError.invalidRequest("Context Builder has no client call budget left for discovery. Retry context_builder.")
                }
                group.addTask {
                    try await ContinuousClock().sleep(until: safeDeadline)
                    return .budgetReached
                }
            }
            group.addTask { @MainActor [self] in
                do {
                    try Task.checkCancellation()
                    if let deadline = callBudget?.discoveryDeadline, deadline <= .now { return .budgetReached }
                    let stream = try await provider.streamAgentMessage(message, runID: id)
                    let fullOutput = try await Self.consumeStreamOffMain(stream)
                    return .completed(fullOutput)
                } catch is CancellationError { throw CancellationError() }
                catch let error as MCPFileToolAuthorityFailure { throw error }
                catch { throw ProviderStreamFailure.failed(error.localizedDescription) }
            }
            defer { group.cancelAll() }
            do {
                guard let raceOutcome = try await group.next() else { throw CancellationError() }
                let output: String?
                let budgetReached: Bool
                switch raceOutcome {
                case let .completed(streamOutput):
                    output = streamOutput
                    budgetReached = false
                case .budgetReached:
                    group.cancelAll()
                    await disposal.join()
                    output = nil
                    budgetReached = true
                }
                let committedViaSession = routeSession?.hasCommittedRoute == true
                if committedViaSession, let committedConnectionID = routeSession?.lastCommittedConnectionID {
                    await lease.recordCommittedRoute(connectionID: committedConnectionID)
                }
                if !committedViaSession,
                   await lease.currentRoutingTerminalOutcome()?.routed != true,
                   await lease.resolveRouteAuthorityAtProviderCompletion() != .committed
                {
                    if budgetReached {
                        throw MCPError.invalidRequest("Context Builder discovery reached the client call budget before its MCP route connected. Retry context_builder.")
                    }
                    throw MCPError.invalidRequest("Context Builder discovery finished without its MCP route")
                }
                guard await lease.releaseWhenRoutedIndefinitely().routed else { throw MCPFileToolAuthorityFailure.superseded }
                return (output: output, budgetReached: budgetReached)
            } catch {
                group.cancelAll()
                await disposal.join()
                throw error
            }
        }
    }

    private func finalize(output: String?, commitCarrier: @MainActor () async throws -> Void) async throws {
        guard let connectionID = admittedConnectionID, accepts(connectionID) || detachedConnectionID == connectionID else {
            throw MCPError.invalidRequest("The Context Builder discovery connection is no longer available")
        }
        var drain: ContextBuilderResponseDeliveryDrainOutcome = .failed
        var commitError: Error?
        let completed = await ContextBuilderChildConnectionFinalizer.finalize(connectionIDs: [connectionID], awaitResponseDeliveryDrain: { cid in
            drain = await ContextBuilderResponseDeliveryDrainResolver.resolve(
                initiallyDetached: self.detachedConnectionID == cid,
                awaitDrain: { await ServerNetworkManager.shared.waitUntilResponseDeliveryDrained(for: cid) },
                isAuthoritativeDetached: { self.detachedConnectionID == cid },
                awaitTeardownPublication: { await self.teardown.wait(runID: self.id, connectionID: cid, timeoutSeconds: ContextBuilderDefaults.peerEOFDetachmentHandoffTimeoutSeconds) }
            )
            return drain.succeeded
        }, commitContext: { cid in
            guard self.accepts(cid) || self.detachedConnectionID == cid else { return false }
            do { try await self.commit(output: output, persist: commitCarrier)
                return true
            } catch { commitError = error
                return false
            }
        }, beforeTerminationRequest: {}, requestTermination: { cid in
            Task {
                if !drain.transportAlreadyClosed {
                    await ServerNetworkManager.shared.terminateConnection(cid, reason: .runCompleted, message: "Context Builder completed")
                }
            }
        }, beforeTerminationJoin: {}, cleanupMapping: { cid in self.route.removeProviderContext(connectionID: cid, runID: self.id) })
        if let commitError { throw commitError }
        guard completed else { throw MCPError.invalidRequest("Context Builder could not drain its discovery connection") }
    }

    private nonisolated static func currentThreadIsMain() -> Bool {
        Thread.isMainThread
    }

    @concurrent
    nonisolated static func consumeStreamOffMain(
        _ stream: AsyncThrowingStream<AIStreamResult, Error>,
        onEventConsumed: (@Sendable (Bool) -> Void)? = nil
    ) async throws -> String? {
        var output = ContextBuilderAssistantOutputAccumulator()
        for try await event in stream {
            try Task.checkCancellation()
            onEventConsumed?(currentThreadIsMain())
            if event.type == "content" { output.append(event.text ?? "", messageID: event.contentMessageID) }
            if event.type == "final_content", let text = event.text { output.replace(with: text) }
        }
        // A cancelled AsyncThrowingStream can end with nil without yielding another event.
        try Task.checkCancellation()
        return output.fullOutput()
    }

    @concurrent
    private nonisolated static func assembleUserMessageOffMain(
        fileTree: String,
        userPrompt: String,
        discoverInstructions: String,
        adjustedBudget: Int,
        metaPromptText: String?
    ) async -> String {
        ContextBuilderExecutionService.assembleUserMessage(
            fileTree: fileTree,
            userPrompt: userPrompt,
            discoverInstructions: discoverInstructions,
            adjustedBudget: adjustedBudget,
            metaPromptText: metaPromptText
        )
    }

    @concurrent
    private nonisolated static func formatSelectionSummaryOffMain(
        selectionReply: ToolResultDTOs.SelectionReply,
        tokenStatsNote: String?
    ) async -> String {
        ToolOutputFormatter.formatSelectionReplyToString(selectionReply) + (tokenStatsNote.map { "\n" + $0 } ?? "")
    }

    @concurrent
    private nonisolated static func formatExportMarkdownOffMain(_ result: ContextBuilderToolResult) async -> String {
        ToolOutputFormatter.formatDiscoverContext(value: result.toMCPValue()).compactMap { block -> String? in
            if case let .text(text, _, _) = block { return text }
            return nil
        }.joined(separator: "\n")
    }
}
