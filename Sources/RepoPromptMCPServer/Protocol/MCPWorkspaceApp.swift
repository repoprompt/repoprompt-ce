import CryptoKit
import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptShared

/// An MCP Apps view over the connection's existing tools. This type has no filesystem,
/// workspace or provider authority. Opening it always goes through bind_context.list.
package struct MCPWorkspaceApp {
    package static let openToolName = "open_repoprompt_workspace"
    private static let mimeType = "text/html;profile=mcp-app"
    private static let discovery: [String: Value] = ["op": .string("list"), "_rawJSON": .bool(true)]
    private let html: String
    package let uri: String

    package init?(data: Data) {
        guard data.count <= 1024 * 1024, let text = String(data: data, encoding: .utf8),
              text.hasPrefix("<!doctype html>"), text.contains("</html>"), !text.contains("\0")
        else { return nil }
        html = text
        let revision = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        uri = "ui://repoprompt-ce/workspace-\(revision).html"
    }

    package var resource: Resource {
        Resource(name: "RepoPrompt CE workspace", uri: uri, mimeType: Self.mimeType)
    }

    package var contents: Resource.Content {
        .text(html, uri: uri, mimeType: Self.mimeType, _meta: Metadata(additionalFields: [
            "ui": .object([
                "prefersBorder": .bool(false),
                "csp": .object(["connectDomains": .array([]), "resourceDomains": .array([])])
            ]),
            "openai/ui": .object([
                "preferredDisplayMode": .string("fullscreen"),
                "availableDisplayModes": .array([.string("inline"), .string("fullscreen")])
            ])
        ]))
    }

    package func openingTool(in tools: [MCP.Tool]) -> MCP.Tool? {
        guard tools.contains(where: { $0.name == MCPGlobalToolName.bindContext }) else { return nil }
        return MCP.Tool(
            name: Self.openToolName,
            title: "RepoPrompt CE",
            description: "Open the RepoPrompt CE panel to browse workspaces, find sessions, read conversations, choose a model, search code or review changes. Use when the user asks for the interactive workspace.",
            inputSchema: .object(["type": .string("object"), "properties": .object([:]), "additionalProperties": .bool(false)]),
            annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false),
            _meta: Metadata(additionalFields: [
                "ui": .object(["resourceUri": .string(uri)]),
                "openai/ui": .object([
                    "entrypoints": .array([.object(["type": .string("global")]), .object(["type": .string("thread")])])
                ])
            ])
        )
    }

    /// Reject *all* arguments, including transport selectors. In particular, never
    /// let a read-only entry point become a way to bind or switch a workspace.
    package static func openingArguments(_ arguments: [String: Value]) -> [String: Value]? {
        guard arguments.isEmpty else { return nil }
        return discovery
    }

    /// Desktop may restore a panel without its opener result and forward only
    /// the tool name and arguments. Match the exact read-only discovery shape.
    /// The connection owner independently verifies panel access and tool policy.
    package static func requestsCatalogRefresh(tool: String, arguments: [String: Value]) -> Bool {
        tool == MCPGlobalToolName.bindContext && arguments == discovery
    }

    /// Bound-tab aggregate counts deliberately stay stale on cache hits. Measure
    /// only the actual source blocks returned for review. Do not relabel the
    /// cached counts or include unrelated preset, prompt, Git or tree data.
    private struct RenderedSource: Decodable {
        struct CodeStructure: Decodable {
            let content: String
        }

        let fileBlocks: [String]
        let codeStructure: CodeStructure?

        static func byteCount(in result: CallTool.Result) -> Int? {
            guard result.content.count == 1, case let .text(text, _, _) = result.content[0],
                  text.utf8.count <= 1024 * 1024 else { return nil }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let source = try? decoder.decode(Self.self, from: Data(text.utf8)) else { return nil }
            let bytes = source.fileBlocks.reduce(0) { $0 + $1.utf8.count } + (source.codeStructure?.content.utf8.count ?? 0)
            return bytes > 0 ? bytes : nil
        }
    }

    /// The opener's full list can contain thousands of session names and local
    /// paths. Keep it in app metadata, separate from the conversation. Ordinary
    /// bind_context.list calls continue to return their original data.
    private static func openingResult(_ result: CallTool.Result, metadata: Metadata) -> CallTool.Result {
        // Discovery can contain private tab names and paths even when the
        // server returns an unfamiliar shape. Never forward an unparsed opener.
        let unavailable = CallTool.Result(content: [
            .text(text: "Could not verify the workspace list. Refresh the panel.", annotations: nil, _meta: nil)
        ], isError: true)
        let data: Value
        if let object = result.structuredContent {
            data = object
        } else if result.content.count == 1, case let .text(text, _, _) = result.content[0],
                  let object = try? JSONDecoder().decode(Value.self, from: Data(text.utf8))
        {
            data = object
        } else {
            return unavailable
        }
        guard let windows = data.objectValue?["windows"]?.arrayValue else { return unavailable }
        var metadata = metadata
        metadata.fields["repoprompt/discovery"] = data
        let summary = windows.isEmpty
            ? "No project window is available. Open a project in RepoPrompt CE and refresh the panel."
            : "RepoPrompt CE is connected. Choose what to share in the workspace panel."
        return CallTool.Result(content: [.text(text: summary, annotations: nil, _meta: nil)], isError: result.isError, _meta: metadata)
    }

    /// Preserve the regular result. The panel compares the resolved route with its
    /// selected tab, even if the host strips custom request metadata. Do not echo
    /// an unvalidated selector back to the caller as evidence of routing.
    package static func presenting(
        _ result: CallTool.Result,
        openingTools: [String]?,
        resolvedContext: MCPTabContextHint?,
        tool: String,
        invocationID: UUID,
        estimateSourceTokens: ((Int) -> Int)? = nil
    ) -> CallTool.Result {
        guard result.isError != true, openingTools != nil || resolvedContext != nil else { return result }
        var presented = result
        var metadata = result._meta ?? Metadata()
        if let openingTools {
            metadata.fields["repoprompt/tools"] = .array(openingTools.sorted().map(Value.string))
            // A newer panel can be restored against an older server. Only enable
            // native paging on an advertised desktop library. Authorization still
            // belongs to the individual workspace and tool handlers.
            if openingTools.contains(MCPWindowToolName.agentManage) {
                metadata.fields["repoprompt/sessionLibrary"] = .int(1)
            }
            if tool == openToolName { return openingResult(result, metadata: metadata) }
        }
        if let resolvedContext {
            if tool == MCPWindowToolName.workspaceContext, let estimateSourceTokens, let bytes = RenderedSource.byteCount(in: result) {
                metadata.fields["repoprompt/source"] = .object([
                    "utf8_bytes": .int(bytes),
                    "estimated_tokens": .int(estimateSourceTokens(bytes))
                ])
            }
            metadata.fields["repoprompt/route"] = .object([
                "tool": .string(tool),
                "invocation_id": .string(invocationID.uuidString),
                "context_id": .string(resolvedContext.tabID.uuidString),
                "workspace_id": resolvedContext.workspaceID.map { .string($0.uuidString) } ?? .null,
                "window_id": resolvedContext.windowID.map(Value.int) ?? .null
            ])
        }
        presented._meta = metadata
        return presented
    }
}
