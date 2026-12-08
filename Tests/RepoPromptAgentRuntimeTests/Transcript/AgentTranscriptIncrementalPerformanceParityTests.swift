import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import XCTest

final class AgentTranscriptIncrementalPerformanceParityTests: XCTestCase {
    private func makeMultiTurnItems(turnCount: Int, longConclusions: Bool = false) -> [AgentChatItem] {
        var items: [AgentChatItem] = []
        var seq = 0
        for turn in 0 ..< turnCount {
            items.append(AgentChatItem.user("Prompt \(turn)", sequenceIndex: seq))
            seq += 1
            let invocationID = UUID()
            items.append(AgentChatItem.toolCall(
                name: "read_file",
                invocationID: invocationID,
                argsJSON: #"{"path":"Sources/File\#(turn).swift"}"#,
                sequenceIndex: seq
            ))
            seq += 1
            items.append(AgentChatItem.toolResult(
                name: "read_file",
                invocationID: invocationID,
                argsJSON: #"{"path":"Sources/File\#(turn).swift"}"#,
                resultJSON: #"{"content":"let x = \#(turn)","total_lines":1,"first_line":1,"last_line":1,"display_path":"Sources/File\#(turn).swift"}"#,
                isError: false,
                sequenceIndex: seq
            ))
            seq += 1
            let conclusionText = longConclusions
                ? "   \n" + String(repeating: "turn\(turn)-payload ", count: 40) + "\n   "
                : "Completed turn \(turn)."
            items.append(AgentChatItem.assistant(conclusionText, sequenceIndex: seq))
            seq += 1
        }
        return items
    }

    func testBuildUpdatingFinalFullTurnMatchesFullBuildAcrossStreamingUpdates() throws {
        var items = makeMultiTurnItems(turnCount: 60)
        let streamingUserSeq = items.count
        items.append(AgentChatItem.user("Stream prompt", sequenceIndex: streamingUserSeq))
        var streamingAssistant = AgentChatItem.assistant("initial ", sequenceIndex: streamingUserSeq + 1)
        streamingAssistant.isStreaming = true
        items.append(streamingAssistant)

        var previousTranscript = AgentTranscriptIO.importLegacyItems(items, terminalState: .running)
        let initialBuild = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: previousTranscript,
            protection: .none,
            turnCaches: [:],
            excludingQuiet: true,
            replyPresentation: true
        )
        var previousBase = initialBuild.projection
        var previousWorking = AgentTranscriptProjectionBuilder.workingProjection(from: previousBase)
        var previousCaches = initialBuild.updatedTurnCaches
        var previousAnalytics = AgentTranscriptAnalyticsBuilder.build(from: previousTranscript, selectedAgent: .claudeCode)

        for step in 1 ... 5 {
            var updatedTranscript = previousTranscript
            let lastTurnIdx = updatedTranscript.turns.count - 1
            let lastSpanIdx = updatedTranscript.turns[lastTurnIdx].responseSpans.count - 1
            let lastActIdx = updatedTranscript.turns[lastTurnIdx].responseSpans[lastSpanIdx].activities.count - 1
            updatedTranscript.turns[lastTurnIdx].responseSpans[lastSpanIdx].activities[lastActIdx].text += "chunk-\(step)-payload "

            let fast = try XCTUnwrap(
                AgentTranscriptProjectionBuilder.buildUpdatingFinalFullTurn(
                    from: updatedTranscript,
                    previousTranscript: previousTranscript,
                    previousBaseProjection: previousBase,
                    previousWorkingProjection: previousWorking,
                    previousProtection: .none,
                    protection: .none,
                    turnCaches: previousCaches,
                    excludingQuiet: true,
                    replyPresentation: true
                ),
                "Expected buildUpdatingFinalFullTurn to succeed on streaming delta step \(step)"
            )
            let full = AgentTranscriptProjectionBuilder.buildWithCaches(
                from: updatedTranscript,
                protection: .none,
                turnCaches: previousCaches,
                excludingQuiet: true,
                replyPresentation: true
            )
            let fullWorking = AgentTranscriptProjectionBuilder.workingProjection(from: full.projection)

            XCTAssertEqual(fast.baseProjection, full.projection)
            XCTAssertEqual(fast.workingProjection, fullWorking)

            let fastAnalytics = try XCTUnwrap(
                AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
                    from: updatedTranscript,
                    previousTranscript: previousTranscript,
                    previousSnapshot: previousAnalytics,
                    selectedAgent: .claudeCode
                )
            )
            let fullAnalytics = AgentTranscriptAnalyticsBuilder.build(from: updatedTranscript, selectedAgent: .claudeCode)
            XCTAssertEqual(fastAnalytics, fullAnalytics)

            previousTranscript = updatedTranscript
            previousBase = fast.baseProjection
            previousWorking = fast.workingProjection
            previousCaches = fast.updatedTurnCaches
            previousAnalytics = fastAnalytics
        }
    }

    func testLinearCompactionAndConclusionTruncationPreserveExpectedTiersAndText() {
        let items = makeMultiTurnItems(turnCount: 150, longConclusions: true)
        let imported = AgentTranscriptIO.importLegacyItems(items, terminalState: .completed)
        let compacted = AgentTranscriptCompactor.compact(imported)

        XCTAssertEqual(compacted.turns.count, 150)
        let archivedCount = compacted.turns.count(where: { $0.retentionTier == .archived })
        let fullCount = compacted.turns.count(where: { $0.retentionTier == .full })
        XCTAssertGreaterThan(archivedCount, 100)
        XCTAssertGreaterThanOrEqual(fullCount, 1)

        let projection = AgentTranscriptProjectionBuilder.build(from: compacted)
        XCTAssertLessThanOrEqual(projection.workingUnitCount, AgentTranscriptCompactor.softMaxWorkingUnitCount)

        if let archivedSummary = compacted.turns.first?.summary?.compactConclusionText {
            XCTAssertEqual(archivedSummary.count, 221)
            XCTAssertTrue(archivedSummary.hasPrefix("turn0-payload"))
            XCTAssertTrue(archivedSummary.hasSuffix("…"))
        } else {
            XCTFail("Expected compacted summary on first archived turn")
        }
    }

    @MainActor
    func testAppendAssistantTextFastPathMatchesMutateItemSemantics() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var assistant = AgentChatItem.assistant("Hello", sequenceIndex: 0)
        assistant.isStreaming = true
        session.appendItem(assistant)
        session.isDirty = false
        let revisionBefore = session.sourceItemsRevision

        XCTAssertFalse(session.appendAssistantText("", at: 0))
        XCTAssertEqual(session.sourceItemsRevision, revisionBefore)

        XCTAssertTrue(session.appendAssistantText(", world!", at: 0))
        XCTAssertEqual(session.items[0].text, "Hello, world!")
        XCTAssertEqual(session.sourceItemsRevision, revisionBefore + 1)
        XCTAssertTrue(session.isDirty)

        session.mutateItem(at: 0) { $0.isStreaming = false }
        XCTAssertFalse(session.appendAssistantText(" ignored", at: 0))
        XCTAssertEqual(session.items[0].text, "Hello, world!")
    }
}
