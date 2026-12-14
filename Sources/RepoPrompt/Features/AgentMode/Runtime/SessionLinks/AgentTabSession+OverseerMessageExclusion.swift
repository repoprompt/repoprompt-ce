import RepoPromptAgentRuntime

extension AgentTabSession {
    /// Computer Use activation, arming, or negotiated enablement excludes overseer messages.
    var isExcludedFromOverseerMessages: Bool {
        isCodexComputerUseArmed
            || codexComputerUseArmingRequestID != nil
            || codexControllerFeatureState?.computerUseEnabled == true
    }
}
