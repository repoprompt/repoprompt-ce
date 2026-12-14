import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

final class AgentReadableActivityPresentationTests: XCTestCase {
    private func linkedMessages(terminal: Bool = false) -> [AgentChatItem] {
        let workspace = UUID()
        let links = [UUID(), UUID()].map { id in
            AgentSessionDeepLinkRoute(workspaceID: workspace, tabID: UUID(), sessionID: id).url
        }
        let body = "**Review both results**\n\n" + String(repeating: "Sample context. ", count: 24)
            + "\n\n[First](\(links[0])) and [Second](\(links[1]))\n\nEnd of message."
        var items: [AgentChatItem] = [.user("Compare", sequenceIndex: 0), .assistant("Initial response", sequenceIndex: 1)]
        func addTool(_ name: String) {
            let id = UUID()
            items.append(.toolCall(name: name, invocationID: id, argsJSON: "{}", sequenceIndex: items.count))
            items.append(.toolResult(name: name, invocationID: id, resultJSON: "{}", isError: false, sequenceIndex: items.count))
        }
        for name in ["read_file", "Edit", "Bash"] {
            for _ in 0 ..< 3 {
                addTool(name)
            }
        }
        if !terminal { items.append(.assistant(body, sequenceIndex: items.count)) }
        for _ in 0 ..< 8 {
            addTool("agent_session_link")
        }
        if terminal {
            items.append(.assistant(body, sequenceIndex: items.count))
        } else {
            addTool("self_noop")
        }
        return items
    }

    private func localProjection(_ transcript: AgentTranscript, cold: Bool) -> AgentTranscriptProjection {
        AgentSessionTranscriptBuilder.buildTranscriptPresentation(
            from: transcript, sourceItems: AgentTranscriptIO.workingSourceItems(from: transcript),
            selectedAgent: .codexExec, previousPerformanceSnapshot: .empty,
            isCompressedHistoryRevealed: true, isColdLoad: cold
        ).projection
    }

    private func assertLinkedRows(_ rows: [AgentChatItem], expected: [AgentChatItem], file: StaticString = #filePath, line: UInt = #line) throws {
        let messages = rows.filter { $0.kind == .assistant || $0.kind == .assistantInline }
        XCTAssertEqual(messages.map(\.id), expected.map(\.id), file: file, line: line)
        for source in expected {
            let row = try XCTUnwrap(messages.first { $0.id == source.id }, file: file, line: line)
            XCTAssertTrue(row.text.utf8.elementsEqual(source.text.utf8), "Markdown copy source changed", file: file, line: line)
        }
        let linked = try XCTUnwrap(messages.last, file: file, line: line)
        let parsed = try AttributedString(markdown: linked.text)
        let ids = parsed.runs.compactMap { run -> UUID? in
            guard let url = run.link, case let .route(.agentSession(route)) = AppDeepLinkRoute.parse(url: url) else { return nil }
            return route.sessionID
        }
        XCTAssertEqual(Set(ids).count, 2, file: file, line: line)
    }

    func testReadableActivityColdRetainsPublicMessageWithoutToolDetails() throws {
        let items = linkedMessages()
        let input = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed)
        let saved = AgentTranscriptPolicyPipeline.persistedTranscript(from: input).transcript
        let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(restored.turns.first?.retentionTier, .full)
        let expected = items.filter { $0.kind == .assistant }
        let warm = localProjection(restored, cold: false).workingBlocks
        let actionable = try XCTUnwrap(warm.first { $0.kind == .groupedHistory && !$0.rows.isEmpty })
        XCTAssertTrue(actionable.supportsActivityExpansion)
        XCTAssertEqual(actionable.defaultPresentation, .collapsed)
        XCTAssertFalse(actionable.showsInlineAssistantRows(locked: false))
        let expanded = warm.flatMap { block in
            block.groupedHistory?.sections.flatMap(\.childBlocks).flatMap(\.rows) ?? block.rows
        }
        try assertLinkedRows(expanded, expected: expected)
        let cold = localProjection(restored, cold: true).workingBlocks
        let degraded = try XCTUnwrap(cold.first { $0.id == actionable.id })
        XCTAssertFalse(degraded.supportsActivityExpansion)
        XCTAssertTrue(degraded.showsInlineAssistantRows(locked: false))
        XCTAssertEqual(degraded.primaryAnchor, actionable.primaryAnchor)
        let groups = cold.compactMap(\.groupedHistory)
        XCTAssertFalse(groups.isEmpty)
        XCTAssertTrue(groups.allSatisfy(\.sections.isEmpty))
        XCTAssertTrue(cold.filter { $0.kind == .groupedHistory }.flatMap(\.rows).allSatisfy { $0.kind == .assistant || $0.kind == .assistantInline })
        try assertLinkedRows(cold.flatMap(\.rows), expected: expected)
    }

    func testReadableActivityLiveLockedMessageNeedsNoDisclosure() throws {
        let items = linkedMessages()
        let input = AgentTranscriptIO.buildTranscript(from: items, terminalState: .running)
        let turn = try XCTUnwrap(input.turns.last)
        XCTAssertFalse(turn.isCompleted)
        let projection = localProjection(input, cold: false)
        let blocks = projection.workingBlocks
        XCTAssertTrue(blocks.contains { $0.turnID == turn.id && $0.kind == .groupedHistory })
        let group = try XCTUnwrap(blocks.first { $0.kind == .groupedHistory && !$0.rows.isEmpty })
        XCTAssertTrue(group.showsInlineAssistantRows(locked: true))
        XCTAssertFalse(group.showsInlineAssistantRows(locked: false))
        // The active latest turn's summary is locked; no section disclosure can be required.
        try assertLinkedRows(blocks.flatMap(\.rows), expected: items.filter { $0.kind == .assistant })
    }

    func testReadableActivityArchivedConclusionUsesRetainedBodyLocally() throws {
        let items = linkedMessages(terminal: true)
        let answer = try XCTUnwrap(items.last)
        var input = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed, compact: false)
        input.turns[0].retentionTier = .archived
        let saved = AgentTranscriptPolicyPipeline.persistedTranscript(from: input).transcript
        let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(restored.allActivities.first { $0.id == answer.id }?.text, answer.text)
        let historical = AgentTranscriptProjectionBuilder.build(from: restored)
        XCTAssertNotEqual(historical.archivedRows.first { $0.id == answer.id }?.text, answer.text)
        let local = localProjection(restored, cold: true)
        try assertLinkedRows(local.archivedBlocks.flatMap(\.rows), expected: [answer])
        XCTAssertEqual(AgentTranscriptProjectionBuilder.build(from: restored), historical)
    }

    func testReadableActivityColdExcludesCertifiedQuietAndPrivateFields() {
        let request = AgentChatItem.user("Compare", sequenceIndex: 0)
        let answer = AgentChatItem.assistant("Public body", sequenceIndex: 1)
        let wake = UUID()
        var quiet = AgentChatItem.assistant("Private wake", sequenceIndex: 3)
        quiet.quietCheckInWakeID = wake
        var noop = AgentChatItem.toolCall(name: "self_noop", invocationID: UUID(), argsJSON: "{}", sequenceIndex: 4)
        noop.quietCheckInWakeID = wake
        let baseline = AgentTranscriptQuietLocalTurn(summary: nil, conclusionActivityID: nil, completedAt: request.timestamp)
        var source = AgentTranscriptIO.buildTranscript(
            from: [request, answer, .thinking("Private thought", sequenceIndex: 2), quiet, noop],
            terminalState: .completed, compact: false, quietLocalBaselines: [request.id: baseline]
        )
        source.turns[0].responseSpans[0].activities[0].reasoning = "Private reasoning"
        source.turns[0].responseSpans[0].activities[0].attachments = [.init(source: .url("https://example.invalid/private"))]
        let blocks = localProjection(source, cold: true).workingBlocks
        XCTAssertTrue(Set(blocks.flatMap(\.activityIDs)).isDisjoint(with: [quiet.id, noop.id]))
        let rows = blocks.flatMap(\.rows).filter { $0.kind == .assistant || $0.kind == .assistantInline }
        XCTAssertEqual(rows.map(\.text), [answer.text])
    }

    func testReadableActivityLegacyPreviewHasNoInventedReply() throws {
        var input = AgentTranscriptIO.buildTranscript(from: linkedMessages(), terminalState: .completed, compact: false)
        input.turns[0].retentionTier = .summary
        input.turns[0].responseSpans[0].activities = []
        input.turns[0].responseSpans[0].collapsedSummary = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: 17, hiddenAssistantCount: 3, hiddenProgressCount: 0, hiddenNoteCount: 0,
            toolSummary: .init(
                toolCount: 17,
                toolNames: ["Bash"],
                keyPaths: [],
                containsRunningWork: false,
                containsFailure: false,
                containsWarning: true,
                shortNarration: "**Review both results**…"
            )
        )
        let decoded = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(input))
        let blocks = localProjection(decoded, cold: true).workingBlocks
        let history = try XCTUnwrap(blocks.compactMap(\.groupedHistory).first)
        XCTAssertEqual(history.summary.hiddenToolCardCount, 17)
        XCTAssertEqual(history.summary.toolSummary?.shortNarration, "**Review both results**…")
        XCTAssertTrue(history.sections.isEmpty)
        XCTAssertFalse(blocks.contains { $0.supportsActivityExpansion || $0.showsInlineAssistantRows(locked: false) })
        XCTAssertFalse(blocks.contains { $0.kind == .conclusion || $0.kind == .standaloneAssistant })
    }

    func testReadableActivityLocalFallbackUsesOnlyPublicFields() throws {
        let items = linkedMessages()
        let linked = try XCTUnwrap(items.last { $0.kind == .assistant })
        var input = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed)
        let index = try XCTUnwrap(input.turns[0].responseSpans[0].activities.firstIndex { $0.id == linked.id })
        input.turns[0].responseSpans[0].activities[index].reasoning = "private"
        input.turns[0].responseSpans[0].activities[index].attachments = [.init(source: .url("https://example.invalid/private"))]
        let compacted = AgentTranscriptCompactor.compact(input)
        let historical = AgentTranscriptProjectionBuilder.build(from: compacted)
        XCTAssertTrue(historical.workingBlocks.filter { $0.kind == .groupedHistory }.allSatisfy(\.rows.isEmpty))
        let local = localProjection(compacted, cold: true)
        let fallback = local.workingBlocks.filter { $0.showsInlineAssistantRows(locked: false) }.flatMap(\.rows)
        XCTAssertEqual(fallback.map(\.id), [linked.id])
        let row = try XCTUnwrap(fallback.first)
        XCTAssertEqual(row.text, linked.text)
        XCTAssertNil(row.reasoning)
        XCTAssertTrue(row.attachments.isEmpty)
        XCTAssertNil(row.toolResultJSON)
        XCTAssertFalse(local.workingRows.contains { $0.id == linked.id })
    }

    func testReadableActivityLargeHistoryPreservesProjectionBudgetAndReuse() {
        var items: [AgentChatItem] = []
        for _ in 0 ..< 50 {
            for var item in linkedMessages() {
                item.sequenceIndex = items.count
                items.append(item)
            }
        }
        let input = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed, compact: false)
        let baseline = AgentTranscriptProjectionBuilder.buildWithCaches(from: input, turnCaches: [:], replyPresentation: true).projection
        let first = AgentTranscriptProjectionBuilder.buildWithCaches(from: input, turnCaches: [:], excludingQuiet: true, replyPresentation: true)
        XCTAssertEqual(first.projection.workingUnitCount, baseline.workingUnitCount)
        XCTAssertEqual(first.projection.workingBlocks.map(\.id), baseline.workingBlocks.map(\.id))
        XCTAssertEqual(first.projection.workingRows.map(\.id), baseline.workingRows.map(\.id))
        XCTAssertEqual(first.projection.anchorBlockIndex, baseline.anchorBlockIndex)
        let messages = first.projection.workingBlocks.flatMap(\.rows).filter { $0.kind == .assistant }
        XCTAssertEqual(messages.map(\.id), items.filter { $0.kind == .assistant }.map(\.id))
        var classified: [UUID] = []
        let warm = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: input, turnCaches: first.updatedTurnCaches, excludingQuiet: true, replyPresentation: true,
            onReplyClassification: { classified.append($0) }
        )
        XCTAssertTrue(classified.isEmpty)
        XCTAssertEqual(first.projection, warm.projection)
    }
}
