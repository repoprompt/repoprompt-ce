import RepoPromptAgentRuntime
import RepoPromptFileSystem
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

//
//  MCPServerViewModel.swift
//  RepoPrompt
//
//  Created by Repo Prompt – MCP integration
//

import AppKit
import Foundation
import JSONSchema
import Logging
import MCP
import Ontology
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptRegexCore
import RepoPromptShared
import RepoPromptWorkspaceCore

@MainActor
extension MCPServerViewModel {
    @MainActor
    func applyReadFileAutoSelectionBatch(
        route routeResources: MCPHostRouteResources,
        _ batch: MCPReadFileAutoSelectionCoordinator.CanonicalBatch,
        for key: MCPReadFileAutoSelectionCoordinator.ContextKey
    ) async -> MCPReadFileAutoSelectionCoordinator.CanonicalApplyResult {
        let certificateLookup = await lookupReadFileAutoSelectionCoverageCertificate(route: routeResources, batch: batch, for: key)
        if certificateLookup == .hit {
            return MCPReadFileAutoSelectionCoordinator.CanonicalApplyResult(
                mirrorKey: nil,
                disposition: .semanticNoOp,
                coverageCertificateOutcome: .hit
            )
        }
        guard case let .miss(missReason) = certificateLookup else { return .unchanged }
        guard isReadFileAutoSelectionContextCurrent(route: routeResources, key), readFileAutoSelectionContext(route: routeResources, for: key) != nil else {
            return authoritativeReadFileAutoSelectionResult(
                changed: false,
                key: key,
                missReason: missReason
            )
        }

        // Never re-resolve a queued intent against a newer workspace authority.
        let authoritativeLookupContext = batch.authority.lookupContext
        let lookupRootScope = authoritativeLookupContext.rootScope
        let batchIdentity = batch.coverageIdentity
        let logicalAbsoluteSliceRebaseCandidates = batch.sliceEntries.compactMap { entry -> String? in
            let standardized = (entry.path as NSString).standardizingPath
            return standardized.hasPrefix("/") ? standardized : nil
        }
        let sliceRebaseCandidates: [String]
        if let batchIdentity {
            let physicalPaths = batchIdentity.slices.map(\.path)
            let projectedLogicalPaths = authoritativeLookupContext.logicalizeSelection(
                StoredSelection(selectedPaths: physicalPaths)
            ).selectedPaths
            sliceRebaseCandidates = logicalAbsoluteSliceRebaseCandidates + projectedLogicalPaths + physicalPaths
        } else {
            sliceRebaseCandidates = batch.sliceEntries.map(\.path)
        }
        var verifiedCanonicalChange = false

        // A file projection can register its slice-rebase task after the first wait. Each bounded
        // attempt revalidates path quiescence, the canonical base, and the full persisted result so
        // no still-running task can certify or overwrite a stale canonical selection.
        for attempt in 0 ..< 3 {
            if attempt > 0 { await Task.yield() }
            guard let fileManager = workspaceManager?.fileManager else { break }
            let sliceRebaseFence = await fileManager.waitForPendingSliceRebasesAndCaptureFence(
                affectingCandidatePaths: sliceRebaseCandidates
            )
            guard fileManager.isSliceRebaseFenceCurrent(sliceRebaseFence) else { continue }
            guard !Task.isCancelled,
                  isReadFileAutoSelectionContextCurrent(route: routeResources, key),
                  let workspaceID = key.workspaceID,
                  let manager = workspaceManager,
                  let initialSelection = manager.composeTab(
                      for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: key.tabID)
                  )?.selection
            else { break }
            var selection = await readFileAutoSelectionCandidate(
                route: routeResources,
                batch: batch,
                base: initialSelection,
                lookupRootScope: lookupRootScope
            )
            if !MCPReadFileAutoSelectionCoordinator.authoritativeSelection(
                initialSelection,
                isPreservedBy: authoritativeLookupContext.logicalizeSelection(selection),
                automaticCodemapDisposition: batch.automaticCodemapDisposition
            ) {
                guard let batchIdentity,
                      batchIdentity.isCovered(
                          by: authoritativeLookupContext.physicalizeSelection(initialSelection)
                      )
                else { continue }
                selection = initialSelection
            }
            guard !Task.isCancelled,
                  isReadFileAutoSelectionContextCurrent(route: routeResources, key),
                  manager.composeTab(
                      for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: key.tabID)
                  )?.selection == initialSelection
            else { continue }

            guard let authoritativeResult = await acceptReadFileAutoSelection(
                route: routeResources,
                selection: selection,
                lookupContext: authoritativeLookupContext,
                contextKey: key,
                expectedBaseSelection: initialSelection,
                automaticCodemapDisposition: batch.automaticCodemapDisposition,
                authority: batch.authority
            ) else { continue }

            verifiedCanonicalChange = verifiedCanonicalChange || !authoritativeResult.canonicalUnchanged
            let minted = await mintReadFileAutoSelectionCoverageCertificate(
                route: routeResources,
                batch: batch,
                authoritativeResult: authoritativeResult,
                authoritativeLookupContext: authoritativeLookupContext,
                sliceRebaseFence: sliceRebaseFence,
                for: key
            )
            if minted {
                return authoritativeReadFileAutoSelectionResult(
                    changed: verifiedCanonicalChange,
                    key: key,
                    missReason: missReason
                )
            }

            let finalSelectionRevision = manager.selectionRevisionForMCP(
                workspaceID: workspaceID,
                tabID: key.tabID
            )
            guard !Task.isCancelled,
                  isReadFileAutoSelectionContextCurrent(route: routeResources, key),
                  fileManager.isSliceRebaseFenceCurrent(sliceRebaseFence),
                  let finalSelection = manager.composeTab(
                      for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: key.tabID)
                  )?.selection,
                  finalSelectionRevision >= authoritativeResult.selectionRevision,
                  MCPReadFileAutoSelectionCoordinator.authoritativeSelection(
                      authoritativeResult.persistedSelection,
                      isPreservedBy: finalSelection
                  )
            else { continue }
            if let batchIdentity,
               batchIdentity.isCovered(by: authoritativeLookupContext.physicalizeSelection(finalSelection))
            {
                let changed = verifiedCanonicalChange || finalSelection != initialSelection
                return authoritativeReadFileAutoSelectionResult(
                    changed: changed,
                    key: key,
                    missReason: missReason
                )
            }
        }

        evictReadFileAutoSelectionCoverageCertificate(for: key)
        return authoritativeReadFileAutoSelectionResult(
            changed: verifiedCanonicalChange,
            key: key,
            missReason: missReason
        )
    }

    @MainActor
    func readFileAutoSelectionContext(
        route routeResources: MCPHostRouteResources,
        for key: MCPReadFileAutoSelectionCoordinator.ContextKey
    ) -> TabContextSnapshot? {
        guard case let .bound(connectionID, _) = key.route else { return nil }
        return routeResources.runRouteBindings.tabContextByConnectionID[connectionID]
    }

    func autoSelectedFullFilePaths(route routeResources: MCPHostRouteResources) async -> [String] {
        let metadata = await captureRequestMetadata()
        let lookupRootScope = await resolveFileToolLookupContext(route: routeResources, from: metadata).rootScope
        guard let resolvedContext = try? resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "autoSelectedFullFilePaths"
        ) else { return [] }
        return await autoSelectedFullFilePaths(
            route: routeResources,
            selection: resolvedContext.snapshot.selection,
            lookupRootScope: lookupRootScope
        )
    }

    func autoSelectedFullFilePaths(
        route routeResources: MCPHostRouteResources,
        selection: StoredSelection,
        lookupRootScope: WorkspaceLookupRootScope
    ) async -> [String] {
        let selectedPaths = StoredSelectionPathNormalization.standardizedPaths(selection.selectedPaths)
        let slicedPaths = Set(StoredSelectionPathNormalization.standardizedSlices(selection.slices).keys)
        let resolved = await selectionFindFiles(atPaths: selectedPaths, lookupRootScope: lookupRootScope)
        var fullPaths: [String] = []
        for path in selectedPaths {
            guard !slicedPaths.contains(path), let file = resolved[path] else { continue }
            await fullPaths.append(prefixedRelativePath(for: file, rootScope: lookupRootScope))
        }
        return fullPaths
    }

    func enqueueFileSearchAutoSelection(
        route routeResources: MCPHostRouteResources,
        mode: SearchMode,
        contextLines: Int,
        reply: ToolResultDTOs.SearchResultDTO,
        resolvedPhysicalPaths: [String],
        metadata: RequestMetadata,
        authority: FrozenFileToolAuthority
    ) async throws -> Bool {
        let shapeEligibility = EditFlowPerf.begin(
            EditFlowPerf.Stage.Search.AutoSelect.shapeEligibility,
            EditFlowPerf.Dimensions(searchMode: mode.rawValue, contextLines: contextLines)
        )
        guard AutoSliceSelection.shouldSliceFileSearch(mode: mode, contextLines: contextLines) else {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Search.AutoSelect.shapeEligibility,
                shapeEligibility,
                EditFlowPerf.Dimensions(outcome: "skippedShape", searchMode: mode.rawValue, contextLines: contextLines)
            )
            return false
        }
        guard !reply.contentMatchGroups.isEmpty else {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Search.AutoSelect.shapeEligibility,
                shapeEligibility,
                EditFlowPerf.Dimensions(outcome: "skippedEmpty", searchMode: mode.rawValue, contextLines: contextLines)
            )
            return false
        }
        EditFlowPerf.end(
            EditFlowPerf.Stage.Search.AutoSelect.shapeEligibility,
            shapeEligibility,
            EditFlowPerf.Dimensions(outcome: "eligible", searchMode: mode.rawValue, contextLines: contextLines)
        )

        let agentEligibility = EditFlowPerf.begin(EditFlowPerf.Stage.Search.AutoSelect.agentEligibility)
        guard let connectionID = metadata.connectionID else {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Search.AutoSelect.agentEligibility,
                agentEligibility,
                EditFlowPerf.Dimensions(outcome: "missingConnection")
            )
            throw MCPError.invalidParams("file_search auto-selection requires an admitted MCP connection")
        }
        let purpose: MCPRunPurpose = if let capturedPurpose = metadata.runPurpose {
            capturedPurpose
        } else {
            await ServerNetworkManager.shared.runPurpose(for: connectionID)
        }
        let resolvedContext: ResolvedTabContextSnapshot
        do {
            resolvedContext = try resolveTabContextSnapshot(
                route: routeResources,
                from: metadata,
                toolName: "enqueueFileSearchAutoSelection"
            )
        } catch {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Search.AutoSelect.agentEligibility,
                agentEligibility,
                EditFlowPerf.Dimensions(outcome: "invalidContext")
            )
            throw error
        }
        if resolvedContext.isRunlessOneShotHint {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Search.AutoSelect.agentEligibility,
                agentEligibility,
                EditFlowPerf.Dimensions(outcome: "oneShotHint")
            )
            return false
        }
        let shouldApply = AutoSliceSelection.shouldApply(
            purpose: purpose,
            hasVirtualContext: true
        )
        EditFlowPerf.end(
            EditFlowPerf.Stage.Search.AutoSelect.agentEligibility,
            agentEligibility,
            EditFlowPerf.Dimensions(outcome: shouldApply ? "eligible" : "ineligible")
        )
        guard shouldApply else { return false }

        let mutation = EditFlowPerf.begin(EditFlowPerf.Stage.Search.AutoSelect.mutation)
        let entries = AutoSliceSelection.searchEntries(from: reply.contentMatchGroups).map { entry in
            WorkspaceSelectionSliceInput(path: entry.path, ranges: entry.ranges)
        }
        guard !entries.isEmpty else {
            EditFlowPerf.end(
                EditFlowPerf.Stage.Search.AutoSelect.mutation,
                mutation,
                EditFlowPerf.Dimensions(outcome: "skippedEmpty")
            )
            return false
        }
        let intent = MCPReadFileAutoSelectionCoordinator.Intent.slices(
            entries: entries,
            automaticCodemapDisposition: .preserve
        )
        let coverageIdentity = MCPReadFileAutoSelectionCoordinator.CoverageIdentity(
            intent: intent,
            resolvedPaths: resolvedPhysicalPaths
        )
        let key = try readFileAutoSelectionContextKey(resolvedContext: resolvedContext, metadata: metadata)
        let accepted = readFileAutoSelectionCoordinator(route: routeResources).enqueue(
            intent: intent,
            authority: authority,
            coverageIdentity: coverageIdentity,
            for: key
        )
        #if DEBUG
            setDebugFileSearchAutoSelectionTrace(DebugFileSearchAutoSelectionTrace(
                contentGroupCount: reply.contentMatchGroups.count,
                logicalEntryCount: entries.count,
                resolvedPhysicalPathCount: resolvedPhysicalPaths.count,
                hasCoverageIdentity: coverageIdentity != nil,
                accepted: accepted
            ))
        #endif
        EditFlowPerf.end(
            EditFlowPerf.Stage.Search.AutoSelect.mutation,
            mutation,
            EditFlowPerf.Dimensions(outcome: accepted ? "enqueued" : "invalidated")
        )
        return accepted
    }

    private func applySelectionSlices(
        route routeResources: MCPHostRouteResources,
        entries: [WorkspaceSelectionSliceInput],
        mode: SliceMutationMode
    ) async throws -> MCPSelectionSlicesMutationResult {
        do {
            let metadata = await captureRequestMetadata()
            let lookupContext = await resolveFileToolLookupContext(route: routeResources, from: metadata)
            let lookupRootScope = lookupContext.rootScope
            let resolvedContext = try resolveTabContextSnapshot(
                route: routeResources,
                from: metadata,
                toolName: "applySelectionSlices"
            )
            return try await applySelectionSlicesVirtual(
                route: routeResources,
                resolvedContext: resolvedContext,
                metadata: metadata,
                entries: entries,
                mode: mode,
                lookupRootScope: lookupRootScope
            )
        } catch let sliceError as MCPSelectionSliceError {
            switch sliceError {
            case .workspaceUnavailable:
                throw MCPError.internalError(sliceError.localizedDescription)
            case .noWorkspaceLoaded:
                throw MCPError.invalidParams(sliceError.localizedDescription)
            }
        } catch let mcpError as MCPError {
            throw mcpError
        } catch {
            throw MCPError.internalError("Failed to update selection slices: \(error.localizedDescription)")
        }
    }

    @MainActor
    func computeSelectionSlicesVirtual(
        base: StoredSelection,
        entries: [WorkspaceSelectionSliceInput],
        mode: SliceMutationMode,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> (selection: StoredSelection, result: MCPSelectionSlicesMutationResult, mutated: Bool) {
        await mutateStoredSelectionSlices(
            base: base,
            entries: entries,
            mode: mode,
            lookupRootScope: lookupRootScope
        )
    }

    private func applySelectionSlicesVirtual(
        route routeResources: MCPHostRouteResources,
        resolvedContext: ResolvedTabContextSnapshot,
        metadata: RequestMetadata,
        entries: [WorkspaceSelectionSliceInput],
        mode: SliceMutationMode,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async throws -> MCPSelectionSlicesMutationResult {
        var resolvedContext = resolvedContext
        let computed = await computeSelectionSlicesVirtual(
            base: resolvedContext.snapshot.selection,
            entries: entries,
            mode: mode,
            lookupRootScope: lookupRootScope
        )
        if computed.mutated {
            resolvedContext.snapshot.selection = computed.selection
            let verification = await persistResolvedTabContextSnapshot(route: routeResources, resolvedContext, metadata: metadata, mutated: true)
            _ = try MCPSelectionToolProvider.requireCanonicalSelection(
                verification,
                requested: computed.selection,
                tabID: resolvedContext.snapshot.tabID,
                operation: "selection slice update",
                recovery: "Retry the selection slice mutation for the same context_id before continuing."
            )
        }
        return computed.result
    }

    /// Root-aware path helpers (useful for multi-root disambiguation)
    func prefixedRelativePath(
        for file: WorkspaceFileRecord,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> String {
        let roots = await promptVM.workspaceFileContextStore.rootRefs(scope: rootScope)
        guard let root = roots.first(where: { $0.id == file.rootID }) else { return file.standardizedFullPath }
        return ClientPathFormatter.displayPath(root: root, relativePath: file.standardizedRelativePath, visibleRoots: roots)
    }

    nonisolated static func prefixedRelativePath(forPath path: String, rootRefs: [WorkspaceRootRef]) -> String {
        ClientPathFormatter.displayAbsolutePath(fullPath: path, visibleRoots: rootRefs)
    }

    nonisolated static func mcpDisplayPath(
        forPath path: String,
        visibleRoots: [WorkspaceRootRef],
        allRoots: [WorkspaceRootRef]
    ) -> String {
        let visible = ClientPathFormatter.displayAbsolutePath(fullPath: path, visibleRoots: visibleRoots)
        if visible != StandardizedPath.absolute(path) { return visible }
        return ClientPathFormatter.displayAbsolutePath(fullPath: path, visibleRoots: allRoots)
    }

    nonisolated static func makeCachedMCPDisplayPathResolver(
        visibleRoots: [WorkspaceRootRef],
        allRoots: [WorkspaceRootRef]
    ) -> (String) -> String {
        var cache: [String: String] = [:]
        return { rawPath in
            // Search results already carry full paths, so the raw full path is a
            // root-safe cache identity without adding an extra standardization pass.
            if let cached = cache[rawPath] {
                return cached
            }
            let result = mcpDisplayPath(forPath: rawPath, visibleRoots: visibleRoots, allRoots: allRoots)
            cache[rawPath] = result
            return result
        }
    }

    /// Builds a helpful error message for selection failures, including loaded roots and path hints.
    func makeSelectionHintError(
        paths: [String],
        operation: String,
        lookupContext: WorkspaceLookupContext = .visibleWorkspace
    ) async -> String {
        let trimmed = paths.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let roots = await promptVM.workspaceFileContextStore.rootRefs(scope: lookupContext.rootScope)
        if roots.isEmpty {
            return "No workspace is currently loaded in this window. Use the 'manage_workspaces' tool with action: 'list' to see available workspaces, then action: 'switch' to load one."
        }

        let displayRoots = lookupContext.bindingProjection?.visibleLogicalRootRefs ?? roots
        let rootSummaries = displayRoots.map { "\($0.name) → \($0.fullPath)" }.joined(separator: "; ")

        var outside: [String] = []
        for path in trimmed where path.hasPrefix("/") {
            let standardized = StandardizedPath.absolute(lookupContext.translateInputPath(path))
            let under = roots.contains {
                standardized == $0.standardizedFullPath
                    || StandardizedPath.isDescendant(standardized, of: $0.standardizedFullPath)
            }
            if !under { outside.append(path) }
        }

        var lines: [String] = []
        lines.append("No provided paths matched any files or folders for '\(operation)'.")
        lines.append("Loaded roots: \(rootSummaries)")
        lines.append("Provide either: (a) Root-name + relative path (e.g., 'Root/Sub/Path.swift'), or (b) a full absolute path under a loaded root.")
        if !outside.isEmpty {
            let sample = outside.prefix(2).joined(separator: ", ")
            lines.append("Not under any loaded root: \(sample)")
        }
        return lines.joined(separator: " ")
    }

    func resolveSelectedFilesForCodeStructure(
        route routeResources: MCPHostRouteResources,
        metadata: RequestMetadata,
        lookupContext: WorkspaceLookupContext,
        maximumSeedCount: Int
    ) async throws -> [WorkspaceFileRecord] {
        precondition(maximumSeedCount > 0)
        try Task.checkCancellation()
        let resolved = try resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: MCPWindowToolName.getCodeStructure
        )
        return try await MCPCodeStructureRead.resolveSelectedFiles(
            selection: resolved.snapshot.selection,
            store: promptVM.workspaceFileContextStore,
            lookupContext: lookupContext,
            maximumSeedCount: maximumSeedCount,
            recordVisited: recordCodeStructureSeedsVisited
        )
    }

    func resolveFilesForCodeStructure(
        paths: [String],
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        maximumSeedCount: Int
    ) async throws -> [WorkspaceFileRecord] {
        try await MCPCodeStructureRead.resolveFiles(
            paths: paths,
            store: promptVM.workspaceFileContextStore,
            lookupRootScope: lookupRootScope,
            maximumSeedCount: maximumSeedCount,
            recordVisited: recordCodeStructureSeedsVisited
        )
    }

    private func recordCodeStructureSeedsVisited(_ count: Int) {
        #if DEBUG
            codeStructureUniqueSeedCandidatesVisitedForTesting += count
        #endif
    }

    func buildCodeStructureDTO(
        fromRecords files: [WorkspaceFileRecord],
        request: WorkspaceCodemapStructureRequest,
        includePathNotFoundIssue: Bool,
        requestedPaths: [String] = [],
        lookupContext: WorkspaceLookupContext = .visibleWorkspace
    ) async throws -> ToolResultDTOs.CodeStructureReplyDTO {
        try Task.checkCancellation()
        #if DEBUG
            lastCodeStructureRequestForTesting = request
        #endif
        return try await MCPCodeStructureRead.buildReply(
            fromRecords: files, request: request, includePathNotFoundIssue: includePathNotFoundIssue,
            requestedPaths: requestedPaths, lookupContext: lookupContext,
            store: promptVM.workspaceFileContextStore, codeMapsDisabled: promptVM.codeMapsGloballyDisabled,
            presentationWillStart: {
                #if DEBUG
                    await MainActor.run {
                        self.codeStructureCoordinatorInvocationsForTesting += 1
                    }
                #endif
            }
        )
    }

    func readSelectedAuthorizedGitArtifact(
        route routeResources: MCPHostRouteResources,
        requestedPath: String,
        translatedLookupPath: String,
        startLine1Based: Int?,
        lineCount: Int?,
        metadata: RequestMetadata,
        lookupContext: WorkspaceLookupContext,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO? = nil
    ) async throws -> ToolResultDTOs.ReadFileReply? {
        guard Self.shouldAttemptSelectedGitArtifactRead(
            requestedPath: requestedPath,
            translatedLookupPath: translatedLookupPath
        ) else { return nil }

        guard var resolvedContext = try? resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: MCPWindowToolName.readFile
        ) else { return nil }

        resolvedContext.snapshot = await stabilizedVirtualContext(for: resolvedContext.snapshot)
        let context = resolvedContext.snapshot
        let reviewGitContext = await promptVM.freezePromptGitReviewContext(
            workspaceID: context.workspaceID,
            tabID: context.tabID,
            sessionID: context.activeAgentSessionID,
            bindings: context.worktreeBindings,
            base: "HEAD"
        )
        let targetsGitData = isGitDataArtifactRequest(
            requestedPath,
            resolvedPath: translatedLookupPath,
            capability: reviewGitContext.artifactCapability
        )
        guard let capability = reviewGitContext.artifactCapability else {
            if targetsGitData {
                throw MCPError.invalidParams(
                    "Cannot read '\(requestedPath)'. Git-data artifacts must already be selected and authorized."
                )
            }
            return nil
        }

        let physicalSelection = lookupContext.physicalizeSelection(context.selection)
        let authorization = await SelectedGitDiffArtifactAuthorizationService().authorize(
            SelectedGitArtifactAuthorizationRequest(
                physicalSelection: physicalSelection,
                capability: capability,
                store: promptVM.workspaceFileContextStore
            )
        )
        let requestedCandidates = Set([requestedPath, translatedLookupPath].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        })
        guard let entry = authorization.entries.first(where: { entry in
            let absolutePath = entry.file.standardizedFullPath
            return requestedCandidates.contains(absolutePath)
                || authorization.displayAliasesByAbsolutePath[absolutePath]
                .map(requestedCandidates.contains) == true
        }),
            let content = entry.loadedContent,
            let displayPath = authorization.displayAliasesByAbsolutePath[entry.file.standardizedFullPath]
        else {
            if targetsGitData {
                throw MCPError.invalidParams(
                    "Cannot read '\(requestedPath)'. Git-data artifacts must already be selected and authorized."
                )
            }
            return nil
        }

        let preparedContent = await WorkspaceInteractiveReadProcessor.prepareOffActor(content)
        do {
            let preparedReply = try await MCPReadFileToolProjection.makeReply(
                preparedContent: preparedContent,
                startLine1Based: startLine1Based,
                lineCount: lineCount,
                displayPath: displayPath,
                worktreeScope: worktreeScope
            )
            return preparedReply.reply
        } catch WorkspaceInteractiveReadRangeError.limitWithNegativeStart {
            throw MCPError.invalidParams("limit parameter is not allowed with negative start_line. Use start_line=-N to read the last N lines.")
        } catch WorkspaceInteractiveReadRangeError.zeroStart {
            throw MCPError.invalidParams("start_line must be positive (1-based) or negative (tail-like behavior)")
        }
    }

    private nonisolated static func shouldAttemptSelectedGitArtifactRead(
        requestedPath: String,
        translatedLookupPath: String
    ) -> Bool {
        // Advertised aliases retain the `_git_data/` prefix and absolute artifacts retain
        // the same path component, so ordinary reads never need selected-artifact authorization.
        [requestedPath, translatedLookupPath]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains {
                $0 == "_git_data"
                    || $0.hasPrefix("_git_data/")
                    || $0.contains("/_git_data/")
            }
    }

    #if DEBUG
        nonisolated static func shouldAttemptSelectedGitArtifactReadForTesting(
            requestedPath: String,
            translatedLookupPath: String
        ) -> Bool {
            shouldAttemptSelectedGitArtifactRead(
                requestedPath: requestedPath,
                translatedLookupPath: translatedLookupPath
            )
        }
    #endif

    private func isGitDataArtifactRequest(
        _ requestedPath: String,
        resolvedPath: String,
        capability: SelectedGitArtifactCapability?
    ) -> Bool {
        let candidates = [requestedPath, resolvedPath].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if candidates.contains(where: {
            $0 == "_git_data"
                || $0.hasPrefix("_git_data/")
                || $0.contains("/_git_data/")
        }) {
            return true
        }
        guard let rootPath = capability?.gitDataRoot.standardizedFullPath else { return false }
        return candidates.contains {
            $0 == rootPath || StandardizedPath.isDescendant($0, of: rootPath)
        }
    }

    func readFile(
        input: WorkspaceExactFileInput,
        startLine1Based: Int? = nil,
        lineCount: Int? = nil,
        lookupContext: WorkspaceLookupContext = .visibleWorkspace,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO? = nil
    ) async throws -> MCPAppFileReadResult {
        try await MCPWorkspaceFileRead.readStoreFile(
            input: input, startLine1Based: startLine1Based, lineCount: lineCount,
            lookupContext: lookupContext, store: promptVM.workspaceFileContextStore,
            worktreeScope: worktreeScope,
            workspaceMessage: { [weak self] path in
                await self?.workspaceContextMessage(forOperation: "read file", path: path) ?? "Workspace authority unavailable."
            }
        )
    }

    /// Performs a file action (create, delete, or move/rename)
    func performFileAction(
        route routeResources: MCPHostRouteResources,
        action: String,
        path: String,
        content: String? = nil,
        newPath: String? = nil,
        ifExists: String? = nil,
        operationID: String
    ) async throws -> MCPFileActionMutationAcknowledgement {
        try Task.checkCancellation()
        await MCPToolExecutionHandlerPhaseContext.report(.fileActionsPreMutationChecks)
        // Enforce workspace presence in multi-window mode
        try await requireWorkspaceForTool(MCPWindowToolName.fileActions)
        try Task.checkCancellation()
        let metadata = await captureRequestMetadata()
        let (resolvedContext, lookupContext) = try await resolveMutationFileToolContext(
            route: routeResources,
            from: metadata,
            toolName: MCPWindowToolName.fileActions
        )
        if let failure = MCPMutationRetryableFailure.unresolvedRouteFailure(
            for: resolvedContext.snapshot
        ) {
            throw failure
        }
        return try await fileActionExecution.perform(
            action: action, path: path, content: content, newPath: newPath, ifExists: ifExists,
            operationID: operationID, lookupContext: lookupContext
        ) { change in
            guard case let .created(file) = change else { return nil }
            return await self.selectCreatedFile(route: routeResources, file, resolvedContext: resolvedContext, metadata: metadata, lookupContext: lookupContext)
        }
    }

    private var fileActionExecution: MCPFileActionExecution {
        .init(store: promptVM.workspaceFileContextStore, selectionCoordinator: selectionCoordinator, mapError: { error, action, path in
            await self.mapFileManagerErrorToMCP(error, action: action, path: path)
        })
    }

    func resolvedDefaultOracleExportPath(mode: String, chatID: String?, destination: OracleExportDestination) throws -> String {
        try GeneratedOracleExportFileWriter(store: promptVM.workspaceFileContextStore).resolvedDefaultOracleExportPath(mode: mode, chatID: chatID, destination: destination)
    }

    static func makeOracleExportDestination(workspace: WorkspaceModel?, windowID: Int, tabID: UUID?, lookupContext: WorkspaceLookupContext = .visibleWorkspace) throws -> OracleExportDestination {
        guard let workspace else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: no active workspace is available.")
        }
        return try GeneratedOracleExportFileWriter.makeOracleExportDestination(workspaceID: workspace.id, repoPaths: workspace.repoPaths, windowID: windowID, tabID: tabID, lookupContext: lookupContext)
    }

    func writeGeneratedOracleExportFile(
        path rawPath: String,
        content: String,
        destination: OracleExportDestination
    ) async throws -> String {
        try await GeneratedOracleExportFileWriter(store: promptVM.workspaceFileContextStore).write(
            path: rawPath,
            content: content,
            destination: destination
        )
    }

    /// Writes prompt export content inside an admitted workspace root; external destinations fail closed.
    func writePromptExportFile(
        path rawPath: String,
        content: String,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        mutationRootMappings: [DomainMutationPhysicalRootMapping]
    ) async throws -> WorkspaceFileWriteDestination {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedPath = (trimmed as NSString).expandingTildeInPath
        let standardizedPath = (expandedPath as NSString).standardizingPath
        let resolvedPath = expandedPath.hasPrefix("/") ? standardizedPath : trimmed

        if resolvedPath.hasPrefix("/") {
            let roots = await promptVM.workspaceFileContextStore.rootRefs(scope: lookupRootScope)
            guard roots.contains(where: { StandardizedPath.isDescendant(resolvedPath, of: $0.standardizedFullPath) }) else {
                throw MCPError.invalidParams("Protected prompt export outside a loaded workspace root is unsupported.")
            }
        }

        let receipt = try await fileActionExecution.writeFile(
            path: resolvedPath,
            content: content,
            overwrite: false,
            lookupRootScope: lookupRootScope,
            mutationRootMappings: mutationRootMappings
        )
        guard let destination = receipt.destination else {
            throw MCPError.internalError("Prompt export write completed without a destination receipt.")
        }
        return destination
    }

    // MARK: - File-tree builder for get_file_tree

    /// Uses the headless store snapshot for get_file_tree requests.
    func buildStoreBackedFileTreeResult(
        route routeResources: MCPHostRouteResources,
        mode: String,
        maxDepth: Int?,
        startPath: String?,
        lookupContext: WorkspaceLookupContext = .visibleWorkspace
    ) async throws -> (result: FileTreeResult, rootCount: Int, emptyReason: MCPStoreBackedFileTreeEmptyReason?) {
        // Keep historical mode-error precedence before resolving the physical selection.
        guard ["selected", "full", "folders", "auto"].contains(mode.lowercased()) else {
            throw MCPError.invalidParams("invalid mode: \(mode)")
        }
        let display = await MainActor.run { promptVM.filePathDisplayOption }
        let markers = await MainActor.run { !promptVM.codeMapsGloballyDisabled }
        let selection = try await storedSelectionForCurrentTabContext(route: routeResources, includeCodemapPathsWhenSelectedUsage: true)
        return try await MCPFileReadResources.build(
            store: promptVM.workspaceFileContextStore, selection: selection,
            display: display, showCodeMapMarkers: markers,
            mode: mode, maxDepth: maxDepth, startPath: startPath, lookupContext: lookupContext,
            workspaceMessage: { [self] path in await workspaceContextMessage(forOperation: MCPWindowToolName.getFileTree, path: path) }
        )
    }

    @MainActor
    func storedSelection(
        for context: TabContextSnapshot,
        includeCodemapPathsWhenSelectedUsage: Bool
    ) -> StoredSelection {
        _ = includeCodemapPathsWhenSelectedUsage
        return context.selection
    }

    @MainActor
    private func storedSelectionForCurrentTabContext(route routeResources: MCPHostRouteResources, includeCodemapPathsWhenSelectedUsage: Bool) async throws -> StoredSelection {
        let metadata = await captureRequestMetadata()
        let resolved = try resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: MCPWindowToolName.getFileTree
        )
        return storedSelection(
            for: resolved.snapshot,
            includeCodemapPathsWhenSelectedUsage: includeCodemapPathsWhenSelectedUsage
        )
    }

    // MARK: - Error handling helpers

    nonisolated static func friendlySearchErrorParts(for pattern: String, isRegex: Bool, error: SearchPatternError) -> (issue: String, suggestion: String?) {
        SearchPatternErrorFormatter.parts(for: pattern, isRegex: isRegex, error: error)
    }

    private static func friendlySearchError(for pattern: String, isRegex: Bool, error: SearchPatternError) -> String {
        let base = error.localizedDescription
        switch error {
        case .unmatchedParentheses, .unmatchedBrackets, .invalidEscape, .invalidQuantifier:
            if isRegex {
                return base + " Tip: If you intended a literal search, set interpretation=\"literal\" (or regex=false). For regex, escape special characters: \"(\" as \"\\(\", \")\" as \"\\)\". Remember JSON doubles backslashes, so \"\\(\" in regex is written as \"\\\\(\" in JSON."
            } else {
                return base + " Tip: You're in literal mode. Backslashes are matched as normal characters. If you meant a regex, set interpretation=\"regex\" (or regex=true) and escape special characters (e.g., \"\\(\")."
            }
        default:
            return base
        }
    }

    nonisolated static func sanitizeSearchScopeInputs(_ inputs: [String]) -> [String] {
        var seen = Set<String>()
        var sanitized: [String] = []
        sanitized.reserveCapacity(inputs.count)
        for input in inputs {
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                sanitized.append(trimmed)
            }
        }
        return sanitized
    }

    nonisolated static func pathFilterSuggestion(
        hadPathFilter: Bool,
        scopedFileCount: Int?
    ) -> String? {
        guard hadPathFilter, (scopedFileCount ?? 0) == 0 else { return nil }
        return "The specified path filter resolved to no files in the current workspace. Use get_file_tree to inspect the project structure and confirm the path."
    }

    private nonisolated static func parseContextAlias(_ args: [String: Value]) -> Int? {
        // Direct key "-C"
        if let alias = args["-C"] {
            if let value = alias.intValue { return value }
            if let string = alias.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int(string)
            {
                return parsed
            }
        }

        // Support variants like "-C: 2" or "-C=3"
        for (key, value) in args {
            let lower = key.lowercased()
            guard lower.hasPrefix("-c") else { continue }

            if lower == "-c" {
                if let intValue = value.intValue { return intValue }
                if let string = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let parsed = Int(string)
                {
                    return parsed
                }
                continue
            }

            var suffix = key.dropFirst(2)
            while let first = suffix.first, first == ":" || first == "=" || first == " " {
                suffix = suffix.dropFirst()
            }
            let trimmed = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int(trimmed) {
                return parsed
            }
        }

        return nil
    }

    @MainActor
    func workspaceContextMessage(forOperation op: String? = nil, path: String? = nil) async -> String {
        let roots = await promptVM.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
        if roots.isEmpty {
            return "No workspace is currently loaded in this window. Use the 'manage_workspaces' tool with action: 'list' to see available workspaces, then action: 'switch' to load one."
        }

        if let p = path, !p.isEmpty {
            let standardized = StandardizedPath.absolute((p as NSString).expandingTildeInPath)
            let underRoot = roots.contains { standardized == $0.standardizedFullPath || StandardizedPath.isDescendant(standardized, of: $0.standardizedFullPath) }
            if p.hasPrefix("/"), !underRoot {
                let rootsList = roots.map { "\($0.name) → \($0.fullPath)" }.joined(separator: "; ")
                return "The requested path '\(p)' is not inside any loaded folder in this window. Loaded roots: \(rootsList). Use the 'manage_workspaces' tool to switch to a workspace containing this path, or add the folder to the current workspace."
            }
        }

        let rootsList = roots.map { "\($0.name) → \($0.fullPath)" }.joined(separator: "; ")
        return "Loaded roots: \(rootsList)"
    }

    private func requireWorkspaceForTool(_ toolName: String) async throws {
        if await promptVM.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace).isEmpty {
            let msg = await workspaceContextMessage(forOperation: toolName, path: nil)
            throw MCPError.invalidParams(msg)
        }
    }

    @MainActor
    func mapFileManagerErrorToMCP(_ error: FileManagerError, action: String, path: String?) async -> MCPError {
        switch error {
        case let .fileSystemServiceNotFoundWithContext(context):
            return MCPError.invalidParams(context)
        default:
            let ctx = await workspaceContextMessage(forOperation: action, path: path)
            return MCPError.invalidParams(ctx)
        }
    }

    // MARK: - Tab workspace helpers

    @MainActor
    func tabWorkspaceContextMessage(forOperation op: String? = nil, path: String? = nil) async -> String {
        await workspaceContextMessage(forOperation: op, path: path)
    }

    var tabFileTreeToolName: String {
        MCPWindowToolName.getFileTree
    }

    // MARK: - Selection helpers

    func selectionFindFiles(
        atPaths paths: [String],
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> [String: WorkspaceFileRecord] {
        await promptVM.workspaceFileContextStore.lookupFiles(
            atPaths: paths,
            profile: .mcpSelection,
            rootScope: lookupRootScope
        )
    }

    var selectionCodemapAutoEnabled: Bool {
        get async {
            let selection = try? await storedSelectionForCurrentTabContext(route: routeResources, includeCodemapPathsWhenSelectedUsage: false)
            return selection?.codemapAutoEnabled ?? false
        }
    }

    func selectedFiles(route routeResources: MCPHostRouteResources) async throws -> [WorkspaceFileRecord] {
        let selection = try await storedSelectionForCurrentTabContext(route: routeResources, includeCodemapPathsWhenSelectedUsage: false)
        let paths = StoredSelectionPathNormalization.standardizedPaths(selection.selectedPaths)
        let resolved = await promptVM.workspaceFileContextStore.lookupFiles(atPaths: paths, profile: .mcpSelection, rootScope: .allLoaded)
        return paths.compactMap { resolved[$0] }
    }

    func selectionSnapshot(route routeResources: MCPHostRouteResources) async throws -> (selected: [WorkspaceFileRecord], codemap: [WorkspaceFileRecord], slices: [UUID: [LineRange]], autoEnabled: Bool) {
        let selection = try await storedSelectionForCurrentTabContext(route: routeResources, includeCodemapPathsWhenSelectedUsage: false)
        let selectedPaths = StoredSelectionPathNormalization.standardizedPaths(selection.selectedPaths)
        let manualCodemapPaths = StoredSelectionPathNormalization.standardizedPaths(
            selection.manualCodemapPaths
        )
        let resolved = await promptVM.workspaceFileContextStore.lookupFiles(
            atPaths: selectedPaths + manualCodemapPaths,
            profile: .mcpSelection,
            rootScope: .allLoaded
        )
        var sliceSnapshot: [UUID: [LineRange]] = [:]
        for (path, ranges) in StoredSelectionPathNormalization.standardizedSlices(selection.slices) {
            if let file = resolved[path] { sliceSnapshot[file.id] = ranges }
        }
        return (
            selected: selectedPaths.compactMap { resolved[$0] },
            codemap: manualCodemapPaths.compactMap { resolved[$0] },
            slices: sliceSnapshot,
            autoEnabled: selection.codemapAutoEnabled
        )
    }
}

extension MCPFrozenFileToolAuthority {
    @MainActor
    static func capture(
        lookupContext: WorkspaceLookupContext,
        rootCatalogSnapshot: WorkspaceRootCatalogSnapshot,
        store: WorkspaceFileContextStore,
        sourceIdentity: AgentWorkspaceLookupContextIdentity? = nil
    ) async throws -> MCPFrozenFileToolAuthority {
        try Task.checkCancellation()
        let lifetime: WorkspaceSessionRootLifetimeSnapshot?
        if let projection = lookupContext.bindingProjection {
            guard Set(projection.visibleLogicalRootRefs) == Set(rootCatalogSnapshot.primaryRoots) else {
                throw MCPFileToolAuthorityFailure.mismatchedProjection
            }
            lifetime = await store.sessionBoundRootScopeValidationSnapshot(
                lookupContext.rootScope,
                expectedPhysicalRoots: projection.physicalRootRefs
            )
        } else {
            lifetime = nil
        }
        let canonicalRoots = Set(rootCatalogSnapshot.primaryRoots)
        guard await Set(store.rootRefs(scope: .visibleWorkspace)) == canonicalRoots else {
            throw MCPFileToolAuthorityFailure.mismatchedProjection
        }
        try Task.checkCancellation()
        if lookupContext.bindingProjection != nil, lifetime == nil {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        if let lifetime, await !(lifetime.isCurrent()) {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        return MCPFrozenFileToolAuthority(
            lookupContext: lookupContext,
            rootCatalogSnapshot: rootCatalogSnapshot,
            sessionRootLifetimeSnapshot: lifetime,
            sourceIdentity: sourceIdentity
        )
    }

    @MainActor
    func validate(
        workspaceManager: WorkspaceManagerViewModel,
        store: WorkspaceFileContextStore
    ) async throws {
        guard rootCatalogSnapshot.workspaceID == rootCatalogSnapshot.ticket.workspaceID else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        func requireCurrentCatalog() throws {
            do {
                try workspaceManager.validateWorkspaceSearchReadiness(
                    rootCatalogSnapshot.ticket,
                    admission: .rootCatalog
                )
            } catch {
                throw MCPFileToolAuthorityFailure.superseded
            }
        }
        try requireCurrentCatalog()
        guard await Set(store.rootRefs(scope: .visibleWorkspace)) == canonicalRoots else {
            throw MCPFileToolAuthorityFailure.mismatchedProjection
        }
        if lookupContext.bindingProjection != nil {
            guard let sessionRootLifetimeSnapshot else {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            guard await sessionRootLifetimeSnapshot.isCurrent(), sessionRootLifetimeSnapshot.isGenerationCurrent() else {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
        }
        // A workspace switch can finish during either the store or the lifetime check.
        try requireCurrentCatalog()
    }

    @MainActor
    func performIfCurrent(
        workspaceManager: WorkspaceManagerViewModel,
        operation: @MainActor () throws -> Void
    ) throws -> Bool {
        if let projection = lookupContext.bindingProjection {
            guard Set(projection.visibleLogicalRootRefs) == Set(rootCatalogSnapshot.primaryRoots) else {
                throw MCPFileToolAuthorityFailure.mismatchedProjection
            }
        }

        var operationError: Error?
        do {
            try workspaceManager.validateWorkspaceSearchReadiness(
                rootCatalogSnapshot.ticket,
                admission: .rootCatalog
            )
        } catch {
            return false
        }
        if lookupContext.bindingProjection != nil {
            guard let sessionRootLifetimeSnapshot else { return false }
            let performed = sessionRootLifetimeSnapshot.performIfGenerationCurrent {
                do {
                    try operation()
                } catch {
                    operationError = error
                }
            }
            if let operationError { throw operationError }
            return performed
        } else {
            try operation()
            return true
        }
    }
}

extension MCPServerViewModel {
    /// set_model alone must not use the generic resolver's rehydration, tab binding, mirroring,
    /// or persistence. Only an already-installed exact run route may identify its caller.
    @MainActor
    func resolveAgentSessionLinkModelObserverEndpoint(
        route routeResources: MCPHostRouteResources,
        metadata: RequestMetadata,
        network: ServerNetworkManager = .shared,
        modelRouteToken: AgentSessionLinkRunCatalogRouteToken? = nil
    ) async -> DomainAgentSessionLinkEndpointIdentity? {
        guard let connectionID = metadata.connectionID,
              let route = await network.cachedModelRunRoute(connectionID: connectionID),
              metadata.windowID == route.windowID else { return nil }
        return cachedModelObserverEndpoint(
            resources: routeResources,
            connectionID: connectionID,
            route: route,
            hint: metadata.tabContextHint,
            modelRouteToken: modelRouteToken
        )
    }

    @MainActor
    func cachedModelObserverEndpoint(
        resources routeResources: MCPHostRouteResources,
        connectionID: UUID,
        route: ServerNetworkManager.CachedModelRunRoute,
        hint: TabContextHint? = nil,
        modelRouteToken: AgentSessionLinkRunCatalogRouteToken? = nil
    ) -> DomainAgentSessionLinkEndpointIdentity? {
        guard let window = WindowStatesManager.shared.modelRoutingWindow(withID: route.windowID),
              window.mcpServer === self,
              routeResources.runRouteBindings.connectionIDToRunID[connectionID] == route.runID,
              routeResources.runRouteBindings.connectionIDByRunID[route.runID] == connectionID,
              let context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
              context.runID == route.runID, context.windowID == route.windowID,
              context.workspaceID == route.workspaceID, context.tabID == route.tabID,
              hint.map({ Self.hint($0, matches: context) }) ?? true,
              let sessionID = context.activeAgentSessionID,
              let identity = window.agentModeViewModel.agentSessionLinkModelIdentity(
                  workspaceID: route.workspaceID, tabID: route.tabID, sessionID: sessionID
              ) else { return nil }
        guard let endpoint = identity.monitorEndpoint(windowID: route.windowID) else { return nil }
        if let token = modelRouteToken {
            guard token.connectionID == connectionID, token.runID == route.runID,
                  token.routingAuthorityGeneration == route.routingAuthorityGeneration,
                  token.connectionLifecycleGeneration == route.connectionLifecycleGeneration,
                  token.observerEndpoint == endpoint else { return nil }
        }
        return endpoint
    }
}
