import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptWorkspaceContext

extension AgentSessionRuntimeHost {
    func executeHostFileActions(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try await MCPFileActionExecution.reply(args: args) { [self] action, path, content, newPath, ifExists, operationID in
            guard let connectionID = invocation.connectionID,
                  await ServerNetworkManager.shared.runPurpose(for: connectionID) == .agentModeRun,
                  let outer = MCPDomainMutationCommitContext.controller else { throw MCPFileToolAuthorityFailure.unavailable }

            let origin = try await captureHostFileInvocation(invocation)
            let (lookup, selection, execution, controller) = await MainActor.run {
                let selection = origin.lookup.physicalizeSelection(origin.tab.selection)
                let execution = MCPFileActionExecution(
                    store: origin.lease.resources.files,
                    capturedSelectedPaths: Set(selection.selectedPaths)
                )
                return (origin.lookup, selection, execution, origin.mutationController(outer))
            }
            return try await MCPDomainMutationCommitContext.controllerTaskLocal.withValue(controller) {
                try await execution.perform(action: action, path: path, content: content, newPath: newPath, ifExists: ifExists, operationID: operationID, lookupContext: lookup) { change in
                    let next: StoredSelection
                    switch change {
                    case let .created(file):
                        guard let file else { return "The file was written, but it is not yet indexed for selection." }
                        next = WorkspaceSelectionMutationService(store: execution.store).mutatePreResolvedFullFilePaths(
                            base: selection, absolutePaths: [file.standardizedFullPath], mode: .add
                        )
                    case let .deleted(path):
                        next = selection.updatingFileActionPaths { candidate in
                            candidate == path || StandardizedPath.isDescendant(candidate, of: path) ? nil : candidate
                        }
                    case let .moved(from, to):
                        next = selection.updatingFileActionPaths { $0 == from ? to : $0 }
                    }
                    guard next != selection else { return nil }
                    return await self.commitHostFileActionSelection(lookup.logicalizeSelection(next), origin: origin)
                }
            }
        }
    }

    private func commitHostFileActionSelection(
        _ logicalSelection: StoredSelection,
        origin: HostFileInvocation
    ) async -> String? {
        do {
            let snapshot = try await origin.currentWorkspace()
            _ = try await commitToolSelection(logicalSelection, origin: origin, in: snapshot) {
                await (try? origin.requireCurrent()) != nil
            }
            return nil
        } catch {
            return "The filesystem change was applied, but the originating selection could not be updated."
        }
    }
}

private extension StoredSelection {
    func updatingFileActionPaths(_ transform: (String) -> String?) -> StoredSelection {
        var updatedSlices = slices
        for (path, ranges) in slices {
            let next = transform(path)
            if next != path {
                updatedSlices.removeValue(forKey: path)
                if let next { updatedSlices[next] = ranges }
            }
        }
        return .init(
            selectedPaths: StoredSelectionPathNormalization.standardizedPaths(selectedPaths.compactMap(transform)),
            manualCodemapPaths: StoredSelectionPathNormalization.standardizedPaths(manualCodemapPaths.compactMap(transform)),
            slices: updatedSlices,
            codemapAutoEnabled: codemapAutoEnabled
        )
    }
}
