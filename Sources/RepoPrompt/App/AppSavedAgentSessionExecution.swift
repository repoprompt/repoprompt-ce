import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// App composition for a saved Agent carrier. Dependencies describe app authority, not an
/// active presenter. Runtime publication still happens only through the canonical store.
@MainActor
enum AppSavedAgentSessionExecution {
    typealias Target = AgentSavedSessionTargetLoader.Target
    typealias InstallRoute = (AgentSessionRuntimeHost) async throws -> Void

    struct ApprovedLinkOrigin {
        let observer: DomainAgentSessionLinkEndpointIdentity
        let target: AgentSessionRuntimeStore.WriterIdentity
        let canonicalWriters: [AgentSessionRuntimeStore.WriterIdentity]
    }

    /// Retain both admitted incarnations across the asynchronous administration call.
    static let approvedLinkOrigin = BoxedTaskLocal<ApprovedLinkOrigin?>(nil)

    /// The admission continuation can read canonical bytes asynchronously; the membership
    /// projector stays synchronous and joins this proof to the still-current exact writer.
    static func captureApprovedLinkOrigin(
        observer: DomainAgentSessionLinkEndpointIdentity, writer: AgentSessionRuntimeStore.Writer
    ) async -> ApprovedLinkOrigin {
        let candidates = [writer] + [exactLinkObserverWriter(observer)].compactMap(\.self)
        let allowed = await canonicalLinkWriters(candidates, expectedObserver: observer)
        return .init(observer: observer, target: writer.identity, canonicalWriters: allowed)
    }

    static func revalidateApprovedLinkOrigin(_ origin: ApprovedLinkOrigin, writer: AgentSessionRuntimeStore.Writer) async -> Bool {
        guard origin.target == writer.identity else { return false }
        let candidates = [writer] + [exactLinkObserverWriter(origin.observer)].compactMap(\.self)
        let expected = origin.canonicalWriters
        guard !expected.isEmpty else { return true } // This transaction did not use a canonical fallback.
        let current = await canonicalLinkWriters(candidates.filter { expected.contains($0.identity) }, expectedObserver: origin.observer)
        return expected.allSatisfy { current.contains($0) }
    }

    private static func exactLinkObserverWriter(_ observer: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionRuntimeStore.Writer? {
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: observer.sessionID, expectedWorkspaceID: observer.workspaceID
        ), writer.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: observer.tabID) == observer else { return nil }
        return writer
    }

    private static func canonicalLinkWriters(
        _ writers: [AgentSessionRuntimeStore.Writer], expectedObserver: DomainAgentSessionLinkEndpointIdentity
    ) async -> [AgentSessionRuntimeStore.WriterIdentity] {
        let receipts = writers.compactMap { writer in
            writer.scope.executableHost.map { (writer: writer, host: $0, activation: $0.workspaceActivation) }
        }
        guard let runtime = receipts.first?.host.route,
              receipts.allSatisfy({ $0.host.route.domainRuntimeIdentity == runtime.domainRuntimeIdentity })
        else { return [] }
        let snapshots = await runtime.canonicalWorkspaceSnapshots(Set(receipts.map(\.writer.identity.workspaceID)))
        guard !Task.isCancelled else { return [] }
        return receipts.compactMap { receipt -> AgentSessionRuntimeStore.WriterIdentity? in
            let identity = receipt.writer.identity
            let host = receipt.host
            let tabID = receipt.writer.session.tabID
            guard let snapshot = snapshots[identity.workspaceID], snapshot.health != .removed,
                  !host.route.isClosing, host.workspaceActivation === receipt.activation,
                  (try? receipt.writer.admitCommand().get()) != nil,
                  identity.sessionID != expectedObserver.sessionID
                  || receipt.writer.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID) == expectedObserver
            else { return nil }
            if let activation = receipt.activation {
                guard activation.owns(scope: receipt.writer.scope, route: host.route),
                      activation.executionTab(in: snapshot, workspaceID: identity.workspaceID, tabID: tabID, sessionID: identity.sessionID) != nil
                else { return nil }
            } else {
                let matches = snapshot.contexts.filter { $0.metadata.identity.contextID == tabID && $0.health != .removed }
                let tab = matches.first.flatMap { try? JSONDecoder().decode(ComposeTabState.self, from: $0.metadata.documentBytes) }
                guard matches.count == 1, tab?.id == tabID, tab?.activeAgentSessionID == identity.sessionID else { return nil }
            }
            return identity
        }
    }

    struct ProviderEnvironment {
        let resources: AgentRunProviderComposition
        let settings: APISettingsViewModel
        var claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory?
        var mcpTransport: MCPService?
        var modelRouterSettings: GlobalSettingsStore?
    }

    struct Lookup {
        let target: Target
        let catalog: AgentSavedSessionTargetLoader.Catalog
    }

    static func resolve(
        _ sessionID: UUID, domain: MCPDomainRuntime, workspaceID: UUID? = nil,
        isStillAuthorized: @MainActor () -> Bool
    ) async throws -> Lookup {
        try await resolve(sessionID, store: domain.workspaceStore, workspaceID: workspaceID, isStillAuthorized: isStillAuthorized)
    }

    /// A caller with an already-proven workspace can resolve within it. The unscoped
    /// lookup still requires a complete catalog before it can rule out duplicate targets.
    static func resolve(
        _ sessionID: UUID, store: DomainWorkspaceStore, workspaceID: UUID? = nil,
        isStillAuthorized: @MainActor () -> Bool
    ) async throws -> Lookup {
        let snapshots: [DomainWorkspaceSnapshot]
        let catalogRevision: UInt64?
        let unavailableIDs: Set<UUID>
        if let workspaceID {
            guard let exact = await store.canonicalWorkspaceSnapshot(workspaceID), exact.health.acceptsMutations else {
                throw AgentSavedSessionTargetLoader.Failure.changed
            }
            snapshots = [exact]
            catalogRevision = nil
            unavailableIDs = []
        } else {
            let catalog = await store.snapshot()
            guard catalog.isBootstrapped else { throw AgentSavedSessionTargetLoader.Failure.changed }
            unavailableIDs = catalog.unavailableWorkspaceIDs
            if !unavailableIDs.isEmpty, await !store.unavailableWorkspacesAreProvenAbsent(unavailableIDs) {
                guard !Task.isCancelled, isStillAuthorized() else { throw AgentSavedSessionTargetLoader.Failure.changed }
                throw AgentSavedSessionTargetLoader.Failure.catalogIncomplete
            }
            snapshots = catalog.workspaces.filter { $0.health != .removed }
            catalogRevision = catalog.catalogRevision
        }
        guard !Task.isCancelled, isStillAuthorized() else { throw AgentSavedSessionTargetLoader.Failure.changed }
        let workspaces = try snapshots.map { try WorkspaceModel.sessionWorkspace(from: $0.document) }
        func workspace(_ id: UUID) -> WorkspaceModel? {
            workspaces.first { $0.id == id }
        }
        let target = try await AgentSavedSessionTargetLoader.load(
            sessionID: sessionID, workspaces: workspaces,
            readRecord: { try await AgentSessionDataService.shared.metadataRecordForSessionID($0, for: $1) },
            currentMetadata: { _ in nil }, currentWorkspace: workspace,
            isAvailable: { !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID) },
            isCurrent: { _ in isStillAuthorized() }
        ).get()
        let validate: (Target) async -> Bool = { candidate in
            let current: DomainWorkspaceSnapshot?
            if let catalogRevision {
                // A temporary folder can return without a catalog revision change. Re-prove
                // absence and check the same membership after the probe suspends.
                if !unavailableIDs.isEmpty, await !store.unavailableWorkspacesAreProvenAbsent(unavailableIDs) { return false }
                let latest = await store.snapshot()
                guard latest.catalogRevision == catalogRevision, latest.unavailableWorkspaceIDs == unavailableIDs else { return false }
                if !unavailableIDs.isEmpty {
                    let loadedIDs = latest.workspaces.lazy.filter { $0.health != .removed }.map(\.document.workspaceID)
                    guard latest.health.acceptsMutations, Set(loadedIDs) == Set(workspaces.map(\.id)) else { return false }
                }
                current = latest.workspaces.first { $0.document.workspaceID == candidate.workspace.id }
            } else {
                current = await store.canonicalWorkspaceSnapshot(candidate.workspace.id)
            }
            guard let original = snapshots.first(where: { $0.document.workspaceID == candidate.workspace.id }),
                  let current, current.health != .removed,
                  current.document.fileURL == original.document.fileURL,
                  workspaceID == nil || current.health.acceptsMutations,
                  let decoded = try? WorkspaceModel.sessionWorkspace(from: current.document) else { return false }
            return candidate.carrier(in: decoded) != nil
        }
        guard await validate(target), !Task.isCancelled, isStillAuthorized() else {
            throw AgentSavedSessionTargetLoader.Failure.changed
        }
        return Lookup(target: target, catalog: .init(
            workspaces: { workspaces }, currentWorkspace: workspace, currentMetadata: { _, _ in nil },
            isCurrent: { candidate in workspace(candidate.workspace.id).flatMap { candidate.carrier(in: $0) } != nil },
            validateCanonicalTarget: validate
        ))
    }

    static func hydrateOriginal(
        _ writer: AgentSessionRuntimeStore.Writer, lookup: Lookup,
        isStillAuthorized: @escaping @MainActor () -> Bool
    ) async throws -> AgentSavedSessionTargetLoader.RuntimeLoad {
        guard let host = writer.scope.executableHost, !host.route.isClosing,
              writer.identity.workspaceID == lookup.target.workspace.id else { throw AgentSavedSessionTargetLoader.Failure.changed }
        let workspace = lookup.target.workspace
        let storage = AgentSessionStorageInputs(
            workspaceID: workspace.id, workspaceWithID: { $0 == workspace.id ? workspace : nil },
            displayName: { _ in lookup.target.entry.name }, isSuppressed: { AppLaunchConfiguration.current.suppressesAgentSessionPersistence },
            attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
        )
        let availability = if let available = host.workspaceActivation?.modelAvailability {
            available
        } else {
            try await makeProviderSettings().agentModeAvailabilityContext
        }
        try Task.checkCancellation()
        guard isStillAuthorized(), writer.isCurrent, !host.route.isClosing else {
            throw AgentSavedSessionTargetLoader.Failure.changed
        }
        return try await AgentSavedSessionTargetLoader.loadRuntime(
            sessionID: writer.identity.sessionID, scope: writer.scope, catalog: lookup.catalog, storage: storage,
            selection: { AgentSessionHydrationRuntime.selection(for: $0, availability: availability, codexDynamicModels: nil) },
            codexPolicy: { host.codexCoordinator.selectionPolicy(forModelRaw: $0.modelRaw, includeGlobalFallback: true) },
            isStillAuthorized: { isStillAuthorized() && !host.route.isClosing }, originalColdWriter: writer
        ).get()
    }

    static func compose(
        target: Target, catalog: AgentSavedSessionTargetLoader.Catalog,
        domain: MCPDomainRuntime, installRoute: InstallRoute, providerEnvironment: ProviderEnvironment?,
        rootProbeCheckpoint: WorkspaceRootDirectoryProbe.Checkpoint?, isStillAuthorized: @escaping @MainActor () -> Bool
    ) async throws -> AgentSavedSessionTargetLoader.RuntimeLoad {
        try Task.checkCancellation()
        guard isStillAuthorized(), !AppLaunchConfiguration.current.suppressesAgentSessionPersistence else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }

        let workspace = target.workspace
        let loadablePaths = StandardizedPath.canonicalWorkspaceRootPaths(
            WorkspaceManagerViewModel.loadableRepoPaths(for: workspace)
        )
        if !loadablePaths.isEmpty {
            let failure = try await WorkspaceRootDirectoryProbe().run(paths: loadablePaths, attemptID: UUID(), checkpoint: rootProbeCheckpoint)
            try Task.checkCancellation()
            guard isStillAuthorized() else { throw AgentSavedSessionTargetLoader.Failure.changed }
            if let failure { throw AgentSavedSessionTargetLoader.Failure.rootsUnavailable(failure) }
        }
        let providerSettings = if let providerEnvironment { providerEnvironment.settings } else { try await makeProviderSettings() }
        try Task.checkCancellation()
        guard isStillAuthorized() else { throw AgentSavedSessionTargetLoader.Failure.changed }
        let owner = MCPHostRouteResources.LeaseOwner(
            identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: domain.routingCoordinator, runtime: domain
        )
        guard let routeLease = owner.acquire(.execution) else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        let route = owner.route
        let settings = providerEnvironment?.modelRouterSettings ?? GlobalSettingsStore.shared
        let diagnostics = AppAgentSessionLinkCatalogEventSink()
        let perf = AppAgentModePerfRecorder()
        let paths = AgentSessionRuntimeHost.makeSessionWorkspaceProviders {
            StandardizedPath.canonicalWorkspaceRootPaths(
                workspace.isSystemWorkspace ? [] : workspace.repoPaths
            ).first
        }
        let host = AgentSessionRuntimeHost(
            route: route, executionRouteLease: routeLease,
            workspacePath: paths.sessionWorkspacePath, runtimeWorkspacePaths: paths.codexRuntimeWorkspacePaths,
            connectionPolicyInstaller: AgentSessionRuntimeHost.defaultConnectionPolicyInstaller,
            modelRouterSettingsStore: settings, catalogDiagnosticsSink: diagnostics, perfRecorder: perf,
            providerResources: providerEnvironment?.resources, claudeControllerFactory: providerEnvironment?.claudeControllerFactory
        )
        // A saved carrier does not attach a presenter to this physical route. Disposal is
        // requested exactly once, and waits for the transferred execution lease's release.
        await owner.requestTerminalDisposal()
        let authority = DomainWorkspaceAuthorityClient(
            store: domain.workspaceStore, windowID: route.identity.routeID, metadataPathPolicy: domain.configuration.metadataPathPolicy
        )
        let canonicalStorage = AgentSessionPersistenceRuntime.CanonicalStorage(workspaceID: workspace.id) { id in
            guard let snapshot = await authority.canonicalWorkspaceSnapshot(id), snapshot.health != .removed else { return nil }
            return try? await WorkspaceFileDecodeCache.shared.documentPreparation.sessionWorkspace(from: snapshot.document)
        }
        let storage = AgentSessionStorageInputs(
            workspaceID: workspace.id, workspaceWithID: { $0 == workspace.id ? workspace : nil },
            displayName: { [weak host] _ in host?.workspaceActivation?.savedTitle ?? target.entry.name }, isSuppressed: { AppLaunchConfiguration.current.suppressesAgentSessionPersistence },
            attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
        )
        host.scope.persistence.composition = storage.persistenceComposition(scope: host.scope, canonicalStorage: canonicalStorage)
        let registry = AppDomainRuntimeComposition.shared.workspaceRuntimeRegistry(for: domain, settingsStore: settings)
        let resources = await AgentHostWorkspaceResources.attach(
            workspaceID: workspace.id, rootPaths: workspace.repoPaths, registry: registry, contexts: domain.contextStore
        )
        let files = resources.files
        let index = AgentWorkspaceSessionIndexStore()
        index.receiveWorkspaceSwitchNotification(workspace)
        let loaded: AgentSavedSessionTargetLoader.RuntimeLoad
        var pendingRetentions: [WorkspaceFileContextStore.RootRetention] = []
        do {
            guard isStillAuthorized() else { throw AgentSavedSessionTargetLoader.Failure.changed }
            guard let settingsLease = APISettingsRuntimeLease.acquire(from: providerSettings) else {
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            do {
                try await host.installWorkspaceActivation(.init(
                    windowID: route.identity.routeID, authority: authority, activations: index,
                    resources: resources, settings: settingsLease, savedTarget: target
                ), attachmentWorkspaceDirectory: FileManager.default.temporaryDirectory, suppressesAttachmentPersistence: false)
            } catch {
                settingsLease.release()
                throw error
            }
            let fileSystemSettings = settings.fileSystemSettingsSnapshot()
            var rootIDs: [UUID] = []
            rootIDs.reserveCapacity(loadablePaths.count)
            for path in loadablePaths {
                try Task.checkCancellation()
                guard isStillAuthorized() else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
                do {
                    let retained = try await files.loadOrJoinAndRetainPrimaryRoot(path: path, fileSystemSettings: fileSystemSettings)
                    pendingRetentions.append(retained.retention)
                    rootIDs.append(retained.root.id)
                } catch {
                    guard isStillAuthorized(), !Task.isCancelled else { throw AgentSavedSessionTargetLoader.Failure.changed }
                    throw AgentSavedSessionTargetLoader.Failure.rootsUnavailable(.loadFailed)
                }
            }
            guard let activation = host.workspaceActivation, isStillAuthorized() else {
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            try await activation.retainHostFileResources(rootIDs: rootIDs)
            for retention in pendingRetentions {
                await files.releaseRootRetention(retention)
            }
            pendingRetentions.removeAll()
            guard isStillAuthorized(), !Task.isCancelled else { throw AgentSavedSessionTargetLoader.Failure.changed }
            try host.installHostRunExecution(sessionTitle: { [weak activation] _ in activation?.savedTitle ?? target.entry.name }, settings: settings, perf: perf, diagnostics: diagnostics)
            try await installRoute(host)
            var catalog = catalog
            let validateCatalog = catalog.validateCanonicalTarget
            catalog.validateCanonicalTarget = { candidate in
                if let validateCatalog, await !validateCatalog(candidate) { return false }
                guard candidate.workspace.id == workspace.id, candidate.entry.id == target.entry.id,
                      candidate.tab.id == target.tab.id, candidate.stashedTabID == target.stashedTabID,
                      let current = await canonicalStorage.readWorkspace(workspace.id) as? WorkspaceModel
                else { return false }
                return target.carrier(in: current) != nil
            }
            loaded = try await AgentSavedSessionTargetLoader.loadRuntime(
                sessionID: target.entry.id, scope: host.scope, catalog: catalog, storage: storage,
                selection: { payload in
                    AgentSessionHydrationRuntime.selection(for: payload, availability: activation.modelAvailability ?? .none, codexDynamicModels: nil)
                }, codexPolicy: { host.codexCoordinator.selectionPolicy(forModelRaw: $0.modelRaw, includeGlobalFallback: true) },
                isStillAuthorized: isStillAuthorized
            ).get()
        } catch {
            for retention in pendingRetentions {
                await files.releaseRootRetention(retention)
            }
            if host.workspaceActivation == nil { await resources.releaseRuntimeAttachment() }
            host.beginRetirement().startIfNeeded()
            throw error
        }
        guard loaded.writer.scope === host.scope else {
            host.beginRetirement().startIfNeeded()
            return loaded
        }
        host.scope.retainExecutableHost()
        return loaded
    }

    private static func makeProviderSettings() async throws -> APISettingsViewModel {
        let keys = KeyManager()
        let settings = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys)
        // An approved delivery can dispatch as soon as the writer is published. Ready the app
        // settings before then; a stuck load must not hold the requester, route or writer.
        let ready = await settings.awaitInitialAgentProviderSettings(until: .now.advanced(by: .seconds(8)))
        try Task.checkCancellation()
        guard ready else { throw AgentSavedSessionTargetLoader.Failure.providerSettingsUnavailable }
        return settings
    }
}

extension AgentSessionRuntimeHost {
    /// Shared execution composition for app-resident canonical hosts. Installation needs no
    /// session, window, or presenter; each request supplies its original host resources.
    func installHostRunExecution(
        sessionTitle: @escaping @MainActor (AgentTabSession) -> String, settings: GlobalSettingsStore,
        perf: any AgentModePerfRecording, diagnostics: any AgentSessionLinkCatalogEventSink
    ) throws {
        let links = try installCanonicalLinkExecution(skillCatalog: AgentSkillCatalog(), perfRecorder: perf, diagnostics: diagnostics)
        scope.mcp.installRunRoute(id: routeID, bindings: route.runRouteBindings)
        let enable: AgentRunExecutionContracts.MCPServerEnabler = { [route] in await route.ensureHostProviderTransport() }
        installCodexRuntime(codexCoordinator, routeID: routeID, approvalStore: .shared, links: links, mcpServerEnabler: enable, modelRouterSettingsStore: settings)
        let input = makeCanonicalInputEnvironment()
        claudeCoordinator.installHostCapabilities(
            makeClaudeCapabilities(links: links, inputEnvironmentForSession: input, sessionTitle: sessionTitle),
            providerBindingService: providerBindingService
        )
        let tools = route.toolExecutionRuntime
        let publication = scope.mcp
        let dependencies = AgentModeRunService.Dependencies(
            windowID: routeID, connectionPolicyInstaller: Self.defaultConnectionPolicyInstaller,
            expectedPIDPolicyArmer: { _ in false }, mcpServerEnabler: enable,
            codexCoordinator: codexCoordinator, claudeCoordinator: claudeCoordinator, shouldManageCodexTooling: true,
            providerRuntimePermissionResolver: { [providerBindingService] in providerBindingService.runtimePermission(for: $0, profile: $1) },
            bindPendingOracleReviewContext: { publication.mcpBindPendingAgentRunOracleReviewContext(tabID: $0, runID: $1) },
            cancelMCPToolsForRun: { _ = tools.cancelActiveToolsForRun(runID: $0, reason: $1) },
            awaitNoActiveMCPTools: { try await tools.awaitNoActiveToolExecutions(runID: $0) },
            activeAgentRunWaitQuery: { tools.hasActiveChildAgentRunWaits(runID: $0) },
            childAgentRunWaitDrainTimeoutSeconds: Self.childAgentRunWaitDrainTimeoutSeconds
        )
        scope.installExecution(makeExecution(
            dependencies: dependencies, inputEnvironmentForSession: input,
            sessionTitle: sessionTitle, prepareLaunch: { nil }, perfRecorder: perf
        ))
    }
}
