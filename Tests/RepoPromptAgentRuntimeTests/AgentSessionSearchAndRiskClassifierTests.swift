import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionSearchAndRiskClassifierTests: XCTestCase {
    func testSearchQueryParsingHandlesQuotesPinnedAndGroupFacets() {
        let query = AgentSessionSearchQuery.parse(#"is:pinned group:"Core Runtime" "exact phrase" auth"#)
        XCTAssertTrue(query.requiresPinned)
        XCTAssertEqual(query.groupFacets, ["core runtime"])
        XCTAssertEqual(query.tokens, ["exact phrase", "auth"])
        XCTAssertEqual(query.normalizedTokens, ["exact phrase", "auth"])
        XCTAssertFalse(query.isEmpty)
        XCTAssertTrue(query.hasFacets)

        let unquotedGroup = AgentSessionSearchQuery.parse("group:Backend fix")
        XCTAssertFalse(unquotedGroup.requiresPinned)
        XCTAssertEqual(unquotedGroup.groupFacets, ["backend"])
        XCTAssertEqual(unquotedGroup.normalizedTokens, ["fix"])
    }

    func testSearchMatcherScoresTitlePrefixHigherThanSecondaryAndEnforcesFacets() throws {
        let titleHit = AgentSessionSearchFields(title: "Café Auth Flow", secondary: ["notes"])
            .withFacets(isPinned: true, group: "Core Runtime")
        let secondaryHit = AgentSessionSearchFields(title: "Billing", secondary: ["cafe auth flow"])
            .withFacets(isPinned: true, group: "Core Runtime")
        let unpinned = AgentSessionSearchFields(title: "Café Auth Flow")
            .withFacets(isPinned: false, group: "Core Runtime")

        let query = AgentSessionSearchQuery.parse(#"is:pinned group:"Core Runtime" cafe auth"#)
        let titleScore = try XCTUnwrap(AgentSessionSearchMatcher.score(query: query, fields: titleHit))
        let secondaryScore = try XCTUnwrap(AgentSessionSearchMatcher.score(query: query, fields: secondaryHit))
        XCTAssertGreaterThan(titleScore, secondaryScore)
        let otherGroup = titleHit.withFacets(isPinned: true, group: "Other")
        XCTAssertNil(AgentSessionSearchMatcher.score(query: query, fields: otherGroup))
        XCTAssertNil(AgentSessionSearchMatcher.score(query: query, fields: unpinned))
        XCTAssertEqual(AgentSessionRunState.waitingForApproval.searchLabel, "Approval")
    }

    func testCommandRiskClassifierAndVerbatimDisplayChecks() {
        XCTAssertFalse(AgentNotificationCommandRiskClassifier.isHighRisk("swift test --filter Foo"))
        XCTAssertFalse(AgentNotificationCommandRiskClassifier.isHighRisk("git status"))
        XCTAssertTrue(AgentNotificationCommandRiskClassifier.isHighRisk("git status && rm -rf /tmp/x"))
        XCTAssertTrue(AgentNotificationCommandRiskClassifier.isHighRisk("git push origin main --force"))
        XCTAssertTrue(AgentNotificationCommandRiskClassifier.isHighRisk("sudo launchctl kickstart system/foo"))

        XCTAssertTrue(AgentNotificationCommandRiskClassifier.isDisplayableVerbatim("swift test", maximumLength: 40))
        XCTAssertFalse(AgentNotificationCommandRiskClassifier.isDisplayableVerbatim("  padded  ", maximumLength: 40))
        XCTAssertFalse(AgentNotificationCommandRiskClassifier.isDisplayableVerbatim("line1\nline2", maximumLength: 40))
        XCTAssertFalse(AgentNotificationCommandRiskClassifier.isDisplayableVerbatim("12345", maximumLength: 4))
    }
}
