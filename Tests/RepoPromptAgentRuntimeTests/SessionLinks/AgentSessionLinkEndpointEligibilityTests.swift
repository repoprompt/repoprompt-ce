import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionLinkEndpointEligibilityTests: XCTestCase {
    // MARK: - Eligibility classification

    private func input(
        hasDurableBinding: Bool = true,
        hasLoadedPersistedState: Bool = true,
        isChildSession: Bool = false,
        isMCPControlled: Bool = false,
        isMCPOriginated: Bool = false,
        bindingTransitionInProgress: Bool = false,
        isClosing: Bool = false
    ) -> AgentSessionLinkEndpointEligibility.Input {
        AgentSessionLinkEndpointEligibility.Input(
            hasDurableBinding: hasDurableBinding,
            hasLoadedPersistedState: hasLoadedPersistedState,
            isChildSession: isChildSession,
            isMCPControlled: isMCPControlled,
            isMCPOriginated: isMCPOriginated,
            bindingTransitionInProgress: bindingTransitionInProgress,
            isClosing: isClosing
        )
    }

    func testPermanentCapabilityLossDisqualifiesTheObserver() {
        let disqualifying: [(String, AgentSessionLinkEndpointEligibility.Input, Bool)] = [
            ("mcp controlled", input(isMCPControlled: true), true),
            ("mcp originated", input(isMCPOriginated: true), true),
            ("child session", input(isChildSession: true), true),
            ("closing", input(isClosing: true), true),
            ("role denied", input(), false)
        ]
        for (label, value, roleAllows) in disqualifying {
            XCTAssertEqual(
                AgentSessionLinkEndpointEligibility.observerOperationEligibility(
                    value,
                    roleAllowsOutboundMonitoring: roleAllows
                ),
                .disqualified,
                label
            )
        }
    }

    func testMomentaryStatesDenyWithoutDestroyingTheGrant() {
        // Revoking here would tear down a healthy link every time a thread reloads or rebinds.
        for (label, value) in [
            ("rebinding", input(bindingTransitionInProgress: true)),
            ("hydrating", input(hasLoadedPersistedState: false)),
            ("unbound", input(hasDurableBinding: false))
        ] {
            XCTAssertEqual(
                AgentSessionLinkEndpointEligibility.observerOperationEligibility(
                    value,
                    roleAllowsOutboundMonitoring: true
                ),
                .transientlyUnavailable,
                label
            )
        }
    }

    func testFullyEligibleObserverProceeds() {
        XCTAssertEqual(
            AgentSessionLinkEndpointEligibility.observerOperationEligibility(
                input(),
                roleAllowsOutboundMonitoring: true
            ),
            .eligible
        )
    }

    func testDisqualifiedObserverIsAlsoBlockedFromAddingNewLinks() {
        // The Add gate and the operation-time gate must not disagree about the same session.
        XCTAssertEqual(
            AgentSessionLinkEndpointEligibility.addDisabledReason(
                input(isMCPControlled: true),
                roleAllowsOutboundMonitoring: true
            ),
            AgentSessionLinkEndpointEligibility.roleDeniedReason
        )
    }
}
