import RepoPromptDomainRuntime
import XCTest

final class AgentSessionNameTests: XCTestCase {
    func testValidatedNameCollapsesWhitespaceAndFallsBack() {
        XCTAssertEqual(AgentSessionName.validated("  Fix\t\nbug   now "), "Fix bug now")
        XCTAssertEqual(AgentSessionName.validated("   \n\t "), "Agent Session")
    }
}
