import Foundation

/// App-side typed adapters over `AgentTabSession`'s module-boundary storage slots.
@MainActor
extension AgentTabSession {
    var selectedModel: AgentModel {
        get { AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel }
        set { selectedModelRaw = newValue.rawValue }
    }

    var codexController: (any CodexSessionControlling)? {
        get { codexControllerStorage as? (any CodexSessionControlling) }
        set { codexControllerStorage = newValue }
    }

    /// The effective window belongs to a provider and model, so a switch recomputes it at once
    /// rather than leaving the previous identity's window in place until the next usage event.
    func reconcileContextWindowAfterIdentityChange() {
        guard ClaudeContextUsageEstimator.estimatesUsage(for: selectedAgent) else { return }
        ClaudeContextUsageEstimator.reconcileContextWindow(session: self, createsUsage: false)
    }
}
