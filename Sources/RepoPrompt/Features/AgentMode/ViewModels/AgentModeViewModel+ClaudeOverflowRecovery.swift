import Foundation

extension AgentModeViewModel {
    /// Prepare the next *user* message to start a new provider conversation. This action sends nothing.
    func continueFreshAfterClaudeOverflow(_ session: TabSession, expectedHoldID: UUID) async -> Bool {
        await handoffRuntime.continueFreshAfterClaudeOverflow(
            session,
            expectedHoldID: expectedHoldID,
            claudeCoordinator: claudeCoordinator,
            onBindingsChanged: { [weak self] in self?.updateBindingsFromSession($0) }
        )
    }
}
