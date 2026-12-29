import CryptoKit
import Foundation
import RepoPromptShared

/// The checked-in marketplace works with an installed release. In-app setup
/// specializes it for this exact CE helper and the current workflow catalog.
package struct ChatGPTPluginPackage {
    package let name: String
    package let marketplace: String
    package let version: String
    package let files: [String: Data]
    package let catalog: Data
    package let directory: String

    package var pluginID: String {
        "\(name)@\(marketplace)"
    }

    private static let manifestPath = ".codex-plugin/plugin.json"
    private static let templateName = "repoprompt-ce"
    private static let templateServer = "rpce_chatgpt"
    private static let skills = ["setup", "workspace", "oracle", "sessions"]
    private static let mentions = ["opus", "neon", "ask-model"]

    package enum Failure: LocalizedError {
        case invalidSource
        case unexpectedContents
        case unsafeDestination

        package var errorDescription: String? {
            switch self {
            case .invalidSource: "The ChatGPT plugin or its CE helper is missing or invalid. Reinstall RepoPrompt CE."
            case .unexpectedContents: "The ChatGPT plugin folder has unexpected changes. Your files were preserved."
            case .unsafeDestination: "Choose a local plugin folder without symbolic links."
            }
        }
    }

    package init(templates: URL, server: RepoPromptMCPServerConfiguration, flavor: MCPFilesystemIdentity.BuildFlavor) throws {
        let base = templates.appendingPathComponent("plugins/\(Self.templateName)")
        let manifestURL = base.appendingPathComponent(Self.manifestPath)
        guard server.command.hasPrefix("/"), !server.command.utf8.contains(0),
              server.args == ["--backend", "app"], server.env.isEmpty,
              var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any],
              var presentation = manifest["interface"] as? [String: Any],
              manifest["name"] as? String == Self.templateName,
              let baseVersion = manifest["version"] as? String
        else { throw Failure.invalidSource }

        let isDebug = flavor == .debug
        name = Self.templateName + (isDebug ? "-debug" : "")
        marketplace = Self.templateName + "-desktop" + (isDebug ? "-debug" : "")
        let serverName = Self.templateServer + (isDebug ? "_debug" : "")
        if isDebug { presentation["displayName"] = "RepoPrompt CE Debug" }
        manifest["interface"] = presentation
        manifest["name"] = name

        // The portable stdio schema rejects absolute executables and timeouts.
        // ChatGPT's compatibility manifest accepts both, without a shell wrapper.
        var connection = server.settingsJSONObject
        connection["type"] = "stdio"
        connection["startup_timeout_sec"] = 60
        connection["tool_timeout_sec"] = MCPTimeoutPolicy.codexServerActiveTimeoutSeconds
        var output = try [
            ".mcp.json": Self.json(["mcpServers": [serverName: connection]]),
            Self.manifestPath: Self.json(manifest)
        ]
        let instructions = (Self.skills + Self.mentions).map { "skills/\($0)/SKILL.md" }
        let policies = Self.mentions.map { "skills/\($0)/agents/openai.yaml" }
        for path in ["assets/repoprompt.png"] + instructions + policies {
            let bytes = try Data(contentsOf: base.appendingPathComponent(path))
            guard !bytes.isEmpty else { throw Failure.invalidSource }
            output[path] = bytes
        }
        for workflow in WorkflowPromptCatalog.installDescriptors {
            let prefix = "skills/\(workflow.name)"
            let skill = try Self.desktopSkill(workflow, serverName: serverName)
            output["\(prefix)/SKILL.md"] = Data(skill.utf8)
            let policy = RepoPromptWorkflowPrompts.codexSkillAgentPolicy(forSkillNamed: workflow.name, variant: .mcp)
            output["\(prefix)/agents/openai.yaml"] = Data(policy.utf8)
        }

        // Include the helper path and every workflow in the host cache identity.
        var digest = SHA256()
        for (path, bytes) in output.sorted(by: { $0.key < $1.key }) {
            digest.update(data: Data(path.utf8))
            digest.update(data: Data(SHA256.hash(data: bytes)))
        }
        let revision = digest.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
        version = "\(baseVersion)+ce.\(revision)"
        manifest["version"] = version
        output[Self.manifestPath] = try Self.json(manifest)
        files = output
        directory = "plugins/\(revision)/\(name)"
        catalog = try Self.catalog(name: name, marketplace: marketplace, directory: directory)
    }

    private static func desktopSkill(_ workflow: WorkflowPromptDescriptor, serverName: String) throws -> String {
        let rendered = RepoPromptWorkflowPrompts.render(id: workflow.id, variant: .mcp, includeSessionCleanupGuidance: false)
        guard let end = rendered.range(of: "\n---\n") else { throw Failure.invalidSource }
        // The desktop host chooses fully qualified tool names. Examples in the
        // shared investigation workflow use a legacy server prefix.
        let body = rendered[end.upperBound...].replacingOccurrences(of: "mcp__RepoPrompt__", with: "")
        return """
        \(rendered[..<end.upperBound])
        In ChatGPT, use this plugin’s \(serverName) tools. Follow the [project routing steps](../workspace/SKILL.md) first.
        Use the user’s task as $ARGUMENTS. Stay within their scope. Confirm any unrequested provider runs, delegation, file changes or exports before proceeding.
        \(body)
        """
    }

    private static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    private static func catalog(name: String, marketplace: String, directory: String) throws -> Data {
        try json([
            "name": marketplace,
            "interface": ["displayName": name == templateName ? "RepoPrompt CE" : "RepoPrompt CE Debug"],
            "plugins": [[
                "name": name,
                "category": "Developer Tools",
                "source": ["source": "local", "path": "./\(directory)"],
                "policy": ["installation": "AVAILABLE", "authentication": "ON_INSTALL"]
            ]]
        ])
    }

    /// Only a byte-identical CE catalog pointing to a previous CE revision can be
    /// advanced. Never decode and rewrite someone else's marketplace.
    package func ownsCatalog(_ data: Data) throws -> Bool {
        guard let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = document["plugins"] as? [[String: Any]],
              let source = entries.first?["source"] as? [String: String],
              let path = source["path"],
              path.range(of: #"^\./plugins/[0-9a-f]{32}/"# + name + "$", options: .regularExpression) != nil
        else { return false }
        return try data == Self.catalog(name: name, marketplace: marketplace, directory: String(path.dropFirst(2)))
    }
}
