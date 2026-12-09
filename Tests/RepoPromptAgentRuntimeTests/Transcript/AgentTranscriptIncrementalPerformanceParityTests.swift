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

    func testCompactConclusionTrimsAtUnicodeScalarBoundaries() {
        for text in [" \u{0301}answer", "answer\u{0600} ", " \u{0301}" + String(repeating: "a", count: 221)] {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = trimmed.count > 220
                ? String(trimmed.prefix(220)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
                : trimmed
            XCTAssertEqual(AgentTranscriptIO.compactConclusionText(from: text), expected)
        }
    }

    func testCompactionClearsStaleFrontierForSingleFullTurn() throws {
        var transcript = AgentTranscriptIO.importLegacyItems(makeMultiTurnItems(turnCount: 1), terminalState: .completed)
        let onlyTurn = try XCTUnwrap(transcript.turns.first)
        XCTAssertEqual(onlyTurn.retentionTier, .full)
        transcript.compactionFrontier = .init(frozenPrefixTurnCount: 1, lastFrozenTurnID: onlyTurn.id)

        XCTAssertNil(AgentTranscriptCompactor.compact(transcript).compactionFrontier)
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

    func testFinalTurnFastProjectionKeepsInterleavedResponseRowsInSourceOrder() throws {
        let invocationID = UUID()
        let items = [
            AgentChatItem.user("Earlier request", sequenceIndex: 0),
            AgentChatItem.assistant("Earlier reply.", sequenceIndex: 1),
            AgentChatItem.user("Current request", sequenceIndex: 2),
            AgentChatItem.toolCall(name: "read_file", invocationID: invocationID, argsJSON: #"{"path":"File.swift"}"#, sequenceIndex: 3),
            AgentChatItem.system("Independent response span", sequenceIndex: 4),
            AgentChatItem.toolResult(
                name: "read_file", invocationID: invocationID, resultJSON: #"{"content":"result"}"#,
                isError: false, sequenceIndex: 5
            ),
            AgentChatItem.assistant("Current reply.", sequenceIndex: 6)
        ]
        var previousTranscript = AgentTranscriptIO.importLegacyItems(items, terminalState: .running)
        let finalIndex = try XCTUnwrap(previousTranscript.turns.indices.last)
        let finalActivities = previousTranscript.turns[finalIndex].allActivities
        let toolActivities = finalActivities.filter { $0.itemKind == .toolCall || $0.itemKind == .toolResult }
        let otherActivities = finalActivities.filter { $0.itemKind == .system || $0.itemKind == .assistant }
        let toolStart = try XCTUnwrap(toolActivities.first?.timestamp)
        let otherStart = try XCTUnwrap(otherActivities.first?.timestamp)
        let assistantIndex = try XCTUnwrap(otherActivities.firstIndex(where: { $0.itemKind == .assistant }))
        previousTranscript.turns[finalIndex].responseSpans = [
            AgentTranscriptProviderResponseSpan(startedAt: toolStart, activities: toolActivities),
            AgentTranscriptProviderResponseSpan(startedAt: otherStart, activities: otherActivities)
        ]
        let previousBase = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: previousTranscript, protection: .none, turnCaches: [:], excludingQuiet: true, replyPresentation: true
        ).projection
        let oldToolBlock = try XCTUnwrap(previousBase.workingBlocks.first(where: { $0.kind == .standaloneTool }))
        XCTAssertEqual(oldToolBlock.rows.map(\.sequenceIndex), [3, 5], "The tool block spans the cross-span row at sequence 4")

        var updatedTranscript = previousTranscript
        updatedTranscript.turns[finalIndex].responseSpans[1].activities[assistantIndex].text += " Updated."
        let fast = try XCTUnwrap(AgentTranscriptProjectionBuilder.buildUpdatingFinalFullTurn(
            from: updatedTranscript,
            previousTranscript: previousTranscript,
            previousBaseProjection: previousBase,
            previousWorkingProjection: AgentTranscriptProjectionBuilder.workingProjection(from: previousBase),
            previousProtection: .none,
            protection: .none,
            turnCaches: [:]
        ))
        let full = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: updatedTranscript, protection: .none, turnCaches: [:], excludingQuiet: true, replyPresentation: true
        ).projection
        XCTAssertEqual(full.workingRows.map(\.sequenceIndex), Array(0 ... 6))
        XCTAssertEqual(fast.baseProjection, full)
        XCTAssertEqual(fast.workingProjection, AgentTranscriptProjectionBuilder.workingProjection(from: full))
    }

    func testFinalTurnFastProjectionKeepsQuietAliasesInTheBaseIndex() throws {
        let items = [
            AgentChatItem.user("Earlier request", sequenceIndex: 0),
            AgentChatItem.assistant("Earlier reply", sequenceIndex: 1),
            AgentChatItem.user("Current request", sequenceIndex: 2),
            AgentChatItem.assistant("Visible reply", sequenceIndex: 3)
        ]
        var previous = AgentTranscriptIO.importLegacyItems(items, terminalState: .running)
        let finalIndex = try XCTUnwrap(previous.turns.indices.last)
        let spanIndex = try XCTUnwrap(previous.turns[finalIndex].responseSpans.indices.last)
        previous.turns[finalIndex].quietLocal = .init(completedAt: items[3].timestamp)
        let previousBase = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: previous, turnCaches: [:], excludingQuiet: true, replyPresentation: true
        ).projection

        var current = previous
        let quietRow = AgentChatItem.assistant("Certified background output", sequenceIndex: 4)
        var quietActivity = AgentTranscriptActivity(from: quietRow)
        quietActivity.quietCheckInWakeID = UUID()
        current.turns[finalIndex].responseSpans[spanIndex].activities.append(quietActivity)
        current.nextSequenceIndex = 5

        let fast = try XCTUnwrap(AgentTranscriptProjectionBuilder.buildUpdatingFinalFullTurn(
            from: current,
            previousTranscript: previous,
            previousBaseProjection: previousBase,
            previousWorkingProjection: AgentTranscriptProjectionBuilder.workingProjection(from: previousBase),
            previousProtection: .none,
            protection: .none,
            turnCaches: [:]
        ))
        let full = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: current, turnCaches: [:], excludingQuiet: true, replyPresentation: true
        ).projection
        XCTAssertTrue(full.archivedRows.isEmpty)
        XCTAssertNotNil(full.rowAnchorIndex[quietRow.id])
        XCTAssertFalse(full.workingRows.contains { $0.id == quietRow.id })
        let fullWorking = AgentTranscriptProjectionBuilder.workingProjection(from: full)
        XCTAssertNil(fullWorking.rowAnchorIndex[quietRow.id])
        XCTAssertEqual(fast.baseProjection, full)
        XCTAssertEqual(fast.workingProjection, fullWorking)
    }

    func testIncrementalAnalyticsPreservesCharacterRemaindersOnShortAppends() throws {
        let initialItems = [
            AgentChatItem.user("x", sequenceIndex: 0),
            AgentChatItem.assistant("oo", sequenceIndex: 1)
        ]
        var previousTranscript = AgentTranscriptIO.importLegacyItems(initialItems, terminalState: .running)
        var previousAnalytics = AgentTranscriptAnalyticsBuilder.build(from: previousTranscript, selectedAgent: .claudeCode)
        XCTAssertEqual(previousAnalytics.estimatedTranscriptTokens, 0)

        for delta in ["a", "b", "é", "語", "z", "\u{0301}", "\r", "\n"] {
            var updatedTranscript = previousTranscript
            updatedTranscript.turns[0].responseSpans[0].activities[0].text += delta
            let fullAnalytics = AgentTranscriptAnalyticsBuilder.build(from: updatedTranscript, selectedAgent: .claudeCode)
            let incrementalAnalytics = try XCTUnwrap(AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
                from: updatedTranscript,
                previousTranscript: previousTranscript,
                previousSnapshot: previousAnalytics,
                selectedAgent: .claudeCode
            ))
            XCTAssertEqual(incrementalAnalytics, fullAnalytics)
            let requestLength = initialItems[0].text.count
            let responseLength = updatedTranscript.turns[0].responseSpans[0].activities[0].text.count
            XCTAssertEqual(incrementalAnalytics.estimatedTranscriptTokens, (requestLength + responseLength) / 4)
            XCTAssertNil(AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
                from: updatedTranscript,
                previousTranscript: previousTranscript,
                previousSnapshot: AgentTranscriptAnalyticsSnapshot(selectedAgent: .claudeCode),
                selectedAgent: .claudeCode
            ), "A reset snapshot does not have an exact character count")
            previousTranscript = updatedTranscript
            previousAnalytics = incrementalAnalytics
        }
        XCTAssertEqual(previousAnalytics.estimatedTranscriptTokens, 2)
    }

    func testIncrementalAnalyticsCountsSameByteTextReplacement() throws {
        let tail = String(repeating: "z", count: 40)
        let initialItems = [
            AgentChatItem.user("x", sequenceIndex: 0),
            AgentChatItem.assistant("é" + tail, sequenceIndex: 1)
        ]
        let previousTranscript = AgentTranscriptIO.importLegacyItems(initialItems, terminalState: .running)
        let previousAnalytics = AgentTranscriptAnalyticsBuilder.build(from: previousTranscript, selectedAgent: .claudeCode)
        var updatedTranscript = previousTranscript
        updatedTranscript.turns[0].responseSpans[0].activities[0].text = "ab" + tail

        let incrementalAnalytics = try XCTUnwrap(AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
            from: updatedTranscript,
            previousTranscript: previousTranscript,
            previousSnapshot: previousAnalytics,
            selectedAgent: .claudeCode
        ))
        XCTAssertEqual(
            incrementalAnalytics,
            AgentTranscriptAnalyticsBuilder.build(from: updatedTranscript, selectedAgent: .claudeCode)
        )
    }

    func testLatestWorkspaceContextUsesTranscriptOrderAcrossSpans() {
        let start = Date(timeIntervalSince1970: 1000)

        func contextResult(sequenceIndex: Int, offset: TimeInterval) -> AgentTranscriptActivity {
            let id = UUID()
            return AgentTranscriptActivity(
                id: id,
                timestamp: start.addingTimeInterval(offset),
                sequenceIndex: sequenceIndex,
                role: .toolExecution,
                itemKind: .toolResult,
                text: "{}",
                toolExecution: AgentTranscriptToolExecution(
                    stableExecutionID: id.uuidString,
                    toolName: "workspace_context",
                    invocationID: id,
                    argsJSON: nil,
                    resultJSON: "{}",
                    toolIsError: false,
                    status: .success
                )
            )
        }

        let firstExactTie = contextResult(sequenceIndex: 2, offset: 2)
        let expected = contextResult(sequenceIndex: 2, offset: 2)
        let olderAtSameSequence = contextResult(sequenceIndex: 2, offset: 1)
        let olderSequence = contextResult(sequenceIndex: 1, offset: 3)
        let transcript = AgentTranscript(turns: [
            AgentTranscriptTurn(responseSpans: [
                AgentTranscriptProviderResponseSpan(startedAt: start, activities: [firstExactTie, expected]),
                AgentTranscriptProviderResponseSpan(startedAt: start, activities: [olderAtSameSequence, olderSequence])
            ], startedAt: start)
        ], nextSequenceIndex: 3)

        XCTAssertEqual(transcript.allActivities.last?.id, expected.id)
        XCTAssertEqual(
            AgentTranscriptAnalyticsBuilder.build(from: transcript, selectedAgent: .claudeCode).latestWorkspaceContextItem?.id,
            expected.id
        )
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
