import Foundation
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class ChatGPTPluginInstallationTests: XCTestCase {
    func testFirstInstallCreatesAnIsolatedProfileThenChecksTheCopyAndEnabledState() async throws {
        let fixture = try makeFixture()
        try await fixture.install()
        let calls = await fixture.calls
        XCTAssertEqual(calls, [
            ["plugin", "marketplace", "list", "--json"],
            ["plugin", "marketplace", "add", fixture.source.path, "--json"],
            ["plugin", "add", fixture.plugin.pluginID, "--json"],
            ["plugin", "list", "--marketplace", fixture.plugin.marketplace, "--json"]
        ])
        try fixture.plugin.verify(at: fixture.cache)
        let preferences = fixture.home.appendingPathComponent("config.toml")
        XCTAssertEqual(try String(contentsOf: preferences, encoding: .utf8), "unchanged = true")
    }

    func testManagerReturnsPhysicalMacOSPathsForAnAliasedHome() async throws {
        let fixture = try makeFixture(.physicalPaths)
        try await fixture.install()
        try await fixture.check()
        try fixture.plugin.verify(at: fixture.cache)
        let calls = await fixture.calls
        XCTAssertEqual(calls.count(where: { $0.starts(with: ["plugin", "marketplace", "add"]) }), 1)
    }

    func testConflictingMarketplaceDoesNotPublishOrInstall() async throws {
        let fixture = try makeFixture(.conflicting)
        do {
            try await fixture.install()
            XCTFail("Must not take over another local marketplace")
        } catch ChatGPTPluginPackage.InstallationError.conflictingSource {}
        let calls = await fixture.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.source.path))
    }

    func testCheckNeverInstallsOrReenablesAnything() async throws {
        let fixture = try makeFixture(.disabled)
        do {
            try await fixture.check()
            XCTFail("A missing profile has no installation")
        } catch ChatGPTPluginPackage.InstallationError.notInstalled {}
        let before = await fixture.calls
        XCTAssertTrue(before.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.path))
        do {
            try await fixture.install()
            XCTFail("The host left the plugin disabled")
        } catch ChatGPTPluginPackage.InstallationError.disabled {}
        do {
            try await fixture.check()
            XCTFail("Checking must report the existing disabled state")
        } catch ChatGPTPluginPackage.InstallationError.disabled {}
        let calls = await fixture.calls
        XCTAssertEqual(calls.dropFirst(4), [
            ["plugin", "marketplace", "list", "--json"],
            ["plugin", "list", "--marketplace", fixture.plugin.marketplace, "--json"]
        ])
    }

    func testEnabledListingDoesNotProveTheCacheWasInstalledCorrectly() async throws {
        for fault in [Manager.Fault.alteredCache, .alteredCatalog, .staleReceipt, .wrongSource, .disabled] {
            let fixture = try makeFixture(fault)
            do {
                try await fixture.install()
                XCTFail("Unexpected success with \(fault)")
            } catch ChatGPTPluginPackage.Failure.unexpectedContents {
                XCTAssertTrue(fault == .alteredCache || fault == .alteredCatalog)
            } catch ChatGPTPluginPackage.InstallationError.verificationFailed {
                XCTAssertTrue([.staleReceipt, .wrongSource].contains(fault))
            } catch ChatGPTPluginPackage.InstallationError.disabled {
                XCTAssertEqual(fault, .disabled)
            }
        }
    }

    private func makeFixture(_ fault: Manager.Fault = .none) throws -> Manager {
        let temporary = fault == .physicalPaths ? URL(fileURLWithPath: "/tmp", isDirectory: true) : FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let root = temporary.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let templates = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("AppResources/ChatGPT")
        return try Manager(root: root, templates: templates, fault: fault)
    }

    private actor Manager {
        enum Fault { case none, physicalPaths, conflicting, alteredCache, alteredCatalog, staleReceipt, wrongSource, disabled }
        let plugin: ChatGPTPluginPackage
        let source: URL
        let home: URL
        let cache: URL
        let fault: Fault
        var calls: [[String]] = []

        init(root: URL, templates: URL, fault: Fault) throws {
            self.fault = fault
            plugin = try ChatGPTPluginPackage(
                templates: templates, server: .init(command: "/A B/CE Helper", args: ["--backend", "app"]), flavor: .debug
            )
            source = root.appendingPathComponent("App Support/ChatGPT")
            home = root.appendingPathComponent("Home/.codex")
            cache = home.appendingPathComponent("plugins/cache/\(plugin.marketplace)/\(plugin.name)/\(plugin.version)")
        }

        func install() async throws {
            try await plugin.install(from: source, codexHome: home) { try await self.run($0) }
        }

        func check() async throws {
            try await plugin.checkInstallation(from: source, codexHome: home) { try await self.run($0) }
        }

        private func reported(_ url: URL) -> String {
            fault == .physicalPaths ? "/private" + url.path : url.path
        }

        private func run(_ args: [String]) throws -> Data {
            calls.append(args)
            switch args {
            case ["plugin", "marketplace", "list", "--json"]:
                if FileManager.default.fileExists(atPath: cache.path) {
                    return try json(["marketplaces": [["name": plugin.marketplace, "root": reported(source)]]])
                }
                let prefs = home.appendingPathComponent("config.toml")
                try Data("unchanged = true".utf8).write(to: prefs, options: .withoutOverwriting)
                let entries = fault == .conflicting ? [["name": plugin.marketplace, "root": "/somewhere/else"]] : []
                return try json(["marketplaces": entries])
            case ["plugin", "marketplace", "add", source.path, "--json"]:
                try plugin.verify(at: source.appendingPathComponent(plugin.directory))
                return try json(["marketplaceName": plugin.marketplace, "installedRoot": reported(source)])
            case ["plugin", "add", plugin.pluginID, "--json"]:
                try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: source.appendingPathComponent(plugin.directory), to: cache)
                if fault == .alteredCache {
                    try Data("{}".utf8).write(to: cache.appendingPathComponent(".mcp.json"))
                }
                if fault == .alteredCatalog {
                    try Data("{}".utf8).write(to: source.appendingPathComponent(".agents/plugins/marketplace.json"))
                }
                return try json([
                    "pluginId": plugin.pluginID, "installedPath": reported(cache), "version": fault == .staleReceipt ? "old" : plugin.version
                ])
            case ["plugin", "list", "--marketplace", plugin.marketplace, "--json"]:
                let path = fault == .wrongSource ? "/another" : reported(source.appendingPathComponent(plugin.directory))
                return try json(["installed": [[
                    "pluginId": plugin.pluginID, "version": plugin.version, "installed": true, "enabled": fault != .disabled,
                    "source": ["source": "local", "path": path]
                ]]])
            default:
                throw CocoaError(.executableNotLoadable)
            }
        }

        private func json(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object)
        }
    }
}
