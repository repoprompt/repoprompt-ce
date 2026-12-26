import Foundation
import MCP
import RepoPromptAgentRuntime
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
    @MainActor
    func acceptReadFileAutoSelection(
        route routeResources: MCPHostRouteResources,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext,
        contextKey: MCPReadFileAutoSelectionCoordinator.ContextKey,
        expectedBaseSelection: StoredSelection,
        automaticCodemapDisposition: MCPReadFileAutoSelectionCoordinator.AutomaticCodemapDisposition,
        authority: MCPFrozenFileToolAuthority
    ) async -> ReadFileAutoSelectionAuthoritativeResult? {
        guard isReadFileAutoSelectionContextCurrent(route: routeResources, contextKey) else { return nil }

        #if DEBUG
            if let handler = readFileAutoSelectionPersistenceWillResolveHandlerForTesting {
                await handler()
            }
        #endif
        guard isReadFileAutoSelectionContextCurrent(route: routeResources, contextKey),
              let currentTarget = currentReadFileAutoSelectionTab(route: routeResources, for: contextKey),
              currentTarget.tab.selection == expectedBaseSelection
        else { return nil }

        guard let manager = workspaceManager else { return nil }
        do {
            try await authority.validate(workspaceManager: manager, store: promptVM.workspaceFileContextStore)
        } catch { return nil }
        let commitAuthorization: WorkspaceSelectionCoordinator.CommitAuthorization = { [weak self] commit in
            guard let self, !Task.isCancelled,
                  isReadFileAutoSelectionContextCurrent(route: routeResources, contextKey),
                  let context = readFileAutoSelectionContext(route: routeResources, for: contextKey)
            else { return false }
            if context.runID == nil {
                guard let workspaceID = contextKey.workspaceID,
                      prospectiveFileToolLookupSourceIsCurrent(
                          route: routeResources,
                          tabID: contextKey.tabID,
                          workspaceID: workspaceID,
                          expectedSourceIdentity: authority.sourceIdentity
                      )
                else { return false }
            } else if context.fileToolAuthoritySourceIdentity != authority.sourceIdentity {
                return false
            }
            return (try? authority.performIfCurrent(workspaceManager: manager, operation: commit)) == true
        }
        guard commitAuthorization({}) else { return nil }

        let logicalSelection = lookupContext.logicalizeSelection(selection)
        let logicalExpectedBaseSelection = lookupContext.logicalizeSelection(expectedBaseSelection)
        let expectedBaseForPreservation = StoredSelection(
            selectedPaths: StoredSelectionPathNormalization.standardizedPaths(logicalExpectedBaseSelection.selectedPaths),
            manualCodemapPaths: StoredSelectionPathNormalization.standardizedPaths(
                logicalExpectedBaseSelection.manualCodemapPaths
            ),
            slices: StoredSelectionPathNormalization.standardizedSlices(logicalExpectedBaseSelection.slices).mapValues {
                SliceRangeMath.normalize($0)
            },
            codemapAutoEnabled: logicalExpectedBaseSelection.codemapAutoEnabled
        )
        let persistedSelection = StoredSelection(
            selectedPaths: StoredSelectionPathNormalization.standardizedPaths(logicalSelection.selectedPaths),
            manualCodemapPaths: StoredSelectionPathNormalization.standardizedPaths(
                logicalSelection.manualCodemapPaths
            ),
            slices: StoredSelectionPathNormalization.standardizedSlices(logicalSelection.slices).mapValues {
                SliceRangeMath.normalize($0)
            },
            codemapAutoEnabled: logicalSelection.codemapAutoEnabled
        )
        guard MCPReadFileAutoSelectionCoordinator.authoritativeSelection(
            expectedBaseForPreservation,
            isPreservedBy: persistedSelection,
            automaticCodemapDisposition: automaticCodemapDisposition
        ),
            let target = currentReadFileAutoSelectionTab(route: routeResources, for: contextKey)
        else { return nil }
        let canonicalUnchanged = target.tab.selection == persistedSelection
        var coordinatorVerified = canonicalUnchanged

        if !canonicalUnchanged {
            var verification = await EditFlowPerf.measure(EditFlowPerf.Stage.ReadFile.AutoSelect.canonicalStoredCommit) {
                await Self.persistMCPSelectionAndVerifyThroughCoordinator(
                    persistedSelection,
                    for: contextKey.tabID,
                    workspaceID: contextKey.workspaceID,
                    selectionCoordinator: selectionCoordinator,
                    mirrorToUIIfActive: false,
                    expectedCurrentSelection: expectedBaseSelection,
                    commitAuthorization: commitAuthorization
                )
            }
            guard let refreshedTarget = currentReadFileAutoSelectionTab(route: routeResources, for: contextKey) else { return nil }
            if verification.outcome == .unavailable {
                guard refreshedTarget.tab.selection == expectedBaseSelection else { return nil }
                var updatedTab = refreshedTarget.tab
                updatedTab.selection = persistedSelection
                updatedTab.lastModified = Date()
                await EditFlowPerf.measure(EditFlowPerf.Stage.ReadFile.AutoSelect.canonicalStoredCommit) {
                    _ = commitAuthorization {
                        _ = refreshedTarget.manager.updateComposeTabStoredOnly(
                            updatedTab,
                            inWorkspaceID: refreshedTarget.identity.workspaceID
                        )
                    }
                }
                verification = MCPSelectionPersistenceVerification(
                    outcome: .unavailable,
                    expectedSelection: persistedSelection,
                    canonicalSelection: currentReadFileAutoSelectionTab(route: routeResources, for: contextKey)?.tab.selection
                )
            }
            coordinatorVerified = verification.isVerified
        }

        guard coordinatorVerified, commitAuthorization({}),
              let finalTarget = currentReadFileAutoSelectionTab(route: routeResources, for: contextKey),
              finalTarget.tab.selection == persistedSelection
        else { return nil }
        if canonicalUnchanged {
            finalTarget.manager.updateComposeTabSelectionPresentation(
                persistedSelection,
                for: finalTarget.identity
            )
        }
        let selectionRevision = finalTarget.manager.selectionRevisionForMCP(
            workspaceID: finalTarget.identity.workspaceID,
            tabID: finalTarget.identity.tabID
        )

        if case let .bound(connectionID, _) = contextKey.route,
           var latest = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
           latest.readFileAutoSelectionGeneration == contextKey.bindingGeneration
        {
            latest.selection = persistedSelection
            latest.selectionRevision = selectionRevision
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = latest
        }

        return ReadFileAutoSelectionAuthoritativeResult(
            persistedSelection: persistedSelection,
            canonicalUnchanged: canonicalUnchanged,
            coordinatorVerified: coordinatorVerified,
            selectionRevision: selectionRevision
        )
    }

    @MainActor
    func resolveFileToolLookupRootScope(
        route routeResources: MCPHostRouteResources,
        from metadata: MCPRequestMetadata
    ) async -> WorkspaceLookupRootScope {
        await resolveFileToolLookupContext(route: routeResources, from: metadata).rootScope
    }

    @MainActor
    func resolveFileToolLookupContext(
        route routeResources: MCPHostRouteResources,
        tabID: UUID,
        workspaceID: UUID?
    ) async throws -> WorkspaceLookupContext {
        try await resolveFileToolAuthority(
            route: routeResources,
            tabID: tabID,
            workspaceID: workspaceID
        ).lookupContext
    }

    @MainActor
    func resolveFileToolAuthority(
        route routeResources: MCPHostRouteResources,
        tabID: UUID,
        workspaceID: UUID?
    ) async throws -> MCPFrozenFileToolAuthority {
        try await requiredFileToolLookupContext(route: routeResources, from: MCPRequestMetadata(
            connectionID: nil,
            clientName: nil,
            windowID: routeResources.identity.routeID,
            tabContextHint: MCPTabContextHint(
                tabID: tabID,
                workspaceID: workspaceID,
                windowID: routeResources.identity.routeID
            )
        ))
    }

    @MainActor
    func prospectiveFileToolLookupSourceIsCurrent(
        route routeResources: MCPHostRouteResources,
        tabID: UUID,
        workspaceID: UUID,
        expectedSourceIdentity: AgentWorkspaceLookupContextIdentity?
    ) -> Bool {
        guard var snapshot = try? makeTabContextSnapshot(
            tabID: tabID,
            workspaceID: workspaceID,
            windowID: routeResources.identity.routeID,
            runID: nil,
            explicitlyBound: false,
            captureActiveUIState: false,
            flushActiveSelection: false
        ) else { return false }

        if let sessionID = snapshot.activeAgentSessionID {
            snapshot.worktreeBindingState = agentWorktreeBindingStateProvider?(sessionID, snapshot.tabID) ?? .unhydrated
        } else {
            snapshot.worktreeBindingState = .notApplicable
        }
        let source = AgentWorkspaceLookupContextSource(
            activeAgentSessionID: snapshot.activeAgentSessionID,
            worktreeBindingState: snapshot.worktreeBindingState
        )
        return fileToolLookupSnapshotIsCurrent(route: routeResources, snapshot, connectionID: nil)
            && source.authorityIdentity == expectedSourceIdentity
    }

    @MainActor
    func performIfFileToolAuthorityIsCurrent(
        route routeResources: MCPHostRouteResources,
        _ authority: MCPFrozenFileToolAuthority,
        tabID: UUID,
        workspaceID: UUID,
        operation: @MainActor () throws -> Void
    ) async throws -> Bool {
        guard prospectiveFileToolLookupSourceIsCurrent(
            route: routeResources,
            tabID: tabID,
            workspaceID: workspaceID,
            expectedSourceIdentity: authority.sourceIdentity
        ) else { return false }

        #if DEBUG
            if let debugAfterFileToolLookupContextRootValidationForTesting {
                await debugAfterFileToolLookupContextRootValidationForTesting()
            }
        #endif

        guard prospectiveFileToolLookupSourceIsCurrent(
            route: routeResources,
            tabID: tabID,
            workspaceID: workspaceID,
            expectedSourceIdentity: authority.sourceIdentity
        ) else { return false }
        guard let workspaceManager else { return false }
        do {
            try await authority.validate(
                workspaceManager: workspaceManager,
                store: promptVM.workspaceFileContextStore
            )
        } catch is MCPFileToolAuthorityFailure {
            return false
        }
        try Task.checkCancellation()
        guard prospectiveFileToolLookupSourceIsCurrent(
            route: routeResources,
            tabID: tabID,
            workspaceID: workspaceID,
            expectedSourceIdentity: authority.sourceIdentity
        ) else { return false }
        return try authority.performIfCurrent(
            workspaceManager: workspaceManager,
            operation: operation
        )
    }

    @MainActor
    func resolveFileToolLookupContext(
        route routeResources: MCPHostRouteResources,
        from metadata: MCPRequestMetadata
    ) async -> WorkspaceLookupContext {
        await (try? resolveFileToolLookupContext(route: routeResources, from: metadata, rootCatalogSnapshot: nil))
            ?? AgentWorkspaceLookupContextResolver.failClosedLookupContext
    }

    @MainActor
    func requiredFileToolLookupContext(
        route routeResources: MCPHostRouteResources,
        from metadata: MCPRequestMetadata,
        readinessTimeout: Duration = MCPTimeoutPolicy.fileToolAuthorityReadinessWaitTimeout,
        toolName: String = "file_tool_lookup_scope"
    ) async throws -> MCPFrozenFileToolAuthority {
        let routed = try resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: toolName
        )
        let authorityConnectionID = fileToolAuthorityConnectionID(metadata: metadata, routed: routed)
        if let frozenAuthority = routed.snapshot.frozenFileToolAuthority {
            guard let workspaceManager else { throw MCPFileToolAuthorityFailure.unavailable }
            var liveSourceSnapshot = routed.snapshot
            if routed.snapshot.runID == nil,
               let workspaceID = routed.snapshot.workspaceID,
               let current = try? makeTabContextSnapshot(
                   tabID: routed.snapshot.tabID,
                   workspaceID: workspaceID,
                   windowID: routed.snapshot.windowID,
                   runID: nil,
                   explicitlyBound: routed.snapshot.explicitlyBound,
                   captureActiveUIState: false,
                   flushActiveSelection: false
               )
            {
                liveSourceSnapshot.activeAgentSessionID = current.activeAgentSessionID
                liveSourceSnapshot.worktreeBindingState = current.activeAgentSessionID.map {
                    agentWorktreeBindingStateProvider?($0, current.tabID) ?? .unhydrated
                } ?? .notApplicable
            }
            if frozenAuthority.sourceIdentity != liveSourceSnapshot.fileToolAuthoritySourceIdentity {
                if let connectionID = authorityConnectionID,
                   var bound = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
                   fileToolLookupRouteMatches(bound, routed.snapshot)
                {
                    replaceFileToolBindingSource(
                        route: routeResources,
                        connectionID: connectionID,
                        context: &bound,
                        activeAgentSessionID: liveSourceSnapshot.activeAgentSessionID,
                        worktreeBindingState: liveSourceSnapshot.worktreeBindingState
                    )
                    routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = bound
                }
                throw MCPFileToolAuthorityFailure.superseded
            }
            do {
                try await frozenAuthority.validate(
                    workspaceManager: workspaceManager,
                    store: promptVM.workspaceFileContextStore
                )
            } catch {
                // A changed visible-root catalog permanently revokes a nested run's
                // frozen scope, including when a newly loaded root was not admitted.
                let currentRoots = await Set(promptVM.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace))
                if routed.snapshot.runID != nil,
                   let connectionID = authorityConnectionID,
                   frozenAuthority.canonicalRoots != currentRoots,
                   var bound = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
                   fileToolLookupRouteMatches(bound, routed.snapshot),
                   bound.frozenFileToolAuthority?.rootCatalogSnapshot == frozenAuthority.rootCatalogSnapshot
                {
                    bound.frozenLookupContext = nil
                    routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = bound
                }
                throw error
            }
            return frozenAuthority
        }
        var authoritySnapshot = routed.snapshot
        guard await hydrateFileToolLookupSnapshotIfNeeded(
            route: routeResources,
            &authoritySnapshot,
            connectionID: authorityConnectionID
        ) else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        guard let workspaceID = authoritySnapshot.workspaceID,
              let workspaceManager
        else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let authoritySource = AgentWorkspaceLookupContextSource(
            activeAgentSessionID: authoritySnapshot.activeAgentSessionID,
            worktreeBindingState: authoritySnapshot.worktreeBindingState
        )
        let capturedRoute = MCPResolvedTabContextSnapshot(
            snapshot: authoritySnapshot,
            source: routed.source
        )

        // A nested run keeps the original root identities even if readiness for
        // the changed catalog fails before a new snapshot can be captured. The
        // scope's canonicalRoots are only the retained (unbound) subset, so the
        // live catalog is compared against the captured full logical catalog.
        if authoritySnapshot.runID != nil,
           let frozenLookupContext = authoritySnapshot.frozenLookupContext,
           case let .validatedSessionBoundWorkspace(canonicalRoots, _, _) = frozenLookupContext.rootScope
        {
            let capturedLogicalRoots = frozenLookupContext.bindingProjection.map { Set($0.visibleLogicalRootRefs) }
                ?? canonicalRoots
            let currentRoots = await Set(promptVM.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace))
            guard capturedLogicalRoots == currentRoots else {
                if let connectionID = authorityConnectionID,
                   var bound = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
                   fileToolLookupRouteMatches(bound, authoritySnapshot),
                   bound.frozenLookupContext == frozenLookupContext
                {
                    bound.frozenLookupContext = nil
                    routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = bound
                }
                throw MCPFileToolAuthorityFailure.superseded
            }
        }

        let rootCatalogSnapshot: WorkspaceRootCatalogSnapshot
        do {
            rootCatalogSnapshot = try await workspaceManager.awaitWorkspaceRootCatalogSnapshot(
                workspaceID: workspaceID,
                timeout: readinessTimeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as WorkspaceRootCatalogSnapshotError {
            throw Self.fileToolAuthorityFailure(for: error)
        }

        guard fileToolLookupSnapshotIsCurrent(
            route: routeResources,
            authoritySnapshot,
            connectionID: authorityConnectionID
        ), fileToolBindingSourceIsCurrent(authoritySource, for: authoritySnapshot)
        else {
            throw MCPFileToolAuthorityFailure.superseded
        }

        do {
            let lookupContext: WorkspaceLookupContext
            if authoritySnapshot.runID != nil,
               let frozenLookupContext = authoritySnapshot.frozenLookupContext
            {
                if case let .validatedSessionBoundWorkspace(canonicalRoots, _, _) = frozenLookupContext.rootScope {
                    let capturedLogicalRoots = frozenLookupContext.bindingProjection.map { Set($0.visibleLogicalRootRefs) }
                        ?? canonicalRoots
                    let currentRoots = await Set(promptVM.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace))
                    guard capturedLogicalRoots == currentRoots else {
                        if let connectionID = authorityConnectionID,
                           var bound = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
                           fileToolLookupRouteMatches(bound, authoritySnapshot),
                           bound.frozenLookupContext == frozenLookupContext
                        {
                            bound.frozenLookupContext = nil
                            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = bound
                        }
                        throw MCPFileToolAuthorityFailure.superseded
                    }
                }
                lookupContext = frozenLookupContext
            } else if metadata.runPurpose == .discoverRun,
                      authoritySnapshot.runID != nil
            {
                // A nested run whose frozen scope was revoked must never recover it
                // from the newly visible roots.
                throw MCPFileToolAuthorityFailure.superseded
            } else {
                lookupContext = try await resolveFileToolLookupContext(
                    route: routeResources,
                    from: metadata,
                    rootCatalogSnapshot: rootCatalogSnapshot,
                    capturedRoute: capturedRoute
                )
            }
            guard lookupContext != AgentWorkspaceLookupContextResolver.failClosedLookupContext,
                  fileToolRootCatalogSnapshotIsCurrent(rootCatalogSnapshot)
            else {
                throw MCPFileToolAuthorityFailure.superseded
            }
            let frozenAuthority = try await MCPFrozenFileToolAuthority.capture(
                lookupContext: lookupContext,
                rootCatalogSnapshot: rootCatalogSnapshot,
                store: promptVM.workspaceFileContextStore,
                sourceIdentity: authoritySource.authorityIdentity
            )
            guard fileToolLookupSnapshotIsCurrent(
                route: routeResources,
                authoritySnapshot,
                connectionID: authorityConnectionID
            ), fileToolBindingSourceIsCurrent(authoritySource, for: authoritySnapshot),
            fileToolRootCatalogSnapshotIsCurrent(rootCatalogSnapshot)
            else {
                throw MCPFileToolAuthorityFailure.superseded
            }
            try await frozenAuthority.validate(
                workspaceManager: workspaceManager,
                store: promptVM.workspaceFileContextStore
            )
            return frozenAuthority
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as MCPFileToolAuthorityFailure {
            if error == .unavailable,
               !fileToolLookupSnapshotIsCurrent(
                   route: routeResources,
                   authoritySnapshot,
                   connectionID: authorityConnectionID
               ) || !fileToolBindingSourceIsCurrent(authoritySource, for: authoritySnapshot)
            {
                throw MCPFileToolAuthorityFailure.superseded
            }
            throw error
        } catch let error as WorkspaceLookupContextResolutionError where toolName == MCPWindowToolName.git {
            // Git reports which checkout could not be authorized, including cold bindings.
            throw MCPError.invalidParams(error.localizedDescription)
        } catch {
            throw MCPFileToolAuthorityFailure.unavailable
        }
    }

    static func fileToolAuthorityFailure(
        for error: WorkspaceRootCatalogSnapshotError
    ) -> MCPFileToolAuthorityFailure {
        switch error {
        case .readinessTimedOut: .timedOut
        case .readinessSuperseded, .workspaceNotActive: .superseded
        case .inconsistentRootProjection: .mismatchedProjection
        case .missingWorkspaceIdentity, .readinessUnavailable: .unavailable
        }
    }

    private func unavailableFileToolLookupContext(
        rootCatalogSnapshot: WorkspaceRootCatalogSnapshot?
    ) throws -> WorkspaceLookupContext {
        guard rootCatalogSnapshot == nil else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        return AgentWorkspaceLookupContextResolver.failClosedLookupContext
    }

    @MainActor
    func resolveFileToolLookupContext(
        route routeResources: MCPHostRouteResources,
        from metadata: MCPRequestMetadata,
        rootCatalogSnapshot: WorkspaceRootCatalogSnapshot?,
        capturedRoute: MCPResolvedTabContextSnapshot? = nil
    ) async throws -> WorkspaceLookupContext {
        let purpose = metadata.runPurpose ?? .unknown
        var resolved = capturedRoute ?? (try? resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "file_tool_lookup_scope"
        ))
        let authorityConnectionID = resolved.map {
            fileToolAuthorityConnectionID(metadata: metadata, routed: $0)
        } ?? metadata.connectionID
        if var snapshot = resolved?.snapshot {
            if capturedRoute == nil,
               snapshot.runID == nil,
               let workspaceID = snapshot.workspaceID,
               let liveTab = workspaceManager?.composeTab(
                   for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: snapshot.tabID)
               ),
               liveTab.activeAgentSessionID != snapshot.activeAgentSessionID
            {
                snapshot.activeAgentSessionID = liveTab.activeAgentSessionID
                snapshot.worktreeBindingState = liveTab.activeAgentSessionID.map {
                    agentWorktreeBindingStateProvider?($0, snapshot.tabID) ?? .unhydrated
                } ?? .notApplicable
                if let connectionID = authorityConnectionID,
                   var bound = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
                   fileToolLookupRouteMatches(bound, snapshot)
                {
                    replaceFileToolBindingSource(
                        route: routeResources,
                        connectionID: connectionID,
                        context: &bound,
                        activeAgentSessionID: snapshot.activeAgentSessionID,
                        worktreeBindingState: snapshot.worktreeBindingState
                    )
                    routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = bound
                }
            }

            guard await hydrateFileToolLookupSnapshotIfNeeded(
                route: routeResources,
                &snapshot,
                connectionID: authorityConnectionID
            ) else {
                return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
            }

            resolved?.snapshot = snapshot
            if let connectionID = authorityConnectionID,
               var bound = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
               fileToolLookupRouteMatches(bound, snapshot)
            {
                if bound.activeAgentSessionID != snapshot.activeAgentSessionID
                    || bound.worktreeBindingState != snapshot.worktreeBindingState
                {
                    replaceFileToolBindingSource(
                        route: routeResources,
                        connectionID: connectionID,
                        context: &bound,
                        activeAgentSessionID: snapshot.activeAgentSessionID,
                        worktreeBindingState: snapshot.worktreeBindingState
                    )
                }
                routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = bound
            }
        }

        let baseScope = Self.resolveFileToolLookupRootScope(purpose: purpose, resolvedContext: resolved)
        guard let resolved else {
            if purpose == .agentModeRun {
                return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
            }
            return WorkspaceLookupContext(rootScope: baseScope, bindingProjection: nil)
        }
        if let frozenAuthority = resolved.snapshot.frozenFileToolAuthority {
            guard let workspaceManager else {
                return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
            }
            do {
                try await frozenAuthority.validate(
                    workspaceManager: workspaceManager,
                    store: promptVM.workspaceFileContextStore
                )
                return frozenAuthority.lookupContext
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
            }
        }

        let source = AgentWorkspaceLookupContextSource(
            activeAgentSessionID: resolved.snapshot.activeAgentSessionID,
            worktreeBindingState: resolved.snapshot.worktreeBindingState
        )
        guard let connectionID = authorityConnectionID,
              let boundSnapshot = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
              fileToolLookupSnapshotMatches(boundSnapshot, resolved.snapshot),
              source.activeAgentSessionID != nil,
              !source.worktreeBindings.isEmpty
        else {
            let lookupContext = try await authoritativeFileToolLookupContext(
                source: source,
                rootCatalogSnapshot: rootCatalogSnapshot
            )
            return Self.fileToolLookupContext(lookupContext, applying: baseScope)
        }

        let visibleRootFingerprint = await fileToolVisibleRootFingerprint(
            rootCatalogSnapshot: rootCatalogSnapshot
        )
        guard fileToolLookupSnapshotIsCurrent(route: routeResources, resolved.snapshot, connectionID: connectionID),
              fileToolBindingSourceIsCurrent(source, for: resolved.snapshot)
        else {
            #if DEBUG
                fileToolLookupContextStaleCompletionCount += 1
            #endif
            return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
        }
        let cacheKey = FileToolLookupContextCacheKey(
            connectionID: connectionID,
            windowID: resolved.snapshot.windowID,
            workspaceID: resolved.snapshot.workspaceID,
            tabID: resolved.snapshot.tabID,
            runID: resolved.snapshot.runID,
            bindingGeneration: resolved.snapshot.readFileAutoSelectionGeneration,
            baseScope: baseScope,
            sourceIdentity: source.identity,
            visibleRootFingerprint: visibleRootFingerprint,
            readinessTicket: rootCatalogSnapshot?.ticket
        )
        if let cached = fileToolLookupContextCacheByConnectionID[routeResources.connectionKey(connectionID)],
           cached.key == cacheKey,
           cached.sessionRootLifetimeSnapshot.isGenerationCurrent()
        {
            let canReuse = await AgentWorkspaceLookupContextResolver.canReuseAuthoritativeLookupContext(
                cached.context,
                source: source,
                visibleRoots: rootCatalogSnapshot?.primaryRoots,
                store: promptVM.workspaceFileContextStore
            )
            if canReuse {
                #if DEBUG
                    if let debugAfterFileToolLookupContextRootValidationForTesting {
                        await debugAfterFileToolLookupContextRootValidationForTesting()
                    }
                #endif
                try Task.checkCancellation()
                let currentVisibleRootFingerprint = await fileToolVisibleRootFingerprint(
                    rootCatalogSnapshot: rootCatalogSnapshot
                )
                try Task.checkCancellation()
                guard currentVisibleRootFingerprint == visibleRootFingerprint,
                      fileToolRootCatalogSnapshotIsCurrent(rootCatalogSnapshot),
                      fileToolLookupSnapshotIsCurrent(route: routeResources, resolved.snapshot, connectionID: connectionID),
                      fileToolBindingSourceIsCurrent(source, for: resolved.snapshot)
                else {
                    fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
                    #if DEBUG
                        fileToolLookupContextStaleCompletionCount += 1
                    #endif
                    return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
                }
                var currentCachedContext: WorkspaceLookupContext?
                let cachedLifetimeIsCurrent = await cached.sessionRootLifetimeSnapshot.isCurrent()
                try Task.checkCancellation()
                guard cachedLifetimeIsCurrent,
                      cached.sessionRootLifetimeSnapshot.performIfGenerationCurrent({
                          currentCachedContext = cached.context
                      }), let currentCachedContext
                else {
                    fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
                    #if DEBUG
                        fileToolLookupContextStaleCompletionCount += 1
                    #endif
                    return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
                }
                #if DEBUG
                    fileToolLookupContextCacheHitCount += 1
                #endif
                try Task.checkCancellation()
                return currentCachedContext
            }
            fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
        }
        fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))

        let pendingResolution: PendingFileToolLookupContextResolution
        if var pending = pendingFileToolLookupContextResolutionByConnectionID[routeResources.connectionKey(connectionID)],
           pending.key == cacheKey
        {
            pending.waiterCount += 1
            pendingFileToolLookupContextResolutionByConnectionID[routeResources.connectionKey(connectionID)] = pending
            #if DEBUG
                fileToolLookupContextCoalescedWaitCount += 1
                if let debugFileToolLookupContextDidCoalesceForTesting {
                    await debugFileToolLookupContextDidCoalesceForTesting()
                }
            #endif
            pendingResolution = pending
        } else {
            supersedePendingFileToolLookupContextResolution(route: routeResources, connectionID: connectionID)
            #if DEBUG
                fileToolLookupContextCacheMissCount += 1
                let beforeResolution = debugBeforeFileToolLookupContextResolutionForTesting
            #endif
            let resolutionID = UUID()
            let resolutionTask: Task<FileToolLookupResolution, Never> = Task { @MainActor in
                do {
                    #if DEBUG
                        if let beforeResolution {
                            await beforeResolution()
                        }
                    #endif
                    return try await .success(authoritativeFileToolLookupContext(
                        source: source,
                        rootCatalogSnapshot: rootCatalogSnapshot
                    ))
                } catch is CancellationError {
                    return .failure(.cancelled)
                } catch {
                    return .failure(.authority((error as? MCPFileToolAuthorityFailure) ?? .unavailable))
                }
            }
            pendingResolution = PendingFileToolLookupContextResolution(
                id: resolutionID,
                key: cacheKey,
                task: resolutionTask,
                supersession: FileToolLookupResolutionSupersession(),
                waiterCount: 1
            )
            pendingFileToolLookupContextResolutionByConnectionID[routeResources.connectionKey(connectionID)] = pendingResolution
        }

        let resolution: FileToolLookupResolution
        do {
            resolution = try await FileToolLookupResolutionWaiter().value(from: pendingResolution.task)
        } catch is CancellationError {
            releaseCancelledFileToolLookupResolutionWaiter(
                route: routeResources,
                connectionID: connectionID,
                pendingResolution: pendingResolution
            )
            throw CancellationError()
        }
        guard !pendingResolution.supersession.isSuperseded else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let lookupContext: WorkspaceLookupContext
        switch resolution {
        case let .success(context):
            lookupContext = context
        case .failure(.cancelled):
            if pendingFileToolLookupContextResolutionByConnectionID[routeResources.connectionKey(connectionID)]?.id == pendingResolution.id {
                pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
            }
            throw CancellationError()
        case let .failure(.authority(failure)):
            if pendingFileToolLookupContextResolutionByConnectionID[routeResources.connectionKey(connectionID)]?.id == pendingResolution.id {
                pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
            }
            throw failure
        }
        try checkFileToolLookupCallerCancellation(
            route: routeResources,
            connectionID: connectionID,
            pendingResolution: pendingResolution
        )
        let currentVisibleRootFingerprint = await fileToolVisibleRootFingerprint(
            rootCatalogSnapshot: rootCatalogSnapshot
        )
        try checkFileToolLookupCallerCancellation(
            route: routeResources,
            connectionID: connectionID,
            pendingResolution: pendingResolution
        )
        let ownsPendingResolution = pendingFileToolLookupContextResolutionByConnectionID[routeResources.connectionKey(connectionID)]?.id
            == pendingResolution.id
        let publishedEntry = fileToolLookupContextCacheByConnectionID[routeResources.connectionKey(connectionID)]
            .flatMap { $0.key == cacheKey ? $0 : nil }
        guard currentVisibleRootFingerprint == visibleRootFingerprint,
              fileToolRootCatalogSnapshotIsCurrent(rootCatalogSnapshot),
              ownsPendingResolution || publishedEntry != nil,
              fileToolLookupSnapshotIsCurrent(route: routeResources, resolved.snapshot, connectionID: connectionID),
              fileToolBindingSourceIsCurrent(source, for: resolved.snapshot)
        else {
            if ownsPendingResolution {
                pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
            }
            #if DEBUG
                fileToolLookupContextStaleCompletionCount += 1
            #endif
            return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
        }
        let adjustedLookupContext = publishedEntry?.context
            ?? Self.fileToolLookupContext(lookupContext, applying: baseScope)
        guard let bindingProjection = adjustedLookupContext.bindingProjection else {
            if ownsPendingResolution {
                pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
            }
            return adjustedLookupContext
        }

        let lifetime = if let publishedEntry {
            publishedEntry.sessionRootLifetimeSnapshot
        } else {
            await promptVM.workspaceFileContextStore.sessionBoundRootScopeValidationSnapshot(
                adjustedLookupContext.rootScope,
                expectedPhysicalRoots: bindingProjection.physicalRootRefs
            )
        }
        try checkFileToolLookupCallerCancellation(
            route: routeResources,
            connectionID: connectionID,
            pendingResolution: pendingResolution
        )
        guard let lifetime, await lifetime.isCurrent() else {
            if ownsPendingResolution {
                pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
            }
            #if DEBUG
                fileToolLookupContextStaleCompletionCount += 1
            #endif
            return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
        }

        if let publishedEntry {
            var currentContext: WorkspaceLookupContext?
            guard fileToolLookupContextCacheByConnectionID[routeResources.connectionKey(connectionID)]?.key == cacheKey,
                  lifetime.performIfGenerationCurrent({ currentContext = publishedEntry.context }),
                  let currentContext
            else {
                fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
                return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
            }
            return currentContext
        }

        let entry = FileToolLookupContextCacheEntry(
            key: cacheKey,
            context: adjustedLookupContext,
            sessionRootLifetimeSnapshot: lifetime
        )
        guard pendingFileToolLookupContextResolutionByConnectionID[routeResources.connectionKey(connectionID)]?.id == pendingResolution.id,
              fileToolLookupContextCacheByConnectionID[routeResources.connectionKey(connectionID)] == nil,
              lifetime.performIfGenerationCurrent({
                  fileToolLookupContextCacheByConnectionID[routeResources.connectionKey(connectionID)] = entry
              })
        else {
            pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
            return try unavailableFileToolLookupContext(rootCatalogSnapshot: rootCatalogSnapshot)
        }
        pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
        return adjustedLookupContext
    }

    @MainActor
    private func checkFileToolLookupCallerCancellation(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        pendingResolution: PendingFileToolLookupContextResolution
    ) throws {
        do {
            try Task.checkCancellation()
        } catch {
            releaseCancelledFileToolLookupResolutionWaiter(
                route: routeResources,
                connectionID: connectionID,
                pendingResolution: pendingResolution
            )
            throw error
        }
    }

    @MainActor
    private func releaseCancelledFileToolLookupResolutionWaiter(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        pendingResolution: PendingFileToolLookupContextResolution
    ) {
        guard var pending = pendingFileToolLookupContextResolutionByConnectionID[routeResources.connectionKey(connectionID)],
              pending.id == pendingResolution.id
        else { return }
        pending.waiterCount = max(0, pending.waiterCount - 1)
        pendingFileToolLookupContextResolutionByConnectionID[routeResources.connectionKey(connectionID)] = pending
        guard pending.waiterCount == 0 else { return }

        Task { @MainActor [weak self, task = pending.task, resolutionID = pending.id] in
            _ = await task.value
            guard let self,
                  let completed = pendingFileToolLookupContextResolutionByConnectionID[routeResources.connectionKey(connectionID)],
                  completed.id == resolutionID,
                  completed.waiterCount == 0
            else { return }
            pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
        }
    }

    /// Routing replacement is not caller cancellation. Mark the flight before stopping its work so
    /// every existing waiter receives a retryable superseded result, including across ABA changes.
    @MainActor
    func supersedePendingFileToolLookupContextResolution(route routeResources: MCPHostRouteResources, connectionID: UUID) {
        let pending = pendingFileToolLookupContextResolutionByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
        pending?.supersession.markSuperseded()
        pending?.task.cancel()
    }

    @MainActor
    func replaceFileToolBindingSource(
        route routeResources: MCPHostRouteResources,
        connectionID: UUID,
        context: inout MCPTabContextSnapshot,
        activeAgentSessionID: UUID?,
        worktreeBindingState: AgentSessionWorktreeBindingState
    ) {
        let currentIdentity = AgentWorkspaceLookupContextSource(
            activeAgentSessionID: context.activeAgentSessionID,
            worktreeBindingState: context.worktreeBindingState
        ).identity
        let replacementIdentity = AgentWorkspaceLookupContextSource(
            activeAgentSessionID: activeAgentSessionID,
            worktreeBindingState: worktreeBindingState
        ).identity
        guard currentIdentity != replacementIdentity else { return }

        invalidateReadFileAutoSelection(route: routeResources, connectionID: connectionID, context: context)
        context.frozenFileToolAuthority = nil
        context.activeAgentSessionID = activeAgentSessionID
        context.worktreeBindingState = worktreeBindingState
        activateReadFileAutoSelection(route: routeResources, &context)
        fileToolLookupContextCacheByConnectionID.removeValue(forKey: routeResources.connectionKey(connectionID))
        supersedePendingFileToolLookupContextResolution(route: routeResources, connectionID: connectionID)
    }

    @MainActor
    private func hydrateFileToolLookupSnapshotIfNeeded(
        route routeResources: MCPHostRouteResources,
        _ snapshot: inout MCPTabContextSnapshot,
        connectionID: UUID?
    ) async -> Bool {
        guard let sessionID = snapshot.activeAgentSessionID else {
            snapshot.worktreeBindingState = .notApplicable
            return true
        }
        if snapshot.runID == nil,
           let agentWorktreeBindingStateProvider
        {
            snapshot.worktreeBindingState = agentWorktreeBindingStateProvider(sessionID, snapshot.tabID)
        }
        guard snapshot.worktreeBindingState == .unhydrated,
              let agentWorktreeBindingStateResolver
        else { return true }

        let bindingGeneration = snapshot.readFileAutoSelectionGeneration
        let hydratedState = await agentWorktreeBindingStateResolver(sessionID, snapshot.tabID)
        guard fileToolLookupSnapshotIsCurrent(
            route: routeResources,
            snapshot,
            connectionID: connectionID,
            expectedBindingGeneration: bindingGeneration
        ),
            agentWorktreeBindingStateProvider?(sessionID, snapshot.tabID) == hydratedState
            || agentWorktreeBindingStateProvider == nil
        else {
            #if DEBUG
                fileToolLookupContextStaleCompletionCount += 1
            #endif
            return false
        }
        snapshot.worktreeBindingState = hydratedState
        return true
    }

    /// Resolves mutation routing and lookup authority together so an inactive,
    /// persisted Agent tab can hydrate its worktree binding before the mutation
    /// gate evaluates it. Re-resolving the snapshot after hydration keeps stale or
    /// superseded routes fail-closed instead of falling back to the visible checkout.
    @MainActor
    func resolveMutationFileToolContext(
        route routeResources: MCPHostRouteResources,
        from metadata: MCPRequestMetadata,
        toolName: String
    ) async throws -> (
        resolvedContext: MCPResolvedTabContextSnapshot,
        lookupContext: WorkspaceLookupContext
    ) {
        var resolvedContext = try resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: toolName
        )
        let lookupContext = await resolveFileToolLookupContext(route: routeResources, from: metadata)
        if resolvedContext.snapshot.activeAgentSessionID != nil,
           case .unhydrated = resolvedContext.snapshot.worktreeBindingState
        {
            resolvedContext = try resolveTabContextSnapshot(
                route: routeResources,
                from: metadata,
                toolName: toolName
            )
        }
        return (resolvedContext, lookupContext)
    }

    @MainActor
    private func fileToolVisibleRootFingerprint(
        rootCatalogSnapshot: WorkspaceRootCatalogSnapshot? = nil
    ) async -> String {
        let roots = if let rootCatalogSnapshot {
            rootCatalogSnapshot.primaryRoots
        } else {
            await promptVM.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
        }
        return roots
            .map { "\($0.id.uuidString)\u{1F}\($0.standardizedFullPath)" }
            .sorted()
            .joined(separator: "\u{1E}")
    }

    @MainActor
    private func authoritativeFileToolLookupContext(
        source: AgentWorkspaceLookupContextSource,
        rootCatalogSnapshot: WorkspaceRootCatalogSnapshot?
    ) async throws -> WorkspaceLookupContext {
        guard let rootCatalogSnapshot else {
            return await AgentWorkspaceLookupContextResolver.authoritativeLookupContextOrFailClosed(
                source: source,
                store: promptVM.workspaceFileContextStore
            )
        }
        return try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
            source: source,
            visibleRoots: rootCatalogSnapshot.primaryRoots,
            store: promptVM.workspaceFileContextStore
        )
    }

    @MainActor
    private func fileToolRootCatalogSnapshotIsCurrent(
        _ snapshot: WorkspaceRootCatalogSnapshot?
    ) -> Bool {
        guard let snapshot else { return true }
        return fileToolRootCatalogTicketIsCurrent(snapshot.ticket)
    }

    @MainActor
    func fileToolRootCatalogTicketIsCurrent(
        _ ticket: WorkspaceSearchReadinessTicket
    ) -> Bool {
        do {
            try workspaceManager?.validateWorkspaceSearchReadiness(
                ticket,
                admission: .rootCatalog
            )
            return workspaceManager != nil
        } catch {
            return false
        }
    }

    @MainActor
    func fileToolLookupSnapshotIsCurrent(
        route routeResources: MCPHostRouteResources,
        _ snapshot: MCPTabContextSnapshot,
        connectionID: UUID?,
        expectedBindingGeneration: UInt64? = nil
    ) -> Bool {
        if snapshot.runID == nil,
           let workspaceID = snapshot.workspaceID
        {
            guard let liveTab = workspaceManager?.composeTab(
                for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: snapshot.tabID)
            ), liveTab.activeAgentSessionID == snapshot.activeAgentSessionID
            else { return false }
        }
        guard let connectionID else { return true }
        guard let current = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
              fileToolLookupSnapshotMatches(current, snapshot)
        else { return false }
        return expectedBindingGeneration == nil
            || current.readFileAutoSelectionGeneration == expectedBindingGeneration
    }

    @MainActor
    func fileToolAuthorityConnectionID(
        metadata: MCPRequestMetadata,
        routed: MCPResolvedTabContextSnapshot
    ) -> UUID? {
        // A runless one-shot hint never installs a connection binding. Its authority is
        // the captured tab and root catalog, not a connection entry that cannot exist.
        if routed.isRunlessOneShotHint {
            return nil
        }
        return metadata.connectionID
    }

    @MainActor
    private func fileToolLookupRouteMatches(
        _ lhs: MCPTabContextSnapshot,
        _ rhs: MCPTabContextSnapshot
    ) -> Bool {
        lhs.tabID == rhs.tabID
            && lhs.windowID == rhs.windowID
            && lhs.workspaceID == rhs.workspaceID
            && lhs.runID == rhs.runID
            && lhs.readFileAutoSelectionGeneration == rhs.readFileAutoSelectionGeneration
    }

    @MainActor
    func fileToolLookupSnapshotMatches(
        _ lhs: MCPTabContextSnapshot,
        _ rhs: MCPTabContextSnapshot
    ) -> Bool {
        fileToolLookupRouteMatches(lhs, rhs)
            && lhs.activeAgentSessionID == rhs.activeAgentSessionID
    }

    @MainActor
    func fileToolBindingSourceIsCurrent(
        _ source: AgentWorkspaceLookupContextSource,
        for snapshot: MCPTabContextSnapshot
    ) -> Bool {
        guard let sessionID = source.activeAgentSessionID else { return true }
        if snapshot.runID != nil {
            return AgentWorkspaceLookupContextSource(
                activeAgentSessionID: sessionID,
                worktreeBindingState: snapshot.worktreeBindingState
            ).identity == source.identity
        }
        guard let agentWorktreeBindingStateProvider else { return true }
        let currentState = agentWorktreeBindingStateProvider(sessionID, snapshot.tabID)
        return AgentWorkspaceLookupContextSource(
            activeAgentSessionID: sessionID,
            worktreeBindingState: currentState
        ).identity == source.identity
    }

    static func fileToolLookupContext(
        _ lookupContext: WorkspaceLookupContext,
        applying baseScope: WorkspaceLookupRootScope
    ) -> WorkspaceLookupContext {
        if baseScope == .visibleWorkspacePlusGitData,
           lookupContext.bindingProjection == nil,
           case let .validatedSessionBoundWorkspace(canonicalRoots, physicalRoots, _) = lookupContext.rootScope,
           !canonicalRoots.isEmpty, physicalRoots.isEmpty
        {
            return WorkspaceLookupContext(
                rootScope: .validatedSessionBoundWorkspace(
                    canonicalRoots: canonicalRoots,
                    physicalRoots: physicalRoots,
                    includesGitData: true
                ),
                bindingProjection: nil
            )
        }
        if lookupContext == .visibleWorkspace, baseScope != .visibleWorkspace {
            return WorkspaceLookupContext(rootScope: baseScope, bindingProjection: nil)
        }
        return lookupContext
    }

    @MainActor
    func materializeWorkspaceBindingProjection(
        sessionID: UUID,
        bindings: [AgentSessionWorktreeBinding]
    ) async -> WorkspaceRootBindingProjection? {
        await WorkspaceRootBindingProjectionMaterializer(store: promptVM.workspaceFileContextStore).materialize(
            sessionID: sessionID,
            bindings: bindings
        )
    }

    static func resolveFileToolLookupRootScope(
        purpose: MCPRunPurpose,
        resolvedContext: MCPResolvedTabContextSnapshot?
    ) -> WorkspaceLookupRootScope {
        if purpose == .discoverRun,
           let resolvedContext,
           resolvedContext.snapshot.runID != nil
        {
            return .visibleWorkspacePlusGitData
        }
        return .visibleWorkspace
    }

    static func spawnParentSourceTabIDForAgentSessionCreation(
        purpose: MCPRunPurpose,
        resolvedContext: MCPResolvedTabContextSnapshot?
    ) -> UUID? {
        guard purpose == .agentModeRun,
              let resolvedContext,
              isExactRunScopedTabContext(resolvedContext)
        else {
            return nil
        }
        return resolvedContext.snapshot.tabID
    }

    /// Whether this request presents exact run-scoped tab context, independent of connection purpose.
    ///
    /// This is the marker that separates an Agent Mode run's *own* connection from an external client
    /// that merely started a run: a supervisor connection also carries a connection→run mapping, but
    /// only a run-installed, handed-over, or pending-run-scoped context is server-installed routing
    /// for the run itself. It is therefore usable as fail-closed Agent-origin evidence when every
    /// captured/live/cached run purpose has been lost.
    @MainActor
    func hasExactRunScopedTabContext(route routeResources: MCPHostRouteResources, metadata: MCPRequestMetadata) -> Bool {
        guard let resolvedContext = try? resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "agent_session_run_scope"
        ) else {
            return false
        }
        return Self.isExactRunScopedTabContext(resolvedContext)
    }

    static func isExactRunScopedTabContext(
        _ resolvedContext: MCPResolvedTabContextSnapshot
    ) -> Bool {
        guard resolvedContext.snapshot.runID != nil
        else {
            return false
        }
        switch resolvedContext.source {
        case .runInstall, .runHandover, .pendingRunScoped:
            return true
        case .explicitBinding, .explicitHint, nil:
            return false
        }
    }

    /// Compatibility wrapper for Agent Explore/Manage call sites that have not yet adopted the
    /// parent-only name. This resolver must never be used as an Oracle packaging-source resolver.
    static func spawnSourceTabIDForAgentSessionCreation(
        purpose: MCPRunPurpose,
        resolvedContext: MCPResolvedTabContextSnapshot?
    ) -> UUID? {
        spawnParentSourceTabIDForAgentSessionCreation(
            purpose: purpose,
            resolvedContext: resolvedContext
        )
    }

    @MainActor
    func resolveSpawnParentSourceTabIDForAgentSessionCreation(
        route routeResources: MCPHostRouteResources,
        metadata: MCPRequestMetadata
    ) async -> UUID? {
        var purpose: MCPRunPurpose
        if let connectionID = metadata.connectionID {
            purpose = await ServerNetworkManager.shared.runPurpose(for: connectionID)
            if purpose == .agentModeRun || purpose == .unknown {
                let didRehydrate = await ServerNetworkManager.shared.rehydrateRunTabContextForConnectionIfPossible(connectionID)
                if didRehydrate {
                    purpose = await ServerNetworkManager.shared.runPurpose(for: connectionID)
                }
            }
        } else {
            purpose = .unknown
        }
        let resolvedContext = try? resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "agent_session_spawn_source"
        )
        return Self.spawnParentSourceTabIDForAgentSessionCreation(
            purpose: purpose,
            resolvedContext: resolvedContext
        )
    }

    /// Compatibility wrapper for Agent Explore/Manage call sites. Agent Run uses the explicit
    /// parent-only resolver plus a separate immutable Oracle launch-source resolver.
    @MainActor
    func resolveSpawnSourceTabIDForAgentSessionCreation(
        route routeResources: MCPHostRouteResources,
        metadata: MCPRequestMetadata
    ) async -> UUID? {
        await resolveSpawnParentSourceTabIDForAgentSessionCreation(route: routeResources, metadata: metadata)
    }

    @MainActor
    private func reconciledAgentRunLaunchPurpose(
        metadata: MCPRequestMetadata
    ) async throws -> MCPRunPurpose {
        var currentPurpose: MCPRunPurpose = .unknown
        var cachedRunPolicyPurpose: MCPRunPurpose?
        if let connectionID = metadata.connectionID {
            let networkManager = ServerNetworkManager.shared
            currentPurpose = await networkManager.runPurpose(for: connectionID)
            if currentPurpose == .agentModeRun || currentPurpose == .discoverRun || currentPurpose == .unknown {
                _ = await networkManager.rehydrateRunTabContextForConnectionIfPossible(connectionID)
                currentPurpose = await networkManager.runPurpose(for: connectionID)
            }
            if let runID = await networkManager.runIDForConnection(connectionID) {
                cachedRunPolicyPurpose = await networkManager.runPolicyPurpose(for: runID)
            }
        }

        let scopedPurposes = [metadata.runPurpose, currentPurpose, cachedRunPolicyPurpose]
            .compactMap { purpose -> MCPRunPurpose? in
                guard let purpose, purpose != .unknown else { return nil }
                return purpose
            }
        let distinctPurposes = Set(scopedPurposes.map(\.rawValue))
        guard distinctPurposes.count <= 1 else {
            throw MCPError.invalidParams(
                "agent_run.start observed conflicting run purposes while resolving its launch source. Refusing ambiguous routing."
            )
        }
        return scopedPurposes.first ?? .unknown
    }

    @MainActor
    func resolveImplicitContextBuilderGitTarget(
        route routeResources: MCPHostRouteResources,
        metadata: MCPRequestMetadata
    ) async throws -> ContextBuilderReviewTargetResolution? {
        let purpose = try await reconciledAgentRunLaunchPurpose(metadata: metadata)
        guard purpose == .discoverRun else { return nil }
        let resolved = try resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "context_builder nested git target"
        )
        guard Self.isExactRunScopedTabContext(resolved),
              resolved.snapshot.activeAgentSessionID != nil
        else { return nil }
        guard resolved.snapshot.runID != nil else {
            return .unavailable(.missingFrozenTarget)
        }
        return resolved.snapshot.contextBuilderReviewTargetResolution
            ?? .unavailable(.missingFrozenTarget)
    }

    @MainActor
    func validateContextBuilderGitArtifactSelection(
        route routeResources: MCPHostRouteResources,
        metadata: MCPRequestMetadata,
        target: ContextBuilderReviewTarget
    ) async throws {
        let resolved = try resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "context_builder nested git publication"
        )
        guard Self.isExactRunScopedTabContext(resolved),
              let workspaceID = resolved.snapshot.workspaceID,
              workspaceID == target.workspaceID,
              resolved.snapshot.tabID == target.tabID,
              resolved.snapshot.contextBuilderReviewTargetResolution == .available(target),
              let lookupContext = resolved.snapshot.frozenLookupContext
        else {
            throw ContextBuilderReviewTargetUnavailableReason.workspaceOrTabMismatch
        }
        let reviewContext = FrozenPromptGitReviewContext(
            artifactCapability: target.artifactCapability,
            compareIntent: .uncommittedHEAD,
            displayContext: target.displayContext
        )
        _ = try await ContextBuilderReviewTargetResolver().finalizeSelection(
            input: ContextBuilderReviewTargetInput(
                workspaceID: workspaceID,
                tabID: resolved.snapshot.tabID,
                selectionRevision: resolved.snapshot.selectionRevision,
                selection: resolved.snapshot.selection,
                lookupContext: lookupContext,
                reviewGitContext: reviewContext
            ),
            initialResolution: .available(target),
            store: promptVM.workspaceFileContextStore
        )
    }

    /// Resolves and freezes the exact compose tab whose immutable review package will be
    /// delegated to a child Agent run. This is intentionally separate from conversation-parent
    /// resolution: a top-level explicit-window launch has no Agent parent but still has a packaging
    /// source.
    @MainActor
    func resolveAgentRunOracleReviewLaunchSnapshot(
        route routeResources: MCPHostRouteResources,
        metadata: MCPRequestMetadata,
        targetWindow: WindowState
    ) async throws -> AgentRunOracleReviewLaunchSnapshot {
        let purpose = try await reconciledAgentRunLaunchPurpose(metadata: metadata)
        let binding = metadata.connectionID.map { connectionBindingSnapshot(route: routeResources, forConnection: $0) }
        let explicitWindowRoutingHint = metadata.explicitWindowRoutingHint

        for candidateWindowID in [
            metadata.windowID,
            metadata.tabContextHint?.windowID,
            binding?.windowID,
            explicitWindowRoutingHint?.windowID
        ].compactMap(\.self) {
            guard candidateWindowID == targetWindow.windowID else {
                throw MCPError.invalidParams(
                    "agent_run.start launch-source routing conflicts with the target window. Bind or hint the intended window before retrying."
                )
            }
        }

        let hasValidatedExplicitWindowRoute: Bool
        if let explicitWindowRoutingHint {
            guard explicitWindowRoutingHint.connectionID == metadata.connectionID,
                  explicitWindowRoutingHint.toolName == "agent_run",
                  explicitWindowRoutingHint.provenance == .hiddenWindowArgument,
                  explicitWindowRoutingHint.windowID == metadata.windowID,
                  explicitWindowRoutingHint.windowID == targetWindow.windowID,
                  explicitWindowRoutingHint.windowStateIdentity == ObjectIdentifier(targetWindow),
                  explicitWindowRoutingHint.serverViewModelIdentity == ObjectIdentifier(targetWindow.mcpServer)
            else {
                throw MCPError.invalidParams(
                    "agent_run.start received an explicit window route that does not match its authorized connection, tool, effective window, or target window."
                )
            }
            hasValidatedExplicitWindowRoute = true
        } else {
            hasValidatedExplicitWindowRoute = false
        }

        let isRunScoped = purpose == .agentModeRun || purpose == .discoverRun
        let resolved: MCPResolvedTabContextSnapshot
        let route: AgentRunOracleReviewLaunchRoute
        if metadata.tabContextHint != nil || binding?.bindingKind == .tabContext || isRunScoped {
            resolved = try resolveTabContextSnapshot(
                route: routeResources,
                from: metadata,
                toolName: "agent_run.start review source"
            )
            if isRunScoped, !Self.isExactRunScopedTabContext(resolved) {
                throw MCPError.invalidParams(
                    "agent_run.start was invoked from a run-scoped connection without an exact run tab."
                )
            }
            route = isRunScoped ? .runScoped : .explicitTabContext
        } else {
            guard hasValidatedExplicitWindowRoute else {
                throw MCPError.invalidParams(
                    "agent_run.start requires an explicit tab context, an exact run-scoped tab, or an explicit request-scoped window route."
                )
            }
            guard let workspace = targetWindow.workspaceManager.activeWorkspace,
                  !workspace.isSystemWorkspace,
                  let activeComposeTabID = workspace.activeComposeTabID
            else {
                throw MCPError.invalidParams(
                    "agent_run.start could not capture an active project compose tab for its explicit window launch source."
                )
            }
            resolved = try MCPResolvedTabContextSnapshot(
                snapshot: makeTabContextSnapshot(
                    tabID: activeComposeTabID,
                    workspaceID: workspace.id,
                    windowID: targetWindow.windowID,
                    runID: nil,
                    explicitlyBound: false,
                    captureActiveUIState: true,
                    flushActiveSelection: true
                ),
                source: nil
            )
            route = .explicitWindowActiveCompose
        }

        guard resolved.snapshot.windowID == targetWindow.windowID,
              let sourceWorkspaceID = resolved.snapshot.workspaceID,
              let activeWorkspace = targetWindow.workspaceManager.activeWorkspace,
              activeWorkspace.id == sourceWorkspaceID,
              !activeWorkspace.isSystemWorkspace
        else {
            throw MCPError.invalidParams(
                "agent_run.start review source must belong to the target window's active project workspace."
            )
        }

        return AgentRunOracleReviewLaunchSnapshot(
            route: route,
            windowID: resolved.snapshot.windowID,
            workspaceID: sourceWorkspaceID,
            tabID: resolved.snapshot.tabID,
            selectionRevision: resolved.snapshot.selectionRevision,
            promptText: resolved.snapshot.promptText,
            selection: resolved.snapshot.selection,
            sourceAgentSessionID: resolved.snapshot.activeAgentSessionID,
            routedRunID: resolved.snapshot.runID
        )
    }

    nonisolated static func shouldRejectAgentRunStartWithoutResolvedSource(
        capturedPurpose: MCPRunPurpose?,
        currentPurpose: MCPRunPurpose,
        cachedRunPolicyPurpose: MCPRunPurpose?
    ) -> Bool {
        capturedPurpose == .agentModeRun || capturedPurpose == .discoverRun
            || currentPurpose == .agentModeRun || currentPurpose == .discoverRun
            || cachedRunPolicyPurpose == .agentModeRun || cachedRunPolicyPurpose == .discoverRun
    }

    @MainActor
    func validateAgentRunStartRouting(
        metadata: MCPRequestMetadata,
        resolvedSourceTabID: UUID?
    ) async throws {
        guard resolvedSourceTabID == nil, let connectionID = metadata.connectionID else {
            return
        }
        let networkManager = ServerNetworkManager.shared
        let purpose = await networkManager.runPurpose(for: connectionID)
        let cachedRunPolicyPurpose: MCPRunPurpose? = if purpose == .agentModeRun {
            nil
        } else if let runID = await networkManager.runIDForConnection(connectionID) {
            await networkManager.runPolicyPurpose(for: runID)
        } else {
            nil
        }
        guard Self.shouldRejectAgentRunStartWithoutResolvedSource(
            capturedPurpose: metadata.runPurpose,
            currentPurpose: purpose,
            cachedRunPolicyPurpose: cachedRunPolicyPurpose
        ) else {
            return
        }
        throw MCPError.invalidParams("agent_run.start was invoked from an Agent Mode run, but RepoPrompt could not resolve its run-scoped tab context. Refusing to create an unparented top-level run; reconnect the agent MCP client or retry after the run is routed.")
    }

    @MainActor
    func resolveSpawnParentSessionID(
        route routeResources: MCPHostRouteResources,
        metadata: MCPRequestMetadata,
        targetWindow: WindowState
    ) async -> UUID? {
        guard let sourceTabID = await resolveSpawnParentSourceTabIDForAgentSessionCreation(
            route: routeResources,
            metadata: metadata
        ) else {
            return nil
        }
        return targetWindow.agentModeViewModel.mcpSpawnParentSessionID(sourceTabID: sourceTabID)
    }

    /// The caller's exact oversight endpoint incarnation, derived from the same server-owned routing as
    /// `resolveSpawnParentSessionID` and then resolved to a live `(window, tab)` binding.
    ///
    /// Oversight authority is incarnation-scoped, so a session UUID is not a sufficient caller
    /// identity: the same UUID can be live in two windows at once. The routed source tab is what the
    /// server actually knows, so the endpoint is built from it and cross-checked against the session
    /// the spawn-parent resolver reports, and any disagreement fails closed.
    @MainActor
    func resolveAgentSessionLinkObserverEndpoint(
        route routeResources: MCPHostRouteResources,
        metadata: MCPRequestMetadata,
        targetWindow: WindowState
    ) async -> DomainAgentSessionLinkEndpointIdentity? {
        guard let sourceTabID = await resolveSpawnParentSourceTabIDForAgentSessionCreation(
            route: routeResources,
            metadata: metadata
        ) else {
            return nil
        }
        let agentModeVM = targetWindow.agentModeViewModel
        guard let sessionID = agentModeVM.mcpSpawnParentSessionID(sourceTabID: sourceTabID),
              let endpoint = agentModeVM.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: sourceTabID),
              endpoint.sessionID == sessionID
        else {
            return nil
        }
        return endpoint
    }
}
