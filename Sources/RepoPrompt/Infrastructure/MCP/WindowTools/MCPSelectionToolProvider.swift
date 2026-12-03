import Foundation
import JSONSchema
import MCP
import Ontology
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

@MainActor
final class MCPSelectionToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .selection

    private let runtime: MCPAppToolBinder
    private typealias Dependencies = (
        context: MCPAppPhysicalCapabilityAdapters.Context,
        selection: MCPAppPhysicalCapabilityAdapters.Selection,
        files: MCPAppPhysicalCapabilityAdapters.Files
    )

    private let dependencies: Dependencies

    private struct ArtifactCommitConflict: Error {
        let reason: String
    }

    init(runtime: MCPAppToolBinder, context: MCPAppPhysicalCapabilityAdapters.Context, selection: MCPAppPhysicalCapabilityAdapters.Selection, files: MCPAppPhysicalCapabilityAdapters.Files) {
        self.runtime = runtime
        dependencies = (context: context, selection: selection, files: files)
    }

    nonisolated static func invalidOnlySelectionError(
        invalidPaths: [String],
        fallback: String
    ) -> MCPError {
        .invalidParams(
            invalidPaths.isEmpty
                ? fallback
                : "Invalid selection inputs: \(invalidPaths.joined(separator: ", "))"
        )
    }

    func buildTools() -> [Tool] {
        [manageSelectionTool()]
    }

    private func manageSelectionTool() -> Tool {
        runtime.tool(
            name: MCPWindowToolName.manageSelection,
            freshnessPolicy: .providerManaged,
            description: """
            Manage the file selection used by all tools.

            **Operations**: get | add | remove | set | clear | preview | promote | demote

            **Modes** (how files appear in context):
            - `full` (default): Complete file content
            - `slices`: Specific line ranges only
            - `codemap_only`: API signatures only (function/type definitions)

            **Key behaviors**:
            - Incremental context changes use `op=add` / `op=remove`
            - `op=set` with `mode=full`: Complete selection replacement
            - `op=set` with `mode=codemap_only`: Complete codemap-only replacement
            - `op=set` with `mode=slices`: File-scoped slice replacement (requires `#L` ranges or `slices` entries; preserves unrelated full files and slices)
            - Mixed full-file + slice additions use `op=add` with both `paths` and `slices`
            - Auto-codemap: When adding files with `mode=full/slices`, related files get auto-added as codemaps
            - Manual mode: Using `mode=codemap_only`, `promote`, or `demote` disables auto-management

            **Path handling**:
            - Accepts files or directories (directories expand recursively)
            - Relative or absolute paths accepted
            - Multi-root: prefix with root name (e.g., "ProjectA/src/main.swift")
            - Single-root: prefix optional
            - Fuzzy matching enabled by default
            - Exact `_git_data/...` aliases advertised by the Git tool may be added, removed, set, or previewed as full files
            - Git artifact aliases do not support fuzzy matching, folder expansion, codemaps, or slices

            **Options**:
            - `view`: "summary" | "files" | "content" | "codemaps" (default: "summary")
            - `path_display`: "relative" | "full" (default: "relative")
            - `strict`: When true, errors if no paths resolve (default: false)

            **Examples**:
            - Get selection: `{"op":"get","view":"files"}`
            - Add files: `{"op":"add","paths":["src/main.swift"]}`
            - Add slices: `{"op":"add","slices":[{"path":"file.swift","ranges":[{"start_line":45,"end_line":120}]}]}`
            - Set codemap-only: `{"op":"set","paths":["utils/"],"mode":"codemap_only"}`
            - Promote codemap→full: `{"op":"promote","paths":["helper.swift"]}`

            Related: get_file_tree, file_search, workspace_context, prompt, apply_edits
            """,
            annotations: .repoPromptLocalEphemeralState,
            inputSchema: .object(
                properties: [
                    "op": .string(description: "Operation", enum: ["get", "add", "remove", "set", "clear", "preview", "promote", "demote"]),
                    "paths": .array(description: "File or folder paths (required for add/remove/set)", items: .string(description: "Relative or absolute file or folder path")),
                    "mode": .string(description: "How to represent files in selection: 'full' (complete content), 'slices' (line ranges), or 'codemap_only' (signatures only). With op=set, mode changes semantics (see 'op=set semantics' above).", enum: ["full", "slices", "codemap_only"]),
                    "slices": .array(
                        description: "Selection slices to apply (path + line ranges)",
                        items: .object(
                            properties: [
                                "path": .string(description: "Relative or absolute file path"),
                                "ranges": .array(
                                    description: "Explicit line ranges (inclusive)",
                                    items: .object(
                                        properties: [
                                            "start_line": .integer(description: "1-based start line"),
                                            "end_line": .integer(description: "1-based end line"),
                                            "description": .string(description: "Optional slice description (aliases: desc, label)")
                                        ],
                                        required: ["start_line"]
                                    )
                                ),
                                "lines": .string(description: "Comma-separated shorthand like '10-20,40'")
                            ],
                            required: ["path"]
                        )
                    ),
                    "view": .string(description: "Amount of detail to return", enum: ["summary", "files", "content", "codemaps"]),
                    "path_display": .string(description: "Path display for blocks", enum: ["full", "relative"]),
                    "strict": .boolean(description: "Throw when no paths resolve (mutations)")
                ],
                required: []
            )
        ) { [self] invocation, args in
            try await Value(executeManageSelection(args: args, invocationContext: invocation.context))
        }
    }

    private func executeManageSelection(args: [String: Value], invocationContext: ToolInvocationContext) async throws -> ToolResultDTOs.SelectionReply {
        #if DEBUG
            let metadata = invocationContext.metadata
            let lookupContext = await dependencies.selection.resolveFileToolLookupContext(metadata)
            let tag = lookupContext.bindingProjection.map(\.sessionID).flatMap {
                WorktreeStartupBenchmarkDiagnostics.shared.activeBenchmarkMetricTag(
                    agentSessionID: $0
                )
            }
            return try await WorktreeStartupInstrumentation.currentBenchmarkMetricTagTaskLocal.withValue(tag) {
                try await executeManageSelectionWithRetry(args: args, invocationContext: invocationContext)
            }
        #else
            return try await executeManageSelectionWithRetry(args: args, invocationContext: invocationContext)
        #endif
    }

    private func executeManageSelectionWithRetry(
        args: [String: Value],
        invocationContext: ToolInvocationContext
    ) async throws -> ToolResultDTOs.SelectionReply {
        do {
            return try await executeManageSelectionAttempt(args: args, invocationContext: invocationContext)
        } catch is ArtifactCommitConflict {
            do {
                return try await executeManageSelectionAttempt(args: args, invocationContext: invocationContext)
            } catch let retryConflict as ArtifactCommitConflict {
                throw MCPError.internalError(
                    "Canonical selection changed concurrently (\(retryConflict.reason)). Retry manage_selection."
                )
            }
        }
    }

    private func executeManageSelectionAttempt(args: [String: Value], invocationContext: ToolInvocationContext) async throws -> ToolResultDTOs.SelectionReply {
        try Task.checkCancellation()
        let op = (args["op"]?.stringValue ?? "get").lowercased()
        let rawPaths = args["paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let parsedInputs = dependencies.selection.parseManageSelectionInputs(rawPaths, args["slices"])
        let mode = args["mode"]?.stringValue?.lowercased() ?? "full"
        if try await (dependencies.context.requirePromptVM()).codeMapsGloballyDisabled, mode == "codemap_only" || op == "demote" {
            throw MCPError.invalidParams(MCPSelectionArguments.codeMapsGloballyDisabledMCPMessage)
        }
        try Task.checkCancellation()
        let view = (args["view"]?.stringValue ?? "summary").lowercased()
        let strict = args["strict"]?.boolValue ?? false
        let display: FilePathDisplay = ((args["path_display"]?.stringValue ?? "relative").lowercased() == "full") ? .full : .relative
        let includeBlocks = view == "content"
        let metadata = invocationContext.metadata
        try Task.checkCancellation()
        await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionAutoSelectionDrain)
        let drainRequirement: MCPReadFileAutoSelectionCoordinator.DrainRequirement = op == "get"
            ? .canonicalSelection
            : .mirroredSelectionAndMetrics
        try await MCPServerViewModel.requireReadFileAutoSelectionPrerequisite {
            try await dependencies.files.drainReadFileAutoSelection(metadata, drainRequirement)
        }
        await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionAutoSelectionDrain, transition: .completed)
        try Task.checkCancellation()
        var resolvedContext = try dependencies.context.resolveTabContextSnapshot(metadata, MCPWindowToolName.manageSelection)
        let lookupContext = await dependencies.selection.resolveFileToolLookupContext(metadata)
        try Task.checkCancellation()
        let lookupRootScope = lookupContext.rootScope
        if op != "get" {
            await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionIngressWait)
            _ = try await (dependencies.context.requirePromptVM()).workspaceFileContextStore.awaitAppliedIngress(rootScope: lookupRootScope)
            await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionIngressWait, transition: .completed)
        }
        try Task.checkCancellation()
        await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionConstruction)
        resolvedContext.snapshot.selection = await dependencies.selection.stabilizedVirtualSelection(resolvedContext.snapshot)
        try Task.checkCancellation()
        resolvedContext.snapshot.selection = lookupContext.physicalizeSelection(resolvedContext.snapshot.selection)
        let frozenReviewContext: FrozenPromptGitReviewContext?
        let artifactResolution: MCPManageSelectionArtifactResolution
        if ["add", "remove", "set", "preview"].contains(op) {
            let frozen = await dependencies.selection.freezePromptGitReviewContext(resolvedContext.snapshot)
            frozenReviewContext = frozen
            let identity = resolvedContext.snapshot.workspaceID.map {
                WorkspaceSelectionIdentity(
                    workspaceID: $0,
                    tabID: resolvedContext.snapshot.tabID
                )
            }
            artifactResolution = await dependencies.selection.resolveManageSelectionArtifactInputs(
                MCPManageSelectionArtifactResolutionRequest(
                    paths: parsedInputs.paths,
                    sliceInputs: parsedInputs.sliceInputs,
                    use: op == "remove" ? .remove : .insert,
                    mode: mode,
                    physicalSelection: resolvedContext.snapshot.selection,
                    identity: identity,
                    capability: frozen.artifactCapability
                )
            )
        } else {
            frozenReviewContext = nil
            let artifactInputs = parsedInputs.paths.filter {
                let path = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return path == "_git_data" || path.hasPrefix("_git_data/")
            }
            if !artifactInputs.isEmpty, op == "promote" || op == "demote" {
                throw MCPError.invalidParams(
                    "Git artifact aliases support add, remove, set, and preview in mode 'full' only."
                )
            }
            artifactResolution = MCPManageSelectionArtifactResolution(
                ordinaryPaths: parsedInputs.paths,
                ordinarySliceInputs: parsedInputs.sliceInputs,
                artifacts: [],
                invalidDiagnostics: [],
                fence: nil
            )
        }
        let context = resolvedContext.snapshot
        let vm = try dependencies.context.requirePromptVM()
        let computed = try await MCPSelectionArguments.applying(
            op: op, mode: mode, strict: strict, to: context.selection, inputs: parsedInputs, artifacts: artifactResolution,
            lookup: lookupContext, service: .init(
                store: vm.workspaceFileContextStore,
                codemapsGloballyDisabled: vm.codeMapsGloballyDisabled,
                codemapsGloballyDisabledMessage: MCPSelectionArguments.codeMapsGloballyDisabledMCPMessage
            )
        ) { paths, operation in await dependencies.selection.makeSelectionHintError(paths, operation, lookupContext) }
        let extraInvalid = computed.invalid
        switch op {
        case "get":
            let ctx = resolvedContext.snapshot
            selectionLog("[Virtual] manage_selection op=get tab=\(ctx.tabID) selected=\(ctx.selection.selectedPaths.count) manualCodemaps=\(ctx.selection.manualCodemapPaths.count) slices=\(ctx.selection.slices.count)")
            await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionConstruction, transition: .completed)
            try Task.checkCancellation()
            await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionReplyConstruction)
            let reply = try await dependencies.selection.buildCurrentSelectionReply(includeBlocks, display, extraInvalid, view, resolvedContext, lookupContext)
            await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionReplyConstruction, transition: .completed)
            try Task.checkCancellation()
            return reply
        case "preview":
            let previewCodeMapOverride: CodeMapUsage? = context.runID != nil ? .auto : nil
            await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionConstruction, transition: .completed)
            try Task.checkCancellation()
            await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionReplyConstruction)
            let previewReply = try await dependencies.selection.buildSelectionPreviewReply(
                computed.selection,
                includeBlocks,
                display,
                extraInvalid,
                view,
                previewCodeMapOverride,
                lookupContext,
                context,
                frozenReviewContext
            )
            if let fence = artifactResolution.fence {
                let fenceIsCurrent = await dependencies.selection.validateManageSelectionArtifactFence(fence)
                if !fenceIsCurrent {
                    throw ArtifactCommitConflict(reason: "Git artifact advertisement changed during preview")
                }
            }
            await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionReplyConstruction, transition: .completed)
            try Task.checkCancellation()
            if strict, previewReply.files?.isEmpty != false, previewReply.fileSlices?.isEmpty != false {
                throw await MCPError.invalidParams(dependencies.selection.makeSelectionHintError(parsedInputs.paths + parsedInputs.sliceInputs.map(\.path), "preview", lookupContext))
            }
            return previewReply
        default:
            return try await persistAndReply(
                resolvedContext: &resolvedContext,
                metadata: metadata,
                lookupContext: lookupContext,
                baseContext: context,
                selection: computed.selection,
                includeBlocks: includeBlocks,
                display: display,
                extraInvalid: extraInvalid,
                view: view,
                mutated: !["promote", "demote"].contains(op) || computed.selection != context.selection,
                artifactFence: artifactResolution.fence,
                reviewGitContext: frozenReviewContext
            )
        }
    }

    private func persistAndReply(
        resolvedContext: inout MCPResolvedTabContextSnapshot,
        metadata: MCPRequestMetadata,
        lookupContext: WorkspaceLookupContext,
        baseContext: MCPTabContextSnapshot,
        selection: StoredSelection,
        includeBlocks: Bool,
        display: FilePathDisplay,
        extraInvalid: [String],
        view: String,
        mutated: Bool = true,
        artifactFence: MCPManageSelectionArtifactAuthorizationFence? = nil,
        reviewGitContext: FrozenPromptGitReviewContext? = nil
    ) async throws -> ToolResultDTOs.SelectionReply {
        resolvedContext.snapshot.selection = selection
        await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionConstruction, transition: .completed)
        try Task.checkCancellation()
        await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionPersistence)
        let canonicalSelection: StoredSelection
        if let artifactFence {
            let result = await dependencies.selection.commitManageSelectionArtifactMutation(
                resolvedContext,
                metadata,
                baseContext.selection,
                selection,
                lookupContext,
                artifactFence
            )
            switch result {
            case let .committed(selection, _):
                canonicalSelection = selection
            case let .conflict(reason):
                throw ArtifactCommitConflict(reason: reason)
            case let .unavailable(reason):
                throw MCPError.internalError(
                    "Selection persistence handoff failed for manage_selection: \(reason)."
                )
            }
        } else if mutated {
            let verification = await dependencies.selection.persistResolvedTabContextSnapshot(
                resolvedContext,
                metadata,
                true
            )
            canonicalSelection = try Self.requireCanonicalSelection(
                verification,
                requested: selection,
                tabID: resolvedContext.snapshot.tabID,
                operation: "manage_selection",
                recovery: "Retry manage_selection for the same context_id or rebind the tab context before continuing."
            )
        } else {
            canonicalSelection = baseContext.selection
        }
        await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionPersistence, transition: .completed)
        try Task.checkCancellation()
        let codeMapOverride: CodeMapUsage? = baseContext.runID != nil ? .auto : nil
        var replyContext = baseContext
        replyContext.selection = canonicalSelection
        await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionReplyConstruction)
        let reply = try await dependencies.selection.buildSelectionMutationReply(
            canonicalSelection,
            includeBlocks,
            display,
            extraInvalid,
            view,
            codeMapOverride,
            replyContext,
            lookupContext,
            reviewGitContext
        )
        await MCPToolExecutionHandlerPhaseContext.report(.manageSelectionReplyConstruction, transition: .completed)
        try Task.checkCancellation()
        return reply
    }

    static func requireCanonicalSelection(
        _ verification: MCPServerViewModel.MCPSelectionPersistenceVerification?,
        requested: StoredSelection,
        tabID: UUID,
        operation: String,
        recovery: String
    ) throws -> StoredSelection {
        guard let verification,
              let canonicalSelection = verification.canonicalSelection,
              verification.isVerified
        else {
            throw MCPError.internalError(selectionPersistenceMismatchMessage(
                expected: verification?.expectedSelection ?? requested,
                canonical: verification?.canonicalSelection,
                tabID: tabID,
                operation: operation,
                recovery: recovery
            ))
        }
        return canonicalSelection
    }

    private static func selectionPersistenceMismatchMessage(
        expected: StoredSelection,
        canonical: StoredSelection?,
        tabID: UUID,
        operation: String,
        recovery: String
    ) -> String {
        let canonicalSummary = canonical.map(selectionSummary) ?? "unavailable"
        return "Selection persistence handoff failed for \(operation) on tab \(tabID.uuidString): canonical selection did not match the requested mutation (expected \(selectionSummary(expected)); canonical \(canonicalSummary)). \(recovery)"
    }

    private static func selectionSummary(_ selection: StoredSelection) -> String {
        "selected=\(selection.selectedPaths.count), manualCodemaps=\(selection.manualCodemapPaths.count), slices=\(selection.slices.count), auto=\(selection.codemapAutoEnabled)"
    }
}
