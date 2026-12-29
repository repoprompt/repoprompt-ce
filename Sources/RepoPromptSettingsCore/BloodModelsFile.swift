import Foundation
import RepoPromptAIContracts

/// Maps rpce-blood's `models.json` onto the app's model settings. Only keys present in the file
/// change anything. Entries the app cannot run are reported and leave the current setting alone.
package enum BloodModelsFile {
    package struct Result: Equatable {
        package var profile: AgentModelsSettingsProfile
        /// Entries that were skipped or run differently from how the file states them.
        package var notes: [String]
    }

    private struct Document: Decodable {
        struct Oracle: Decodable {
            var primary: String?
            var additional: [String]?
        }

        var oracle: Oracle?
        var contextBuilder: String?
        var roles: [String: String]?

        enum CodingKeys: String, CodingKey {
            case oracle, roles
            case contextBuilder = "context_builder"
        }
    }

    package static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".rpce-blood/models.json")
    }

    package static func apply(
        _ data: Data,
        to current: AgentModelsSettingsProfile,
        isKnownChatModel: (String) -> Bool
    ) throws -> Result {
        let document = try JSONDecoder().decode(Document.self, from: data)
        var profile = current
        var notes: [String] = []

        func chat(_ raw: String, _ key: String) -> String? {
            guard let model = chatModel(raw, key: key, notes: &notes) else { return nil }
            guard isKnownChatModel(model) else {
                notes.append("\(key): this app has no model for \(raw).")
                return nil
            }
            return model
        }

        if let raw = document.oracle?.primary, let model = chat(raw, "oracle.primary") {
            profile.planningModelRaw = model
        }
        if let raws = document.oracle?.additional {
            let models = raws.compactMap { chat($0, "oracle.additional") }
            if raws.isEmpty || !models.isEmpty {
                profile.additionalOracleModelRaws = models
            }
        }
        if let raw = document.contextBuilder, let selection = agentSelection(raw, key: "context_builder", notes: &notes) {
            profile.contextBuilderAgentRaw = selection.agent.rawValue
            var models = profile.contextBuilderModelsByAgent ?? [:]
            models[selection.agent.rawValue] = selection.model
            profile.contextBuilderModelsByAgent = models
        }
        for role in ["pair", "engineer", "explore", "design"] {
            guard let raw = document.roles?[role],
                  let selection = agentSelection(raw, key: "roles.\(role)", notes: &notes)
            else { continue }
            var overrides = profile.mcpAgentRoleOverrides ?? [:]
            overrides[role] = AgentModelSelectionID(agentRaw: selection.agent.rawValue, modelRaw: selection.model).rawValue
            profile.mcpAgentRoleOverrides = overrides
        }
        return Result(profile: profile, notes: notes)
    }

    /// `<agent>:<model>[:<effort>]`
    private static func agentSelection(
        _ raw: String,
        key: String,
        notes: inout [String]
    ) -> (agent: AgentProviderKind, model: String)? {
        if let selection = AgentModelSelectionID.parse(raw) {
            if let agent = AgentProviderKind(rawValue: selection.agentRaw) {
                return (agent, selection.modelRaw)
            }
            if selection.agentRaw == "fxBlood", selection.modelRaw.hasPrefix("claude-") {
                notes.append("\(key): \(raw) runs in Claude Code, because this app has no FX Blood runner.")
                return (.claudeCode, selection.modelRaw)
            }
        }
        notes.append("\(key): this app cannot run \(raw).")
        return nil
    }

    /// The app's chat model identifier for an agent model or an HTTP `<provider>/<model>`.
    private static func chatModel(_ raw: String, key: String, notes: inout [String]) -> String? {
        if let slash = raw.firstIndex(of: "/"), !raw[..<slash].contains(":") {
            let model = String(raw[raw.index(after: slash)...])
            return switch String(raw[..<slash]) {
            case "custom": "custom_provider_\(model)"
            case "ollama": "ollama_\(model)"
            case "openrouter": "openrouter_custom_\(model)"
            default: model
            }
        }
        guard let selection = agentSelection(raw, key: key, notes: &notes) else { return nil }
        let model = selection.model
        switch selection.agent {
        case .claudeCode: return "claude_code__\(model)"
        case .codexExec: return "codex_cli_\(model.replacingOccurrences(of: ":", with: "-"))"
        case .openCode: return "opencode_custom_\(model)"
        case .cursor: return "cursor_custom_\(model)"
        case .grokBuild: return "grokbuild_custom_\(model)"
        case .antigravity: return "antigravity_custom_\(model)"
        case .devin: return "devin_custom_\(model)"
        case .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            notes.append("\(key): \(raw) cannot be used as an Oracle model here.")
            return nil
        }
    }
}
