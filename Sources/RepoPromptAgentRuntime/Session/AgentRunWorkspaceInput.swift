import Foundation
import RepoPromptDomainRuntime

/// The logical launch root supplied by the command's composition, not a later UI selection.
/// Resolving a bound worktree remains a live filesystem/identity check at execution time.
package struct AgentRunWorkspaceInput {
    package let fallbackWorkspacePath: String?

    package init(fallbackWorkspacePath: String?) {
        self.fallbackWorkspacePath = fallbackWorkspacePath
    }

    package func resolve(bindings: [AgentSessionWorktreeBinding]) throws -> String? {
        try AgentWorktreeRuntimeWorkspaceResolver.effectiveWorkspacePath(
            bindings: bindings,
            fallbackWorkspacePath: fallbackWorkspacePath
        )
    }
}

/// Transient input attached to the existing ACP attempt. This grants no writer or run authority;
/// queued steering must still prove its controller, run ID, Stop fence and exact attempt.
package struct AgentACPWorkspaceAdmission {
    package let input: AgentRunWorkspaceInput
    package let ownership: AgentRunOwnership
    package let binding: AgentSessionRestorationBindingToken?
    private let sessionIdentity: ObjectIdentifier
    private let transitionGeneration: UInt64

    @MainActor
    package init(input: AgentRunWorkspaceInput, ownership: AgentRunOwnership, session: AgentTabSession) {
        self.input = input
        self.ownership = ownership
        binding = session.currentRestorationBindingToken
        sessionIdentity = ObjectIdentifier(session)
        transitionGeneration = session.bindingTransitionGeneration
    }

    @MainActor
    package func isCurrent(for session: AgentTabSession) -> Bool {
        ObjectIdentifier(session) == sessionIdentity
            && !session.bindingTransitionInProgress
            && session.bindingTransitionGeneration == transitionGeneration
            && session.currentRestorationBindingToken == binding
            && session.activeRunOwnership == ownership
    }
}
