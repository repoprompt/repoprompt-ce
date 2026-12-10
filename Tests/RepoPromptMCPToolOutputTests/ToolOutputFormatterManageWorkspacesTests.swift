import MCP
import RepoPromptMCPToolOutput
import XCTest

final class ToolOutputFormatterManageWorkspacesTests: XCTestCase {
    func testOpenInNewWindowSwitchUsesNeutralWindowWording() {
        let content = ToolOutputFormatter.formatManageWorkspaces(
            args: [
                "action": .string("switch"),
                "workspace": .string("Example Workspace"),
                "open_in_new_window": .bool(true)
            ],
            value: .object([
                "action": .string("switch"),
                "status": .string("ok"),
                "window_id": .int(7)
            ])
        )
        guard content.count == 1, case let .text(text, _, _) = content[0] else {
            return XCTFail("Expected single text content item, got: \(content)")
        }

        XCTAssertTrue(text.contains("## Workspace Opened ✅"), text)
        XCTAssertTrue(text.contains("- **Workspace**: Example Workspace"), text)
        XCTAssertTrue(text.contains("- **Window ID**: `7`"), text)
        XCTAssertTrue(text.contains("Your connection has been automatically bound to this window (ID: 7)."), text)
        XCTAssertFalse(text.contains("Opened in New Window"), text)
        XCTAssertFalse(text.contains("New Window ID"), text)
        XCTAssertFalse(text.contains("bound to the new window"), text)
    }
}
