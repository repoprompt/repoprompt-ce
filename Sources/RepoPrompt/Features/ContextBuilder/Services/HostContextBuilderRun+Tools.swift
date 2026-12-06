import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

extension HostContextBuilderRun {
    func executeDiscoveryTool(name: String, args: [String: Value], invocation: ToolInvocationContext, executeHostTool: @MainActor () async throws -> Value) async throws -> Value {
        guard toolSupport.supports(toolName: name, operation: args["op"]?.stringValue),
              toolSupport.projectionKey(for: name)?.allowedParameters.map({ Set(args.keys).isSubset(of: $0) && (args["op"] == nil || args["op"]?.stringValue != nil) }) ?? true, args["context_id"] == nil, args["_tabID"] == nil,
              let cid = invocation.connectionID, accepts(cid),
              await ServerNetworkManager.shared.runPurpose(for: cid) == .discoverRun else { throw MCPFileToolAuthorityFailure.unavailable }
        try await requireCurrent()
        guard accepts(cid) else { throw MCPFileToolAuthorityFailure.superseded }
        let value: Value
        switch name {
        case MCPWindowToolName.prompt:
            let operation = MCPPromptContextOperation.parse(toolName: name, arguments: args)
            switch operation {
            case .get: break
            case .append, .set, .clear:
                let text = args["text"]?.stringValue
                guard operation == .clear || text != nil else { throw MCPError.invalidParams("text is required") }
                try await MCPDomainMutationCommitContext.willCommit()
                try await requireCurrent()
                guard accepts(cid) else { throw MCPFileToolAuthorityFailure.superseded }
                if operation == .append { tab.promptText += text ?? "" }
                else { tab.promptText = operation == .clear ? "" : text ?? "" }
            default: throw MCPError.invalidParams("Unsupported discovery prompt operation")
            }
            value = try Value(MCPPromptContextToolProvider.simplePromptReply(tab.promptText, op: operation.rawValue))
        case MCPWindowToolName.workspaceContext:
            guard MCPPromptContextOperation.parse(toolName: name, arguments: args) == .snapshot, args["copy_preset"] == nil else {
                throw MCPError.invalidParams("Discovery uses a snapshot of the run's frozen context")
            }
            value = try await Value(render(
                selection: tab.selection,
                include: Set(args["include"]?.arrayValue?.compactMap(\.stringValue) ?? ["prompt", "selection", "code", "tokens"]),
                display: args["path_display"]?.stringValue == "full" ? .full : .relative
            ))
        default: value = try await executeHostTool()
        }
        try await requireCurrent()
        guard accepts(cid) else { throw MCPFileToolAuthorityFailure.superseded }
        return value
    }

    func render(selection: StoredSelection, include: Set<String>, display: FilePathDisplay) async throws -> ToolResultDTOs.PromptContextDTO {
        try await copyContext.render(
            selection: selection,
            prompt: tab.contextOverrides.useOverridePrompt ? tab.contextOverrides.overridePromptText : tab.promptText,
            tabID: tab.id,
            files: files,
            lookup: lookup,
            reviewGitContext: workspaceContext.reviewGitContext,
            include: include,
            display: display
        )
    }
}
