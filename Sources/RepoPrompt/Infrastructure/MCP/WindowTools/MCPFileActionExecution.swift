import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

struct MCPFileActionExecution {
    enum Change {
        case created(WorkspaceFileRecord?)
        case moved(from: String, to: String)
        case deleted(String)
    }

    let store: WorkspaceFileContextStore
    var selectionCoordinator: WorkspaceSelectionCoordinator?
    var capturedSelectedPaths: Set<String>?
    var mapError: @Sendable (FileManagerError, String, String) async -> MCPError = { error, _, _ in
        .invalidParams(error.localizedDescription)
    }

    static func reply(args: [String: Value], perform: MCPAppPhysicalCapabilityAdapters.PerformFileAction) async throws -> Value {
        try Task.checkCancellation()
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsPreMutationChecks)
        guard let action = args["action"]?.stringValue,
              let path = args["path"]?.stringValue
        else { throw MCPError.invalidParams("missing required fields") }

        let content = args["content"]?.stringValue
        let newPath = args["new_path"]?.stringValue
        let ifExists = args["if_exists"]?.stringValue?.lowercased() ?? "error"
        let suppliedOperationID = args["operation_id"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let operationID = suppliedOperationID.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsPreMutationChecks, transition: .completed)
        try Task.checkCancellation()

        let reply: ToolResultDTOs.FileActionReply
        do {
            let acknowledgement = try await perform(action, path, content, newPath, ifExists, operationID)
            reply = ToolResultDTOs.FileActionReply(
                status: "ok",
                action: action,
                path: path,
                newPath: newPath,
                warning: acknowledgement.warning,
                operationID: acknowledgement.operationID,
                mutationState: acknowledgement.mutationState,
                freshness: acknowledgement.freshness
            )
        } catch {
            let cause = (error as? DomainMutationRefusedBeforeEffects)?.underlying ?? error
            let failure: MCPMutationRetryableFailure
            if let retryable = cause as? MCPMutationRetryableFailure {
                failure = retryable
            } else if let authority = cause as? MCPFileToolAuthorityFailure {
                failure = .init(authority)
            } else {
                throw error
            }
            let refused = ToolResultDTOs.FileActionReply.retryableFailure(
                action: action,
                path: path,
                newPath: newPath,
                failure: failure,
                operationID: operationID
            )
            if MCPDomainMutationCommitContext.controller != nil {
                throw DomainMutationRefusedBeforeEffects(cause) { try Value(refused) }
            }
            reply = refused
        }
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsReplyConstruction)
        let value = try Value(reply)
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsReplyConstruction, transition: .completed)
        return value
    }

    func perform(
        action: String, path: String, content: String?, newPath: String?, ifExists: String?, operationID: String,
        lookupContext: WorkspaceLookupContext, updateSelection: @Sendable (Change) async -> String?
    ) async throws -> MCPFileActionMutationAcknowledgement {
        if let failure = await MCPMutationRetryableFailure.mutationScopeFailure(
            for: lookupContext,
            store: store
        ) {
            throw failure
        }
        try Task.checkCancellation()
        let effectivePath = lookupContext.translateInputPath(path)
        let effectiveNewPath = newPath.map { lookupContext.translateInputPath($0) }
        let mutationRootMappings = await lookupContext.domainMutationPhysicalRootMappings(store: store)
        let change: Change
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsPreMutationChecks, transition: .completed)
        try Task.checkCancellation()
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsCatalogEligibility)
        do {
            let mutationPaths = [effectivePath] + (effectiveNewPath.map { [$0] } ?? [])
            _ = try await store.awaitAppliedIngressForExplicitRequests(
                userPaths: mutationPaths,
                fallbackScope: lookupContext.rootScope,
                timeout: MCPTimeoutPolicy.mutationPreflightFreshnessWaitTimeout
            )
        } catch is WorkspaceAppliedIngressWaitError {
            throw MCPMutationRetryableFailure.workspaceFreshnessUnavailable()
        }
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsCatalogEligibility, transition: .completed)
        try Task.checkCancellation()

        do {
            await MCPToolExecutionHandlerPhaseContext.report(.fileActionsMutationIO)
            switch action.lowercased() {
            case "create":
                guard let content else {
                    throw MCPError.invalidParams("content is required for create action")
                }
                let policy = (ifExists ?? "error").lowercased()
                guard ["error", "overwrite"].contains(policy) else { throw MCPError.invalidParams("if_exists must be 'error' or 'overwrite'") }
                let writtenReceipt = try await writeFile(
                    path: effectivePath,
                    content: content,
                    overwrite: policy == "overwrite",
                    lookupRootScope: lookupContext.rootScope,
                    mutationRootMappings: mutationRootMappings
                )
                change = .created(writtenReceipt.file)

            case "delete":
                // Validate that the path is absolute for safety. Destructive delete intentionally
                // does not accept relative/display aliases even when other MCP tools can read them.
                guard path.hasPrefix("/") else {
                    throw MCPError.invalidParams("delete requires an absolute path. Received: \(path)")
                }
                change = try await moveItemToTrash(
                    path: effectivePath,
                    lookupRootScope: lookupContext.rootScope,
                    mutationRootMappings: mutationRootMappings
                )

            case "move", "rename":
                guard let newPath else {
                    throw MCPError.invalidParams("new_path is required for move/rename action")
                }
                change = try await renameFile(
                    oldPath: effectivePath,
                    newPath: effectiveNewPath ?? newPath,
                    lookupRootScope: lookupContext.rootScope,
                    mutationRootMappings: mutationRootMappings
                )

            default:
                throw MCPError.invalidParams("invalid action: \(action). Must be 'create', 'delete', or 'move'")
            }
            await MCPToolExecutionHandlerPhaseContext.report(.fileActionsMutationIO, transition: .completed)
        } catch is CancellationError {
            await MCPToolExecutionHandlerPhaseContext.report(.fileActionsMutationIO, transition: .completed)
            throw CancellationError()
        } catch let failure as MCPMutationRetryableFailure {
            await MCPToolExecutionHandlerPhaseContext.report(.fileActionsMutationIO, transition: .completed)
            throw failure
        } catch let failure as MCPFileToolAuthorityFailure {
            await MCPToolExecutionHandlerPhaseContext.report(.fileActionsMutationIO, transition: .completed)
            throw failure
        } catch let refusal as DomainMutationRefusedBeforeEffects {
            throw refusal
        } catch let fmErr as FileManagerError {
            await MCPToolExecutionHandlerPhaseContext.report(.fileActionsMutationIO, transition: .completed)
            // Convert internal file-manager errors to friendly, contextual MCP errors
            throw await mapError(fmErr, action, path)
        } catch let mcpErr as MCPError {
            await MCPToolExecutionHandlerPhaseContext.report(.fileActionsMutationIO, transition: .completed)
            throw mcpErr
        } catch {
            await MCPToolExecutionHandlerPhaseContext.report(.fileActionsMutationIO, transition: .completed)
            // Generic fallback
            throw MCPError.invalidParams("File action '\(action)' failed: \(error.localizedDescription)")
        }

        // The filesystem mutation is durable. From this point cancellation must not be
        // misreported as a safe-to-retry pre-mutation failure.
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsPostMutationCatalog)
        // Workspace-backed mutations publish their catalog delta before returning.
        // Re-entering the store here to await watcher ingress is both redundant and
        // unsafe for request settlement: a concurrent Context Builder rebuild can hold
        // the store actor after the durable mutation and strand this acknowledgement.
        // External watcher reconciliation remains asynchronous by design.
        let freshness = "fresh"
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsPostMutationCatalog, transition: .completed)
        var acknowledgementWarnings: [String] = []
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsPostMutationSelection)
        if let warning = await updateSelection(change) { acknowledgementWarnings.append(warning) }
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsPostMutationSelection, transition: .completed)
        if Task.isCancelled {
            acknowledgementWarnings.append(
                MCPDomainProtectedMutationToolProvider.fileActionCancellationWarning(operationID: operationID)
            )
        }
        return MCPFileActionMutationAcknowledgement(
            warning: acknowledgementWarnings.isEmpty ? nil : acknowledgementWarnings.joined(separator: " "),
            operationID: operationID,
            mutationState: "applied",
            freshness: freshness
        )
    }

    /// Creates a **new** file, with optional overwrite behavior.
    /// - Parameter overwrite: when true and a file already exists, its content will be replaced.
    @discardableResult
    func writeFile(
        path: String,
        content: String,
        overwrite: Bool = false,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        mutationRootMappings: [DomainMutationPhysicalRootMapping] = []
    ) async throws -> WorkspaceFileEditHost.WriteReceipt {
        do {
            let mutationService = WorkspaceFileMutationService(store: store)
            let target: WorkspaceFileEditHost.Target = if let existing = await mutationService.exactExistingFile(
                path,
                rootScope: lookupRootScope
            ) {
                .existing(existing)
            } else {
                .create(path: path)
            }
            let receipt = WorkspaceFileEditHost.WriteReceipt()
            let host = WorkspaceFileEditHost(
                store: store,
                target: target,
                selectionCoordinator: selectionCoordinator,
                lookupRootScope: lookupRootScope,
                capturedSelectedPaths: capturedSelectedPaths,
                createPathResolutionPolicy: .literalPreferredIfStronger,
                selectCreatedFiles: false,
                mutationRootMappings: mutationRootMappings,
                writeReceipt: receipt
            )
            try await host.writeText(path: path, content: content, overwrite: overwrite)
            return receipt
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as MCPMutationRetryableFailure {
            throw failure
        } catch let failure as MCPFileToolAuthorityFailure {
            throw failure
        } catch FileSystemError.fileAlreadyExists {
            throw MCPError.invalidParams("path already exists: \(path)")
        } catch FileSystemError.isDirectory {
            throw MCPError.invalidParams("path resolves to a directory: \(path)")
        } catch let refusal as DomainMutationRefusedBeforeEffects {
            throw refusal
        } catch let fmErr as FileManagerError {
            throw await mapError(fmErr, "create", path)
        } catch let mcpErr as MCPError {
            throw mcpErr
        } catch {
            throw MCPError.invalidParams("File creation failed for '\(path)': \(error.localizedDescription)")
        }
    }

    private func renameFile(
        oldPath: String,
        newPath: String,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        mutationRootMappings: [DomainMutationPhysicalRootMapping] = []
    ) async throws -> Change {
        let mutationService = WorkspaceFileMutationService(store: store)
        let source = try await mutationService.resolveExactExistingFileForMutation(oldPath, rootScope: lookupRootScope)
        guard let sourceRoot = await store.rootRefs(scope: .allLoaded).first(where: { $0.id == source.rootID }) else {
            throw MCPError.invalidParams("Cannot resolve source root for '\(oldPath)'.")
        }
        let visibleRoots = await store.rootRefs(scope: lookupRootScope)
        let newRelativePath: String
        do {
            newRelativePath = try MovePathResolver.resolveRelativePathInRoot(
                userPath: newPath,
                sourceRoot: sourceRoot,
                visibleRoots: visibleRoots
            )
        } catch let error as MovePathResolver.Error {
            switch error {
            case .emptyDestination:
                throw MCPError.invalidParams("new_path cannot be empty")
            case let .destinationOutsideRoot(root):
                throw MCPError.invalidParams("new_path must stay inside source root '\(root.name)'.")
            case let .ambiguousAlias(alias, roots):
                let rendered = roots.map(\.renderedLabel).joined(separator: "; ")
                throw MCPError.invalidParams("Ambiguous root alias '\(alias)': \(rendered)")
            case let .crossRootAlias(alias, resolvedRoot):
                throw MCPError.invalidParams("new_path alias '\(alias)' resolves to root '\(resolvedRoot.name)', but moves across roots are not supported.")
            }
        }
        if await store.file(rootID: source.rootID, relativePath: newRelativePath) != nil {
            throw MCPError.invalidParams("path already exists: \(newPath)")
        }
        let destination = StandardizedPath.join(
            standardizedRoot: sourceRoot.standardizedFullPath,
            standardizedRelativePath: newRelativePath
        )
        try await MCPDomainMutationCommitContext.admitPhysicalTargets(
            [source.standardizedFullPath, destination],
            rootMappings: mutationRootMappings
        )
        try await store.moveFile(rootID: source.rootID, from: source.standardizedRelativePath, to: newRelativePath)
        return .moved(from: source.standardizedFullPath, to: destination)
    }

    private func moveItemToTrash(
        path: String,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        mutationRootMappings: [DomainMutationPhysicalRootMapping] = []
    ) async throws -> Change {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if let issue = await store.exactPathResolutionIssue(for: trimmed, kind: .either, rootScope: lookupRootScope) {
            throw MCPError.invalidParams(PathResolutionIssueRenderer.message(for: issue))
        }
        let mutationService = WorkspaceFileMutationService(store: store)
        if let file = await mutationService.exactExistingFile(trimmed, rootScope: lookupRootScope), file.standardizedFullPath == StandardizedPath.absolute(trimmed) {
            try await MCPDomainMutationCommitContext.admitPhysicalTargets(
                [file.standardizedFullPath],
                rootMappings: mutationRootMappings
            )
            try await store.moveItemToTrash(rootID: file.rootID, relativePath: file.standardizedRelativePath)
            return .deleted(file.standardizedFullPath)
        }
        guard let lookup = await store.lookupPath(WorkspacePathLookupRequest(userPath: trimmed, profile: .moveSourceExact, rootScope: lookupRootScope)) else {
            throw MCPError.invalidParams("Unknown or unloaded path: \(path).")
        }
        if let folder = lookup.folder, folder.standardizedFullPath == StandardizedPath.absolute(trimmed) {
            try await MCPDomainMutationCommitContext.admitPhysicalTargets(
                [folder.standardizedFullPath],
                rootMappings: mutationRootMappings
            )
            try await store.moveItemToTrash(rootID: folder.rootID, relativePath: folder.standardizedRelativePath)
            return .deleted(folder.standardizedFullPath)
        } else {
            throw MCPError.invalidParams("Unknown or unloaded path: \(path).")
        }
    }
}
