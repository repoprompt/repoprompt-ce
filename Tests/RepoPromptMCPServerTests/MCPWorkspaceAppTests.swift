import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptShared
import XCTest

final class MCPWorkspaceAppTests: XCTestCase {
    func testAdvertisedEntrypointsResolveToTheSameOfflineResourceAndChangeWithContent() throws {
        let html = "<!doctype html><html>Workspace</html>"
        let app = try XCTUnwrap(MCPWorkspaceApp(data: Data(html.utf8)))
        XCTAssertNil(MCPWorkspaceApp(data: Data("<html>".utf8)))
        XCTAssertNotEqual(app.uri, MCPWorkspaceApp(data: Data((html + "\n").utf8))?.uri)
        XCTAssertNil(app.openingTool(in: []))
        let binding = Tool(name: MCPGlobalToolName.bindContext, description: "Discover", inputSchema: .object([:]))
        let tool = try XCTUnwrap(app.openingTool(in: [binding]))
        let encoded = try JSONEncoder().encode(tool)
        let advertised = try JSONDecoder().decode(Tool.self, from: encoded)
        XCTAssertEqual(advertised._meta?["ui"]?.objectValue?["resourceUri"], .string(app.resource.uri))
        XCTAssertEqual(advertised._meta?["openai/ui"]?.objectValue?["entrypoints"], .array([
            .object(["type": .string("global")]), .object(["type": .string("thread")])
        ]))
        XCTAssertEqual(app.contents.uri, app.resource.uri)
        XCTAssertEqual(app.contents.mimeType, "text/html;profile=mcp-app")
        XCTAssertEqual(app.contents.text, html)
        XCTAssertEqual(app.contents._meta?["ui"]?.objectValue?["csp"], .object([
            "resourceDomains": .array([]), "connectDomains": .array([])
        ]))
    }

    func testSessionLibraryCapabilitySurvivesBothEntryPointsAndRequiresAgentAccess() {
        let result = CallTool.Result(content: [.text(text: #"{"windows":[]}"#, annotations: nil, _meta: nil)])
        for entry in [MCPWorkspaceApp.openToolName, "bind_context"] {
            for enabled in [true, false] {
                let advertised = enabled ? ["bind_context", "agent_manage"] : ["bind_context"]
                let output = MCPWorkspaceApp.presenting(
                    result, openingTools: advertised, resolvedContext: nil, tool: entry, invocationID: UUID()
                )
                XCTAssertEqual(output._meta?["repoprompt/sessionLibrary"], enabled ? .int(1) : nil)
                XCTAssertNil(output.structuredContent)
                XCTAssertEqual(output.content.count, 1)
            }
        }
    }

    func testOpeningCanOnlyListAndCannotSelectOrOverrideAContext() throws {
        let arguments = try XCTUnwrap(MCPWorkspaceApp.openingArguments([:]))
        let normalized = MCPToolCallPreparation.normalize(
            params: arguments, originalToolName: MCPWorkspaceApp.openToolName,
            canonicalToolName: MCPGlobalToolName.bindContext
        )
        XCTAssertEqual(normalized.payload, ["op": .string("list")])
        XCTAssertTrue(normalized.rawJSON)
        XCTAssertNil(normalized.contextID)
        for key in ["op", "working_dirs", "context_id", "_tabID", "window_id", "_rawJSON"] {
            XCTAssertNil(MCPWorkspaceApp.openingArguments([key: .string("bind")]), key)
        }
    }

    func testRefreshAdvertisesOnlyTheLiveCatalogOnPanelDiscovery() throws {
        let discovery = try XCTUnwrap(MCPWorkspaceApp.openingArguments([:]))
        let name = MCPGlobalToolName.bindContext
        let request = try JSONDecoder().decode(CallTool.Parameters.self, from: Data(
            #"{"name":"bind_context","arguments":{"op":"list","_rawJSON":true}}"#.utf8
        ))
        XCTAssertNil(request._meta)
        let arguments = try XCTUnwrap(request.arguments)
        XCTAssertTrue(MCPWorkspaceApp.requestsCatalogRefresh(tool: request.name, arguments: arguments))
        XCTAssertFalse(MCPWorkspaceApp.requestsCatalogRefresh(tool: "git", arguments: discovery))
        XCTAssertFalse(MCPWorkspaceApp.requestsCatalogRefresh(tool: name, arguments: ["op": .string("list")]))
        for (key, value) in ["op": Value.string("bind"), "context_id": .string(UUID().uuidString), "_rawJSON": .bool(false)] {
            var other = discovery
            other[key] = value
            XCTAssertFalse(MCPWorkspaceApp.requestsCatalogRefresh(tool: name, arguments: other), key)
        }
        let result = MCPWorkspaceApp.presenting(
            CallTool.Result(content: []), openingTools: ["workspace_context", name], resolvedContext: nil, tool: name, invocationID: UUID()
        )
        XCTAssertEqual(result._meta?["repoprompt/tools"], .array([.string(name), .string("workspace_context")]))
        XCTAssertNil(result._meta?["repoprompt/route"])
    }

    func testMalformedOpenerNeverReturnsDiscoveryContentToTheConversation() {
        let part = Tool.Content.text(text: "/private/Project", annotations: nil, _meta: nil)
        for result in [
            CallTool.Result(content: [part]), CallTool.Result(content: [part, part]),
            CallTool.Result(content: [], structuredContent: Optional.some(Value.object(["path": .string("/private/Project")])))
        ] {
            let opened = MCPWorkspaceApp.presenting(
                result, openingTools: ["bind_context"], resolvedContext: nil, tool: MCPWorkspaceApp.openToolName, invocationID: UUID()
            )
            XCTAssertEqual(opened.isError, true)
            XCTAssertNil(opened.structuredContent)
            XCTAssertNil(opened._meta?["repoprompt/discovery"])
            guard case let .text(summary, _, _) = opened.content.first else { return XCTFail("Missing opener error") }
            XCTAssertFalse(summary.contains("/private/Project"))
        }
    }

    func testOpenerKeepsSessionNamesInAppMetadataWhileOrdinaryDiscoveryRemainsIntact() throws {
        let raw = #"{"windows":[{"tabs":[{"context_id":"tab-id","name":"Private task","repo_paths":["/private/Project"]}]}]}"#
        let data = try JSONDecoder().decode(Value.self, from: Data(raw.utf8))
        func presented(_ result: CallTool.Result, tool: String) -> CallTool.Result {
            MCPWorkspaceApp.presenting(
                result, openingTools: ["bind_context"], resolvedContext: nil, tool: tool, invocationID: UUID()
            )
        }
        for content in [
            CallTool.Result(content: [.text(text: raw, annotations: nil, _meta: nil)]),
            CallTool.Result(content: [], structuredContent: Optional.some(data))
        ] {
            let opened = presented(content, tool: MCPWorkspaceApp.openToolName)
            let wire = try JSONDecoder().decode(CallTool.Result.self, from: JSONEncoder().encode(opened))
            XCTAssertEqual(wire._meta?["repoprompt/discovery"], data)
            XCTAssertEqual(wire._meta?["repoprompt/tools"], .array([.string("bind_context")]))
            XCTAssertNil(wire.structuredContent)
            guard case let .text(summary, _, _) = wire.content.first else { return XCTFail("Missing opener summary") }
            XCTAssertFalse(summary.contains("Private task"))
            XCTAssertFalse(summary.contains("/private/Project"))
            XCTAssertEqual(presented(content, tool: "bind_context").content, content.content)
            XCTAssertEqual(presented(content, tool: "bind_context").structuredContent, content.structuredContent)
        }
        let denied = CallTool.Result(content: [.text(text: raw, annotations: nil, _meta: nil)], isError: true)
        XCTAssertEqual(presented(denied, tool: MCPWorkspaceApp.openToolName), denied)
    }

    func testReviewMeasuresReturnedBlocksAndMapsIndependentlyOfStaleTabCounts() {
        let route = MCPTabContextHint(tabID: UUID(), workspaceID: UUID(), windowID: 3)
        func measured(_ raw: String, tool: String = "workspace_context", context: MCPTabContextHint? = nil) -> Value? {
            let result = CallTool.Result(content: [.text(text: raw, annotations: nil, _meta: nil)])
            let presented = MCPWorkspaceApp.presenting(
                result, openingTools: nil, resolvedContext: context, tool: tool, invocationID: UUID(),
                estimateSourceTokens: { $0 / 3 }
            )
            XCTAssertEqual(presented.content, result.content)
            return presented._meta?["repoprompt/source"]
        }
        let raw = #"{"file_blocks":["猫","abc"],"code_structure":{"content":"API"},"prompt":"ignored","token_accounting":{"status":"stale"}}"#
        XCTAssertEqual(measured(raw, context: route), .object(["utf8_bytes": .int(9), "estimated_tokens": .int(3)]))
        XCTAssertEqual(measured(#"{"file_blocks":["source"]}"#, context: route)?.objectValue?["utf8_bytes"], .int(6))
        XCTAssertNil(measured(raw))
        XCTAssertNil(measured(raw, tool: "git", context: route))
        XCTAssertNil(measured(#"{"file_blocks":[]}"#, context: route))
        XCTAssertNil(measured(#"{"selection":{"total_tokens":9}}"#, context: route))
        XCTAssertNil(measured("{", context: route))
    }

    func testScopedResultCarriesResolvedRouteWithoutChangingNativeContentOrMetadata() throws {
        let route = MCPTabContextHint(tabID: UUID(), workspaceID: UUID(), windowID: 41)
        let result = CallTool.Result(
            content: [.text(text: "native reply", annotations: nil, _meta: nil)],
            isError: false,
            _meta: Metadata(additionalFields: ["existing": .int(37)])
        )
        let invocation = UUID()
        let scoped = MCPWorkspaceApp.presenting(
            result, openingTools: nil, resolvedContext: route, tool: "workspace_context", invocationID: invocation
        )
        let wire = try JSONDecoder().decode(CallTool.Result.self, from: JSONEncoder().encode(scoped))
        XCTAssertEqual(wire.content, result.content)
        XCTAssertEqual(wire._meta?["existing"], .int(37))
        XCTAssertEqual(wire._meta?["repoprompt/route"]?.objectValue?["context_id"], .string(route.tabID.uuidString))
        XCTAssertEqual(wire._meta?["repoprompt/route"]?.objectValue?["window_id"], .int(41))
        XCTAssertEqual(wire._meta?["repoprompt/route"]?.objectValue?["invocation_id"], .string(invocation.uuidString))
        let ordinary = MCPWorkspaceApp.presenting(
            result, openingTools: nil, resolvedContext: nil, tool: "workspace_context", invocationID: UUID()
        )
        XCTAssertEqual(ordinary, result)
        let denied = CallTool.Result(isError: true)
        let refused = MCPWorkspaceApp.presenting(
            denied, openingTools: ["bind_context"], resolvedContext: route, tool: "workspace_context", invocationID: invocation
        )
        XCTAssertEqual(refused, denied)
    }
}
