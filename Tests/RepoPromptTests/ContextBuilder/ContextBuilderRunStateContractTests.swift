import Foundation
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptShared
import XCTest

@MainActor
final class ContextBuilderRunStateContractTests: XCTestCase {
    func testFinalCommitAndTerminalClaimsAreExactlyOnce() {
        let tabID = UUID()
        let session = ContextBuilderAgentViewModel.TabSession(tabID: tabID)
        let record = makeRecord(
            tabID: tabID,
            session: session,
            ownership: session.beginRunAttempt(source: "claim-contract")
        )

        XCTAssertTrue(record.claimFinalContextCommit())
        XCTAssertTrue(record.finalContextCommitClaimed)
        XCTAssertFalse(record.claimFinalContextCommit())
        XCTAssertTrue(record.claimTerminal(.completed))
        XCTAssertFalse(record.claimTerminal(.cancelled))
    }

    func testRouteSettlementCoordinatorRejectsEventsAfterSettlement() {
        let coordinator = ContextBuilderRouteSettlementCoordinator(
            maxBufferedTextCharacters: 100,
            maxBufferedEventCount: 10
        )
        coordinator.appendWhilePending(
            AIStreamResult(type: "content", text: "before")
        )

        XCTAssertTrue(coordinator.settle(.routed))
        XCTAssertFalse(coordinator.isPending)
        XCTAssertTrue(coordinator.isRouted)

        coordinator.appendWhilePending(
            AIStreamResult(type: "content", text: "after")
        )
        XCTAssertEqual(
            coordinator.drainBufferedEvents().events.map(\.text),
            ["before"]
        )
    }

    func testExpiredDiscoveryBudgetDoesNotLaunchAProvider() async throws {
        let record = makeBudgetedRecord(deadline: .now)
        let result = try await record.runDiscoveryStream(routeIsCurrent: { true }) {
            XCTFail("An expired discovery must not start a provider")
            return .completed
        }
        guard case .failed = result else { return XCTFail("Expected an expired discovery refusal") }
        XCTAssertFalse(record.discoveryBudgetReached)
    }

    func testBudgetJoinsHeldReaderAndOnlyAcceptsPartialDiscoveryOnCurrentRoute() async throws {
        for routed in [true, false] {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            var joined = false
            let record = makeBudgetedRecord(deadline: .now + .milliseconds(250))
            let result = try await record.runDiscoveryStream(routeIsCurrent: {
                XCTAssertTrue(joined)
                return routed
            }) {
                defer { joined = true }
                for await _ in stream {}
                try Task.checkCancellation()
                return .completed
            }
            XCTAssertTrue(joined)
            XCTAssertEqual(record.discoveryBudgetReached, routed)
            if routed {
                XCTAssertEqual(result, .completed)
            } else if case .failed = result {
                continue
            } else {
                XCTFail("A provider without a route cannot publish partial results")
            }
        }
    }

    func testCancellationDoesNotTurnIntoPartialDiscovery() async throws {
        let record = makeBudgetedRecord(deadline: .now + .seconds(60))
        let result = try await record.runDiscoveryStream(routeIsCurrent: { true }) { .cancelled }
        XCTAssertEqual(result, .cancelled)
        XCTAssertFalse(record.discoveryBudgetReached)
    }

    private func makeBudgetedRecord(deadline: ContinuousClock.Instant) -> ContextBuilderRunRecord {
        let tabID = UUID()
        let session = ContextBuilderAgentViewModel.TabSession(tabID: tabID)
        return ContextBuilderRunRecord(
            runID: UUID(), tabID: tabID, session: session,
            ownership: session.beginRunAttempt(source: "discovery-budget"),
            origin: .mcp(controlToken: UUID()), agentKind: .claudeCode,
            modelRaw: AgentModel.defaultModel.rawValue, discoveryDeadline: deadline
        )
    }

    func testAntigravityDispatchTreatsMixedCaseDefaultAsAnUnpinnedModel() {
        let tabID = UUID()
        let session = ContextBuilderAgentViewModel.TabSession(tabID: tabID)
        let ownership = session.beginRunAttempt(source: "dispatch-model-contract")
        let runtimeDefault = makeRecord(
            tabID: tabID, session: session, ownership: ownership,
            agent: .antigravity, modelRaw: " DeFaUlT "
        )
        let explicitModel = makeRecord(
            tabID: tabID, session: session, ownership: ownership,
            agent: .antigravity, modelRaw: "Gemini-Test-Model"
        )

        XCTAssertNil(runtimeDefault.providerModelOverride)
        XCTAssertEqual(explicitModel.providerModelOverride, "Gemini-Test-Model")
    }

    private func makeRecord(
        tabID: UUID,
        session: ContextBuilderAgentViewModel.TabSession,
        ownership: AgentRunOwnership,
        agent: AgentProviderKind = .claudeCode,
        modelRaw: String = AgentModel.defaultModel.rawValue
    ) -> ContextBuilderRunRecord {
        ContextBuilderRunRecord(
            runID: UUID(),
            tabID: tabID,
            session: session,
            ownership: ownership,
            origin: .ui,
            agentKind: agent,
            modelRaw: modelRaw
        )
    }
}
