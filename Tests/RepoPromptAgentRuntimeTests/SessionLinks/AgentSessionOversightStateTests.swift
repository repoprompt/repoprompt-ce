import Foundation
import RepoPromptAgentProviderContracts
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionOversightStateTests: XCTestCase {
    func testClaudeContextAutoWakeHoldBlocksMatchingProviderAndConversation() {
        let hold = ClaudeContextAutoWakeHold(
            provider: .claudeCode,
            failure: ClaudeTurnSizeFailure(
                kind: .inputContextRejected,
                source: .apiError,
                conversationID: "conv-1"
            ),
            conversationID: "conv-1"
        )
        XCTAssertTrue(hold.blocks(provider: .claudeCode, conversationID: "conv-1"))
        XCTAssertTrue(hold.blocks(provider: .claudeCode, conversationID: nil))
        XCTAssertFalse(hold.blocks(provider: .claudeCode, conversationID: "conv-2"))
        XCTAssertFalse(hold.blocks(provider: .codexExec, conversationID: "conv-1"))
    }

    func testOversightStateRetireSnoozeClearsRecordsAndLastDispatch() {
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: 1,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        )
        let now = ContinuousClock.now
        var state = AgentSessionOversightState()
        state.lastOversightWakeDispatch = AgentSessionLinkOversightWakeDispatch(
            observerEndpoint: endpoint,
            instant: now
        )
        XCTAssertNotNil(state.routineWakeIntervalDeadline(observerEndpoint: endpoint))
        state.retireSnoozeState()
        XCTAssertNil(state.lastOversightWakeDispatch)
        XCTAssertNil(state.routineWakeIntervalDeadline(observerEndpoint: endpoint))
    }

    func testOverseerBootstrapRefusalClassifiesPermanentAndTransientStates() {
        XCTAssertTrue(AgentSessionOverseerBootstrapRefusal.classify(candidate: nil, isOverseerLane: true).isPermanent)
        XCTAssertFalse(AgentSessionOverseerBootstrapRefusal.classify(candidate: nil, isOverseerLane: false).isPermanent)
    }
}
