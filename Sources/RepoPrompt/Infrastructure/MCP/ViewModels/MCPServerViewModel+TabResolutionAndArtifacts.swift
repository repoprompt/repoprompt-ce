import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

#if DEBUG
    private func tabContextLog(_ message: @autoclosure () -> String) {
        // print("[TabContext] \(message())")
    }
#else
    private func tabContextLog(_ message: @autoclosure () -> String) {}
#endif

@MainActor
extension MCPServerViewModel {
    nonisolated static func tabContextRoutingErrorMessage(
        toolName: String,
        runPurpose: MCPRunPurpose? = nil
    ) -> String {
        switch runPurpose {
        case .agentModeRun:
            return agentModeRoutingRecoveryMessage(toolName: toolName)
        case .discoverRun:
            // Discovery connections cannot call bind_context; never suggest it.
            return "No tab context is bound for \(toolName) in this Context Builder discovery run. " +
                "Retry the tool call once. If it fails again, stop and report that the RepoPrompt connection lost its Context Builder routing."
        case .unknown, nil:
            break
        }
        return "No tab context is bound for \(toolName). To resolve:\n" +
            "• Call 'bind_context' with op='list' to see available windows and context_id values\n" +
            "• Call 'bind_context' with op='bind' and a context_id to bind this connection to a tab context\n" +
            "• Or pass a matching explicit tab context hint for this tool call"
    }

    private nonisolated static func agentModeRoutingRecoveryMessage(toolName: String) -> String {
        "RepoPrompt could not route \(toolName) to the active Agent Mode run. " +
            "Retry the tool call once. If it fails again, tell the user the RepoPrompt connection failed and ask them to restart this Agent Mode run."
    }

    static func hint(_ hint: MCPTabContextHint, matches context: MCPTabContextSnapshot) -> Bool {
        guard hint.tabID == context.tabID else { return false }
        if let workspaceID = hint.workspaceID, context.workspaceID != workspaceID { return false }
        if let windowID = hint.windowID, context.windowID != windowID { return false }
        return true
    }

    @MainActor
    private func resolveRunHandoverIfPossible(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        clientName: String?,
        providedWindowID: Int?
    ) -> MCPTabContextSnapshot? {
        guard let runID = routeResources.runRouteBindings.connectionIDToRunID[connectionID],
              let previousConnection = routeResources.runRouteBindings.connectionIDByRunID[runID],
              previousConnection != connectionID,
              let existing = routeResources.runRouteBindings.tabContextByConnectionID[previousConnection]
        else {
            return nil
        }

        if let windowID = providedWindowID {
            routeResources.runRouteBindings.presentationWindowByConnection[connectionID] = routeResources.runRouteBindings.presentationWindowByConnection[connectionID] ?? windowID
            guard existing.windowID == windowID else {
                tabContextLog("resolveTabContext handover skipped (window mismatch) runID=\(runID) prevWindow=\(existing.windowID) newWindow=\(windowID)")
                return nil
            }
        }

        routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: previousConnection)
        routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: connectionID)
        fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(previousConnection))
        supersedePendingFileToolLookupContextResolution(route: routeResources, connectionID: previousConnection)
        routeResources.runRouteBindings.tabContextByConnectionID.removeValue(forKey: previousConnection)
        invalidateReadFileAutoSelection(route: routeResources, connectionID: previousConnection, context: existing)
        endMirroringForConnection(route: routeResources, previousConnection)
        routeResources.runRouteBindings.connectionIDToRunID.removeValue(forKey: previousConnection)
        routeResources.runRouteBindings.presentationWindowByConnection.removeValue(forKey: previousConnection)

        var rebound = existing
        activateReadFileAutoSelection(route: routeResources, &rebound)
        routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = rebound
        routeResources.runRouteBindings.presentationWindowByConnection[connectionID] = rebound.windowID
        let mappingOK = registerRunIDMapping(route: routeResources, connectionID: connectionID, runID: runID, windowID: rebound.windowID)
        if let clientName { recordLastContext(route: routeResources, clientName: clientName, context: rebound) }
        beginMirroringForConnection(route: routeResources, connectionID, context: rebound)
        tabContextLog("resolveTabContext handover: runID=\(runID) \(previousConnection) -> \(connectionID) mappingOK=\(mappingOK) window=\(providedWindowID?.description ?? "nil")")
        return rebound
    }

    @MainActor
    func resolveTabContext(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID?,
        clientName: String?,
        providedWindowID: Int?,
        explicitHint: MCPTabContextHint? = nil,
        toolName: String = "unknown",
        runPurpose: MCPRunPurpose? = nil,
        startMirroring: Bool = true
    ) throws -> MCPTabContextResolution {
        try MCPToolEffectAdmission.checkCurrent()
        // Prefer the network's window, then the connection's existing mapping.
        var resolvedWindowID = providedWindowID
        if resolvedWindowID == nil, let cid = connectionID, let mapped = routeResources.runRouteBindings.presentationWindowByConnection[cid] {
            resolvedWindowID = mapped
            tabContextLog("resolveTabContext used stored window mapping for connectionID=\(cid) window=\(mapped)")
        }

        // 1) Existing bound tab-context snapshot for this connection is authoritative only
        // when it is compatible with any current run hint and the requested policy.
        if let connectionID, let bound = routeResources.runRouteBindings.tabContextByConnectionID[connectionID] {
            let requiredRunID = routeResources.runRouteBindings.connectionIDToRunID[connectionID]
            let boundMatchesRunHint = requiredRunID.map { bound.runID == $0 } ?? true
            let boundIsAuthoritative = bound.runID != nil || bound.explicitlyBound
            if !boundMatchesRunHint || !boundIsAuthoritative {
                let shouldPreserveRunHint = requiredRunID != nil && bound.runID == nil
                tabContextLog("resolveTabContext released non-authoritative binding connectionID=\(connectionID) boundRun=\(bound.runID?.uuidString ?? "nil") requiredRun=\(requiredRunID?.uuidString ?? "nil") explicit=\(bound.explicitlyBound) preserveRunHint=\(shouldPreserveRunHint)")
                releaseBinding(route: routeResources, connectionID: connectionID, preserveConnectionRunIDMapping: shouldPreserveRunHint)
            } else if shouldKeepBinding(
                route: routeResources,
                connectionID: connectionID,
                clientName: clientName,
                providedWindowID: resolvedWindowID,
                bound: bound
            ) {
                if let explicitHint, !Self.hint(explicitHint, matches: bound) {
                    var conflicts: [String] = []
                    if explicitHint.tabID != bound.tabID {
                        conflicts.append("context_id hint=\(explicitHint.tabID), bound=\(bound.tabID)")
                    }
                    if let workspaceID = explicitHint.workspaceID, workspaceID != bound.workspaceID {
                        conflicts.append(
                            "workspace_id hint=\(workspaceID), bound=\(bound.workspaceID?.uuidString ?? "none")"
                        )
                    }
                    if let windowID = explicitHint.windowID, windowID != bound.windowID {
                        conflicts.append("window_id hint=\(windowID), bound=\(bound.windowID)")
                    }
                    throw MCPError.invalidParams(
                        "Explicit tab context hint for \(toolName) conflicts with this connection's authoritative " +
                            "tab-context binding: \(conflicts.joined(separator: "; ")); clear or intentionally rebind " +
                            "the connection before targeting a different tab context."
                    )
                }
                if let hinted = resolvedWindowID {
                    if let existing = routeResources.runRouteBindings.presentationWindowByConnection[connectionID], existing != hinted {
                        tabContextLog("resolveTabContext ignoring mismatched window hint for bound connectionID=\(connectionID) existing=\(existing) hinted=\(hinted)")
                    } else if routeResources.runRouteBindings.presentationWindowByConnection[connectionID] == nil {
                        routeResources.runRouteBindings.presentationWindowByConnection[connectionID] = hinted
                    }
                }
                if startMirroring {
                    beginMirroringForConnection(route: routeResources, connectionID, context: bound)
                }
                tabContextLog("resolveTabContext using bound context connectionID=\(connectionID) runID=\(bound.runID?.uuidString ?? "nil") tab=\(bound.tabID)")
                let source: MCPTabContextSnapshotSource = bound.runID == nil ? .explicitBinding : .runInstall
                return .tabContextSnapshot(bound, source: source)
            } else {
                tabContextLog("resolveTabContext released stale binding connectionID=\(connectionID) tab=\(bound.tabID) window=\(bound.windowID)")
                releaseBinding(route: routeResources, connectionID: connectionID)
            }
        }

        // 2) Exact runID handover from a replaced connection.
        if let connectionID,
           let handedOver = resolveRunHandoverIfPossible(
               route: routeResources,
               connectionID: connectionID,
               clientName: clientName,
               providedWindowID: resolvedWindowID
           )
        {
            if let explicitHint, !Self.hint(explicitHint, matches: handedOver) {
                throw MCPError.invalidParams("Explicit tab context hint for \(toolName) conflicts with the active run-scoped tab context. Hint tab: \(explicitHint.tabID); run tab: \(handedOver.tabID).")
            }
            return .tabContextSnapshot(handedOver, source: .runHandover)
        }

        // 3) Explicit one-shot tab/context hint, allowed when no binding exists.
        if let explicitHint {
            let hintWindowID = explicitHint.windowID ?? resolvedWindowID ?? routeResources.identity.routeID
            let snapshot = try makeTabContextSnapshot(
                tabID: explicitHint.tabID,
                workspaceID: explicitHint.workspaceID,
                windowID: hintWindowID,
                runID: connectionID.flatMap { routeResources.runRouteBindings.connectionIDToRunID[$0] },
                explicitlyBound: false,
                captureActiveUIState: true,
                flushActiveSelection: true
            )
            tabContextLog("resolveTabContext using explicit one-shot hint tool=\(toolName) tab=\(snapshot.tabID) window=\(snapshot.windowID)")
            return .tabContextSnapshot(snapshot, source: .explicitHint)
        }

        // 4) Exact pending run-scoped context. This consumes pending only when the
        // connection already carries a runID hint; runless FIFO pending binding is not supported.
        if let connectionID,
           routeResources.runRouteBindings.connectionIDToRunID[connectionID] != nil,
           let clientName,
           let windowID = resolvedWindowID,
           let context = bindPendingContextToConnection(route: routeResources, clientName: clientName, windowID: windowID, connectionID: connectionID)
        {
            tabContextLog("resolveTabContext bound exact pending run context connectionID=\(connectionID) clientName=\(clientName) runID=\(context.runID?.uuidString ?? "nil") tab=\(context.tabID)")
            return .tabContextSnapshot(context, source: .pendingRunScoped)
        }

        // The final runtime never infers domain context from a mutable active tab.
        throw MCPError.invalidParams(Self.tabContextRoutingErrorMessage(toolName: toolName, runPurpose: runPurpose))
    }

    @MainActor
    func contextForCurrentRequest(route routeResources: MCPHostRouteResources, toolName: String) async throws -> (UUID, MCPTabContextSnapshot) {
        guard let connectionID = MCPInvocationContextBridge.current?.connectionID else {
            throw MCPError.invalidParams("No active connection for \(toolName)")
        }
        let invocationContext = try service.captureInvocationContext(
            toolName: toolName,
            expectedWindowID: routeResources.identity.routeID
        )
        let metadata = invocationContext.metadata
        let purpose = metadata.runPurpose

        do {
            let resolution = try resolveTabContext(
                route: routeResources,
                from: metadata,
                toolName: toolName
            )
            guard case let .tabContextSnapshot(context, _) = resolution else {
                throw MCPError.invalidParams(Self.tabContextRoutingErrorMessage(toolName: toolName, runPurpose: purpose))
            }
            routeResources.runRouteBindings.presentationWindowByConnection[connectionID] = context.windowID
            beginMirroringForConnection(route: routeResources, connectionID, context: context)
            return (connectionID, context)
        } catch {
            if purpose == .agentModeRun {
                throw MCPError.invalidParams(Self.tabContextRoutingErrorMessage(
                    toolName: toolName,
                    runPurpose: purpose
                ))
            }
            throw error
        }
    }

    @MainActor
    func requireCurrentTabContext(route routeResources: MCPHostRouteResources, toolName: String) async throws -> MCPTabContextSnapshot {
        let (_, context) = try await contextForCurrentRequest(route: routeResources, toolName: toolName)
        return context
    }

    @MainActor
    func requireCurrentGitRead(route routeResources: MCPHostRouteResources, read: MCPWindowGitRead) throws {
        try Task.checkCancellation()
        let catalog = read.authority.rootCatalogSnapshot
        guard fileToolRootCatalogTicketIsCurrent(catalog.ticket),
              read.authority.sessionRootLifetimeSnapshot?.isGenerationCurrent() != false
        else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        if let routed = read.routed {
            guard routed.snapshot.workspaceID == catalog.workspaceID,
                  routed.snapshot.fileToolAuthoritySourceIdentity == read.authority.sourceIdentity
            else { throw MCPFileToolAuthorityFailure.superseded }
        }
        try requireCurrentRepositoryRoute(route: routeResources, read: .init(
            metadata: read.metadata, routed: read.routed, activeWorkspaceID: catalog.workspaceID,
            ticket: catalog.ticket, repoPaths: read.repoPaths
        ))
    }

    /// Check the original route without resolving a replacement or installing a new binding.
    @MainActor
    func requireCurrentRepositoryRoute(route routeResources: MCPHostRouteResources, read: MCPWindowRepositoryRoute) throws {
        try Task.checkCancellation()
        let metadata = read.metadata
        let routed = read.routed
        guard !routeResources.isClosing, let manager = workspaceManager,
              manager.activeWorkspaceID == read.activeWorkspaceID,
              manager.workspaceSearchReadinessState.ticket == read.ticket
        else { throw MCPFileToolAuthorityFailure.superseded }
        let workspaceID = routed?.snapshot.workspaceID ?? read.activeWorkspaceID
        let workspace = workspaceID == read.activeWorkspaceID
            ? manager.activeWorkspace : manager.workspaces.first { $0.id == workspaceID }
        guard workspace?.repoPaths == read.repoPaths else { throw MCPFileToolAuthorityFailure.superseded }
        if routed == nil, metadata.tabContextHint != nil || metadata.runPurpose == .agentModeRun || metadata.runPurpose == .discoverRun {
            throw MCPFileToolAuthorityFailure.superseded
        }

        let connectionID = metadata.connectionID
        let bindings = routeResources.runRouteBindings
        if let connectionID {
            if let window = bindings.presentationWindowByConnection[connectionID], window != windowID {
                throw MCPFileToolAuthorityFailure.superseded
            }
            if let run = bindings.connectionIDToRunID[connectionID], run != routed?.snapshot.runID {
                throw MCPFileToolAuthorityFailure.superseded
            }
            if let bound = bindings.tabContextByConnectionID[connectionID] {
                guard let routed, !routed.isRunlessOneShotHint,
                      bound.worktreeBindingState == routed.snapshot.worktreeBindingState
                else { throw MCPFileToolAuthorityFailure.superseded }
            }
        }

        guard let routed else { return }
        let snapshot = routed.snapshot
        guard snapshot.windowID == windowID,
              let source = WorkspaceDefaultGitRepositoryElection.Snapshot.bindingSource(routed: routed, runPurpose: metadata.runPurpose),
              fileToolBindingSourceIsCurrent(source, for: snapshot),
              fileToolLookupSnapshotIsCurrent(
                  route: routeResources,
                  snapshot,
                  connectionID: fileToolAuthorityConnectionID(metadata: metadata, routed: routed)
              )
        else { throw MCPFileToolAuthorityFailure.superseded }
    }

    @MainActor
    func commitPrimaryGitArtifactsToCurrentTab(
        route routeResources: MCPHostRouteResources,
        read: MCPWindowGitRead,
        candidates: [GitDiffPublishedArtifact],
        sourceSelection: StoredSelection?
    ) async throws -> PrimaryGitArtifactCommitResult {
        // Commit against the captured tab and lookup, never the current connection's new target.
        try requireCurrentGitRead(route: routeResources, read: read)
        guard let connectionID = read.metadata.connectionID,
              let context = read.routed?.snapshot,
              let workspaceID = context.workspaceID,
              let selectionCoordinator
        else {
            throw MCPError.internalError("Canonical tab selection is unavailable for Git artifact publication")
        }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: context.tabID)
        let lookupContext = read.authority.lookupContext
        let contextSelection = sourceSelection ?? Self.logicalizeSelectionForPersistence(
            context.selection,
            lookupContext: lookupContext
        )
        var mergeResult: WorkspaceGitDiffArtifactSelectionMergeResult?
        guard let transaction = await selectionCoordinator.transformSelection(
            for: identity,
            source: .mcpTabContext,
            mirrorToUIIfActive: context.worktreeBindings.isEmpty,
            { latestSelection in
                let latestSelection = Self.logicalizeSelectionForPersistence(
                    latestSelection,
                    lookupContext: lookupContext
                )
                let commitBase = selectionForPrimaryGitArtifactCommit(
                    latestSelection: latestSelection,
                    contextSelection: contextSelection
                )
                let merged = mergePrimaryGitDiffArtifactsIntoSelection(
                    existing: commitBase,
                    candidates: candidates
                )
                mergeResult = merged
                return merged.selection
            }
        ), let mergeResult else {
            throw MCPError.internalError("Canonical tab selection could not commit Git artifacts")
        }

        guard let canonicalSelection = selectionCoordinator.selectionSnapshot(
            for: identity,
            flushPendingUIIfActive: false
        )?.selection else {
            throw MCPError.internalError("Canonical Git artifact selection disappeared after commit")
        }
        let committedRevision = workspaceManager?.selectionRevisionForMCP(
            workspaceID: workspaceID,
            tabID: context.tabID
        ) ?? transaction.revision
        let committedIdentities = Set(canonicalSelection.selectedPaths.compactMap {
            StoredSelectionPathNormalization.standardizedPath($0)
        })
        let verifiedNewlyAdded = mergeResult.newlyAddedArtifacts.filter { artifact in
            guard let identity = StoredSelectionPathNormalization.standardizedPath(artifact.absolutePath) else {
                return false
            }
            return committedIdentities.contains(identity)
        }
        guard verifiedNewlyAdded.count == mergeResult.newlyAddedArtifacts.count else {
            throw MCPError.internalError("Canonical Git artifact selection verification failed")
        }

        // Do not mirror a completed mutation into a replacement binding, even to the same tab.
        try requireCurrentGitRead(route: routeResources, read: read)
        if var latest = routeResources.runRouteBindings.tabContextByConnectionID[connectionID] {
            latest.selection = canonicalSelection
            latest.selectionRevision = committedRevision
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = latest
        }

        return PrimaryGitArtifactCommitResult(
            selection: canonicalSelection,
            selectionRevision: committedRevision,
            newlyAddedArtifacts: verifiedNewlyAdded,
            autoSelectedAliases: verifiedNewlyAdded.compactMap(\.clientAlias)
        )
    }

    @MainActor
    func replaceAdvertisedGitArtifactsForCurrentTab(
        route routeResources: MCPHostRouteResources,
        read: MCPWindowGitRead,
        artifacts: [GitDiffPublishedArtifact],
        expectedSelectionRevision: UInt64?
    ) async throws -> MCPGitArtifactAdvertisementSnapshot {
        try requireCurrentGitRead(route: routeResources, read: read)
        guard let connectionID = read.metadata.connectionID,
              let context = read.routed?.snapshot,
              let workspaceID = context.workspaceID
        else {
            throw MCPError.internalError("Git artifact advertisement requires a connection, workspace and tab")
        }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: context.tabID)
        let generation = gitArtifactAdvertisementRegistry.generation(for: identity)
        // A late failure may revoke only the grant it observed, never a newer reply's aliases.
        var advertised = false
        defer {
            if !advertised, let generation,
               (try? requireCurrentGitRead(route: routeResources, read: read)) != nil,
               gitArtifactAdvertisementContextIsCurrent(
                   route: routeResources, connectionID: connectionID,
                   expected: context, expectedSelectionRevision: expectedSelectionRevision
               )
            {
                gitArtifactAdvertisementRegistry.invalidate(identity: identity, generation: generation)
            }
        }
        let reviewContext = await promptVM.freezePromptGitReviewContext(
            workspaceID: workspaceID,
            tabID: context.tabID,
            sessionID: context.activeAgentSessionID,
            bindings: context.worktreeBindings,
            base: "HEAD"
        )
        guard let capability = reviewContext.artifactCapability else {
            throw MCPError.internalError("Git artifact capability is unavailable for advertisement")
        }
        let advertisedArtifacts = artifacts.filter {
            $0.selectionDisposition == .primaryAutoSelect
                || $0.selectionDisposition == .advertisedSelectable
        }
        let rootPath = capability.gitDataRoot.standardizedFullPath
        var advertisedPaths: [String] = []
        var seenPaths = Set<String>()
        for artifact in advertisedArtifacts {
            guard let alias = artifact.clientAlias,
                  alias == "_git_data/\(artifact.gitDataRelativePath)",
                  alias.hasPrefix("_git_data/"),
                  GitDiffArtifactPathPolicy.isSafeRelativeArtifactPath(artifact.gitDataRelativePath),
                  artifact.absolutePath == StandardizedPath.join(
                      standardizedRoot: rootPath,
                      standardizedRelativePath: artifact.gitDataRelativePath
                  )
            else {
                throw MCPError.internalError(
                    "Git artifact advertisement contains an invalid selectable alias"
                )
            }
            if seenPaths.insert(artifact.absolutePath).inserted {
                advertisedPaths.append(artifact.absolutePath)
            }
        }

        let authorization = await SelectedGitDiffArtifactAuthorizationService().authorizeExactPaths(
            ExactSelectedGitArtifactAuthorizationRequest(
                exactAbsolutePaths: advertisedPaths,
                capability: capability,
                store: promptVM.workspaceFileContextStore
            )
        )
        let dispositions = authorization.dispositionsByAbsolutePath
        for artifact in advertisedArtifacts {
            guard let disposition = dispositions[artifact.absolutePath] else {
                throw MCPError.internalError(
                    "Git artifact advertisement authorization returned no disposition for \(artifact.clientAlias ?? "_git_data/<invalid>")"
                )
            }
            if case .authorized = disposition {
                continue
            }
            let diagnostic: String = if case let .rejected(_, reason) = disposition {
                reason.diagnosticLabel
            } else {
                "artifact was not authorized"
            }
            throw MCPError.internalError(
                "Git artifact advertisement rejected \(artifact.clientAlias ?? "_git_data/<invalid>"): \(diagnostic)"
            )
        }

        let visibleRootsAreCurrent = await SelectedGitDiffArtifactAuthorizationService()
            .visibleRootCheckoutsAreCurrent(
                capability: capability,
                store: promptVM.workspaceFileContextStore
            )
        try requireCurrentGitRead(route: routeResources, read: read)
        guard visibleRootsAreCurrent,
              generation == gitArtifactAdvertisementRegistry.generation(for: identity),
              gitArtifactAdvertisementContextIsCurrent(
                  route: routeResources,
                  connectionID: connectionID,
                  expected: context,
                  expectedSelectionRevision: expectedSelectionRevision
              )
        else {
            throw MCPError.internalError(
                "Git artifact advertisement context changed during authorization"
            )
        }

        let grant = try gitArtifactAdvertisementRegistry.replace(
            identity: identity,
            capability: capability,
            artifacts: artifacts
        )
        advertised = true
        return grant
    }

    @MainActor
    private func gitArtifactAdvertisementContextIsCurrent(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        expected: MCPTabContextSnapshot,
        expectedSelectionRevision: UInt64?
    ) -> Bool {
        guard let workspaceID = expected.workspaceID,
              routeResources.runRouteBindings.presentationWindowByConnection[connectionID] == expected.windowID,
              let manager = workspaceManager,
              manager.activeWorkspaceID == workspaceID,
              let tab = manager.composeTab(with: expected.tabID)
        else { return false }

        let currentSelectionRevision = expectedSelectionRevision ?? expected.selectionRevision
        guard manager.selectionRevisionForMCP(
            workspaceID: workspaceID,
            tabID: expected.tabID
        ) == currentSelectionRevision else { return false }

        if let latest = routeResources.runRouteBindings.tabContextByConnectionID[connectionID] {
            return latest.tabID == expected.tabID
                && latest.windowID == expected.windowID
                && latest.workspaceID == expected.workspaceID
                && latest.runID == expected.runID
                && latest.activeAgentSessionID == expected.activeAgentSessionID
                && latest.worktreeBindingState == expected.worktreeBindingState
                && latest.selectionRevision == currentSelectionRevision
        }

        let activeTabID = manager.activeWorkspace?.activeComposeTabID
            ?? manager.activeWorkspace?.composeTabs.first?.id
        return activeTabID == expected.tabID
            && tab.activeAgentSessionID == expected.activeAgentSessionID
    }

    @MainActor
    func commitManageSelectionArtifactMutation(
        route routeResources: MCPHostRouteResources,
        resolvedContext: MCPResolvedTabContextSnapshot,
        metadata: MCPRequestMetadata,
        expectedPhysicalSelection: StoredSelection,
        requestedPhysicalSelection: StoredSelection,
        lookupContext: WorkspaceLookupContext,
        fence: MCPManageSelectionArtifactAuthorizationFence
    ) async -> MCPManageSelectionArtifactCommitResult {
        let context = resolvedContext.snapshot
        guard let workspaceID = context.workspaceID,
              fence.identity == WorkspaceSelectionIdentity(
                  workspaceID: workspaceID,
                  tabID: context.tabID
              ),
              let selectionCoordinator
        else {
            return .unavailable(reason: "canonical tab selection is unavailable")
        }

        guard fence.capability.workspaceID == workspaceID,
              fence.capability.creatorTabID == context.tabID,
              fence.capability.sessionID == context.activeAgentSessionID
        else {
            return .conflict(reason: "workspace, tab, or session binding changed")
        }
        let currentRoot = await promptVM.workspaceFileContextStore.exactRootRef(
            path: fence.capability.gitDataRoot.standardizedFullPath,
            kind: .workspaceGitData
        )
        guard currentRoot == fence.capability.gitDataRoot else {
            if let snapshot = fence.grantSnapshot {
                gitArtifactAdvertisementRegistry.invalidate(
                    identity: fence.identity,
                    generation: snapshot.generation
                )
            }
            return .conflict(reason: "Git-data root was unloaded or reloaded")
        }
        let visibleRootsAreCurrent = await SelectedGitDiffArtifactAuthorizationService()
            .visibleRootCheckoutsAreCurrent(
                capability: fence.capability,
                store: promptVM.workspaceFileContextStore
            )
        guard visibleRootsAreCurrent else {
            if let snapshot = fence.grantSnapshot {
                gitArtifactAdvertisementRegistry.invalidate(
                    identity: fence.identity,
                    generation: snapshot.generation
                )
            }
            return .conflict(reason: "visible checkout was unloaded, reloaded, or changed")
        }
        if let snapshot = fence.grantSnapshot,
           !gitArtifactAdvertisementRegistry.isCurrent(snapshot)
        {
            return .conflict(reason: "Git artifact advertisement was replaced")
        }

        if let connectionID = metadata.connectionID {
            guard let latest = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
                  latest.tabID == context.tabID,
                  latest.windowID == context.windowID,
                  latest.workspaceID == context.workspaceID,
                  latest.runID == context.runID,
                  latest.activeAgentSessionID == context.activeAgentSessionID,
                  latest.worktreeBindingState == context.worktreeBindingState
            else {
                return .conflict(reason: "tab routing or checkout binding changed")
            }
        }

        let expected = lookupContext.logicalizeSelection(expectedPhysicalSelection)
        let requested = lookupContext.logicalizeSelection(requestedPhysicalSelection)
        var matchedExpected = false
        guard let transaction = await selectionCoordinator.transformSelection(
            for: fence.identity,
            source: .mcpTabContext,
            mirrorToUIIfActive: context.worktreeBindings.isEmpty,
            { latestSelection in
                guard latestSelection == expected else { return latestSelection }
                matchedExpected = true
                return requested
            }
        ) else {
            return .unavailable(reason: "canonical tab selection could not be committed")
        }
        guard matchedExpected else {
            return .conflict(reason: "canonical selection changed concurrently")
        }
        guard let canonicalSelection = selectionCoordinator.selectionSnapshot(
            for: fence.identity,
            flushPendingUIIfActive: false
        )?.selection,
            canonicalSelection == requested
        else {
            return .conflict(reason: "canonical selection verification failed")
        }

        let revision = workspaceManager?.selectionRevisionForMCP(
            workspaceID: workspaceID,
            tabID: context.tabID
        ) ?? transaction.revision
        if let connectionID = metadata.connectionID,
           var latest = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
           latest.tabID == context.tabID,
           latest.workspaceID == context.workspaceID,
           latest.runID == context.runID
        {
            latest.selection = canonicalSelection
            latest.selectionRevision = revision
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = latest
        }
        return .committed(
            selection: canonicalSelection,
            selectionRevision: revision
        )
    }

    @MainActor
    func validateManageSelectionArtifactFence(
        _ fence: MCPManageSelectionArtifactAuthorizationFence
    ) async -> Bool {
        let currentRoot = await promptVM.workspaceFileContextStore.exactRootRef(
            path: fence.capability.gitDataRoot.standardizedFullPath,
            kind: .workspaceGitData
        )
        guard currentRoot == fence.capability.gitDataRoot else { return false }
        guard await SelectedGitDiffArtifactAuthorizationService()
            .visibleRootCheckoutsAreCurrent(
                capability: fence.capability,
                store: promptVM.workspaceFileContextStore
            )
        else { return false }
        guard let snapshot = fence.grantSnapshot else { return true }
        return gitArtifactAdvertisementRegistry.isCurrent(snapshot)
    }

    @MainActor
    static func test_popPendingContextForBinding(
        from store: inout MCPRunRouteBindings.PendingRunScopedContextStore,
        clientName: String,
        windowID: Int,
        runHint: UUID?
    ) -> (context: MCPTabContextSnapshot?, remaining: Int, usedRunHint: Bool) {
        popPendingContextForBinding(
            from: &store,
            clientName: clientName,
            windowID: windowID,
            runHint: runHint
        )
    }

    static func test_resolveFileToolLookupRootScope(
        purpose: MCPRunPurpose,
        resolvedContext: MCPResolvedTabContextSnapshot?
    ) -> WorkspaceLookupRootScope {
        resolveFileToolLookupRootScope(purpose: purpose, resolvedContext: resolvedContext)
    }

    @MainActor
    func cleanupRunIDMapping(
        route routeResources: MCPHostRouteResources,
        runID: UUID,
        connectionID: UUID,
        signalRoutingFailure: Bool = true,
        routingWaitGeneration: UUID? = nil
    ) {
        guard routeResources.runRouteBindings.allowsLegacyCleanup(runID: runID, connectionID: connectionID) else { return }
        routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: connectionID)
        if routeResources.runRouteBindings.connectionIDByRunID[runID] == connectionID {
            routeResources.runRouteBindings.connectionIDByRunID.removeValue(forKey: runID)
            routeResources.runRouteBindings.pendingPolicyTokenIDByRunID.removeValue(forKey: runID)
        }
        if routeResources.runRouteBindings.connectionIDToRunID[connectionID] == runID {
            routeResources.runRouteBindings.connectionIDToRunID.removeValue(forKey: connectionID)
        }
        tabContextLog("cleanupRunIDMapping removed runID=\(runID) connectionID=\(connectionID)")

        // A stale generation must not fail routing for a newer replacement connection.
        if signalRoutingFailure, routeResources.runRouteBindings.connectionID(forRunID: runID) == nil {
            MCPRoutingWaiter.signalFailed(runID, generation: routingWaitGeneration)
        }
    }

    @MainActor
    @discardableResult
    func registerRunIDMapping(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        runID: UUID,
        windowID: Int,
        signalRouting: Bool = true
    ) -> Bool {
        switch routeResources.runRouteBindings.register(connectionID: connectionID, runID: runID, windowID: windowID) {
        case .refusedOwnerUnavailable:
            tabContextLog("registerRunIDMapping refused: route owner unavailable")
            return false
        case let .refusedBoundRun(boundRun):
            tabContextLog("registerRunIDMapping refused: connectionID=\(connectionID) already bound to runID=\(boundRun), new=\(runID)")
            return false
        case let .refusedWindow(existingWindow):
            tabContextLog("registerRunIDMapping refused window mismatch runID=\(runID) existingWindow=\(existingWindow) newWindow=\(windowID)")
            return false
        case let .registered(displacedConnectionID):
            if let existingConnection = displacedConnectionID {
                Task {
                    await ServerNetworkManager.shared.handleConnectionReplaced(
                        existing: existingConnection,
                        by: connectionID,
                        runID: runID,
                        message: "Connection replaced by new connection for same runID"
                    )
                }
            }
        }
        tabContextLog("registerRunIDMapping connectionID=\(connectionID) runID=\(runID) windowID=\(windowID)")
        if signalRouting { MCPRoutingWaiter.signalRouted(runID) }
        ServerNetworkManager.noteRunRouteChanged(runID: runID)
        return true
    }

    /// Discovery on a window now owns its registration just like an independent
    /// route. Only a borrowed route must retain the context owner through drain.
    /// The window already owns its own resources and must never retain itself.
    @MainActor
    func makeRunRouting(route origin: MCPHostRouteResources) -> MCPHostRouteResources.RunRouting {
        .init(
            install: { [weak self, weak origin] routeResources, receipt, connectionID, clientName, tabID in
                guard let self, origin === routeResources, receipt.routeOwner === routeResources, !receipt.isConsumed,
                      routeResources === self.routeResources || routeResources.retainContextCleanupOwner(self) else { return nil }
                defer { routeResources.releaseContextOwnerIfUnregisteredAndDrained() }
                let token: PendingPolicyRunIDMappingToken?
                var workspaceID: UUID?
                let bindings = routeResources.runRouteBindings
                let detached = bindings.detachedContextBuilderTabContextByRunID[receipt.runID]
                let previous = bindings.connectionIDByRunID[receipt.runID]
                let live = previous.flatMap { bindings.tabContextByConnectionID[$0] }
                // A restarted discovery child continues the run's selection. Looking up
                // the visible tab here would discard work already done by its predecessor.
                if routeResources === self.routeResources, let context = detached?.context ?? live {
                    guard context.runID == receipt.runID, context.windowID == receipt.routeID,
                          tabID == nil || tabID == context.tabID,
                          previous.map({ detached == nil && bindings.hasCurrentMapping(runID: receipt.runID, connectionID: $0) }) ?? true,
                          var resumed = installFrozenTabContext(
                              route: routeResources, clientID: connectionID.uuidString, clientName: clientName,
                              context: context, signalRouting: false, deferRunIDReplacementForPendingPolicy: true,
                              cleanupReceipt: receipt
                          )
                    else { return nil }
                    if let previous, resumed.displacedPendingPolicyTokenID != nil {
                        // Rollback deliberately cannot revive an older policy token. Keep
                        // its last selection as data only, without restoring admission.
                        resumed.detachedDiscovery = .init(connectionID: previous, context: context)
                    } else {
                        resumed.detachedDiscovery = bindings.detachedContextBuilderTabContextByRunID.removeValue(forKey: receipt.runID)
                    }
                    token = resumed
                    workspaceID = context.workspaceID
                } else if let tabID {
                    guard let resolved = workspaceManager?.resolveComposeTabRoutingSnapshot(for: tabID, captureActiveUIState: false) else { return nil }
                    workspaceID = resolved.workspaceID
                    token = installTabContext(
                        route: routeResources, clientID: connectionID.uuidString, clientName: clientName,
                        windowID: receipt.routeID, workspaceID: resolved.workspaceID, snapshot: resolved.snapshot,
                        runID: receipt.runID, signalRouting: false, deferRunIDReplacementForPendingPolicy: true,
                        cleanupReceipt: receipt
                    )
                } else {
                    token = registerPendingPolicyRunIDMapping(
                        route: routeResources, connectionID: connectionID, runID: receipt.runID,
                        windowID: receipt.routeID, clientName: clientName, cleanupReceipt: receipt
                    )
                    workspaceID = routeResources.runRouteBindings.tabContextByConnectionID[connectionID]?.workspaceID
                }
                guard let token else { return nil }
                return .init(token: token, workspaceID: workspaceID, tabID: routeResources.runRouteBindings.tabContextByConnectionID[connectionID]?.tabID)
            },
            rollback: { [weak self, weak origin] routeResources, token, clientName, generation in
                guard let self, origin === routeResources else { return nil }
                defer { routeResources.releaseContextOwnerIfUnregisteredAndDrained() }
                return rollbackPendingPolicyRunIDMapping(
                    route: routeResources, token, clientName: clientName, windowID: routeResources.identity.routeID,
                    signalRoutingFailure: false, routingWaitGeneration: generation
                )
            },
            removeContext: { [weak self, weak origin] routeResources, receipt, connectionID in
                guard let self, origin === routeResources else { return }
                removeTabContext(
                    route: routeResources, forConnectionID: connectionID, clientName: nil,
                    windowID: receipt.routeID, runID: receipt.runID, removeQueuedPendingContext: false
                )
            }
        )
    }

    @MainActor
    func registerPendingPolicyRunIDMapping(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        runID: UUID,
        windowID: Int,
        clientName: String? = nil,
        cleanupReceipt: MCPRunRoutingCleanupReceipt? = nil
    ) -> PendingPolicyRunIDMappingToken? {
        guard var token = routeResources.runRouteBindings.beginPendingPolicy(
            connectionID: connectionID, runID: runID, windowID: windowID, cleanupReceipt: cleanupReceipt
        ) else { return nil }
        if let clientName,
           let promotedContext = promotePendingContextForRunMapping(
               route: routeResources,
               clientName: clientName,
               windowID: windowID,
               connectionID: connectionID
           )
        {
            token.promotedContext = promotedContext
            token.promotedContextClientName = clientName
            token.promotedContextWindowID = windowID
        } else {
            inheritDisplacedRunContextIfNeeded(route: routeResources, for: token, clientName: clientName)
        }
        routeResources.runRouteBindings.installReadFileAutoSelectionHandoverLineage(for: token)
        tabContextLog("registerPendingPolicyRunIDMapping connectionID=\(connectionID) runID=\(runID) windowID=\(windowID)")
        return token
    }

    /// A settlement-retained policy can be re-matched by a restarted MCP child after the
    /// run's pending context was consumed. Copy (not move) the displaced connection's live
    /// run context so rollback leaves the displaced owner intact and its teardown removes
    /// only its own entry.
    @MainActor
    private func inheritDisplacedRunContextIfNeeded(
        route routeResources: MCPHostRouteResources,
        for token: PendingPolicyRunIDMappingToken,
        clientName: String?
    ) {
        guard routeResources.runRouteBindings.tabContextByConnectionID[token.connectionID] == nil,
              let displacedConnectionID = token.displacedConnectionID,
              token.displacedConnectionRunID == token.runID,
              let displacedContext = routeResources.runRouteBindings.tabContextByConnectionID[displacedConnectionID],
              displacedContext.runID == token.runID,
              displacedContext.windowID == routeResources.runRouteBindings.presentationWindowByConnection[token.connectionID]
        else { return }

        var inherited = displacedContext
        activateReadFileAutoSelection(route: routeResources, &inherited)
        routeResources.runRouteBindings.tabContextByConnectionID[token.connectionID] = inherited
        routeResources.publishBinding(connectionID: token.connectionID, context: inherited)
        if let clientName { recordLastContext(route: routeResources, clientName: clientName, context: inherited) }
        beginMirroringForConnection(route: routeResources, token.connectionID, context: inherited)
        tabContextLog("registerPendingPolicyRunIDMapping inherited run context runID=\(token.runID) \(displacedConnectionID) -> \(token.connectionID)")
    }

    @MainActor
    func isCurrentPendingPolicyRunIDMapping(route routeResources: MCPHostRouteResources, _ token: PendingPolicyRunIDMappingToken) -> Bool {
        routeResources.runRouteBindings.isCurrent(token)
    }

    @MainActor
    func rollbackPendingPolicyRunIDMapping(
        route routeResources: MCPHostRouteResources,
        _ token: PendingPolicyRunIDMappingToken,
        clientName: String?,
        windowID: Int?,
        signalRoutingFailure: Bool,
        routingWaitGeneration: UUID? = nil
    ) -> PendingPolicyRunIDMappingRollbackResult {
        guard isCurrentPendingPolicyRunIDMapping(route: routeResources, token) else {
            let supersededBySameConnection = routeResources.runRouteBindings.connectionIDByRunID[token.runID] == token.connectionID
            if routeResources.runRouteBindings.connectionIDToRunID[token.connectionID] != token.runID {
                removeTabContext(
                    route: routeResources,
                    forConnectionID: token.connectionID,
                    clientName: clientName,
                    windowID: windowID,
                    runID: token.runID,
                    removeQueuedPendingContext: false
                )
            }
            if signalRoutingFailure, routeResources.runRouteBindings.connectionID(forRunID: token.runID) == nil {
                MCPRoutingWaiter.signalFailed(token.runID, generation: routingWaitGeneration)
            }
            return supersededBySameConnection
                ? .supersededBySameConnection
                : .supersededByOtherConnection
        }

        routeResources.runRouteBindings.rollback(token) {
            let promotedContextToRestore: (context: MCPTabContextSnapshot, clientName: String, windowID: Int)? = {
                guard let promotedContext = token.promotedContext,
                      let promotedRunID = promotedContext.runID,
                      let promotedContextClientName = token.promotedContextClientName,
                      let promotedContextWindowID = token.promotedContextWindowID,
                      let boundContext = routeResources.runRouteBindings.tabContextByConnectionID[token.connectionID],
                      boundContext.runID == promotedRunID,
                      boundContext.tabID == promotedContext.tabID,
                      boundContext.windowID == promotedContext.windowID,
                      boundContext.workspaceID == promotedContext.workspaceID,
                      !routeResources.runRouteBindings.pendingRunScopedTabContexts.contains(
                          clientName: promotedContextClientName,
                          runID: promotedRunID
                      )
                else {
                    return nil
                }
                return (promotedContext, promotedContextClientName, promotedContextWindowID)
            }()
            removeTabContext(
                route: routeResources,
                forConnectionID: token.connectionID,
                clientName: clientName,
                windowID: windowID,
                runID: token.runID,
                removeQueuedPendingContext: false
            )
            if let detached = token.detachedDiscovery,
               routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID[token.runID] == nil
            {
                routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID[token.runID] = detached
            }
            if let promotedContextToRestore {
                _ = routeResources.runRouteBindings.pendingRunScopedTabContexts.enqueueReplacing(
                    promotedContextToRestore.context,
                    clientName: promotedContextToRestore.clientName,
                    windowID: promotedContextToRestore.windowID
                )
            }
        }

        if signalRoutingFailure, routeResources.runRouteBindings.connectionID(forRunID: token.runID) == nil {
            MCPRoutingWaiter.signalFailed(token.runID, generation: routingWaitGeneration)
        }
        return .restored
    }

    @MainActor
    @discardableResult
    func detachContextBuilderTabContextForDiscoveryTeardown(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        runID: UUID
    ) -> Bool {
        guard routeResources.runRouteBindings.connectionIDByRunID[runID] == connectionID,
              routeResources.runRouteBindings.connectionIDToRunID[connectionID] == runID,
              let context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
              context.runID == runID,
              routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID[runID] == nil
        else { return false }

        routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID[runID] = .init(
            connectionID: connectionID,
            context: context
        )
        invalidateReadFileAutoSelection(route: routeResources, connectionID: connectionID, context: context)
        endMirroringForConnection(route: routeResources, connectionID)
        routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: connectionID)
        fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
        pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))?.task.cancel()
        routeResources.runRouteBindings.tabContextByConnectionID.removeValue(forKey: connectionID)
        routeResources.runRouteBindings.presentationWindowByConnection.removeValue(forKey: connectionID)
        routeResources.runRouteBindings.connectionIDByRunID.removeValue(forKey: runID)
        routeResources.runRouteBindings.pendingPolicyTokenIDByRunID.removeValue(forKey: runID)
        routeResources.runRouteBindings.connectionIDToRunID.removeValue(forKey: connectionID)
        tabContextLog("Detached Context Builder context for discovery teardown connectionID=\(connectionID) runID=\(runID)")
        return true
    }

    @MainActor
    func contextBuilderFinalContextConnectionID(route routeResources: MCPHostRouteResources, runID: UUID) -> UUID? {
        if let connectionID = routeResources.runRouteBindings.connectionIDByRunID[runID],
           routeResources.runRouteBindings.connectionIDToRunID[connectionID] == runID,
           routeResources.runRouteBindings.tabContextByConnectionID[connectionID]?.runID == runID
        {
            return connectionID
        }
        return routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID[runID]?.connectionID
    }

    @MainActor
    func isDetachedContextBuilderConnection(route routeResources: MCPHostRouteResources, connectionID: UUID, runID: UUID) -> Bool {
        routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID[runID]?.connectionID == connectionID
    }

    @MainActor
    func discardDetachedContextBuilderTabContext(route routeResources: MCPHostRouteResources, runID: UUID) {
        routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID.removeValue(forKey: runID)
    }

    @MainActor
    func commitContextBuilderTabContext(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        expectedRunID: UUID,
        isStillCurrent: @MainActor () -> Bool,
        progressReporter: ContextBuilderMCPProgressReporter? = nil,
        deferRunMappingCleanupUntilCaller: Bool = false,
        promptFallback: String? = nil
    ) async -> ContextBuilderTabContextCommitResult {
        guard isStillCurrent(), !Task.isCancelled else {
            discardDetachedContextBuilderTabContext(route: routeResources, runID: expectedRunID)
            return ContextBuilderTabContextCommitResult(
                outcome: .staleOrNoLongerCurrent,
                committedTab: nil
            )
        }

        let alreadyFinishedAutoSelection: Bool
        if routeResources.runRouteBindings.tabContextByConnectionID[connectionID]?.runID == expectedRunID {
            alreadyFinishedAutoSelection = false
        } else if let detached = routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID[expectedRunID],
                  detached.connectionID == connectionID,
                  detached.context.runID == expectedRunID
        {
            // Destructively claim the run-owned snapshot and move it into the existing
            // commit implementation without suspending between removal and insertion.
            routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID.removeValue(forKey: expectedRunID)
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = detached.context
            alreadyFinishedAutoSelection = true
        } else {
            return ContextBuilderTabContextCommitResult(
                outcome: .missingFinalContext(runID: expectedRunID, connectionID: connectionID),
                committedTab: nil
            )
        }

        if var finalContext = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
           finalContext.runID == expectedRunID,
           finalContext.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let promptFallback,
           !promptFallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            finalContext.promptText = promptFallback
            finalContext.usedAgentOutputAsPrompt = true
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = finalContext
        }

        let committedWrite = await commitAndClearTabContextSnapshot(
            route: routeResources,
            connectionID: connectionID,
            expectedRunID: expectedRunID,
            isStillCurrent: isStillCurrent,
            progressReporter: progressReporter,
            deferRunMappingCleanupUntilCaller: deferRunMappingCleanupUntilCaller,
            readFileAutoSelectionAlreadyFinished: alreadyFinishedAutoSelection
        )

        // Peer EOF may have transferred the live context while its auto-selection lane
        // was finishing. The locally captured commit snapshot remains authoritative;
        // consume any duplicate detached ownership exactly once.
        if routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID[expectedRunID]?.connectionID == connectionID {
            routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID.removeValue(forKey: expectedRunID)
        }

        if let committedWrite {
            let committedTab = ContextBuilderCommittedTabSnapshot(
                identity: committedWrite.identity,
                nestedRunID: expectedRunID,
                tab: committedWrite.tab,
                selectionRevision: committedWrite.selectionRevision,
                usedAgentOutputAsPrompt: committedWrite.usedAgentOutputAsPrompt
            )
            return ContextBuilderTabContextCommitResult(
                outcome: .committed,
                committedTab: committedTab
            )
        }
        if !isStillCurrent() || Task.isCancelled {
            return ContextBuilderTabContextCommitResult(
                outcome: .staleOrNoLongerCurrent,
                committedTab: nil
            )
        }
        return ContextBuilderTabContextCommitResult(
            outcome: .failed("Context Builder could not commit its final context for run \(expectedRunID.uuidString)."),
            committedTab: nil
        )
    }

    @MainActor
    @discardableResult
    func commitAndClearTabContext(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        expectedRunID: UUID? = nil,
        isStillCurrent: @MainActor () -> Bool = { true },
        progressReporter: ContextBuilderMCPProgressReporter? = nil,
        deferRunMappingCleanupUntilCaller: Bool = false,
        readFileAutoSelectionAlreadyFinished: Bool = false
    ) async -> Bool {
        await commitAndClearTabContextSnapshot(
            route: routeResources,
            connectionID: connectionID,
            expectedRunID: expectedRunID,
            isStillCurrent: isStillCurrent,
            progressReporter: progressReporter,
            deferRunMappingCleanupUntilCaller: deferRunMappingCleanupUntilCaller,
            readFileAutoSelectionAlreadyFinished: readFileAutoSelectionAlreadyFinished
        ) != nil
    }

    @MainActor
    private func commitAndClearTabContextSnapshot(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        expectedRunID: UUID? = nil,
        isStillCurrent: @MainActor () -> Bool = { true },
        progressReporter: ContextBuilderMCPProgressReporter? = nil,
        deferRunMappingCleanupUntilCaller: Bool = false,
        readFileAutoSelectionAlreadyFinished: Bool = false
    ) async -> CommittedTabWrite? {
        // Capture the authoritative snapshot on the main actor before the first suspension.
        // Connection cleanup may remove the dictionary entry while draining auto-selection,
        // but it cannot invalidate this locally owned snapshot.
        guard let commitOwnedContext = routeResources.runRouteBindings.tabContextByConnectionID[connectionID] else { return nil }

        // Decide whether we will commit stored UI state for this context.
        // Mismatch or logical cancellation => clear binding only.
        var shouldCommit = isStillCurrent()
        if let expected = expectedRunID, commitOwnedContext.runID != expected {
            tabContextLog("commitAndClearTabContext run mismatch connectionID=\(connectionID) expectedRunID=\(expected.uuidString) actualRunID=\(commitOwnedContext.runID?.uuidString ?? "nil") tab=\(commitOwnedContext.tabID) — clearing binding without commit")
            shouldCommit = false
        }

        if shouldCommit, !readFileAutoSelectionAlreadyFinished {
            let key = readFileAutoSelectionContextKey(connectionID: connectionID, context: commitOwnedContext)
            await progressReporter?(.readFileAutoSelectionFinish)
            let finishResult = await readFileAutoSelectionCoordinator(route: routeResources).finish(context: key)
            evictReadFileAutoSelectionCoverageCertificate(for: key)
            #if DEBUG
                readFileAutoSelectionForcedAuthoritativeProbeIDsByContext.removeValue(forKey: key)
            #endif
            if finishResult == .cancelled || finishResult == .invalidated {
                shouldCommit = false
            }
            if !isStillCurrent() || Task.isCancelled {
                shouldCommit = false
            }
        } else if !shouldCommit {
            invalidateReadFileAutoSelection(route: routeResources, connectionID: connectionID, context: commitOwnedContext)
        }

        // Clear the mutable tab snapshot regardless of mismatch so future calls cannot
        // mutate state being committed. Successful Context Builder completion may retain
        // the connection/run routing maps until its independently-owned transport teardown joins.
        endMirroringForConnection(route: routeResources, connectionID)
        routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: connectionID)
        fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
        pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))?.task.cancel()
        routeResources.runRouteBindings.tabContextByConnectionID.removeValue(forKey: connectionID)
        if !deferRunMappingCleanupUntilCaller {
            routeResources.runRouteBindings.presentationWindowByConnection.removeValue(forKey: connectionID)
            if let runID = commitOwnedContext.runID {
                routeResources.runRouteBindings.connectionIDByRunID.removeValue(forKey: runID)
            }
            routeResources.runRouteBindings.connectionIDToRunID.removeValue(forKey: connectionID)
        }

        guard shouldCommit, isStillCurrent(), !Task.isCancelled else { return nil }

        tabContextLog("commitAndClearTabContext committing tab=\(commitOwnedContext.tabID) connectionID=\(connectionID) runID=\(commitOwnedContext.runID?.uuidString ?? "nil")")

        // IMPORTANT: Await the commit to ensure tab state is written before caller reads it.
        // The immutable payload remains owned by this run even if transport cleanup proceeds.
        await progressReporter?(.tabContextCommit)
        guard let committedTab = await commitTabContext(
            commitOwnedContext,
            isStillCurrent: isStillCurrent
        ), isStillCurrent(), !Task.isCancelled else { return nil }

        if !committedTab.tab.name.isEmpty {
            let tabName = committedTab.tab.name
            NotificationService.shared.notifyContextBuilderComplete(
                tabName: tabName,
                tabID: committedTab.tab.id,
                fallbackToDockBounce: true
            )
        }

        // End-of-run flush: persist this run's final state to disk (coalesced by DiskWriter)
        guard let manager = workspaceManager else { return nil }
        await progressReporter?(.statePersistence)
        await manager.pollAndSaveStateAsync(source: .mcpTabContextEndOfRun)
        guard isStillCurrent(), !Task.isCancelled else { return nil }
        return committedTab
    }

    #if DEBUG
        @MainActor
        func readFileAutoSelectionHandoverPredecessorConnectionIDsForTesting(
            connectionID: UUID
        ) -> [UUID] {
            guard let context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
                  let runID = context.runID,
                  routeResources.runRouteBindings.connectionIDByRunID[runID] == connectionID,
                  routeResources.runRouteBindings.connectionIDToRunID[connectionID] == runID,
                  let lineage = runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID[connectionID],
                  lineage.successorKey == readFileAutoSelectionContextKey(
                      connectionID: connectionID,
                      context: context
                  )
            else { return [] }
            return lineage.predecessorKeys.compactMap { key in
                guard case let .bound(predecessorConnectionID, _) = key.route else { return nil }
                return predecessorConnectionID
            }
        }
    #endif

    @MainActor
    func finishReadFileAutoSelectionForConnectionTeardown(route routeResources: MCPHostRouteResources, connectionID: UUID) async {
        guard let context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID] else { return }
        let key = readFileAutoSelectionContextKey(connectionID: connectionID, context: context)
        _ = await readFileAutoSelectionCoordinator(route: routeResources).finish(context: key)
        evictReadFileAutoSelectionCoverageCertificate(for: key)
        #if DEBUG
            readFileAutoSelectionForcedAuthoritativeProbeIDsByContext.removeValue(forKey: key)
            await MCPReadFileAutoSelectionProbeRegistry.shared.cancel(
                serverIdentity: ObjectIdentifier(self),
                contextKey: key
            )
            await MCPApplyEditsRebaseProbeRegistry.shared.cancel(
                serverIdentity: ObjectIdentifier(self),
                contextKey: key
            )
        #endif
    }

    @MainActor
    func removeTabContext(
        route routeResources: MCPHostRouteResources,
        forConnectionID connectionID: UUID?,
        clientName: String?,
        windowID: Int?,
        runID: UUID? = nil,
        removeQueuedPendingContext: Bool = true
    ) {
        if let connectionID {
            routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: connectionID)
            if let context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
               runID == nil || context.runID == runID
            {
                invalidateReadFileAutoSelection(route: routeResources, connectionID: connectionID, context: context)
                endMirroringForConnection(route: routeResources, connectionID)
                fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
                pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))?.task.cancel()
                routeResources.runRouteBindings.tabContextByConnectionID.removeValue(forKey: connectionID)
                routeResources.publishRelease(connectionID: connectionID)
                routeResources.runRouteBindings.presentationWindowByConnection.removeValue(forKey: connectionID)

                if let boundRunID = context.runID,
                   routeResources.runRouteBindings.connectionIDByRunID[boundRunID] == connectionID
                {
                    routeResources.runRouteBindings.connectionIDByRunID.removeValue(forKey: boundRunID)
                    routeResources.runRouteBindings.pendingPolicyTokenIDByRunID.removeValue(forKey: boundRunID)
                }
                if routeResources.runRouteBindings.connectionIDToRunID[connectionID] == context.runID {
                    routeResources.runRouteBindings.connectionIDToRunID.removeValue(forKey: connectionID)
                }

                tabContextLog("removeTabContext removed bound context connectionID=\(connectionID) runID=\(runID?.uuidString ?? "nil") tab=\(context.tabID)")
            } else if let runID {
                // A successful Context Builder commit may already have consumed the mutable
                // tab snapshot while deliberately retaining routing maps for a live child
                // connection. The caller owns removing those maps after termination joins.
                var removedDeferredMapping = false
                if routeResources.runRouteBindings.connectionIDByRunID[runID] == connectionID {
                    routeResources.runRouteBindings.connectionIDByRunID.removeValue(forKey: runID)
                    routeResources.runRouteBindings.pendingPolicyTokenIDByRunID.removeValue(forKey: runID)
                    removedDeferredMapping = true
                }
                if routeResources.runRouteBindings.connectionIDToRunID[connectionID] == runID {
                    routeResources.runRouteBindings.connectionIDToRunID.removeValue(forKey: connectionID)
                    removedDeferredMapping = true
                }
                if removedDeferredMapping {
                    routeResources.runRouteBindings.presentationWindowByConnection.removeValue(forKey: connectionID)
                    tabContextLog("removeTabContext removed deferred mapping connectionID=\(connectionID) runID=\(runID.uuidString)")
                }
            }
        }

        if let runID, connectionID == nil {
            routeResources.runRouteBindings.detachedContextBuilderTabContextByRunID.removeValue(forKey: runID)
            // This is an explicit cleanup by runID (called when discovery ends)
            for (boundConnectionID, context) in routeResources.runRouteBindings.tabContextByConnectionID.snapshot where context.runID == runID {
                routeResources.runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: boundConnectionID)
            }
            if let mappedConnection = routeResources.runRouteBindings.connectionIDByRunID[runID] {
                routeResources.runRouteBindings.connectionIDToRunID.removeValue(forKey: mappedConnection)
                routeResources.runRouteBindings.presentationWindowByConnection.removeValue(forKey: mappedConnection)
            }
            routeResources.runRouteBindings.connectionIDByRunID.removeValue(forKey: runID)
            routeResources.runRouteBindings.pendingPolicyTokenIDByRunID.removeValue(forKey: runID)
        }

        // Only explicit run cleanup owns queued intent. Mapping rollback must not
        // consume a newer pending context for the same client/run generation.
        if removeQueuedPendingContext, let clientName, let runID {
            removePendingContext(route: routeResources, clientName: clientName, windowID: windowID, runID: runID)
        }
    }

    @MainActor
    private func removePendingContext(route routeResources: MCPHostRouteResources, clientName: String, windowID: Int?, runID: UUID) {
        if let windowID {
            let result = routeResources.runRouteBindings.pendingRunScopedTabContexts.pop(clientName: clientName, windowID: windowID, runID: runID)
            if result.context != nil {
                tabContextLog("removePendingContext removed pending context clientName=\(clientName) window=\(windowID) runID=\(runID.uuidString) remaining=\(result.remaining)")
            }
            return
        }

        let result = routeResources.runRouteBindings.pendingRunScopedTabContexts.popByRunID(clientName: clientName, runID: runID)
        if let _ = result.context, let windowID = result.windowID {
            tabContextLog("removePendingContext removed pending context clientName=\(clientName) window=\(windowID) runID=\(runID.uuidString) remaining=\(result.remaining)")
        } else {
            tabContextLog("removePendingContext no pending context found for clientName=\(clientName) runID=\(runID.uuidString)")
        }
    }

    @MainActor
    func commitTabContext(
        _ context: MCPTabContextSnapshot,
        isStillCurrent: @MainActor () -> Bool = { true }
    ) async -> CommittedTabWrite? {
        guard isStillCurrent(), !Task.isCancelled else { return nil }
        guard let manager = workspaceManager else {
            tabContextLog("[warning] commitTabContext missing workspace manager for windowID \(context.windowID); skipping commit.")
            return nil
        }
        tabContextLog("commitTabContext using workspaceManager \(ObjectIdentifier(manager)) for context.windowID=\(context.windowID) self.windowID=\(windowID)")
        let targetWorkspaceID = context.workspaceID ?? manager.activeWorkspace?.id
        guard let workspaceID = targetWorkspaceID,
              let workspaceIndex = manager.workspaces.firstIndex(where: { $0.id == workspaceID }),
              let tabIndex = manager.workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == context.tabID })
        else {
            tabContextLog("[warning] commitTabContext skipping commit for tab \(context.tabID) – workspace unavailable.")
            return nil
        }

        var updatedTab = manager.workspaces[workspaceIndex].composeTabs[tabIndex]
        let isActive = (manager.workspaces[workspaceIndex].activeComposeTabID == updatedTab.id)
        let canonicalSelectionAdvanced = manager.selectionRevisionForMCP(
            workspaceID: workspaceID,
            tabID: context.tabID
        ) != context.selectionRevision

        if canonicalSelectionAdvanced {
            tabContextLog("commitTabContext preserving newer canonical selection tab=\(context.tabID) window=\(context.windowID) runID=\(context.runID?.uuidString ?? "nil")")
        } else {
            updatedTab.selection = context.selection
        }
        updatedTab.promptText = context.promptText
        if context.usedAgentOutputAsPrompt {
            updatedTab.contextOverrides.useOverridePrompt = false
            updatedTab.contextOverrides.overridePromptText = ""
        }
        updatedTab.selectedMetaPromptIDs = context.selectedMetaPromptIDs
        updatedTab.lastModified = Date()

        // Preserve the active file-selector tab before storing. `applyComposeTabState(_:)`
        // reloads from the workspace store, so setting this only on the local apply copy
        // would be discarded and a nil stored value would re-open the license default
        // Context Builder tab on every MCP selection commit.
        if isActive {
            updatedTab.activeSubView = promptVM.storedActiveSubView
        }

        // 1) Persist to backing store without publishing UI snapshots (prevents tool echo)
        guard isStillCurrent(), !Task.isCancelled else { return nil }
        guard manager.updateComposeTabStoredOnly(updatedTab, inWorkspaceID: workspaceID) else { return nil }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: context.tabID)
        guard let storedTab = manager.composeTab(for: identity),
              storedTab.selection == updatedTab.selection
        else { return nil }
        selectionCoordinator?.protectCanonicalMCPSelectionFromDeferredUISnapshots(
            storedTab.selection,
            for: identity
        )
        let committedSelectionRevision = manager.selectionRevisionForMCP(
            workspaceID: identity.workspaceID,
            tabID: identity.tabID
        )
        guard committedSelectionRevision >= context.selectionRevision else { return nil }
        let committedTab = CommittedTabWrite(
            identity: identity,
            tab: storedTab,
            selectionRevision: committedSelectionRevision,
            usedAgentOutputAsPrompt: context.usedAgentOutputAsPrompt
        )
        tabContextLog("commitTabContext stored selection/prompt tab=\(context.tabID) window=\(context.windowID) runID=\(context.runID?.uuidString ?? "nil") workspaceID=\(workspaceID)")

        // 2) Apply to live UI ONLY if this tab is the active tab and the run still owns commit.
        guard isActive else {
            tabContextLog("commitTabContext skipping live UI apply (tab not active) tab=\(updatedTab.id)")
            return committedTab
        }
        guard !canonicalSelectionAdvanced else {
            tabContextLog("commitTabContext skipping stale live UI apply tab=\(updatedTab.id)")
            return committedTab
        }
        guard isStillCurrent(), !Task.isCancelled else { return nil }

        let applyTab = updatedTab

        // Fence cross‑tab snapshot emissions while we apply THIS tab's state
        manager.beginApplyingTabContext(forTabID: context.tabID)
        tabContextLog("commitTabContext applying to UI: tab=\(applyTab.id) selectionCount=\(applyTab.selection.selectedPaths.count) promptChars=\(applyTab.promptText.count)")
        await manager.applyComposeTabState(applyTab)
        // Refresh after the full UI apply because its final recount can enqueue another stale snapshot.
        selectionCoordinator?.protectCanonicalMCPSelectionFromDeferredUISnapshots(
            applyTab.selection,
            for: identity
        )
        manager.endApplyingTabContext(forTabID: context.tabID)
        tabContextLog("commitTabContext UI applied: tab=\(applyTab.id)")
        guard isStillCurrent(), !Task.isCancelled else { return nil }
        return committedTab
    }
}
