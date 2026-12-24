import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptCodexProvider

/// Ephemeral choice for one composer-created user turn. Never written to the model picker or settings.
package struct AutoEffortTurnSelection: Equatable {
    package let provider: AgentProviderKind
    package let selectedModelRaw: String
    package let manualEffortRaw: String?
    package let effortRaw: String
    package let backendID: DecisionServiceID
    package let autoEffortRevision: UInt64

    package init(
        provider: AgentProviderKind,
        selectedModelRaw: String,
        manualEffortRaw: String?,
        effortRaw: String,
        backendID: DecisionServiceID,
        autoEffortRevision: UInt64
    ) {
        self.provider = provider
        self.selectedModelRaw = selectedModelRaw
        self.manualEffortRaw = manualEffortRaw
        self.effortRaw = effortRaw
        self.backendID = backendID
        self.autoEffortRevision = autoEffortRevision
    }

    package func isCurrent(
        provider currentProvider: AgentProviderKind,
        selectedModelRaw currentModelRaw: String,
        manualEffortRaw currentManualEffortRaw: String?,
        configuration: AutoEffortConfiguration
    ) -> Bool {
        configuration.enabled
            && configuration.revision == autoEffortRevision
            && configuration.selectedBackendID == backendID
            && provider == currentProvider
            && selectedModelRaw == currentModelRaw
            && manualEffortRaw == currentManualEffortRaw
    }
}

/// UI-only record of a decision-service choice for a submitted user turn. It is not persisted and does not
/// claim that the provider cached or completed the turn.
package struct AutoEffortTurnFeedback: Equatable {
    package enum Direction: Equatable {
        case up, down, unchanged, unknown
    }

    package let provider: AgentProviderKind
    package let selectedModelRaw: String
    package let effortRaw: String
    package let direction: Direction

    package init(
        provider: AgentProviderKind,
        selectedModelRaw: String,
        effortRaw: String,
        direction: Direction
    ) {
        self.provider = provider
        self.selectedModelRaw = selectedModelRaw
        self.effortRaw = effortRaw
        self.direction = direction
    }

    package init(selection: AutoEffortTurnSelection, previous: AutoEffortTurnFeedback?) {
        provider = selection.provider
        selectedModelRaw = selection.selectedModelRaw
        effortRaw = selection.effortRaw
        let previousEffort = previous.flatMap {
            $0.provider == selection.provider && $0.selectedModelRaw == selection.selectedModelRaw
                ? $0.effortRaw : nil
        } ?? selection.manualEffortRaw
        let order = ["low", "medium", "high", "xhigh", "max", "ultra"]
        if let before = previousEffort.flatMap({ order.firstIndex(of: $0) }),
           let after = order.firstIndex(of: selection.effortRaw)
        {
            direction = after > before ? .up : (after < before ? .down : .unchanged)
        } else {
            direction = .unknown
        }
    }
}

/// Conservative exact-model admission. The provider's live effort catalog supplies the choices;
/// a model name alone never authorizes an effort that the active runtime does not advertise.
package enum AutoEffortModelPolicy {
    private static let codexModels: Set<String> = ["gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna"]
    private static let claudeModels: Set<String> = [
        "claude-sonnet-5-5", "claude-opus-5", "claude-opus-5-5", "claude-opus-5-6", "claude-fable-5-2", "claude-fable-5-1", "claude-mythos-5-1"
    ]

    /// Custom workflow templates are user-authored and may contain private content. The
    /// built-in category is fixed application metadata; never send the template itself.
    package static func shouldJudgeWorkflow(_ workflow: AgentWorkflowDefinition?) -> Bool {
        workflow == nil || workflow?.builtInWorkflow != nil
    }

    package static func shouldJudgeMCPUserTurn(
        isEnabled: Bool,
        startsNewRun: Bool,
        hasPriorUserTurn: Bool,
        isNativePreparedTurn: Bool,
        preserveRoutedInitialEffort: Bool = false
    ) -> Bool {
        isEnabled && startsNewRun && !isNativePreparedTurn
            && (hasPriorUserTurn || !preserveRoutedInitialEffort)
    }

    package static func codexEfforts(
        modelRaw: String,
        advertised: [CodexReasoningEffort],
        catalogRecords: () -> [CodexDynamicModelRecord] = { [] }
    ) -> [String] {
        guard let base = CodexModelSpecifier(raw: modelRaw, catalogRecords: catalogRecords).baseModel?.lowercased(),
              codexModels.contains(base)
        else { return [] }
        let permitted: [CodexReasoningEffort] = [.low, .medium, .high, .xhigh, .max]
        return permitted.filter { advertised.contains($0) }.map(\.rawValue)
    }

    package static func claudeEfforts(modelRaw: String, advertised: [ClaudeCodeEffortLevel]) -> [String] {
        guard let base = ClaudeModelSpecifier(raw: modelRaw).baseModel?.lowercased(),
              claudeModels.contains(base)
        else { return [] }
        let permitted: [ClaudeCodeEffortLevel] = [.low, .medium, .high, .xhigh, .max]
        return permitted.filter { advertised.contains($0) }.map(\.rawValue)
    }
}
