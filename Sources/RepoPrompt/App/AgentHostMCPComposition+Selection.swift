import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension AgentSessionRuntimeHost {
    func makeHostFileReadResources(_ lease: AgentHostWorkspaceResources.Lease) -> MCPFileReadResources {
        .init(workspace: lease, settings: modelRouterSettingsStore, contentEffects: .init(
            artifact: { [weak self] requested, translated, start, count, _, lookup, worktreeScope in
                guard let self else { throw MCPFileToolAuthorityFailure.superseded }
                return try await readHostSelectedGitArtifact(requested: requested, translated: translated, start: start, count: count, lookup: lookup, worktreeScope: worktreeScope)
            },
            selectRead: { [weak self] connection, snapshot, validateResources, lookup, reply, path, physical in
                guard let self, let intent = AutoSliceSelection.readFileSelection(from: reply, fallbackPath: path) else { return nil }
                let ranges: [LineRange]? = if case let .slice(entry) = intent { entry.ranges } else { nil }
                return try await applyHostReadSelection(connection, snapshot: snapshot, validateResources: validateResources, lookup: lookup, files: [physical], slices: ranges.map { [physical: $0] } ?? [:])
            }, selectSearch: { [weak self] connection, snapshot, validateResources, lookup, mode, lines, reply, paths in
                guard let self, !paths.isEmpty else { return nil }
                var slices: [String: [LineRange]] = [:]
                if AutoSliceSelection.shouldSliceFileSearch(mode: mode, contextLines: lines) {
                    let ranges = Dictionary(uniqueKeysWithValues: AutoSliceSelection.searchEntries(from: reply.contentMatchGroups).map { ($0.path, $0.ranges) })
                    for path in paths {
                        let projected = lookup.bindingProjection?.projectedLogicalDisplayPath(forPhysicalPath: path) ?? path
                        if let lines = ranges[projected] { slices[path] = lines }
                    }
                }
                return try await applyHostReadSelection(connection, snapshot: snapshot, validateResources: validateResources, lookup: lookup, files: paths, slices: slices)
            }
        ), hostExecutionTab: { [weak self] snapshot, connection in
            guard let self else { return nil }
            if let discovery = route.discoveryRun(connection) as? AppHostContextBuilderRun, discovery.host === self { return discovery.tab }
            guard let command = hostFileCommand(connection) else { return nil }
            return workspaceActivation?.executionTab(in: snapshot, command: command)
        })
    }

    func executeHostSelection(
        args: [String: Value], invocation: ToolInvocationContext
    ) async throws -> Value {
        let op = (args["op"]?.stringValue ?? "get").lowercased()
        let mode = (args["mode"]?.stringValue ?? "full").lowercased()
        guard ["get", "clear", "set", "preview", "add", "remove", "promote", "demote"].contains(op) else {
            throw MCPError.invalidParams("Unsupported op '\(op)' for manage_selection when tab context is active")
        }
        guard ["full", "slices", "codemap_only"].contains(mode) else { throw MCPError.invalidParams("Unknown selection mode") }
        let codeMapsDisabled = modelRouterSettingsStore.globalCodeMapsDisabled()
        if codeMapsDisabled, mode == "codemap_only" || op == "demote" {
            throw MCPError.invalidParams(MCPSelectionArguments.codeMapsGloballyDisabledMCPMessage)
        }
        guard let activation = workspaceActivation else { throw MCPFileToolAuthorityFailure.unavailable }
        let origin = try await captureHostFileInvocation(invocation)
        let advertisements = origin.discovery?.gitArtifactAdvertisements ?? activation.gitArtifactAdvertisements
        let tab = origin.tab
        let store = origin.lease.resources.files
        let lookup = origin.lookup
        if op != "get" { _ = await store.awaitAppliedIngress(rootScope: lookup.rootScope) }
        try Task.checkCancellation()
        let physical = lookup.physicalizeSelection(tab.selection)
        let input = MCPSelectionArguments.parse(
            rawPaths: args["paths"]?.arrayValue?.compactMap(\.stringValue) ?? [], slicesValue: args["slices"]
        )
        let isArtifact = { (path: String) in path == "_git_data" || path.hasPrefix("_git_data/") }
        let artifacts: MCPManageSelectionArtifactResolution?
        if ["set", "add", "preview", "remove"].contains(op),
           input.paths.contains(where: isArtifact) || input.sliceInputs.contains(where: { isArtifact($0.path) })
        {
            let capability = try await hostGitArtifactCapability(for: origin)
            let resolved = await MCPManageSelectionArtifactResolver(store: store, registry: advertisements).resolve(.init(
                paths: input.paths, sliceInputs: input.sliceInputs, use: op == "remove" ? .remove : .insert, mode: mode,
                physicalSelection: physical, identity: .init(workspaceID: origin.command.identity.workspaceID, tabID: tab.id),
                capability: capability
            ))
            artifacts = resolved
        } else { artifacts = nil }
        let selection = try await MCPSelectionArguments.applying(
            op: op, mode: mode, strict: args["strict"]?.boolValue == true, to: physical, inputs: input,
            artifacts: artifacts, lookup: lookup, service: .init(store: store, codemapsGloballyDisabled: codeMapsDisabled)
        ) { paths, _ in "No selection inputs resolved: " + paths.joined(separator: ", ") }
        let validatesOrigin: @MainActor @Sendable () async -> Bool = {
            if let fence = artifacts?.fence {
                let root = fence.capability.gitDataRoot
                guard await store.exactRootRef(path: root.standardizedFullPath, kind: .workspaceGitData) == root,
                      await SelectedGitDiffArtifactAuthorizationService().visibleRootCheckoutsAreCurrent(capability: fence.capability, store: store),
                      fence.grantSnapshot.map({ advertisements.isCurrent($0) }) ?? true
                else { return false }
            }
            do { try await origin.requireCurrent()
                return true
            } catch { return false }
        }
        guard await validatesOrigin() else { throw MCPFileToolAuthorityFailure.superseded }
        let next = lookup.logicalizeSelection(selection.selection)
        let view = args["view"]?.stringValue?.lowercased() ?? "summary"
        var include: Set = ["selection", "tokens"]
        if view == "content" { include.insert("files") }
        if view == "codemaps" { include.insert("code") }
        let display: FilePathDisplay = args["path_display"]?.stringValue == "full" ? .full : .relative
        let rendered: ToolResultDTOs.PromptContextDTO
        if let discovery = origin.discovery {
            rendered = try await discovery.render(selection: next, include: include, display: display)
        } else {
            let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: origin.lease.snapshot.document.documentBytes)
            let source = try await origin.freezeOracleReviewSource(workspace: workspace, storageDirectory: route.workspaceStorageDirectory)
            let gitContext = source.reviewGitContext.capturingCompleteDiffRoot(source.reviewGitContext.completeDiffRootPath.map(GitRepoRootAuthorization.canonicalPath))
            rendered = try await origin.copyContext(workspace: workspace).render(
                selection: next,
                prompt: tab.contextOverrides.useOverridePrompt ? tab.contextOverrides.overridePromptText : tab.promptText,
                tabID: tab.id,
                files: store,
                lookup: lookup,
                reviewGitContext: gitContext,
                include: include,
                display: display
            )
        }
        guard await validatesOrigin() else { throw MCPFileToolAuthorityFailure.superseded }
        if op != "preview", op != "get", next != tab.selection {
            let current = try await origin.currentWorkspace()
            _ = try await commitToolSelection(
                next, origin: origin, in: current, validatesOrigin: validatesOrigin
            )
        }
        return try Value(rendered.selectionReply(status: op == "preview" ? "preview" : "ok", invalid: selection.invalid, autoEnabled: next.codemapAutoEnabled).filtered(view: view))
    }

    func commitToolSelection(
        _ selection: StoredSelection,
        origin: HostFileInvocation, in snapshot: DomainWorkspaceSnapshot,
        validatesOrigin: @escaping @MainActor @Sendable () async -> Bool
    ) async throws -> DomainWorkspaceSnapshot? {
        guard let activation = workspaceActivation else { throw MCPFileToolAuthorityFailure.superseded }
        if let discovery = origin.discovery {
            guard await validatesOrigin(), discovery.accepts(origin.connection.connectionID), discovery.tab.selection == origin.tab.selection else { throw MCPFileToolAuthorityFailure.superseded }
            discovery.tab.selection = selection
            return nil
        }
        return try await activation.commitHostSelection(selection, replacing: origin.tab.selection, in: snapshot, command: origin.command, connectionID: origin.connection.connectionID, validatesOrigin: validatesOrigin)
    }

    private func hostSelectionOriginIsCurrent(
        _ invocation: ToolInvocationContext, connection: MCPHostRouteResources.FileReadConnection,
        command: AgentSessionRuntimeStore.Command
    ) async -> Bool {
        guard await ServerNetworkManager.shared.validateToolInvocationContext(
            invocation, expectedWindowID: routeID, expectedServerViewModelIdentity: ObjectIdentifier(route)
        ) else { return false }
        return !Task.isCancelled && hostFileCommand(connection)?.identity == command.identity
    }

    private func applyHostReadSelection(
        _ connection: MCPHostRouteResources.FileReadConnection, snapshot: DomainWorkspaceSnapshot,
        validateResources: MCPFileReadResources.ReadResourceCheck, lookup: WorkspaceLookupContext,
        files: [String], slices additions: [String: [LineRange]]
    ) async throws -> DomainWorkspaceSnapshot? {
        if route.discoveryRun(connection) != nil { return nil }
        guard let invocation = MCPInvocationContextBridge.current,
              invocation.connectionID == connection.connectionID,
              let original = hostFileCommand(connection), let activation = workspaceActivation
        else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let purpose = await ServerNetworkManager.shared.runPurpose(for: connection.connectionID)
        guard AutoSliceSelection.shouldApply(purpose: purpose, hasVirtualContext: true) else { return nil }
        let validatesOrigin: @MainActor @Sendable () async -> Bool = {
            guard await self.hostSelectionOriginIsCurrent(invocation, connection: connection, command: original) else { return false }
            do { try await validateResources() }
            catch { return false }
            return self.hostFileCommand(connection)?.identity == original.identity
        }
        guard await validatesOrigin(), let tab = activation.executionTab(in: snapshot, command: original) else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let selection = lookup.physicalizeSelection(tab.selection)
        var selected = selection.selectedPaths
        var slices = selection.slices
        for path in files {
            let wasSelected = selected.contains(path)
            if !wasSelected { selected.append(path) }
            if let ranges = additions[path] {
                // A partial read must not reduce an already-selected full file to a slice.
                if !wasSelected || slices[path] != nil {
                    slices[path] = SliceRangeMath.normalize((slices[path] ?? []) + ranges)
                }
            } else {
                slices.removeValue(forKey: path)
            }
        }
        let next = lookup.logicalizeSelection(.init(
            selectedPaths: selected, manualCodemapPaths: selection.manualCodemapPaths,
            slices: slices, codemapAutoEnabled: selection.codemapAutoEnabled
        ))
        return try await activation.commitHostSelection(
            next, replacing: tab.selection, in: snapshot, command: original,
            connectionID: connection.connectionID, validatesOrigin: validatesOrigin
        )
    }
}
