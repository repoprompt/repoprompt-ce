import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension AgentSessionRuntimeHost {
    @MainActor
    final class HostSelectionCommitReceipt {
        var snapshot: DomainWorkspaceSnapshot?
        var selection: StoredSelection?
    }

    @MainActor
    struct HostFileInvocation {
        let lease: AgentHostWorkspaceResources.Lease
        let tab: ComposeTabState
        let lookup: WorkspaceLookupContext
        let command: AgentSessionRuntimeStore.Command
        let connection: MCPHostRouteResources.FileReadConnection
        var discovery: AppHostContextBuilderRun?
        var savedContextRevision: UInt64 = 0
        let requireRetainedWorkspace: @MainActor @Sendable () async throws -> DomainWorkspaceSnapshot
        let selectionCommit: HostSelectionCommitReceipt
        let currentWorkspace: @MainActor @Sendable () async throws -> DomainWorkspaceSnapshot
        var worktreeScopeIsCurrent: (@MainActor @Sendable () async -> Bool)?

        func mutationController(_ outer: DomainMutationCommitController) -> DomainMutationCommitController {
            DomainMutationCommitController(
                admitPhysicalTargets: { paths, mappings in
                    try await requireCurrent()
                    try await outer.admitPhysicalTargets(paths, rootMappings: mappings)
                    try await requireCurrent()
                }, physicalMutationGuard: {
                    try await requireCurrent()
                    let guardReceipt = try await outer.physicalMutationGuard()
                    try await requireCurrent()
                    return guardReceipt
                }, physicalMutationCapability: {
                    try await requireCurrent()
                    let capability = try await outer.physicalMutationCapability()
                    try await requireCurrent()
                    return capability
                }, willCommit: {
                    try await requireCurrent()
                    try await outer.willCommit()
                }
            )
        }

        var requireCurrent: @MainActor @Sendable () async throws -> Void {
            let read = currentWorkspace
            return { _ = try await read() }
        }
    }

    func captureHostFileInvocation(_ invocation: ToolInvocationContext) async throws -> HostFileInvocation {
        if let discovery = route.discoveryRun(invocation.metadata) as? AppHostContextBuilderRun {
            return try await discovery.fileInvocation(invocation)
        }
        guard let activation = workspaceActivation, let base = activation.catalogFileLease else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let connection = try route.fileReadConnection(metadata: invocation.metadata, workspaceID: base.snapshot.document.workspaceID)
        guard let command = hostFileCommand(connection) else { throw MCPFileToolAuthorityFailure.superseded }
        let lease = try await base.capture(workspaceID: command.identity.workspaceID, authority: .canonical) {
            activation.executionTab(in: $0, command: command) != nil
        }
        guard let tab = activation.executionTab(in: lease.snapshot, command: command) else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        return try await AgentHostFileInvocationScopeAuthority.build(
            host: self,
            activation: activation,
            lease: lease,
            tab: tab,
            command: command,
            connection: connection,
            invocation: invocation
        )
    }

    func executeHostApplyEdits(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        guard let activation = workspaceActivation, let interactions = scope.installedInteractions,
              let outer = MCPDomainMutationCommitContext.controller
        else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let origin = try await captureHostFileInvocation(invocation)
        guard await ServerNetworkManager.shared.runPurpose(for: origin.connection.connectionID) == .agentModeRun else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let requireCurrent = origin.requireCurrent
        let controller = origin.mutationController(outer)
        let previousSelection = origin.tab.selection
        let lookup = origin.lookup
        let selection = lookup.physicalizeSelection(previousSelection)
        let context = MCPApplyEditsToolProvider.ExecutionContext(
            metadata: invocation.metadata, workspaceID: origin.command.identity.workspaceID, tabID: origin.tab.id,
            store: origin.lease.resources.files, lookup: lookup, approvalStore: interactions.approvalStore,
            approvalScope: ApplyEditsApprovalScope(windowID: routeID, tabID: origin.tab.id),
            capturedSelectedPaths: Set(selection.selectedPaths), requireCurrent: requireCurrent,
            selectCreated: { file in
                guard let file else { return "The file was written, but it is not yet indexed for selection." }
                let path = file.standardizedFullPath
                var slices = selection.slices
                slices.removeValue(forKey: path)
                let updated = lookup.logicalizeSelection(.init(
                    selectedPaths: selection.selectedPaths.contains(path) ? selection.selectedPaths : selection.selectedPaths + [path],
                    manualCodemapPaths: selection.manualCodemapPaths, slices: slices, codemapAutoEnabled: selection.codemapAutoEnabled
                ))
                return await Self.commitCreatedFileSelection(
                    updated,
                    replacing: previousSelection,
                    activation: activation,
                    origin: origin,
                    requireCurrent: requireCurrent
                )
            }
        )
        return try await MCPDomainMutationCommitContext.controllerTaskLocal.withValue(controller) {
            try await MCPApplyEditsToolProvider.executeHost(args: args, context: context)
        }
    }

    private static func commitCreatedFileSelection(
        _ updated: StoredSelection,
        replacing previousSelection: StoredSelection,
        activation: AgentSessionHostWorkspaceActivation,
        origin: HostFileInvocation,
        requireCurrent: @escaping @MainActor @Sendable () async throws -> Void
    ) async -> String? {
        do {
            let current = try await origin.currentWorkspace()
            _ = try await activation.commitHostSelection(
                updated, replacing: previousSelection, in: current, command: origin.command,
                connectionID: origin.connection.connectionID, validatesOrigin: {
                    do {
                        try await requireCurrent()
                        return true
                    } catch { return false }
                }
            )
            return nil
        } catch { return "The file was written, but the originating selection changed before it could be updated." }
    }
}

@MainActor
private enum AgentHostFileInvocationScopeAuthority {
    static func build(
        host: AgentSessionRuntimeHost,
        activation: AgentSessionHostWorkspaceActivation,
        lease: AgentHostWorkspaceResources.Lease,
        tab: ComposeTabState,
        command: AgentSessionRuntimeStore.Command,
        connection: MCPHostRouteResources.FileReadConnection,
        invocation: ToolInvocationContext
    ) async throws -> AgentSessionRuntimeHost.HostFileInvocation {
        let savedContextRevision = activation.savedContextRevision
        let store = lease.resources.files
        let lookup: WorkspaceLookupContext
        do {
            lookup = try await lease.lookupContext(for: connection.lookupSource)
        } catch is AgentWorkspaceLookupContextResolutionError {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        let boundWorktreeScopeProof: OracleBoundWorktreeScopeProof?
        let lifetime: WorkspaceSessionRootLifetimeSnapshot?
        if invocation.toolName == MCPWindowToolName.askOracle {
            boundWorktreeScopeProof = try await OracleBoundWorktreeScopeProof.capture(
                lookup: lookup,
                expectedSessionID: connection.lookupSource.activeAgentSessionID,
                expectedBindings: connection.lookupSource.worktreeBindings,
                store: store
            )
            lifetime = boundWorktreeScopeProof?.lifetime
        } else if let projection = lookup.bindingProjection {
            boundWorktreeScopeProof = nil
            lifetime = await store.sessionBoundRootScopeValidationSnapshot(
                lookup.rootScope,
                expectedPhysicalRoots: projection.physicalRootRefs
            )
            guard lifetime != nil else { throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable }
        } else {
            boundWorktreeScopeProof = nil
            lifetime = nil
        }
        let isBoundWorktreeScope = boundWorktreeScopeProof != nil || lifetime != nil
        let selectionCommit = AgentSessionRuntimeHost.HostSelectionCommitReceipt()
        let originalPaths = Set(lease.roots.compactMap { StandardizedPath.canonicalWorkspaceRootPath($0.fullPath) })
        let handle = host.route.catalogHandle
        let frozenOrigin = [MCPWindowToolName.contextBuilder, MCPWindowToolName.askOracle, MCPWindowToolName.oracleChatLog].contains(invocation.toolName)
        let isFileAction = invocation.toolName == MCPWindowToolName.fileActions
        let requiresActiveCatalog = frozenOrigin || isFileAction
        let requiresWritableWorkspace = isFileAction || lease.snapshot.health.acceptsMutations
        let stopFence = AgentRunStartStopFence(session: command.writer.session)
        let worktreeScopeIsCurrent: (@MainActor @Sendable () async -> Bool)? = boundWorktreeScopeProof.map { proof -> @MainActor @Sendable () async -> Bool in
            { [weak host] in
                guard let host,
                      connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings,
                      await lease.retainedRootsAreCurrent(),
                      await proof.isScopeCurrent(requireOpenWatcherIngress: false),
                      let current = await activation.authority.canonicalWorkspaceSnapshot(command.identity.workspaceID),
                      current.health != .removed,
                      current.document.fileURL == lease.snapshot.document.fileURL,
                      current.document.metadata.canonicalLoadableRepoPathSet == originalPaths,
                      current.document.metadata.customStoragePath == lease.snapshot.document.metadata.customStoragePath,
                      current.document.metadata.consolidatedIntoWorkspaceID == nil,
                      activation.executionTab(in: current, command: command) != nil,
                      host.workspaceActivation === activation,
                      await store.validateSessionRootAuthorizations(
                          proof.authorizations,
                          requireOpenWatcherIngress: false
                      ) == nil
                else { return false }
                return proof.isGenerationCurrent
                    && lease.rootsAreCurrent
                    && host.workspaceActivation === activation
                    && connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings
            }
        }
        let validate: @MainActor @Sendable (Bool) async throws -> DomainWorkspaceSnapshot = { [weak host] requiresConnection in
            try Task.checkCancellation()
            guard let host else { throw MCPFileToolAuthorityFailure.superseded }
            if isBoundWorktreeScope,
               connection.lookupSource.worktreeBindings != command.writer.session.worktreeBindings
            {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            if await !lease.retainedRootsAreCurrent() {
                throw isBoundWorktreeScope
                    ? MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                    : MCPFileToolAuthorityFailure.superseded
            }
            if let boundWorktreeScopeProof {
                guard await boundWorktreeScopeProof.isScopeCurrent(requireOpenWatcherIngress: false) else {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            } else if let lifetime, await !lifetime.isCurrent() {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            if requiresActiveCatalog, await !host.route.hasActiveCatalog() { throw MCPFileToolAuthorityFailure.superseded }
            if requiresConnection, await !ServerNetworkManager.shared.validateToolInvocationContext(
                invocation, expectedWindowID: host.routeID, expectedServerViewModelIdentity: ObjectIdentifier(host.route)
            ) { throw MCPFileToolAuthorityFailure.superseded }
            // Presentation can publish a different read overlay or save unrelated fields when
            // leaving this workspace. Neither changes the admitted execution incarnation.
            let current = await activation.authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
            try Task.checkCancellation()
            if isBoundWorktreeScope {
                guard connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings,
                      lease.rootsAreCurrent,
                      let current,
                      current.health != .removed,
                      current.document.fileURL == lease.snapshot.document.fileURL,
                      current.document.metadata.canonicalLoadableRepoPathSet == originalPaths,
                      !frozenOrigin || current.document.metadata.customStoragePath == lease.snapshot.document.metadata.customStoragePath,
                      !frozenOrigin || current.document.metadata.consolidatedIntoWorkspaceID == nil
                else {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            }
            if let boundWorktreeScopeProof {
                guard await store.validateSessionRootAuthorizations(
                    boundWorktreeScopeProof.authorizations,
                    requireOpenWatcherIngress: false
                ) == nil else {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            }
            try Task.checkCancellation()
            if let boundWorktreeScopeProof {
                guard boundWorktreeScopeProof.isGenerationCurrent,
                      lease.rootsAreCurrent,
                      connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings
                else {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            } else if let lifetime {
                guard lifetime.isGenerationCurrent(),
                      lease.rootsAreCurrent,
                      connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings
                else {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
            }
            guard let current,
                  lease.rootsAreCurrent,
                  host.workspaceActivation === activation,
                  command.isCurrent,
                  !requiresConnection || host.hostFileCommand(connection)?.identity == command.identity,
                  !requiresActiveCatalog || (host.route.catalogHandle == handle && !host.route.isClosing && stopFence.permitsStart(of: command.writer.session)),
                  connection.lookupSource.worktreeBindings == command.writer.session.worktreeBindings,
                  !frozenOrigin || current.document.metadata.customStoragePath == lease.snapshot.document.metadata.customStoragePath,
                  !frozenOrigin || current.document.metadata.consolidatedIntoWorkspaceID == nil,
                  current.health != .removed,
                  !requiresWritableWorkspace || current.health.acceptsMutations,
                  current.document.fileURL == lease.snapshot.document.fileURL,
                  current.document.metadata.canonicalLoadableRepoPathSet == originalPaths,
                  let currentTab = activation.executionTab(in: current, command: command),
                  frozenOrigin || currentTab.selection == (selectionCommit.selection ?? tab.selection)
            else { throw MCPFileToolAuthorityFailure.superseded }
            return current
        }
        let currentWorkspace: @MainActor @Sendable () async throws -> DomainWorkspaceSnapshot = { try await validate(true) }
        let retainedWorkspace: @MainActor @Sendable () async throws -> DomainWorkspaceSnapshot = { try await validate(false) }
        _ = try await currentWorkspace()
        return .init(
            lease: lease,
            tab: tab,
            lookup: lookup,
            command: command,
            connection: connection,
            savedContextRevision: savedContextRevision,
            requireRetainedWorkspace: retainedWorkspace,
            selectionCommit: selectionCommit,
            currentWorkspace: currentWorkspace,
            worktreeScopeIsCurrent: worktreeScopeIsCurrent
        )
    }
}
