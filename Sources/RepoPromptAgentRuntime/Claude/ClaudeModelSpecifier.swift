import Foundation
import RepoPromptAgentProviderContracts

package enum AgentModelDefaults {
    /// Raw model identifier representing the provider's default model selection.
    package static let defaultModelRaw = "default"
}

package struct ClaudeModelSpecifier: Equatable {
    package let baseModel: String?
    package let effortLevel: ClaudeCodeEffortLevel?

    package init(raw: String?) {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            baseModel = nil
            effortLevel = nil
            return
        }

        if trimmed.caseInsensitiveCompare(AgentModelDefaults.defaultModelRaw) == .orderedSame {
            baseModel = nil
            effortLevel = nil
            return
        }

        if let colonIndex = trimmed.lastIndex(of: ":") {
            let prefix = String(trimmed[..<colonIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = String(trimmed[trimmed.index(after: colonIndex)...])
            if !prefix.isEmpty, let effort = ClaudeCodeEffortLevel.parse(suffix) {
                baseModel = prefix.caseInsensitiveCompare(AgentModelDefaults.defaultModelRaw) == .orderedSame
                    ? nil
                    : prefix
                effortLevel = effort
                return
            }
        }

        baseModel = trimmed
        effortLevel = nil
    }

    package init(baseModel: String?, effortLevel: ClaudeCodeEffortLevel?) {
        let trimmedBase = baseModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedBase, !trimmedBase.isEmpty,
           trimmedBase.caseInsensitiveCompare(AgentModelDefaults.defaultModelRaw) != .orderedSame
        {
            self.baseModel = trimmedBase
        } else {
            self.baseModel = nil
        }
        self.effortLevel = effortLevel
    }

    package static func encodedRaw(baseModelRaw: String, effort: ClaudeCodeEffortLevel) -> String {
        let trimmedBase = baseModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmedBase.isEmpty ? AgentModelDefaults.defaultModelRaw : trimmedBase
        return "\(base):\(effort.rawValue)"
    }

    package var runtimeModelParam: String? {
        guard let baseModel = baseModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !baseModel.isEmpty,
              baseModel.caseInsensitiveCompare(AgentModelDefaults.defaultModelRaw) != .orderedSame
        else {
            return nil
        }
        return baseModel
    }

    package var explicitEffortLevel: ClaudeCodeEffortLevel? {
        effortLevel
    }
}

package extension AgentContextWindowCapacity {
    /// The identity a capacity is stored under: the base model, or the default model when none is named.
    static func modelKey(forRaw raw: String?) -> String {
        ClaudeModelSpecifier(raw: raw).baseModel ?? AgentModelDefaults.defaultModelRaw
    }
}
