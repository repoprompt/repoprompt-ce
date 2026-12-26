import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

@MainActor
final class MCPPromptContextToolProvider {
    private typealias Dependencies = (
        context: MCPAppPhysicalCapabilityAdapters.Context,
        selection: MCPAppPhysicalCapabilityAdapters.Selection,
        files: MCPAppPhysicalCapabilityAdapters.Files,
        prompt: MCPAppPhysicalCapabilityAdapters.Prompt
    )

    private let dependencies: Dependencies

    init(
        context: MCPAppPhysicalCapabilityAdapters.Context,
        selection: MCPAppPhysicalCapabilityAdapters.Selection,
        files: MCPAppPhysicalCapabilityAdapters.Files,
        prompt: MCPAppPhysicalCapabilityAdapters.Prompt
    ) {
        dependencies = (context: context, selection: selection, files: files, prompt: prompt)
    }

    func executeDomainRead(
        toolName: String,
        context _: DomainReadInvocationContext,
        appContext: MCPServerViewModel.DomainReadAppExecutionContext?,
        args: [String: Value]
    ) async throws -> Value {
        switch toolName {
        case MCPWindowToolName.workspaceContext:
            try await executeWorkspaceContext(args: args, appContext: appContext)
        case MCPWindowToolName.prompt:
            try await executePrompt(args: args, appContext: appContext)
        default:
            throw MCPError.invalidParams("Unsupported prompt/context read tool: \(toolName)")
        }
    }

    func executeWorkspaceContext(
        args: [String: Value],
        appContext: MCPServerViewModel.DomainReadAppExecutionContext? = nil
    ) async throws -> Value {
        let operation = MCPPromptContextOperation.parse(
            toolName: MCPWindowToolName.workspaceContext,
            arguments: args
        )
        if operation != .snapshot {
            var forwarded = args
            forwarded["op"] = .string(operation.rawValue)
            switch operation {
            case .export, .listPresets, .selectPreset:
                return try await executePromptBody(
                    operation: operation,
                    args: forwarded,
                    appContext: appContext
                )
            default:
                throw MCPError.invalidParams("Unsupported workspace_context op '\(operation.rawValue)'. Use snapshot, export, list_presets, or select_preset.")
            }
        }
        let includeArr = args["include"]?.arrayValue?.compactMap { $0.stringValue?.lowercased() } ?? ["prompt", "selection", "code", "tokens"]
        let display: FilePathDisplay = ((args["path_display"]?.stringValue ?? "relative").lowercased() == "full") ? .full : .relative
        let overridePreset = try await resolveCopyPresetOverride(args["copy_preset"])
        let metadata: MCPRequestMetadata
        let lookupContext: WorkspaceLookupContext
        if let appContext {
            metadata = appContext.metadata
            lookupContext = appContext.lookupContext
        } else {
            metadata = await dependencies.context.captureRequestMetadata()
            lookupContext = await dependencies.selection.resolveFileToolLookupContext(metadata)
        }
        try await MCPServerViewModel.requireReadFileAutoSelectionPrerequisite {
            try await dependencies.files.drainReadFileAutoSelection(metadata, .mirroredSelectionAndMetrics)
        }
        if includeArr.contains("files") {
            _ = try await (dependencies.context.requirePromptVM()).workspaceFileContextStore.awaitAppliedIngress(rootScope: lookupContext.rootScope)
        }
        let resolvedTabContext: MCPResolvedTabContextSnapshot = if let appContext {
            selectionRefreshedContext(appContext.resolvedTabContext)
        } else {
            try await dependencies.context.resolveTabContextSnapshot(
                metadata,
                MCPWindowToolName.workspaceContext
            )
        }
        let dto = try await dependencies.prompt.buildTabWorkspaceContext(
            resolvedTabContext.snapshot,
            Set(includeArr),
            display,
            overridePreset,
            false
        )
        return try await Self.encodeValueOffMain(dto)
    }

    func executePrompt(
        args: [String: Value],
        appContext: MCPServerViewModel.DomainReadAppExecutionContext? = nil
    ) async throws -> Value {
        let operation = MCPPromptContextOperation.parse(
            toolName: MCPWindowToolName.prompt,
            arguments: args
        )
        return try await executePromptBody(
            operation: operation,
            args: args,
            appContext: appContext
        )
    }

    private func executePromptBody(
        operation: MCPPromptContextOperation,
        args: [String: Value],
        appContext: MCPServerViewModel.DomainReadAppExecutionContext?
    ) async throws -> Value {
        if operation == .listPresets {
            return try Value(ToolResultDTOs.PromptToolEnvelope.forPresetsList(dependencies.prompt.buildCopyPresetsListDTO()))
        }
        let metadata: MCPRequestMetadata = if let appContext {
            appContext.metadata
        } else {
            await dependencies.context.captureRequestMetadata()
        }
        let resolvedContext: MCPResolvedTabContextSnapshot = if operation == .export {
            try await withPromptExportPhase(.promptExportSelectionDrain) {
                try await MCPServerViewModel.requireReadFileAutoSelectionPrerequisite {
                    try await dependencies.files.drainReadFileAutoSelection(metadata, .mirroredSelectionAndMetrics)
                }
                return if let appContext {
                    selectionRefreshedContext(appContext.resolvedTabContext)
                } else {
                    try await dependencies.context.resolveTabContextSnapshot(
                        metadata,
                        MCPWindowToolName.prompt
                    )
                }
            }
        } else {
            if let appContext {
                selectionRefreshedContext(appContext.resolvedTabContext)
            } else {
                try await dependencies.context.resolveTabContextSnapshot(
                    metadata,
                    MCPWindowToolName.prompt
                )
            }
        }
        return try await executeTabScopedPrompt(
            operation: operation,
            args: args,
            metadata: metadata,
            resolvedContext: resolvedContext
        )
    }

    private func executeTabScopedPrompt(
        operation: MCPPromptContextOperation,
        args: [String: Value],
        metadata: MCPRequestMetadata,
        resolvedContext: MCPResolvedTabContextSnapshot
    ) async throws -> Value {
        let tabContext = resolvedContext.snapshot
        switch operation {
        case .get:
            return try await Self.encodePromptReply(tabContext.promptText, op: operation.rawValue)
        case .set:
            guard let text = args["text"]?.stringValue else { throw MCPError.invalidParams("text required for set") }
            try await MCPDomainMutationCommitContext.willCommit()
            let prompt = try await dependencies.context.updateCurrentTabPrompt(MCPWindowToolName.prompt) { $0 = text }
            return try await Self.encodePromptReply(prompt, op: operation.rawValue)
        case .append:
            guard let text = args["text"]?.stringValue else { throw MCPError.invalidParams("text required for append") }
            try await MCPDomainMutationCommitContext.willCommit()
            let prompt = try await dependencies.context.updateCurrentTabPrompt(MCPWindowToolName.prompt) { $0 += text }
            return try await Self.encodePromptReply(prompt, op: operation.rawValue)
        case .clear:
            try await MCPDomainMutationCommitContext.willCommit()
            let prompt = try await dependencies.context.updateCurrentTabPrompt(MCPWindowToolName.prompt) { $0 = "" }
            return try await Self.encodePromptReply(prompt, op: operation.rawValue)
        case .export:
            return try await exportPrompt(
                args: args,
                metadata: metadata,
                tabContext: tabContext
            )
        case .selectPreset:
            guard tabContext.explicitlyBound, tabContext.runID == nil else {
                throw MCPError.invalidParams("select_preset requires an explicitly bound tab (bind_context or _tabID). It is disabled for run-based bindings; use copy_preset override in workspace_context or export instead.")
            }
            let preset = try await resolveRequiredPreset(args["preset"])
            try await MCPDomainMutationCommitContext.willCommit()
            try await MainActor.run { try (dependencies.context.requirePromptVM()).selectCopyPreset(preset.id) }
            return try Value(ToolResultDTOs.PromptToolEnvelope.forSelectPreset(dependencies.prompt.copyPresetDescriptorDTO(preset)))
        case .snapshot, .listPresets, .unknown:
            throw MCPError.invalidParams("Unsupported op '\(operation.rawValue)' for prompt when tab context is active")
        }
    }

    /// Refreshes only the exact canonical selection consumed after the legacy selection queue
    /// drains. Routing, prompt, worktree, and lookup authority remain the invocation snapshot;
    /// this avoids a second heavyweight tab-routing resolution on MainActor.
    private func selectionRefreshedContext(
        _ captured: MCPResolvedTabContextSnapshot
    ) -> MCPResolvedTabContextSnapshot {
        guard let workspaceID = captured.snapshot.workspaceID,
              let manager = dependencies.context.workspaceManager,
              let tab = manager.composeTab(for: WorkspaceSelectionIdentity(
                  workspaceID: workspaceID,
                  tabID: captured.snapshot.tabID
              ))
        else { return captured }
        let revision = manager.selectionRevisionForMCP(
            workspaceID: workspaceID,
            tabID: tab.id
        )
        guard revision >= captured.snapshot.selectionRevision else { return captured }
        var refreshed = captured
        refreshed.snapshot.selection = tab.selection
        refreshed.snapshot.selectionRevision = revision
        return refreshed
    }

    @concurrent
    private static func encodePromptReply(_ text: String, op: String) async throws -> Value {
        try Value(simplePromptReply(text, op: op))
    }

    nonisolated static func simplePromptReply(_ text: String, op: String) -> ToolResultDTOs.PromptToolEnvelope {
        let lines = text.isEmpty ? 0 : text.components(separatedBy: "\n").count
        return .forPrompt(ToolResultDTOs.PromptReply(prompt: text, lines: lines, copyPresetName: nil, chatPresetName: nil, chatMode: nil, includesFiles: nil, includesFileTree: nil, includesCodemaps: nil, includesGitDiff: nil, includesUserPrompt: nil, includesMetaPrompts: nil, includesStoredPrompts: nil, fileTreeMode: nil, codeMapUsage: nil, gitInclusion: nil, effectiveTokens: nil, fullFilesTokens: nil, codeMapFileCount: nil, codeMapTokens: nil, codeMapFiles: nil), op: op)
    }

    private func validateExportAuthority(_ authority: MCPFrozenFileToolAuthority) async throws {
        guard let workspaceManager = dependencies.context.workspaceManager else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let store = try (dependencies.context.requirePromptVM()).workspaceFileContextStore
        try await authority.validate(workspaceManager: workspaceManager, store: store)
    }

    private func exportPrompt(
        args: [String: Value],
        metadata: MCPRequestMetadata,
        tabContext: MCPTabContextSnapshot
    ) async throws -> Value {
        guard let rawPath = args["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty else {
            throw MCPError.invalidParams("path required for export")
        }

        let exportAuthority = try await dependencies.selection.requiredFileToolLookupContext(metadata)
        let exportLookupContext = exportAuthority.lookupContext

        let preset = try await withPromptExportPhase(.promptExportPresetResolution) {
            let overridePreset = try await resolveCopyPresetOverride(args["copy_preset"])
            let activePreset = try await (dependencies.context.requirePromptVM()).currentCopyPreset()
            let effectivePreset = overridePreset ?? activePreset
            let cfg = try (dependencies.context.requirePromptVM()).resolvePromptContext(
                effectivePreset,
                custom: (dependencies.context.requirePromptVM()).workingCopyCustomizations
            )
            return (effectivePreset: effectivePreset, cfg: cfg)
        }

        let text = try await withPromptExportPhase(.promptExportContentAssembly) {
            try await dependencies.prompt.buildTabClipboardContent(
                preset.cfg,
                tabContext,
                exportLookupContext
            )
        }

        let exportMetadata = try await withPromptExportPhase(.promptExportMetadataAssembly) {
            let pathDisplay = try (dependencies.context.requirePromptVM()).filePathDisplayOption
            let files = try await dependencies.prompt.buildExportSelectedFileInfos(
                MCPResolvedTabContextSnapshot(snapshot: tabContext),
                preset.cfg,
                tabContext.selection,
                pathDisplay,
                exportLookupContext
            )
            let stats = await Self.estimateExportTextStatsOffMain(text)
            return (
                pathDisplay: pathDisplay,
                files: files,
                tokens: stats.tokens,
                bytes: stats.bytes
            )
        }

        let destination = try await withPromptExportPhase(.promptExportDestinationAuthorization) {
            try await validateExportAuthority(exportAuthority)
            let mutationRootMappings = try await exportLookupContext.domainMutationPhysicalRootMappings(
                store: (dependencies.context.requirePromptVM()).workspaceFileContextStore
            )
            return (
                physicalPath: exportLookupContext.translateInputPath(rawPath),
                lookupRootScope: exportLookupContext.rootScope,
                mutationRootMappings: mutationRootMappings
            )
        }

        let written = try await withPromptExportPhase(.promptExportDurableWrite) {
            await dependencies.prompt.reachExportPhaseHook(.beforeDurableWrite)
            try Task.checkCancellation()
            try await validateExportAuthority(exportAuthority)
            let receipt = try await dependencies.prompt.writePromptExportFile(
                destination.physicalPath,
                text,
                destination.lookupRootScope,
                destination.mutationRootMappings,
                .init(tabContext.selection.selectedPaths, lookup: exportLookupContext)
            )
            await dependencies.prompt.reachExportPhaseHook(.afterDurableWrite)
            return receipt
        }

        try await withPromptExportPhase(.promptExportIngressWait) {
            let store = try dependencies.context.requirePromptVM().workspaceFileContextStore
            let scopedRoots = await store.rootRefs(scope: destination.lookupRootScope)
            // An alias can write through a parent root that also contains a separately loaded root.
            // Wait for the root that accepted the write, even when the absolute path is in both.
            if let writtenRoot = scopedRoots.first(where: { $0.id == written.rootID }) {
                _ = await store.awaitAppliedIngress(rootRefs: [writtenRoot])
            }
        }

        return try await withPromptExportPhase(.promptExportReplyAssembly) {
            let exportPath: String
            if exportMetadata.pathDisplay == .full {
                exportPath = written.absolutePath
            } else {
                let rootRefs = try await (dependencies.context.requirePromptVM()).workspaceFileContextStore.rootRefs(
                    scope: destination.lookupRootScope
                )
                exportPath = await Self.formattedRelativeExportPath(for: written, rootRefs: rootRefs)
            }
            let envelope = ToolResultDTOs.PromptToolEnvelope.forExport(ToolResultDTOs.PromptExportReply(
                path: exportPath,
                tokens: exportMetadata.tokens,
                bytes: exportMetadata.bytes,
                files: exportMetadata.files,
                copyPreset: dependencies.prompt.copyPresetDescriptorDTO(preset.effectivePreset)
            ))
            return try await Self.encodeValueOffMain(envelope)
        }
    }

    @concurrent
    private static func encodeValueOffMain(_ dto: some Codable & Sendable) async throws -> Value {
        try Value(dto)
    }

    @concurrent
    private static func estimateExportTextStatsOffMain(_ text: String) async -> (tokens: Int, bytes: Int) {
        (TokenCalculationService.estimateTokens(for: text), text.lengthOfBytes(using: .utf8))
    }

    @concurrent
    private static func formattedRelativeExportPath(
        for written: WorkspaceFileWriteDestination,
        rootRefs: [WorkspaceRootRef]
    ) async -> String {
        guard let root = rootRefs.first(where: { $0.id == written.rootID }) else { return written.absolutePath }
        let candidate = ClientPathFormatter.displayPath(root: root, relativePath: written.relativePath, visibleRoots: rootRefs)
        guard (try? WorkspaceExactFileInput.parse(candidate)) == .relative(candidate) else { return written.absolutePath }
        guard rootRefs.count > 1 else { return candidate }

        // Exact reads and edits try the complete literal path in every root before interpreting an alias.
        guard case let .prefixed(matchedRoot, _, remainder) = WorkspaceAliasResolver.resolve(
            userPath: candidate, roots: rootRefs, options: RootAliasOptions(requireRemainder: true)
        ), matchedRoot.id == root.id, StandardizedPath.relative(remainder) == StandardizedPath.relative(written.relativePath)
        else { return written.absolutePath }

        for scopedRoot in rootRefs {
            let path = StandardizedPath.join(standardizedRoot: scopedRoot.standardizedFullPath, standardizedRelativePath: candidate)
            if FileManager.default.fileExists(atPath: path) || (try? FileManager.default.attributesOfItem(atPath: path)) != nil {
                return written.absolutePath
            }
        }
        return candidate
    }

    private func withPromptExportPhase<T>(
        _ phase: MCPToolExecutionHandlerPhase,
        operation: () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        await MCPToolExecutionHandlerPhaseContext.report(phase)
        do {
            let value = try await operation()
            try Task.checkCancellation()
            await MCPToolExecutionHandlerPhaseContext.report(phase, transition: .completed)
            return value
        } catch {
            await MCPToolExecutionHandlerPhaseContext.report(phase, transition: .completed)
            throw error
        }
    }

    private func resolveCopyPresetOverride(_ value: Value?) async throws -> CopyPreset? {
        guard let selector = dependencies.prompt.parseCopyPresetSelector(value) else { return nil }
        guard let preset = dependencies.prompt.resolveCopyPreset(selector) else { throw MCPError.invalidParams("copy_preset not found") }
        return preset
    }

    private func resolveRequiredPreset(_ value: Value?) async throws -> CopyPreset {
        guard let selector = dependencies.prompt.parseCopyPresetSelector(value) else {
            throw MCPError.invalidParams("preset parameter required for select_preset (UUID, kind, or name)")
        }
        guard let preset = dependencies.prompt.resolveCopyPreset(selector) else { throw MCPError.invalidParams("preset not found") }
        return preset
    }
}
