import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionLinkBridgeTypesTests: XCTestCase {
    func testDurableIntentPolicyPreservesOnlyShutdownAndAppTermination() {
        XCTAssertEqual(AgentSessionLinkDurableIntentPolicy.policy(for: .runtimeShutdown), .preserveIntent)
        XCTAssertEqual(AgentSessionLinkDurableIntentPolicy.policy(for: .appTerminating), .preserveIntent)

        let removalReasons: [DomainAgentSessionLinkRevocationReason] = [
            .userRequested,
            .observerEndpointInvalidated,
            .targetEndpointInvalidated,
            .observerIdentityDrift,
            .observerNoLongerEligible,
            .targetIdentityDrift,
            .tabClosed,
            .windowClosed,
            .workspaceSwitched,
            .bindingChanged,
            .sessionDeleted,
            .activationSeedFailed
        ]
        for reason in removalReasons {
            XCTAssertEqual(
                AgentSessionLinkDurableIntentPolicy.policy(for: reason),
                .removeIntent,
                "Expected .removeIntent for \(reason)"
            )
        }
    }

    func testAuthorizationFailureMapsShutdownDistinctlyFromDenial() {
        XCTAssertEqual(AgentSessionLinkAuthorizationFailure(.runtimeShuttingDown), .shuttingDown)
        XCTAssertEqual(AgentSessionLinkAuthorizationFailure(.capabilityDenied), .denied)
        XCTAssertEqual(AgentSessionLinkAuthorizationFailure(.noActiveLink), .denied)
    }

    func testPassiveStatusInitFromDomainStatusMapsExhaustively() {
        XCTAssertEqual(AgentSessionLinkPassiveStatusNotices.Status(.idle), .idle)
        XCTAssertEqual(AgentSessionLinkPassiveStatusNotices.Status(.running), .running)
        XCTAssertEqual(AgentSessionLinkPassiveStatusNotices.Status(.awaitingUser), .waiting)
    }

    func testForkInheritanceSummaryEmptyAndSendRejectionRawValues() {
        XCTAssertEqual(AgentSessionLinkForkInheritanceSummary.empty.consideredCount, 0)
        XCTAssertEqual(AgentSessionLinkForkInheritanceSummary.empty.addedCount, 0)
        XCTAssertEqual(AgentSessionLinkForkInheritanceSummary.empty.alreadyLinkedCount, 0)
        XCTAssertEqual(AgentSessionLinkForkInheritanceSummary.empty.skippedCount, 0)

        XCTAssertEqual(AgentSessionLinkSendRejection.idempotencyConflict.rawValue, "idempotency_conflict")
        XCTAssertEqual(AgentSessionLinkSendRejection.sendAlreadyInProgress.rawValue, "send_already_in_progress")
        XCTAssertEqual(AgentSessionLinkSendRejection.deliveryLedgerFull.rawValue, "delivery_ledger_full")
        XCTAssertEqual(AgentSessionLinkSendRejection.deliveryLedgerExhausted.rawValue, "delivery_ledger_exhausted")
        XCTAssertEqual(AgentSessionLinkSendRejection.shuttingDown.rawValue, "shutting_down")
        XCTAssertEqual(AgentSessionLinkSendRejection.denied.rawValue, "denied")
    }

    func testModelReceiptAndAttentionDispositionEquality() {
        let receipt = AgentSessionLinkModelReceipt(
            modelID: "claude-opus",
            modelRaw: "opus",
            reasoningEffortRaw: "high",
            changed: true
        )
        XCTAssertEqual(AgentSessionLinkModelOutcome.accepted(receipt), .accepted(receipt))

        let candidate = AgentSessionLinkAttentionObserverCandidate(sessionID: UUID(), displayName: "Overseer")
        let disposition = AgentSessionLinkAttentionRequestDisposition.ambiguous(
            candidates: [candidate],
            omittedCandidateCount: 1
        )
        XCTAssertEqual(disposition, .ambiguous(candidates: [candidate], omittedCandidateCount: 1))
    }
}
