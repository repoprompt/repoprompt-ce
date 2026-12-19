import Foundation

package enum CodexOverrides {
    package static let desiredToolOutputTokenLimit = 25000

    private static let forcedDisabledConfig: [String: Bool] = [
        "features.apps": false,
        "features.memories": false,
        "features.goals": false,
        "features.computer_use": false,
        "features.plugins": false,
        "features.tool_call_mcp_elicitation": false,
        "features.tool_suggest": false,
        "memories.generate_memories": false,
        "memories.use_memories": false
    ]

    private static let computerUseEnabledConfig: [String: Bool] = [
        "features.computer_use": true
    ]

    package typealias ReasoningSummary = CodexProcessConfiguration.ReasoningSummary
    package typealias FeaturePolicy = CodexProcessConfiguration.FeaturePolicy

    package struct ToolPolicy {
        package var toolOutputTokenLimit: Int
        package var shellToolEnabled: Bool?
        package var webSearchRequestEnabled: Bool?
        package var multiAgentEnabled: Bool?

        /// The deprecated features.multi_agent flag controls only the V1 fallback.
        /// The V2 flag takes precedence over agents.enabled, including for Astra.
        package var multiAgentOverrides: [(key: String, value: Bool)] {
            guard let multiAgentEnabled else { return [] }
            if multiAgentEnabled { return [("agents.enabled", true)] }
            return [("agents.enabled", false), ("features.multi_agent_v2", false)]
        }

        /// Keep reasoning summaries enabled for newer Codex models that now default them off.
        package var modelReasoningSummary: ReasoningSummary?

        package init(
            toolOutputTokenLimit: Int,
            shellToolEnabled: Bool? = nil,
            webSearchRequestEnabled: Bool? = nil,
            multiAgentEnabled: Bool? = nil,
            modelReasoningSummary: ReasoningSummary? = .auto
        ) {
            self.toolOutputTokenLimit = toolOutputTokenLimit
            self.shellToolEnabled = shellToolEnabled
            self.webSearchRequestEnabled = webSearchRequestEnabled
            self.multiAgentEnabled = multiAgentEnabled
            self.modelReasoningSummary = modelReasoningSummary
        }
    }

    package enum MCPPolicy {
        case disableAll(exceptBroken: Set<String>)
        case enableOnlyRepoPrompt(repoPromptNormalizedName: String, exceptBroken: Set<String>)
        case enableSelected(
            enabledNormalizedNames: Set<String>,
            repoPromptNormalizedName: String,
            exceptBroken: Set<String>
        )
    }

    package static func cliConfigArgs(
        toolPolicy: ToolPolicy,
        featurePolicy: FeaturePolicy = .defaultDisabled
    ) -> [String] {
        var args: [String] = [
            "-c", "tool_output_token_limit=\(toolPolicy.toolOutputTokenLimit)"
        ]
        if let shellToolEnabled = toolPolicy.shellToolEnabled {
            args.append(contentsOf: ["-c", "features.shell_tool=\(shellToolEnabled)"])
            if shellToolEnabled == false {
                args.append(contentsOf: ["-c", "features.unified_exec=false"])
            }
        }
        if let webSearchRequestEnabled = toolPolicy.webSearchRequestEnabled {
            args.append(contentsOf: ["-c", "web_search=\(webSearchMode(enabled: webSearchRequestEnabled))"])
        }
        for (key, value) in toolPolicy.multiAgentOverrides {
            args.append(contentsOf: ["-c", "\(key)=\(value)"])
        }
        if let modelReasoningSummary = toolPolicy.modelReasoningSummary {
            args.append(contentsOf: ["-c", "model_reasoning_summary=\(modelReasoningSummary.rawValue)"])
        }
        appendForcedConfigOverrideArgs(to: &args, featurePolicy: featurePolicy)
        return args
    }

    package static func appServerConfigMap(
        toolPolicy: ToolPolicy,
        featurePolicy: FeaturePolicy = .defaultDisabled
    ) -> [String: Any] {
        var overrides: [String: Any] = [
            "tool_output_token_limit": toolPolicy.toolOutputTokenLimit
        ]
        if let shellToolEnabled = toolPolicy.shellToolEnabled {
            overrides["features.shell_tool"] = shellToolEnabled
            if shellToolEnabled == false {
                overrides["features.unified_exec"] = false
            }
        }
        if let webSearchRequestEnabled = toolPolicy.webSearchRequestEnabled {
            overrides["web_search"] = webSearchMode(enabled: webSearchRequestEnabled)
        }
        for (key, value) in toolPolicy.multiAgentOverrides {
            overrides[key] = value
        }
        if let modelReasoningSummary = toolPolicy.modelReasoningSummary {
            overrides["model_reasoning_summary"] = modelReasoningSummary.rawValue
        }
        applyForcedConfigOverrides(to: &overrides, featurePolicy: featurePolicy)
        return overrides
    }

    package static func cliMCPServerArgs(
        entries: [CodexExecServerEntry],
        policy: MCPPolicy
    ) -> [String] {
        var args: [String] = []
        for (cliComponent, enabled) in mcpServerOverrideEntries(entries: entries, policy: policy) {
            args.append(contentsOf: ["-c", "mcp_servers.\(cliComponent).enabled=\(enabled)"])
        }
        return args
    }

    package static func appServerMCPServerMap(
        entries: [CodexExecServerEntry],
        policy: MCPPolicy
    ) -> [String: Any] {
        var overrides: [String: Any] = [:]
        for (cliComponent, enabled) in mcpServerOverrideEntries(entries: entries, policy: policy) {
            overrides["mcp_servers.\(cliComponent).enabled"] = enabled
        }
        return overrides
    }

    private static func appendForcedConfigOverrideArgs(
        to args: inout [String],
        featurePolicy: FeaturePolicy
    ) {
        let resolvedConfig = forcedConfig(featurePolicy: featurePolicy)
        for key in resolvedConfig.keys.sorted() {
            guard let enabled = resolvedConfig[key] else { continue }
            args.append(contentsOf: ["-c", "\(key)=\(enabled)"])
        }
    }

    private static func applyForcedConfigOverrides(
        to overrides: inout [String: Any],
        featurePolicy: FeaturePolicy
    ) {
        let resolvedConfig = forcedConfig(featurePolicy: featurePolicy)
        for key in resolvedConfig.keys.sorted() {
            guard let enabled = resolvedConfig[key] else { continue }
            overrides[key] = enabled
        }
    }

    private static func forcedConfig(featurePolicy: FeaturePolicy) -> [String: Bool] {
        var config = forcedDisabledConfig
        config["features.apps"] = featurePolicy.capabilities.appsEnabled
        config["features.plugins"] = featurePolicy.capabilities.pluginsEnabled
        config["features.tool_call_mcp_elicitation"] = featurePolicy.capabilities.mcpElicitationEnabled
        config["features.tool_suggest"] = featurePolicy.capabilities.toolSuggestionsEnabled
        if featurePolicy.goalsEnabled {
            config["features.goals"] = true
        }
        if featurePolicy.memoriesEnabled {
            config["features.memories"] = true
            config["memories.generate_memories"] = true
            config["memories.use_memories"] = true
        }
        guard featurePolicy.computerUseEnabled else {
            return config
        }
        for (key, value) in computerUseEnabledConfig {
            config[key] = value
        }
        return config
    }

    private static func webSearchMode(enabled: Bool) -> String {
        enabled ? "live" : "disabled"
    }

    private static func mcpServerOverrideEntries(
        entries: [CodexExecServerEntry],
        policy: MCPPolicy
    ) -> [(String, Bool)] {
        var overrides: [(String, Bool)] = []

        switch policy {
        case let .disableAll(exceptBroken):
            for entry in entries {
                if entry.normalizedName.isEmpty {
                    continue
                }
                if exceptBroken.contains(entry.normalizedName) {
                    continue
                }
                overrides.append((entry.cliPathComponent, false))
            }
        case let .enableOnlyRepoPrompt(repoPromptName, exceptBroken):
            var didEnableRepoPrompt = false
            for entry in entries {
                if entry.normalizedName.isEmpty {
                    continue
                }
                if entry.normalizedName == repoPromptName {
                    overrides.append((entry.cliPathComponent, true))
                    didEnableRepoPrompt = true
                } else {
                    if exceptBroken.contains(entry.normalizedName) {
                        continue
                    }
                    overrides.append((entry.cliPathComponent, false))
                }
            }
            if !didEnableRepoPrompt {
                let cliComponent = CodexExecServerEntry.cliPathComponent(forNormalizedServerName: repoPromptName)
                overrides.append((cliComponent, true))
            }
        case let .enableSelected(enabledNames, repoPromptName, exceptBroken):
            let normalizedEnabled = Set(enabledNames)
            let normalizedBroken = Set(exceptBroken)
            let normalizedRepoPrompt = repoPromptName
            var didEnableRepoPrompt = false

            for entry in entries {
                if entry.normalizedName.isEmpty {
                    continue
                }

                let normalizedName = entry.normalizedName
                let isRepoPrompt = normalizedName == normalizedRepoPrompt
                let shouldEnable = isRepoPrompt || normalizedEnabled.contains(normalizedName)
                if shouldEnable {
                    if isRepoPrompt {
                        didEnableRepoPrompt = true
                    }
                    overrides.append((entry.cliPathComponent, true))
                    continue
                }

                if normalizedBroken.contains(normalizedName) {
                    continue
                }
                overrides.append((entry.cliPathComponent, false))
            }

            if !didEnableRepoPrompt {
                let cliComponent = CodexExecServerEntry.cliPathComponent(forNormalizedServerName: repoPromptName)
                overrides.append((cliComponent, true))
            }
        }

        return overrides
    }
}
