import Foundation
@testable import RepoPromptAgentRuntime
import XCTest

final class AgentTranscriptSummaryDisplaySanitizationTests: XCTestCase {
    func testDecodingPersistedClusterSummaryStripsNullBytesFromNarration() throws {
        let json = """
        {
          "toolCount": 1,
          "toolNames": ["read_file"],
          "toolNameCounts": {"read_file": 1},
          "toolGroups": [],
          "keyPaths": [],
          "containsRunningWork": false,
          "containsFailure": false,
          "containsWarning": false,
          "shortNarration": "Reading\\u0000 files",
          "collapsedDisplay": {
            "title": "Explored\\u0000 codebase",
            "count": 1,
            "detailText": "Reading\\u0000 files",
            "narrationText": "Reading\\u0000 files",
            "toolGroupText": "Read\\u0000 File",
            "status": "neutral"
          }
        }
        """

        let summary = try JSONDecoder().decode(AgentTranscriptClusterSummary.self, from: Data(json.utf8))

        XCTAssertEqual(summary.shortNarration, "Reading files")
        let display = try XCTUnwrap(summary.collapsedDisplay)
        XCTAssertEqual(display.title, "Explored codebase")
        XCTAssertEqual(display.detailText, "Reading files")
        XCTAssertEqual(display.narrationText, "Reading files")
        XCTAssertEqual(display.toolGroupText, "Read File")
        XCTAssertEqual(display.count, 1)
        XCTAssertEqual(display.status, .neutral)
    }

    func testMemberwiseInitStripsNullBytesFromNarration() {
        let summary = AgentTranscriptClusterSummary(
            toolCount: 0,
            toolNames: [],
            keyPaths: [],
            containsRunningWork: false,
            containsFailure: false,
            containsWarning: false,
            shortNarration: "a\u{0}b"
        )

        XCTAssertEqual(summary.shortNarration, "ab")
    }

    func testEncodeDecodeRoundTripPreservesCleanSummary() throws {
        let original = AgentTranscriptClusterSummary(
            toolCount: 2,
            toolNames: ["read_file"],
            toolNameCounts: ["read_file": 2],
            keyPaths: ["Sources"],
            containsRunningWork: false,
            containsFailure: true,
            containsWarning: false,
            shortNarration: "Checking sources",
            collapsedDisplay: AgentTranscriptCollapsedSummaryDisplay(title: "Explored codebase", count: 2)
        )

        let decoded = try JSONDecoder().decode(
            AgentTranscriptClusterSummary.self,
            from: JSONEncoder().encode(original)
        )

        XCTAssertEqual(decoded, original)
    }
}
