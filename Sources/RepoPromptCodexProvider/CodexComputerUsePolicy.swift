import Foundation
import OSLog
import RepoPromptAIContracts

/// Stateless Computer Use policy constants and approval-decision rules shared by Codex provider and app workflow.
package enum CodexComputerUsePolicy {
    package static let unavailableMessage = "Computer Use requires the installed SkyComputerUseClient companion from Codex or ChatGPT. No companion is available; this turn cannot use computer-use tools."
    package static let collisionMessage = "Computer Use cannot start because the RepoPrompt-owned Codex runtime already contains a reserved 'computer-use' MCP entry. Review and manually remove or rename that entry in the owned runtime configuration, then retry. RepoPrompt will not rewrite it or import personal Codex configuration."

    private static let approvalLogger = Logger(subsystem: "com.repoprompt.agents", category: "CodexComputerUse")

    // swiftformat:disable:next redundantSendable
    package enum ApprovalDecisionPath: String, Sendable {
        case mcpElicitation
        case permissions
        case approval
        case requestUserInput
        case other
    }

    package static func logApprovalDecision(
        path: ApprovalDecisionPath,
        server: String?,
        armed: Bool,
        approvalPolicy: CodexApprovalPolicy,
        sandboxMode: CodexSandboxMode,
        outcome: String
    ) {
        guard armed else { return }
        let server = server ?? "unspecified"
        let mode = approvalPolicy.persistedValue + "/" + sandboxMode.persistedValue
        approvalLogger.notice("Computer Use approval path=\(path.rawValue, privacy: .public) server=\(server, privacy: .private) armed=true mode=\(mode, privacy: .public) outcome=\(outcome, privacy: .public)")
    }

    package static func automaticallyApprovesCompanion(
        armed: Bool,
        approvalPolicy: CodexApprovalPolicy,
        sandboxMode: CodexSandboxMode
    ) -> Bool {
        armed && approvalPolicy == .never && sandboxMode == .dangerFullAccess
    }
}
