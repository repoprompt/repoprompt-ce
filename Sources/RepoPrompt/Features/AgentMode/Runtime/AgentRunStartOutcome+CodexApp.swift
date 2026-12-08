import Foundation
import RepoPromptAgentRuntime

@MainActor
extension AgentRunStartOutcomeRecorder {
    /// Maps the Codex native send outcome onto the provider-neutral vocabulary. A durably queued
    /// fallback counts as started: the message is committed to the provider pipeline.
    func record(codexOutcome: CodexAgentModeCoordinator.NativeSendOutcome) {
        switch codexOutcome {
        case .sent, .queuedFallback:
            recordAccepted()
        case let .preDispatchRejected(message), let .failed(message):
            recordStartFailure(message: message)
        case let .stale(reason):
            recordStartFailure(message: reason)
        case .cancelled:
            recordStartFailure(message: nil)
        }
    }
}
