import Foundation
import MCP
import RepoPromptFoundation
import RepoPromptVCS
import RepoPromptWorkspaceContext

struct WorkspaceGitDiffArtifactSelectionMergeResult: Equatable {
    let selection: StoredSelection
    let newlyAddedArtifacts: [GitDiffPublishedArtifact]
}

struct WorkspaceGitDiffArtifactSelectionService {
    func mergePrimaryArtifacts(
        existing: StoredSelection,
        candidates: [GitDiffPublishedArtifact]
    ) -> WorkspaceGitDiffArtifactSelectionMergeResult {
        var selectedPaths = existing.selectedPaths
        var selectedIdentities = Set(existing.selectedPaths.compactMap {
            StoredSelectionPathNormalization.standardizedPath($0)
        })
        var newlyAddedArtifacts: [GitDiffPublishedArtifact] = []
        var seenCandidates = Set<String>()

        for candidate in candidates where candidate.selectionDisposition == .primaryAutoSelect {
            guard let identity = StoredSelectionPathNormalization.standardizedPath(candidate.absolutePath),
                  identity.hasPrefix("/"),
                  seenCandidates.insert(identity).inserted
            else { continue }
            guard selectedIdentities.insert(identity).inserted else { continue }
            selectedPaths.append(identity)
            newlyAddedArtifacts.append(candidate)
        }

        return WorkspaceGitDiffArtifactSelectionMergeResult(
            selection: StoredSelection(
                selectedPaths: selectedPaths,
                manualCodemapPaths: existing.manualCodemapPaths,
                slices: existing.slices,
                codemapAutoEnabled: existing.codemapAutoEnabled
            ),
            newlyAddedArtifacts: newlyAddedArtifacts
        )
    }
}

extension MCPServerViewModel {
    @MainActor
    func selectCreatedFile(
        route routeResources: MCPHostRouteResources,
        _ file: WorkspaceFileRecord?,
        resolvedContext: MCPResolvedTabContextSnapshot,
        metadata: MCPRequestMetadata,
        lookupContext: WorkspaceLookupContext
    ) async -> String? {
        let warning = "The file was created, but its selection was not confirmed. Retry manage_selection for the same context_id."
        let context = resolvedContext.snapshot
        guard !Task.isCancelled,
              let file,
              let workspaceID = context.workspaceID,
              let selectionCoordinator
        else { return warning }

        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: context.tabID)
        let connectionID = fileToolAuthorityConnectionID(metadata: metadata, routed: resolvedContext)
        let source = AgentWorkspaceLookupContextSource(
            activeAgentSessionID: context.activeAgentSessionID,
            worktreeBindingState: context.worktreeBindingState
        )
        let addedPaths = lookupContext.logicalizeSelection(
            StoredSelection(selectedPaths: [file.standardizedFullPath])
        ).selectedPaths
        var accepted = false
        guard let transaction = await selectionCoordinator.transformSelection(
            for: identity,
            source: .mcpTabContext,
            mirrorToUIIfActive: context.worktreeBindings.isEmpty,
            { latestSelection in
                guard !Task.isCancelled,
                      fileToolLookupSnapshotIsCurrent(route: routeResources, context, connectionID: connectionID),
                      fileToolBindingSourceIsCurrent(source, for: context)
                else { return latestSelection }
                accepted = true
                return mutatePreResolvedFullFilePaths(
                    base: latestSelection,
                    absolutePaths: addedPaths,
                    mode: .add
                )
            }
        ), accepted,
        let canonical = selectionCoordinator.selectionSnapshot(
            for: identity,
            flushPendingUIIfActive: false
        )?.selection
        else { return warning }

        let canonicalPaths = Set(StoredSelectionPathNormalization.standardizedPaths(canonical.selectedPaths))
        guard addedPaths.allSatisfy({ canonicalPaths.contains($0) && canonical.slices[$0] == nil }) else {
            return warning
        }

        if let connectionID,
           var latest = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
           fileToolLookupSnapshotMatches(latest, context)
        {
            latest.selection = canonical
            latest.selectionRevision = workspaceManager?.selectionRevisionForMCP(
                workspaceID: workspaceID,
                tabID: context.tabID
            ) ?? transaction.revision
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = latest
        }
        return nil
    }

    /// Result of building a stored selection
    struct BuildStoredSelectionResult {
        let selection: StoredSelection
        let invalidPaths: [String]
        let codemapUnavailable: [String]
    }

    @MainActor
    private func mcpSelectionMutationService() -> WorkspaceSelectionMutationService {
        WorkspaceSelectionMutationService(
            store: promptVM.workspaceFileContextStore,
            codemapsGloballyDisabled: codeMapsGloballyDisabledForMCP,
            codemapsGloballyDisabledMessage: MCPSelectionArguments.codeMapsGloballyDisabledMCPMessage
        )
    }

    @MainActor
    func buildStoredSelection(
        from inputs: MCPSelectionArguments.Inputs,
        mode: String,
        existing: StoredSelection,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> BuildStoredSelectionResult {
        let service = mcpSelectionMutationService()
        let result = await service.buildSelection(
            paths: inputs.paths,
            slices: inputs.sliceInputs.map(\.self),
            sliceErrors: inputs.sliceErrors,
            mode: mode,
            existing: existing,
            rootScope: lookupRootScope
        )
        return BuildStoredSelectionResult(
            selection: result.selection,
            invalidPaths: result.invalidPaths,
            codemapUnavailable: result.codemapUnavailable
        )
    }

    @MainActor
    func mutatePreResolvedFullFilePaths(
        base: StoredSelection,
        absolutePaths: [String],
        mode: WorkspacePreResolvedFullFileMutationMode
    ) -> StoredSelection {
        mcpSelectionMutationService().mutatePreResolvedFullFilePaths(
            base: base,
            absolutePaths: absolutePaths,
            mode: mode
        )
    }

    @MainActor
    func mutateStoredSelectionSlices(
        base: StoredSelection,
        entries: [WorkspaceSelectionSliceInput],
        mode: SliceMutationMode,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> (selection: StoredSelection, result: MCPSelectionSlicesMutationResult, mutated: Bool) {
        let mutation = await mcpSelectionMutationService().mutateSlices(
            base: base,
            entries: entries,
            mode: mode,
            rootScope: lookupRootScope
        )
        var snapshot: [UUID: [LineRange]] = [:]
        for (full, ranges) in mutation.selection.slices where !ranges.isEmpty {
            if let file = await promptVM.workspaceFileContextStore.lookupFiles(atPaths: [full], rootScope: lookupRootScope)[full] {
                snapshot[file.id] = ranges
            }
        }
        return (
            mutation.selection,
            MCPSelectionSlicesMutationResult(invalidPaths: mutation.invalidPaths, resolvedMap: mutation.resolvedMap, snapshot: snapshot),
            mutation.mutated
        )
    }

    /// Result of adding paths to stored selection
    struct AddStoredSelectionResult {
        let selection: StoredSelection
        let invalidPaths: [String]
        let resolvedMap: [String: String]
        let mutated: Bool
        let codemapUnavailable: [String]
    }

    @MainActor
    func mergePrimaryGitDiffArtifactsIntoSelection(
        existing: StoredSelection,
        candidates: [GitDiffPublishedArtifact]
    ) -> WorkspaceGitDiffArtifactSelectionMergeResult {
        WorkspaceGitDiffArtifactSelectionService().mergePrimaryArtifacts(
            existing: existing,
            candidates: candidates
        )
    }

    @MainActor
    func addStoredSelectionPaths(
        existing: StoredSelection,
        paths: [String],
        rawPaths: [String],
        mode: String,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> AddStoredSelectionResult {
        let result = await mcpSelectionMutationService().addPaths(
            existing: existing,
            paths: paths,
            rawPaths: rawPaths,
            mode: mode,
            rootScope: lookupRootScope
        )
        return AddStoredSelectionResult(
            selection: result.selection,
            invalidPaths: result.invalidPaths,
            resolvedMap: result.resolvedMap,
            mutated: result.mutated,
            codemapUnavailable: result.codemapUnavailable
        )
    }
}
