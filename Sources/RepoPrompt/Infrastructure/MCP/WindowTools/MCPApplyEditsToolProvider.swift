import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

enum MCPApplyEditsMissingTargetPolicy {
    static func requiresExistingFile(
        _ input: WorkspaceExactFileInput,
        namespace: WorkspaceExactFileNamespace
    ) -> Bool {
        // Root-qualified replay identities must not become create destinations after their binding disappears.
        switch input {
        case .absolute:
            false
        case .explicitRoot:
            true
        case let .relative(relativePath):
            // A resolved alias names one binding, so losing that binding must not redirect the request into creation.
            switch WorkspaceAliasResolver.resolve(
                userPath: relativePath,
                roots: namespace.clientRoots,
                options: RootAliasOptions(requireRemainder: true)
            ) {
            case .prefixed: true
            case .ambiguous, .bareRoot, .notAliasPrefixed: false
            }
        }
    }
}

@MainActor
final class MCPApplyEditsToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .applyEdits

    typealias EditSummary = ToolResultDTOs.EditSummary

    struct ExecutionContext {
        let metadata: MCPRequestMetadata
        let workspaceID: UUID?
        let tabID: UUID
        let store: WorkspaceFileContextStore
        let lookup: WorkspaceLookupContext
        let approvalStore: ApplyEditsApprovalStore
        let approvalScope: ApplyEditsApprovalScope?
        var selectionCoordinator: WorkspaceSelectionCoordinator?
        var capturedSelectedPaths: Set<String>?
        var requireCurrent: @Sendable () async throws -> Void = {}
        let selectCreated: @Sendable (WorkspaceFileRecord?) async -> String?
    }

    private enum Admission {
        case admitted(ExecutionContext)
        case refused(MCPMutationRetryableFailure)
    }

    private let runtime: MCPAppToolBinder
    private typealias Dependencies = (
        context: MCPAppPhysicalCapabilityAdapters.Context,
        selection: MCPAppPhysicalCapabilityAdapters.Selection
    )

    private let dependencies: Dependencies

    init(runtime: MCPAppToolBinder, context: MCPAppPhysicalCapabilityAdapters.Context, selection: MCPAppPhysicalCapabilityAdapters.Selection) {
        self.runtime = runtime
        dependencies = (context: context, selection: selection)
    }

    func buildTools() -> [Tool] {
        [
            runtime.canonicalTool(name: MCPWindowToolName.applyEdits, freshnessPolicy: .providerManaged) { [self] _, args in
                try await Self.executeAndEncode(
                    args: args,
                    resolve: { try await self.resolveWindowExecution(args: args) },
                    mapFileError: { error, path in
                        await self.mapWindowFileError(error, path: path)
                    }
                )
            }
        ]
    }

    nonisolated static func resolveMutationTargetAfterFreshness(
        _ input: WorkspaceExactFileInput,
        namespace: WorkspaceExactFileNamespace,
        store: WorkspaceFileContextStore,
        timeout: Duration = .seconds(MCPTimeoutPolicy.workspaceFreshnessWaitTimeoutSeconds)
    ) async throws -> WorkspaceExactExistingFileResolution {
        let call = MCPDomainMutationCall.current
        let effectiveDeadline = call?.preWriteWaitDeadline.clamped(to: timeout)
            ?? MCPDomainAdmissionDeadline.after(timeout)
        let span = call?.begin(.targetResolution)
        func finish(_ outcome: MCPDomainMutationCall.Outcome) {
            if let call, let span { call.end(span, outcome) }
        }
        do {
            try Task.checkCancellation()
            try effectiveDeadline.check()
            _ = try await store.awaitAppliedIngressForExplicitRequest(
                input,
                namespace: namespace,
                timeout: effectiveDeadline.remaining()
            )
            try Task.checkCancellation()
            try effectiveDeadline.check()
            let resolution = try await withThrowingTaskGroup(
                of: WorkspaceExactExistingFileResolution.self
            ) { group in
                group.addTask {
                    try await WorkspaceFileMutationService(store: store)
                        .resolveExactExistingFile(input, namespace: namespace)
                }
                group.addTask {
                    try await effectiveDeadline.waitUntilExpired()
                }
                guard let resolved = try await group.next() else {
                    throw CancellationError()
                }
                group.cancelAll()
                return resolved
            }
            try Task.checkCancellation()
            try effectiveDeadline.check()
            finish(.completed)
            return resolution
        } catch is MCPDomainAdmissionDeadline.Expired {
            if Task.isCancelled {
                finish(.cancelled)
                throw CancellationError()
            }
            finish(.expired)
            throw WorkspaceSeededAuthorityWaitTimeout()
        } catch is CancellationError {
            finish(.cancelled)
            throw CancellationError()
        } catch {
            finish(.failed)
            throw error
        }
    }

    private func resolveWindowExecution(args: [String: Value]) async throws -> Admission {
        let metadata = await dependencies.context.captureRequestMetadata()
        let (resolved, lookup) = try await dependencies.selection.resolveMutationFileToolContext(metadata, MCPWindowToolName.applyEdits)
        if let failure = MCPMutationRetryableFailure.unresolvedRouteFailure(for: resolved.snapshot) {
            return .refused(failure)
        }
        let store = try dependencies.context.requirePromptVM().workspaceFileContextStore
        let purpose: MCPRunPurpose? = if let connectionID = metadata.connectionID {
            await ServerNetworkManager.shared.runPurpose(for: connectionID)
        } else { nil }
        let tabID = try Self.resolveApplyEditsAgentModeTabID(
            runPurpose: purpose, virtualTabID: resolved.snapshot.tabID, rawTabID: args["_tabID"]?.stringValue,
            availableTabIDs: Set(dependencies.context.workspaceManager?.activeWorkspace?.composeTabs.map(\.id) ?? [])
        )
        let scope = purpose == .agentModeRun ? tabID.map { ApplyEditsApprovalScope(windowID: dependencies.context.windowID, tabID: $0) } : nil
        let selectCreated = dependencies.selection.selectCreatedFile
        return .admitted(.init(
            metadata: metadata, workspaceID: resolved.snapshot.workspaceID, tabID: resolved.snapshot.tabID,
            store: store, lookup: lookup, approvalStore: dependencies.context.applyEditsApprovalStore, approvalScope: scope,
            selectionCoordinator: dependencies.context.selectionCoordinator,
            selectCreated: { await selectCreated($0, resolved, metadata, lookup) }
        ))
    }

    private func mapWindowFileError(_ error: FileManagerError, path: String?) async -> MCPError {
        await dependencies.context.mapFileManagerErrorToMCP(error, MCPWindowToolName.applyEdits, path)
    }

    nonisolated static func executeHost(args: [String: Value], context: ExecutionContext) async throws -> Value {
        try await executeAndEncode(args: args, resolve: { .admitted(context) }, mapFileError: { error, _ in
            if case let .fileSystemServiceNotFoundWithContext(message) = error { return MCPError.invalidParams(message) }
            return MCPError.invalidParams(error.localizedDescription)
        })
    }

    private nonisolated static func executeAndEncode(
        args: [String: Value],
        resolve: @Sendable () async throws -> Admission,
        mapFileError: @Sendable (FileManagerError, String?) async -> MCPError
    ) async throws -> Value {
        try await Value(execute(args: args, resolve: resolve, mapFileError: mapFileError))
    }

    private nonisolated static func execute(
        args: [String: Value],
        resolve: @Sendable () async throws -> Admission,
        mapFileError: @Sendable (FileManagerError, String?) async -> MCPError
    ) async throws -> EditSummary {
        var requestPath: String? = nil
        do {
            let request = try EditFlowPerf.measure(EditFlowPerf.Stage.ApplyEdits.requestBuild) {
                try ApplyEditsRequestBuilder().buildFromNormalizedPayload(args)
            }
            requestPath = request.path
            let suppliedOperationID = args["operation_id"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let operationID = suppliedOperationID.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
            let context: ExecutionContext
            switch try await resolve() {
            case let .admitted(value): context = value
            case let .refused(failure): return retryableFailureSummary(request: request, failure: failure)
            }
            #if DEBUG
                let metadata = context.metadata
            #endif
            let lookupContext = context.lookup
            let store = context.store
            try await context.requireCurrent()
            if let failure = await MCPMutationRetryableFailure.mutationScopeFailure(for: lookupContext, store: store) {
                return retryableFailureSummary(request: request, failure: failure)
            }
            let exactInput: WorkspaceExactFileInput
            do {
                exactInput = try WorkspaceExactFileInput.parse(request.path)
            } catch let issue as PathResolutionIssue {
                throw MCPError.invalidParams(PathResolutionIssueRenderer.message(for: issue))
            }
            let roots = await store.rootRefs(scope: lookupContext.rootScope)
            let namespace = lookupContext.exactFileNamespace(storeRoots: roots)
            let resolution: WorkspaceExactExistingFileResolution
            do {
                resolution = try await resolveMutationTargetAfterFreshness(
                    exactInput,
                    namespace: namespace,
                    store: store
                )
            } catch is WorkspaceAppliedIngressWaitError {
                return retryableFailureSummary(
                    request: request,
                    failure: .workspaceFreshnessUnavailable()
                )
            }
            let effectivePath: String
            let displayPath: String
            let target: WorkspaceFileEditHost.Target
            switch resolution {
            case let .matched(match):
                effectivePath = match.file.standardizedFullPath
                displayPath = match.canonicalPath
                target = .existing(match.file)
            case let .issue(issue):
                throw MCPError.invalidParams(PathResolutionIssueRenderer.message(for: issue))
            case .directory:
                throw MCPError.invalidParams("'\(request.path)' is a folder; apply_edits requires a file path.")
            case .claimedMissing, .noCandidate:
                if MCPApplyEditsMissingTargetPolicy.requiresExistingFile(exactInput, namespace: namespace) {
                    throw MCPError.invalidParams(
                        "File '\(request.path)' does not exist. Explicit root and resolved display-alias paths identify existing files only."
                    )
                }
                effectivePath = lookupContext.translateInputPath(request.path)
                displayPath = request.path
                target = .create(path: effectivePath)
            }

            let mutationRootMappings = await lookupContext.domainMutationPhysicalRootMappings(store: store)
            let writeReceipt = WorkspaceFileEditHost.WriteReceipt()
            let host = WorkspaceFileEditHost(
                store: store,
                target: target,
                selectionCoordinator: context.selectionCoordinator,
                lookupRootScope: lookupContext.rootScope,
                capturedSelectedPaths: context.capturedSelectedPaths,
                createPathResolutionPolicy: .canonicalAliasFirst,
                selectCreatedFiles: false,
                mutationRootMappings: mutationRootMappings,
                writeReceipt: writeReceipt,
                originalReadDeadline: MCPDomainMutationCall.current?.preWriteWaitDeadline
            )
            let service = ApplyEditsService(engine: .default, host: host)

            try await context.requireCurrent()

            #if DEBUG
                let probeRequestIdentity = MCPRequestTimelineContext.current
                    ?? MCPApplyEditsRebaseProbeRecorder.latestApplyEditsRequestIdentity(
                        connectionID: metadata.connectionID
                    )
                MCPApplyEditsRebaseProbeRecorder.recordApplyEditsInvocation(
                    connectionID: metadata.connectionID,
                    workspaceID: context.workspaceID,
                    tabID: context.tabID,
                    physicalPath: effectivePath,
                    requestIdentity: probeRequestIdentity
                )
            #endif

            let approvalScope = context.approvalScope

            var shouldRequireApproval = false
            if let approvalScope {
                let autoEditEnabled = await context.approvalStore.autoEditEnabled(for: approvalScope)
                shouldRequireApproval = !autoEditEnabled
            }

            if shouldRequireApproval, let approvalScope {
                try Task.checkCancellation()
                let previewRequest = ApplyEditsRequest(
                    path: effectivePath,
                    mode: request.mode,
                    verbose: true
                )
                let preview = try await service.preview(previewRequest)
                let previewResult = preview.result
                if previewResult.editsApplied == 0 {
                    return editSummary(from: previewResult, path: displayPath)
                }
                let reviewUnifiedDiff = previewResult.unifiedDiffForToolCard(filePath: displayPath)
                    ?? "No textual diff available for this apply_edits request."

                try await context.requireCurrent()
                let decision = await context.approvalStore.requestReview(
                    scope: approvalScope,
                    path: displayPath,
                    unifiedDiff: reviewUnifiedDiff,
                    timeoutSeconds: MCPTimeoutPolicy.applyEditsApprovalTimeoutSeconds
                )

                switch decision {
                case .accept:
                    try Task.checkCancellation()
                    try await context.requireCurrent()
                    try await EditFlowPerf.measure(
                        EditFlowPerf.Stage.ApplyEdits.hostWrite,
                        EditFlowPerf.Dimensions(fileBytes: previewResult.updatedText.utf8.count, appliedCount: previewResult.editsApplied)
                    ) {
                        try Task.checkCancellation()
                        if preview.exists {
                            guard let originalText = preview.originalText else {
                                throw MCPError.internalError("Existing-file preview did not capture its original content.")
                            }
                            try await host.writeTextIfUnchanged(
                                path: effectivePath,
                                content: previewResult.updatedText,
                                expectedOriginalText: originalText
                            )
                        } else {
                            try await host.writeText(
                                path: effectivePath,
                                content: previewResult.updatedText,
                                overwrite: false
                            )
                        }
                    }
                    let freshness = await postMutationFreshness(
                        userPath: effectivePath,
                        rootScope: lookupContext.rootScope, store: store
                    )
                    let persistedResult = previewResult.withFileMetadata(created: !preview.exists, overwritten: false)
                    let selectionWarning = persistedResult.fileCreated
                        ? await context.selectCreated(writeReceipt.file)
                        : nil
                    #if DEBUG
                        MCPApplyEditsRebaseProbeRecorder.recordApplyEditsOutcome(
                            connectionID: metadata.connectionID,
                            workspaceID: context.workspaceID,
                            tabID: context.tabID,
                            physicalPath: effectivePath,
                            requestIdentity: probeRequestIdentity,
                            editsApplied: persistedResult.editsApplied,
                            outcome: "success"
                        )
                    #endif
                    return editSummary(
                        from: persistedResult,
                        path: displayPath,
                        reviewStatus: "accepted",
                        requiresUserApproval: true,
                        operationID: operationID,
                        freshness: freshness,
                        selectionWarning: selectionWarning
                    )
                case let .reject(reason):
                    return editSummary(
                        from: previewResult,
                        path: displayPath,
                        statusOverride: "failed",
                        noteOverride: "Rejected by user: \(reason)",
                        reviewStatus: "rejected",
                        rejectionReason: reason,
                        requiresUserApproval: true
                    )
                case .timeout:
                    return editSummary(
                        from: previewResult,
                        path: displayPath,
                        statusOverride: "failed",
                        noteOverride: "Timed out waiting for apply_edits review approval",
                        reviewStatus: "timeout",
                        requiresUserApproval: true
                    )
                case let .cancelled(reason):
                    return editSummary(
                        from: previewResult,
                        path: displayPath,
                        statusOverride: "failed",
                        noteOverride: "Apply edits review was cancelled: \(reason)",
                        reviewStatus: "cancelled",
                        rejectionReason: reason,
                        requiresUserApproval: true
                    )
                }
            }

            let effectiveRequest = ApplyEditsRequest(path: effectivePath, mode: request.mode, verbose: request.verbose)
            try Task.checkCancellation()
            try await context.requireCurrent()
            let result = try await service.run(effectiveRequest)
            let selectionWarning = result.fileCreated
                ? await context.selectCreated(writeReceipt.file)
                : nil
            let freshness: String?
            if result.editsApplied > 0 {
                freshness = await postMutationFreshness(
                    userPath: effectivePath,
                    rootScope: lookupContext.rootScope, store: store
                )
            } else {
                freshness = nil
                EditFlowPerf.event(
                    EditFlowPerf.Stage.ApplyEdits.flushDeltas,
                    EditFlowPerf.Dimensions(outcome: "skipped", appliedCount: result.editsApplied)
                )
            }
            #if DEBUG
                MCPApplyEditsRebaseProbeRecorder.recordApplyEditsOutcome(
                    connectionID: metadata.connectionID,
                    workspaceID: context.workspaceID,
                    tabID: context.tabID,
                    physicalPath: effectivePath,
                    requestIdentity: probeRequestIdentity,
                    editsApplied: result.editsApplied,
                    outcome: "success"
                )
            #endif
            return editSummary(
                from: result,
                path: displayPath,
                operationID: result.editsApplied > 0 ? operationID : nil,
                freshness: freshness,
                selectionWarning: selectionWarning
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as WorkspaceSeededAuthorityWaitTimeout {
            // The protected mutation journal must settle the failed read before the
            // transport returns the retryable failure to the caller.
            throw error
        } catch let error as DomainMutationRefusedBeforeEffects {
            throw error
        } catch let error as FileManagerError {
            throw await mapFileError(error, requestPath)
        } catch let error as ApplyEditsError {
            throw mapApplyEditsError(error)
        } catch let error as MCPError {
            throw error
        } catch {
            throw MCPError.internalError(error.localizedDescription)
        }
    }

    private nonisolated static func postMutationFreshness(
        userPath: String,
        rootScope: WorkspaceLookupRootScope, store: WorkspaceFileContextStore
    ) async -> String {
        await EditFlowPerf.measure(EditFlowPerf.Stage.ApplyEdits.flushDeltas) {
            do {
                _ = try await store.awaitAppliedIngressForExplicitRequest(
                    userPath: userPath,
                    fallbackScope: rootScope,
                    timeout: .seconds(2)
                )
                return "fresh"
            } catch {
                return "pending"
            }
        }
    }

    private nonisolated static func retryableFailureSummary(
        request: ApplyEditsRequest,
        failure: MCPMutationRetryableFailure
    ) -> EditSummary {
        EditSummary(
            status: "failed",
            editsRequested: request.editCount,
            editsApplied: 0,
            addedLines: nil,
            deletedLines: nil,
            totalLinesChanged: nil,
            totalChunks: nil,
            results: nil,
            unifiedDiff: nil,
            cardUnifiedDiff: nil,
            note: nil,
            fileCreated: nil,
            fileOverwritten: nil,
            reviewStatus: nil,
            rejectionReason: nil,
            requiresUserApproval: nil,
            errorMessage: failure.errorMessage,
            errorCode: failure.errorCode,
            retryable: failure.retryable,
            retryAfterMilliseconds: failure.retryAfterMilliseconds,
            suggestion: failure.suggestion
        )
    }

    private nonisolated static func resolveApplyEditsAgentModeTabID(
        runPurpose: MCPRunPurpose?,
        virtualTabID: UUID?,
        rawTabID: String?,
        availableTabIDs: Set<UUID>
    ) throws -> UUID? {
        guard runPurpose == .agentModeRun else { return virtualTabID }

        let normalizedRawTabID = normalizedTabIDArgument(rawTabID)
        if let normalizedRawTabID, UUID(uuidString: normalizedRawTabID) == nil {
            throw MCPError.invalidParams("Invalid _tabID '\(normalizedRawTabID)'. Expected a UUID.")
        }
        let explicitTabID = normalizedRawTabID.flatMap(UUID.init(uuidString:))

        let resolvedTabID = virtualTabID ?? explicitTabID
        guard let resolvedTabID else {
            throw MCPError.invalidParams(
                "RepoPrompt could not route this Agent Mode MCP call to the active run. Retry the tool call once. If it fails again, tell the user the RepoPrompt connection failed and ask them to restart this Agent Mode run."
            )
        }
        let sourceDescription = (virtualTabID != nil && resolvedTabID == virtualTabID)
            ? "bound tab"
            : "_tabID '\(resolvedTabID.uuidString)'"
        guard availableTabIDs.contains(resolvedTabID) else {
            throw MCPError.invalidParams("Tab not found for \(sourceDescription).")
        }
        return resolvedTabID
    }

    private nonisolated static func normalizedTabIDArgument(_ rawTabID: String?) -> String? {
        let trimmed = rawTabID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func editSummary(
        from result: ApplyEditsResult,
        path: String,
        statusOverride: String? = nil,
        noteOverride: String? = nil,
        reviewStatus: String? = nil,
        rejectionReason: String? = nil,
        requiresUserApproval: Bool? = nil,
        operationID: String? = nil,
        freshness: String? = nil,
        selectionWarning: String? = nil
    ) -> EditSummary {
        let lineStats = result.toolCardLineStats()
        let notes = [noteOverride ?? result.note, selectionWarning].compactMap(\.self)
        return EditSummary(
            status: statusOverride ?? result.status.rawValue,
            editsRequested: result.editsRequested,
            editsApplied: result.editsApplied,
            addedLines: lineStats?.addedLines,
            deletedLines: lineStats?.deletedLines,
            totalLinesChanged: result.stats?.linesChanged,
            totalChunks: result.stats?.chunks,
            results: result.outcomes,
            unifiedDiff: result.unifiedDiff,
            cardUnifiedDiff: result.unifiedDiffForToolCard(filePath: path),
            note: notes.isEmpty ? nil : notes.joined(separator: " "),
            fileCreated: result.fileCreated ? true : nil,
            fileOverwritten: result.fileOverwritten ? true : nil,
            reviewStatus: reviewStatus,
            rejectionReason: rejectionReason,
            requiresUserApproval: requiresUserApproval,
            operationID: operationID,
            mutationState: operationID == nil ? nil : "applied",
            freshness: freshness
        )
    }

    private nonisolated static func mapApplyEditsError(_ error: ApplyEditsError) -> MCPError {
        switch error {
        case let .invalidParams(message):
            MCPError.invalidParams(message)
        case let .internalError(message):
            MCPError.internalError(message)
        }
    }
}
