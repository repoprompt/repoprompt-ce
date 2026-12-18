import Foundation
import Observation
import os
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

    func testPendingCardsObserveFirstRequestAndDenial() {
        let coordinator = BatchConfirmationCoordinator()
        let tabID = UUID()
        let sessionID = UUID()
        let notifications = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            XCTAssertTrue(coordinator.pendingConfirmations(forTab: tabID, sessionID: sessionID).isEmpty)
        } onChange: {
            notifications.withLock { $0 += 1 }
        }

        let scope = DomainDelegationScopeRecord(
            grant: DomainDelegationScopeGrant(
                id: UUID(),
                granteeSessionID: sessionID,
                kind: .allSessions,
                capabilities: [.observe, .organize, .restructure],
                guardrails: DomainDelegationScopeGuardrails(),
                origin: .user,
                grantedAt: Date(timeIntervalSince1970: 1000)
            ),
            generation: 1,
            state: .active
        )
        let result = coordinator.request(
            scope: scope,
            operation: .monitorRetireLane,
            idempotencyKey: "obs-1",
            granteeTabID: tabID,
            reason: .destructive,
            items: [BatchConfirmationItem(sessionID: UUID(), title: "A", effect: "Retire")],
            argumentsDigest: "digest-obs"
        )
        guard case let .created(card) = result else {
            return XCTFail("Expected .created, got \(result)")
        }
        XCTAssertEqual(notifications.withLock { $0 }, 1)

        withObservationTracking {
            XCTAssertEqual(coordinator.pendingConfirmations(forTab: tabID, sessionID: sessionID).map(\.id), [card.id])
        } onChange: {
            notifications.withLock { $0 += 1 }
        }
        coordinator.deny(confirmationID: card.id, reason: "Declined")
        XCTAssertEqual(notifications.withLock { $0 }, 2)
        XCTAssertTrue(coordinator.pendingConfirmations(forTab: tabID, sessionID: sessionID).isEmpty)
    }
}
