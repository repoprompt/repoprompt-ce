import Foundation
import RepoPromptDomainRuntime
import XCTest

final class ChatGPTPluginPackageTests: XCTestCase {
    private let templates = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("AppResources/ChatGPT")
    private let releaseCommand = "/Applications/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp"
    private let index = ".agents/plugins/marketplace.json"

    private func render(debug: Bool = false, command: String? = nil) throws -> ChatGPTPluginPackage {
        try ChatGPTPluginPackage(
            templates: templates, server: .init(command: command ?? releaseCommand, args: ["--backend", "app"]), flavor: debug ? .debug : .release
        )
    }

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testStandaloneMarketplaceMatchesNativeRelease() throws {
        let plugin = try render()
        let registration = try XCTUnwrap(plugin.files[".mcp.json"])
        let bundled = try Data(contentsOf: templates.appendingPathComponent("plugins/\(plugin.name)/.mcp.json"))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: registration) as? NSDictionary, try JSONSerialization.jsonObject(with: bundled) as? NSDictionary)
        let standalone = try Data(contentsOf: templates.appendingPathComponent(index))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: standalone) as? [String: Any])
        XCTAssertEqual(catalog["name"] as? String, plugin.marketplace)
        let entry = try XCTUnwrap((catalog["plugins"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["name"] as? String, plugin.name)
        XCTAssertEqual((entry["source"] as? [String: String])?["path"], "./plugins/\(plugin.name)")
        let manifest = try XCTUnwrap(plugin.files[".codex-plugin/plugin.json"])
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: manifest) as? [String: Any])
        let extensions = try XCTUnwrap(document["extensions"] as? [String: Any])
        let openAI = try XCTUnwrap(extensions["com.openai"] as? [String: Any])
        let onboarding = try XCTUnwrap(openAI["onboardingSkill"] as? String)
        XCTAssertEqual(onboarding, "./skills/setup/SKILL.md")
        let skill = try XCTUnwrap(plugin.files[String(onboarding.dropFirst(2))])
        XCTAssertTrue(String(decoding: skill, as: UTF8.self).contains("name: setup\n"))
    }

    func testModelMentionsAreExplicitAndPackagedWithBothEditions() throws {
        for package in try [render(), render(debug: true, command: "/Applications/CE Debug.app/Contents/MacOS/repoprompt-mcp")] {
            for skill in ["opus", "neon", "ask-model"] {
                let root = "skills/\(skill)"
                let instruction = try XCTUnwrap(package.files["\(root)/SKILL.md"])
                let policy = try XCTUnwrap(package.files["\(root)/agents/openai.yaml"])
                XCTAssertTrue(String(decoding: instruction, as: UTF8.self).hasPrefix("---\nname: \(skill)\n"))
                XCTAssertTrue(String(decoding: policy, as: UTF8.self).contains("allow_implicit_invocation: false"))
                let source = templates.appendingPathComponent("plugins/repoprompt-ce/\(root)")
                XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("SKILL.md")), instruction)
                XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("agents/openai.yaml")), policy)
            }
        }
    }

    func testDebugUsesADistinctServerAndRejectsUnexpectedLaunchOptions() throws {
        let path = "/Users/Dev Machine/Library/RepoPrompt CE/repoprompt_ce_cli_debug"
        let release = try render()
        let debug = try render(debug: true, command: path)
        XCTAssertNotEqual(debug.name, release.name)
        XCTAssertNotEqual(debug.marketplace, release.marketplace)
        XCTAssertFalse(try release.ownsCatalog(debug.catalog))
        let registration = try XCTUnwrap(debug.files[".mcp.json"])
        let servers = try XCTUnwrap((JSONSerialization.jsonObject(with: registration) as? [String: Any])?["mcpServers"] as? [String: [String: Any]])
        XCTAssertEqual(Array(servers.keys), ["rpce_chatgpt_debug"])
        XCTAssertEqual(servers["rpce_chatgpt_debug"]?["command"] as? String, path)
        XCTAssertThrowsError(try render(command: "repoprompt-mcp"))
        XCTAssertThrowsError(try ChatGPTPluginPackage(templates: templates, server: .init(command: path), flavor: .debug))
        XCTAssertThrowsError(try ChatGPTPluginPackage(
            templates: templates, server: .init(command: path, args: ["--backend", "app"], env: [.init(name: "EXTRA", value: "private")]),
            flavor: .debug
        ))
    }

    func testRepeatedPublishAndUpgradeSwitchOnlyTheOwnedCatalog() throws {
        let root = try scratch()
        let initial = try render()
        try initial.publish(at: root)
        let again = try render()
        XCTAssertEqual(again.version, initial.version)
        try again.publish(at: root)
        let next = try render(command: "/new/path with spaces/repoprompt-mcp")
        XCTAssertNotEqual(next.version, initial.version)
        try next.publish(at: root)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(index)), next.catalog)
        try next.verify(at: root.appendingPathComponent(next.directory))
        try initial.verify(at: root.appendingPathComponent(initial.directory))
        let other = try render(debug: true)
        XCTAssertThrowsError(try other.publish(at: root))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(index)), next.catalog)
    }

    func testEditedCatalogAndUnexpectedPluginFilesArePreserved() throws {
        let root = try scratch()
        let initial = try render()
        try initial.publish(at: root)
        let extra = root.appendingPathComponent(initial.directory).appendingPathComponent("hooks.json")
        let custom = Data(#"{"mine":true}"#.utf8)
        try custom.write(to: extra)
        XCTAssertThrowsError(try initial.publish(at: root))
        XCTAssertEqual(try Data(contentsOf: extra), custom)
        var catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: initial.catalog) as? [String: Any])
        catalog["future"] = true
        let edited = try JSONSerialization.data(withJSONObject: catalog)
        let catalogURL = root.appendingPathComponent(index)
        try edited.write(to: catalogURL)
        let update = try render(command: "/another/repoprompt-mcp")
        XCTAssertThrowsError(try update.publish(at: root))
        XCTAssertEqual(try Data(contentsOf: catalogURL), edited)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(update.directory).path))
    }

    func testSymlinkAtIntermediateDirectoryAndIdenticalLinkedManifestAreRefused() throws {
        let root = try scratch()
        let elsewhere = try scratch()
        let plugin = try render()
        let link = root.appendingPathComponent(".agents")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try plugin.publish(at: root))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        try FileManager.default.removeItem(at: link)
        try plugin.publish(at: root)
        let installed = root.appendingPathComponent(plugin.directory)
        let file = installed.appendingPathComponent(".mcp.json")
        let original = elsewhere.appendingPathComponent("original.json")
        try FileManager.default.moveItem(at: file, to: original)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: original)
        XCTAssertThrowsError(try plugin.verify(at: installed))
        XCTAssertThrowsError(try plugin.publish(at: root))
    }
}
