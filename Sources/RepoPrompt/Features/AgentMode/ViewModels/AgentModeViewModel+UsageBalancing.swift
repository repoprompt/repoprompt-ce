import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts

extension AgentModeViewModel {
    /// A fresh task uses the visible model as its starting choice when Model Router is disabled/unavailable.
    /// Runs entirely on attributed memory; acquisition is scheduled independently by the advisor.
    func localUsageDecision(
        basedOn target: AgentRoutingExecutableTarget,
        scope: AgentTaskRoutingScope,
        surface: AgentModelCatalog.AgentSelectionSurface
    ) -> AgentUsageBalancer.Decision? {
        taskRoutingPolicy.localUsageDecision(basedOn: target, scope: scope, surface: surface)
    }

    func submitUserTurnAfterUsageBalancing(
        text: String,
        claim: AgentComposerSubmitClaim,
        session: TabSession,
        destinationTabID: UUID,
        routerAudit: AgentAutomationTurnAudit.Feature? = nil,
        autoWorkflow: AutoWorkflowTurnSelection? = nil,
        repromptedText: String? = nil
    ) async -> UserTurnSubmissionResult {
        let host = claim.canonicalHost
        let policy = taskRoutingPolicy(for: host)
        let baseline = executableTarget(for: session)
        let baselineClaudeEffort = session.selectedClaudeEffortRaw
        let effectiveEffort: String? = switch session.selectedAgent {
        case .codexExec: (host?.codexCoordinator ?? codexCoordinator).effectiveCodexSelection(for: session).reasoningEffort
        case .claudeCode: (host?.claudeCoordinator ?? claudeCoordinator).currentClaudeEffortLevel(for: session).rawValue
        case .antigravity: AntigravityModelSpecifier(raw: baseline.modelRaw).effortRaw
        default: baseline.reasoningEffortRaw
        }
        let balancingBaseline = AgentRoutingExecutableTarget(
            agentRaw: baseline.agentRaw,
            modelRaw: baseline.modelRaw,
            reasoningEffortRaw: effectiveEffort,
            modelParameters: baseline.modelParameters
        )
        guard freshTaskRoutingEligibility(session: session, text: text),
              claim.ownsInput(to: session),
              let decision = policy.localUsageDecision(basedOn: balancingBaseline, scope: .primarySession, surface: .general),
              applyRoutingTarget(decision.candidate, to: session, policy: policy)
        else {
            return await submitUserTurnAfterAutoEffort(text: text, claim: claim, session: session, destinationTabID: destinationTabID, routerAudit: routerAudit, autoWorkflow: autoWorkflow, repromptedText: repromptedText)
        }
        var audit = routerAudit ?? AgentAutomationTurnAudit.Feature(configured: false, eligible: true, judgmentRequested: false, decision: .selected)
        audit.chosenModelRaw = decision.candidate.target.modelRaw
        audit.chosenEffortRaw = decision.candidate.target.reasoningEffortRaw
        audit.usageBalancingReason = decision.reason
        audit.usageBalancingProviderRaw = decision.candidate.target.agentRaw
        let result = await submitUserTurnAfterAutoEffort(text: text, claim: claim, session: session, destinationTabID: destinationTabID, routerAudit: audit, autoWorkflow: autoWorkflow, repromptedText: repromptedText)
        if result != .submitted, executableTarget(for: session) == decision.candidate.target {
            restoreUsageStartingTarget(baseline, claudeEffortRaw: .some(baselineClaudeEffort), on: session)
        } else if result == .submitted {
            session.isDirty = true
            claim.scope.persistence.scheduleSave(for: session)
            if currentTabID == session.tabID {
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
        }
        return result
    }
}
