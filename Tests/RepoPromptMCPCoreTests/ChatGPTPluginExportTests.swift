import Foundation
@testable import RepoPromptMCPCore
import RepoPromptShared
import XCTest

final class ChatGPTPluginExportTests: XCTestCase {
    func testExportIsAnOfflineModeWithArgumentsKeptIntact() {
        let argv = ["rpce-cli-debug", "--export-chatgpt-plugin", "/path with spaces/marketplace", "--release"]
        guard case let .exportChatGPTPlugin(arguments) = parseCLIMode(arguments: argv) else {
            return XCTFail("Export must not enter the MCP transport or connect to a workspace")
        }
        XCTAssertEqual(arguments, Array(argv.dropFirst(2)))
        XCTAssertEqual(ChatGPTPluginExport.run(arguments: []), 2)
        XCTAssertEqual(ChatGPTPluginExport.run(arguments: ["unused", "--unknown"]), 2)
    }

    func testExportTargetsTheCallingAppOrTheStandardReleaseAndNeverReplacesFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let templates = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("AppResources/ChatGPT")
        let helper = root.appendingPathComponent("CE Debug.app/Contents/MacOS/repoprompt-mcp")
        for portable in [true, false] {
            let destination = root.appendingPathComponent(portable ? "Release" : "Installed copy")
            let plugin = try ChatGPTPluginExport.export(to: destination, templates: templates, helper: helper, forRelease: portable)
            try plugin.verify(at: destination.appendingPathComponent(plugin.directory))
            let workflows = WorkflowPromptCatalog.installDescriptors
            let skillNames = plugin.files.keys.filter { $0.hasSuffix("/SKILL.md") }.map { String($0.split(separator: "/")[1]) }
            let desktopSkills = ["setup", "workspace", "oracle", "sessions", "ask-model", "opus", "neon"]
            XCTAssertEqual(Set(skillNames), Set(workflows.map(\.name) + desktopSkills))
            for workflow in workflows {
                let directory = "skills/\(workflow.name)"
                let actual = try XCTUnwrap(plugin.files["\(directory)/SKILL.md"])
                let skill = String(decoding: actual, as: UTF8.self)
                let source = RepoPromptWorkflowPrompts.render(
                    id: workflow.id, variant: .mcp, includeSessionCleanupGuidance: false
                )
                let body = RepoPromptWorkflowPrompts.stripYAMLFrontmatter(source)
                XCTAssertTrue(skill.contains(body.replacingOccurrences(of: "mcp__RepoPrompt__", with: "")))
                XCTAssertFalse(skill.contains("mcp__RepoPrompt__"))
                XCTAssertTrue(skill.contains("../workspace/SKILL.md"))
                let policy = try XCTUnwrap(plugin.files["\(directory)/agents/openai.yaml"])
                XCTAssertTrue(String(decoding: policy, as: UTF8.self).contains("allow_implicit_invocation: \(workflow.name == "rp-reminder")"))
            }
            let registration = try Data(contentsOf: destination.appendingPathComponent(plugin.directory).appendingPathComponent(".mcp.json"))
            let key = portable || MCPFilesystemIdentity.current.buildFlavor == .release ? "rpce_chatgpt" : "rpce_chatgpt_debug"
            let servers = try XCTUnwrap((JSONSerialization.jsonObject(with: registration) as? [String: Any])?["mcpServers"] as? [String: [String: Any]])
            XCTAssertEqual(servers[key]?["command"] as? String, portable ? "/Applications/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp" : helper.path)
            XCTAssertThrowsError(try ChatGPTPluginExport.export(to: destination, templates: templates, helper: helper, forRelease: !portable))
            try plugin.verify(at: destination.appendingPathComponent(plugin.directory))
        }
    }
}
