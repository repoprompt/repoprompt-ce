import Foundation
import MCP
import RepoPromptMCPServer
import RepoPromptSettingsCore

/// Publishes prompts and resources for an already admitted connection. Always
/// consult the live connection when serving a request, including on reconnect.
enum MCPClientPresentation {
    static let workspaceResource: MCPWorkspaceApp? = {
        guard let url = Bundle.main.url(forResource: "workspace", withExtension: "html", subdirectory: "MCPApps"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe)
        else { return nil }
        return MCPWorkspaceApp(data: data)
    }()

    /// Presentation only. Client names never confer tool authority.
    static func supportsWorkspacePanel(_ client: String?) -> Bool {
        MCPClientIdentity.canonicalFamilyID(client) == "codex-mcp-client"
            || ["chatgpt", "chatgpt-desktop"].contains(MCPClientIdentity.normalized(client) ?? "")
    }

    static func register(on server: MCP.Server, manager: ServerNetworkManager, connectionID: UUID) async {
        await server.withMethodHandler(ListPrompts.self) { [weak manager] _ in
            guard let manager else { throw MCPError.internalError("Server unavailable") }
            connectionLog("Handling ListPrompts request for \(connectionID)")
            return await ListPrompts.Result(prompts: MCPPromptRegistry.listPrompts(agent: manager.workflowPromptContext(for: connectionID)))
        }

        await server.withMethodHandler(GetPrompt.self) { [weak manager] params in
            guard let manager else { throw MCPError.internalError("Server unavailable") }
            connectionLog("Handling GetPrompt request name=\(params.name) for \(connectionID)")
            let promptArguments = params.arguments?.mapValues { Value.string($0) }
            return try await MCPPromptRegistry.getPrompt(named: params.name, arguments: promptArguments, agent: manager.workflowPromptContext(for: connectionID))
        }

        await server.withMethodHandler(ListResources.self) { [weak manager] _ in
            connectionLog("Handling ListResources request for \(connectionID)")
            let panel = await manager?.workspacePanel(for: connectionID)
            return ListResources.Result(
                resources: [
                    Resource(
                        name: "RepoPrompt Instructions",
                        uri: "repoprompt://instructions",
                        description: "Usage instructions for RepoPrompt MCP tools - read this to understand how to effectively use the available tools",
                        mimeType: "text/plain"
                    )
                ] + (panel.map { [$0.resource] } ?? []),
                nextCursor: nil
            )
        }

        await server.withMethodHandler(ListResourceTemplates.self) { _ in
            connectionLog("Handling ListResourceTemplates request for \(connectionID)")
            return ListResourceTemplates.Result(templates: [], nextCursor: nil)
        }

        await server.withMethodHandler(ReadResource.self) { [weak manager] params in
            guard let manager else { throw MCPError.internalError("Server unavailable") }
            connectionLog("Handling ReadResource request for \(connectionID), uri=\(params.uri)")
            if let panel = await manager.workspacePanel(for: connectionID), params.uri == panel.uri {
                return ReadResource.Result(contents: [panel.contents])
            }

            switch params.uri {
            case "repoprompt://instructions":
                let hydratedPolicy = await manager.hydratePersistedAgentModePolicyForConnectionIfNeeded(
                    connectionID: connectionID,
                    reason: "resources/read-instructions"
                )
                let purpose = await manager.effectivePolicyState(for: connectionID).purpose
                if hydratedPolicy {
                    mcpPolicyLog("hydrated policy before resources/read instructions connection=\(connectionID) purpose=\(purpose.rawValue)")
                }
                let codeMapsDisabled = await MainActor.run { GlobalSettingsStore.shared.globalCodeMapsDisabled() }
                return ReadResource.Result(
                    contents: [
                        .text(RepoPromptMCPInstructions.text(for: purpose, codeMapsDisabled: codeMapsDisabled), uri: params.uri, mimeType: "text/plain")
                    ]
                )
            default:
                throw MCPError.invalidParams("Unknown resource URI: \(params.uri)")
            }
        }
    }
}
