import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class BatchConfirmationCoordinatorTests: XCTestCase {
    func testRequestApproveApplyAndConsumeLifecycle() throws {
        let coordinator = BatchConfirmationCoordinator()
        let granteeID = UUID()
        let targetA = UUID()
        let targetB = UUID()
        let scope = DomainDelegationScopeRecord(
            grant: DomainDelegationScopeGrant(
                id: UUID(),
                granteeSessionID: granteeID,
                kind: .allSessions,
                capabilities: [.observe, .organize, .restructure],
                guardrails: DomainDelegationScopeGuardrails(),
                origin: .user,
                grantedAt: Date(timeIntervalSince1970: 1000)
            ),
            generation: 1,
            state: .active
        )
        let items = [
            BatchConfirmationItem(sessionID: targetA, title: "A", effect: "Retire"),
            BatchConfirmationItem(sessionID: targetB, title: "B", effect: "Retire")
        ]
        let first = coordinator.request(
            scope: scope,
            operation: .monitorRetireLane,
            idempotencyKey: "k1",
            granteeTabID: nil,
            reason: .destructive,
            items: items,
            argumentsDigest: "digest-1"
        )
        guard case let .created(card) = first else {
            return XCTFail("Expected .created, got \(first)")
        }
        // Identical retry reuses the existing card
        XCTAssertEqual(
            coordinator.request(
                scope: scope,
                operation: .monitorRetireLane,
                idempotencyKey: "k1",
                granteeTabID: nil,
                reason: .destructive,
                items: items,
                argumentsDigest: "digest-1"
            ),
            .existing(card)
        )
        // Changed arguments under same key conflict
        XCTAssertEqual(
            coordinator.request(
                scope: scope,
                operation: .monitorRetireLane,
                idempotencyKey: "k1",
                granteeTabID: nil,
                reason: .destructive,
                items: items,
                argumentsDigest: "digest-2"
            ),
            .idempotencyConflict
        )

        coordinator.setItem(targetB, ticked: false, confirmationID: card.id)
        let approved = try XCTUnwrap(coordinator.approve(confirmationID: card.id))
        XCTAssertEqual(approved.approvedSessionIDs, [targetA])

        XCTAssertTrue(coordinator.beginApplying(confirmationID: card.id))
        XCTAssertFalse(coordinator.beginApplying(confirmationID: card.id))
        coordinator.finishApplying(confirmationID: card.id, succeeded: true)
        XCTAssertEqual(coordinator.confirmations[card.id]?.state, .consumed)
    }
}
