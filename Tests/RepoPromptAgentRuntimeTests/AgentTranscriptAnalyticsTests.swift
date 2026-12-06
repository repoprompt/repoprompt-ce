@testable import RepoPromptAgentRuntime
import XCTest

final class AgentTranscriptAnalyticsTests: XCTestCase {
    func testReadFileResultUsesWireDisplayPath() {
        let result = """
        {
          "structuredContent": {
            "content": "let value = 1",
            "total_lines": 1,
            "first_line": 1,
            "last_line": 1,
            "display_path": "Sources/Example.swift"
          }
        }
        """

        XCTAssertEqual(observedReadFiles(for: result), ["Sources/Example.swift"])
    }

    func testReadFileResultFallsBackWhenNestedContentIsNotAReadFileReply() {
        let result = """
        {
          "structuredContent": { "display_path": "NotAReadFileReply.swift" },
          "content": "let value = 1",
          "total_lines": 1,
          "first_line": 1,
          "last_line": 1,
          "display_path": "Sources/Example.swift"
        }
        """

        XCTAssertEqual(observedReadFiles(for: result), ["Sources/Example.swift"])
    }

    private func observedReadFiles(for resultJSON: String) -> Set<String> {
        let item = AgentChatItem.toolResult(name: "read_file", resultJSON: resultJSON, isError: false)
        let transcript = AgentTranscriptIO.importLegacyItems([item])
        return AgentTranscriptAnalyticsBuilder.build(from: transcript, selectedAgent: nil).observedReadFiles
    }
}
