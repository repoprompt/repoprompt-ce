import Foundation
import RepoPromptCodexProvider
import XCTest

final class CodexOverridesAndPreferencesTests: XCTestCase {
    func testCLIConfigArgsAndMCPServerArgsEscapeSpecialNames() {
        let entries = [
            CodexExecServerEntry(rawName: "RepoPromptCE", normalizedName: "repopromptce", cliPathComponent: "RepoPromptCE"),
            CodexExecServerEntry(rawName: "my.server", normalizedName: "my.server", cliPathComponent: "\"my.server\"")
        ]
        let policy = CodexOverrides.ToolPolicy(
            toolOutputTokenLimit: 25000,
            shellToolEnabled: false,
            webSearchRequestEnabled: true,
            multiAgentEnabled: false
        )
        let configArgs = CodexOverrides.cliConfigArgs(toolPolicy: policy)
        XCTAssertTrue(configArgs.contains("tool_output_token_limit=25000"))
        XCTAssertTrue(configArgs.contains("features.shell_tool=false"))
        XCTAssertTrue(configArgs.contains("features.unified_exec=false"))
        XCTAssertTrue(configArgs.contains("web_search=live"))
        XCTAssertTrue(configArgs.contains("agents.enabled=false"))
        XCTAssertTrue(configArgs.contains("features.multi_agent_v2=false"))

        let mcpArgs = CodexOverrides.cliMCPServerArgs(
            entries: entries,
            policy: .enableOnlyRepoPrompt(repoPromptNormalizedName: "repopromptce", exceptBroken: [])
        )
        XCTAssertEqual(
            mcpArgs,
            ["-c", "mcp_servers.RepoPromptCE.enabled=true", "-c", "mcp_servers.\"my.server\".enabled=false"]
        )
        XCTAssertEqual(CodexExecServerEntry.cliPathComponent(forNormalizedServerName: "a.b\"c"), "\"a.b\\\"c\"")
    }

    func testConfiguredRuntimeUsesTheInjectedSelectionAndFiltersTheLegacyOverride() throws {
        let executable = URL(fileURLWithPath: "/bin/sh")
        let key = CodexRuntimeAuthority.externalExecutableOverrideEnvironmentKey
        let result = try CodexRuntimeAuthority.resolveConfigured(
            environment: [key: "/legacy", "PATH": "/captured"],
            resourcesURL: nil,
            applicationSupportURL: FileManager.default.temporaryDirectory,
            selection: .external(path: executable.path),
            versionReader: { url, environment in
                XCTAssertEqual(url.path, executable.path)
                XCTAssertEqual(environment, ["PATH": "/captured"])
                return .init(major: 0, minor: 156, patch: 0)
            }
        ).get()
        XCTAssertEqual(result.source, .externalOverride)
    }

    func testExplicitExecutableDoesNotReadTheProcessSelection() {
        func unavailableSelection() -> CodexRuntimePreferences.Selection {
            XCTFail("An explicit override must not initialize the launch snapshot")
            return .invalidExternalPreference
        }
        let resolution = CodexProviderHelpers.resolveCodexExecutable(
            commandName: "/bin/sh",
            environment: [:],
            resourcesURL: nil,
            selection: unavailableSelection(),
            versionReader: { _, _ in .init(major: 0, minor: 156, patch: 0) }
        )
        XCTAssertEqual(resolution.status, .available)
    }

    func testRuntimePreferencesSelectionRoundTrip() throws {
        let suiteName = "CodexOverridesAndPreferencesTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(CodexRuntimePreferences.selection(defaults: defaults), .inherited)
        CodexRuntimePreferences.setSelection(.bundled, defaults: defaults)
        XCTAssertEqual(CodexRuntimePreferences.selection(defaults: defaults), .bundled)
        XCTAssertTrue(CodexRuntimePreferences.areSemanticallyEquivalent(.inherited, .bundled))

        CodexRuntimePreferences.setSelection(.external(path: "/usr/local/bin/codex"), defaults: defaults)
        XCTAssertEqual(CodexRuntimePreferences.selection(defaults: defaults), .external(path: "/usr/local/bin/codex"))
        XCTAssertFalse(CodexRuntimePreferences.areSemanticallyEquivalent(.bundled, .external(path: "/usr/local/bin/codex")))
    }
}
