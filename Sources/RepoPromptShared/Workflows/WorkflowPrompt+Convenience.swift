import Foundation

extension RepoPromptWorkflowPrompts {
    // MARK: - CLI Variants (convenience accessors)

    // MARK: - Agent Variants (convenience accessors)

    /// Agent variant of rp-refactor - no Step 0, uses ask_oracle.
    static var rpRefactorAgent: String {
        rpRefactorAgent(includeSessionCleanupGuidance: true)
    }

    static func rpRefactorAgent(includeSessionCleanupGuidance: Bool) -> String {
        rpRefactor(variant: .agent, housekeeping: .init(enabled: includeSessionCleanupGuidance))
    }

    /// Agent variant of rp-investigate - no Phase 0, uses ask_oracle.
    static var rpInvestigateAgent: String {
        rpInvestigateAgent(includeSessionCleanupGuidance: true)
    }

    static func rpInvestigateAgent(includeSessionCleanupGuidance: Bool) -> String {
        rpInvestigate(variant: .agent, housekeeping: .init(enabled: includeSessionCleanupGuidance))
    }

    /// Agent variant of rp-deep-plan - no Phase 0, uses ask_user / ask_oracle / agent_run.
    static var rpDeepPlanAgent: String {
        rpDeepPlanAgent(includeSessionCleanupGuidance: true)
    }

    static func rpDeepPlanAgent(includeSessionCleanupGuidance: Bool) -> String {
        rpDeepPlan(variant: .agent, housekeeping: .init(enabled: includeSessionCleanupGuidance))
    }

    /// Agent variant of rp-orchestrate - no Phase 0, uses agent_run for dispatch.
    static var rpOrchestrateAgent: String {
        rpOrchestrateAgent(includeSessionCleanupGuidance: true)
    }

    static func rpOrchestrateAgent(includeSessionCleanupGuidance: Bool) -> String {
        rpOrchestrate(variant: .agent, housekeeping: .init(enabled: includeSessionCleanupGuidance))
    }

    /// Agent variant of rp-optimize - no Phase 0, uses ask_oracle and agent_run for dispatch.
    static var rpOptimizeAgent: String {
        rpOptimizeAgent(includeSessionCleanupGuidance: true)
    }

    static func rpOptimizeAgent(includeSessionCleanupGuidance: Bool) -> String {
        rpOptimize(variant: .agent, housekeeping: .init(enabled: includeSessionCleanupGuidance))
    }
}
