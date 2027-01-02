import Foundation
@testable import RepoPromptAgentRuntime
import XCTest

final class AgentTranscriptSummaryDisplaySanitizationTests: XCTestCase {
    func testColdCompactSpanCleansCachedTextWithoutRewritingStoredHistory() throws {
        let display = AgentTranscriptCollapsedSummaryDisplay(
            title: "Explored\0 codebase", count: 2, detailText: "Reading\0 files",
            narrationText: " \0\n", toolGroupText: "Read\0 File", status: .failure
        )
        let stored = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: 2, hiddenAssistantCount: 1, hiddenProgressCount: 0, hiddenNoteCount: 0,
            toolSummary: .init(
                toolCount: 2, toolNames: ["read_file"], toolNameCounts: ["read_file": 2],
                toolGroups: [.init(icon: "doc", label: "Re\0ad")], keyPaths: ["Sources"],
                containsRunningWork: false, containsFailure: true, containsWarning: false,
                shortNarration: "Reading\0 files", collapsedDisplay: display
            ),
            collapsedDisplay: display
        )
        var transcript = AgentTranscriptIO.buildTranscript(
            from: [.user("Read", sequenceIndex: 0), .assistant("Done", sequenceIndex: 1)],
            terminalState: .completed, compact: false
        )
        transcript.turns[0].retentionTier = .summary
        transcript.turns[0].responseSpans[0].activities = []
        transcript.turns[0].responseSpans[0].collapsedSummary = stored
        let decoded = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(transcript))
        XCTAssertEqual(decoded.turns[0].responseSpans[0].collapsedSummary, stored)

        let projection = AgentTranscriptProjectionBuilder.buildWithCaches(from: decoded, turnCaches: [:], replyPresentation: true).projection
        let history = try XCTUnwrap(projection.workingBlocks.compactMap(\.groupedHistory).first)
        let tools = try XCTUnwrap(history.summary.toolSummary)
        let presented = try XCTUnwrap(history.summary.collapsedDisplay)
        XCTAssertEqual(history.summary.hiddenToolCardCount, 2)
        XCTAssertEqual(tools.keyPaths, ["Sources"])
        XCTAssertEqual(tools.toolNameCounts, ["read_file": 2])
        XCTAssertEqual(tools.shortNarration, "Reading files")
        XCTAssertEqual(tools.toolGroups.map(\.label), ["Read"])
        XCTAssertEqual(tools.collapsedDisplay, presented)
        XCTAssertEqual(presented.title, "Explored codebase")
        XCTAssertEqual(presented.detailText, "Reading files")
        XCTAssertNil(presented.narrationText, "An empty narration must not hide the detail fallback")
        XCTAssertEqual(presented.toolGroupText, "Read File")
        XCTAssertEqual(presented.count, 2)
        XCTAssertEqual(presented.status, .failure)
    }

    func testFrozenNarrationWithoutDisplayUsesCleanFallbackAndPreservesLongUnicode() {
        let narration = String(repeating: "日本語 👩🏽‍💻 ", count: 32)
        func summary(_ text: String) -> AgentTranscriptGroupedHistorySummary {
            .init(
                hiddenToolCardCount: 1, hiddenAssistantCount: 0, hiddenProgressCount: 0, hiddenNoteCount: 0,
                toolSummary: .init(
                    toolCount: 1, toolNames: ["Bash"], keyPaths: [], containsRunningWork: false,
                    containsFailure: false, containsWarning: false, shortNarration: text
                )
            )
        }
        let clean = summary(narration)
        XCTAssertEqual(AgentTranscriptSummaryTextFormatter.sanitizedFrozenSummary(clean), clean)
        XCTAssertEqual(AgentTranscriptSummaryTextFormatter.sanitizedFrozenSummary(summary("\0" + narration)), clean)
        XCTAssertNil(AgentTranscriptSummaryTextFormatter.sanitizedFrozenSummary(summary("\0")).toolSummary?.shortNarration)
    }
}
