#if DEBUG
    import Foundation
    @testable import RepoPromptAgentRuntime
    import RepoPromptDomainRuntime
    import XCTest

    final class AgentTranscriptSpanAssemblyParityTests: XCTestCase {
        private struct Case {
            let name: String
            let items: [AgentChatItem]
            let terminal: AgentSessionRunState
        }

        private func id(_ value: Int) -> UUID {
            UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", value))!
        }

        private func row(_ index: Int, kind: AgentChatItemKind, text: String = "", name: String? = nil, call: Int? = nil, args: String? = nil, result: String? = nil, error: Bool? = nil) -> AgentChatItem {
            AgentChatItem(
                id: id(1000 + index), timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                kind: kind, text: text, toolName: name, toolInvocationID: call.map { id(2000 + $0) },
                toolArgsJSON: args, toolResultJSON: result, toolIsError: error, sequenceIndex: index
            )
        }

        private func cases() -> [Case] {
            var tools = [row(0, kind: .user, text: "Inspect the fixture")]
            // Leave a full cycle of tool kinds in grouped history before the detailed tail.
            let toolCount = AgentTranscriptProjectionBuilder.globalDetailedToolTailLimit + 4
            for call in 0 ..< toolCount {
                let name = ["read_file", "file_search", "apply_edits", "bash"][call % 4]
                // Unnamed calls exercise the legacy tool-name correlation stack.
                let invocation = call < 2 ? nil : call
                tools.append(row(tools.count, kind: .toolCall, name: name, call: invocation, args: "{\"path\":\"File\(call).swift\"}"))
                tools.append(row(
                    tools.count,
                    kind: .toolResult,
                    name: name,
                    call: invocation,
                    result: name == "bash" ? "{\"stdout\":\"fixture\",\"exitCode\":0}" : "{\"path\":\"File\(call).swift\",\"content\":\"fixture\"}",
                    error: call == 6
                ))
                tools.append(row(tools.count, kind: .assistant, text: "Checked file \(call)."))
            }
            var edited = tools
            edited[10].toolArgsJSON = "{\"path\":\"Changed.swift\"}"
            edited[11].toolResultJSON = "{\"path\":\"Changed.swift\",\"content\":\"revised\"}"
            edited[12].text = "Revised middle narration."
            var prelude = row(tools.count, kind: .assistant, text: "Orphan prelude")
            prelude.sequenceIndex = -1
            var multiple = [prelude]
            multiple.append(contentsOf: tools)
            multiple.append(row(multiple.count, kind: .user, text: "Next request"))
            multiple.append(row(multiple.count, kind: .thinking, text: "Working"))
            multiple.append(row(multiple.count, kind: .assistant, text: "Next answer"))
            return [
                Case(name: "empty", items: [], terminal: .running),
                Case(name: "request_only", items: [tools[0]], terminal: .completed),
                Case(name: "tools_running", items: tools, terminal: .running),
                Case(name: "mid_turn_edit", items: edited, terminal: .running),
                Case(name: "terminal_completed", items: edited, terminal: .completed),
                Case(name: "turn_boundaries", items: multiple, terminal: .completed)
            ]
        }

        private func imported(_ fixture: Case) -> AgentTranscript {
            AgentTranscriptIO.importLegacyItems(fixture.items, terminalState: fixture.terminal)
        }

        func testConsecutiveEmptyTurnsKeepActivitiesAndLifecyclesIsolated() throws {
            let groups = [
                [row(200, kind: .user, text: "user A"), row(201, kind: .assistant, text: "assistant A")],
                [row(202, kind: .user, text: "user B")],
                [row(203, kind: .user, text: "user C"), row(204, kind: .assistant, text: "assistant C")],
                [row(205, kind: .user, text: "user D")]
            ]
            for terminal in [AgentSessionRunState.running, .completed] {
                let transcript = AgentTranscriptIO.importLegacyItems(groups.flatMap(\.self), terminalState: terminal)
                // Independent imports cannot leak an activity buffer from one turn into another.
                let isolated = groups.enumerated().flatMap { index, items in
                    AgentTranscriptIO.importLegacyItems(items, terminalState: index == 3 ? terminal : nil).turns
                }
                XCTAssertEqual(transcript.turns, isolated)
                XCTAssertEqual(transcript.turns.count, 4)
                XCTAssertEqual(transcript.turns.map { $0.request?.id }, groups.map { $0[0].id })
                XCTAssertEqual(transcript.turns.map { $0.allActivities.map(\.id) }, [
                    [groups[0][1].id], [], [groups[2][1].id], []
                ])
                for (index, pair) in zip(groups, transcript.turns).enumerated() {
                    let (group, turn) = pair
                    XCTAssertEqual(turn.responseSpans.count, 1)
                    let span = try XCTUnwrap(turn.responseSpans.first)
                    let isCompleted = index < 3 || terminal == .completed
                    XCTAssertEqual(span.lifecycle, isCompleted ? .completed : .open)
                    let lastActivity = group.last(where: { $0.kind != .user })
                    XCTAssertEqual(span.activities.map(\.id), lastActivity.map { [$0.id] } ?? [])
                    XCTAssertEqual(span.lastActivityAt, lastActivity?.timestamp)
                    let completedAt = isCompleted ? (lastActivity?.timestamp ?? group[0].timestamp) : nil
                    XCTAssertEqual(span.completedAt, completedAt)
                    XCTAssertEqual(turn.completedAt, completedAt)
                    XCTAssertEqual(turn.terminalState, index == 3 ? terminal : nil)
                }
            }
        }

        func testIncrementalUpdatesKeepCompletedPrefixRevisionsAndCaches() throws {
            let fixture = try XCTUnwrap(cases().first { $0.name == "turn_boundaries" })
            let prior = AgentTranscriptIO.buildTranscript(from: fixture.items, terminalState: .running)
            let initial = AgentTranscriptProjectionBuilder.buildWithCaches(
                from: prior, turnCaches: [:], replyPresentation: true
            )
            var edited = fixture.items
            edited[edited.count - 1].text = "Updated final answer"
            let next = try XCTUnwrap(AgentTranscriptIO.incrementallyUpdatedTranscriptForFinalTurn(
                existingTranscript: prior, items: edited, earliestChangedIndex: edited.count - 1,
                terminalState: .running, nextSequenceIndex: edited.count
            ))
            XCTAssertEqual(Array(next.turns.dropLast()), Array(prior.turns.dropLast()))
            for (old, updated) in zip(prior.turns.dropLast(), next.turns.dropLast()) {
                XCTAssertEqual(old.responseSpans.map(\.activityRevision), updated.responseSpans.map(\.activityRevision))
            }
            var classified: [UUID] = []
            let warm = AgentTranscriptProjectionBuilder.buildWithCaches(
                from: next, turnCaches: initial.updatedTurnCaches, replyPresentation: true,
                onReplyClassification: { classified.append($0) }
            )
            let cold = AgentTranscriptProjectionBuilder.buildWithCaches(from: next, turnCaches: [:], replyPresentation: true)
            XCTAssertEqual(warm.projection, cold.projection)
            XCTAssertEqual(classified, try [XCTUnwrap(next.turns.last?.id)])
        }

        func testFreshImportsInvalidateRevisionCachesAndStableSnapshotsReuseThem() throws {
            let fixture = try XCTUnwrap(cases().first { $0.name == "terminal_completed" })
            var rebuilds: [UUID] = []
            let first = AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(
                in: imported(fixture), onSummaryRebuild: { rebuilds.append($0) }
            )
            let span = try XCTUnwrap(first.turns.first?.responseSpans.first)
            let cache = try XCTUnwrap(span.fullRenderGroupedHistoryCache)
            XCTAssertEqual(cache.detailedToolTailLimit, AgentTranscriptProjectionBuilder.globalDetailedToolTailLimit)
            XCTAssertEqual(rebuilds, [first.turns[0].id])
            rebuilds = []
            let stable = AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(
                in: first, reusablePrefixTurnCount: 1, onSummaryRebuild: { rebuilds.append($0) }
            )
            XCTAssertTrue(rebuilds.isEmpty)
            XCTAssertEqual(stable.turns[0].responseSpans[0].activityRevision, span.activityRevision)
            var fresh = imported(fixture)
            XCTAssertNotEqual(fresh.turns[0].responseSpans[0].activityRevision, span.activityRevision)
            // Equal durable content and digest, but a revision from another import is stale.
            fresh.turns[0].responseSpans[0].fullRenderGroupedHistoryCache = cache
            let refreshed = AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(
                in: fresh, reusablePrefixTurnCount: 1, onSummaryRebuild: { rebuilds.append($0) }
            )
            XCTAssertEqual(rebuilds, [first.turns[0].id])
            XCTAssertEqual(
                refreshed.turns[0].responseSpans[0].fullRenderGroupedHistoryCache?.activityRevision,
                fresh.turns[0].responseSpans[0].activityRevision
            )
            let prior = AgentTranscriptProjectionBuilder.buildWithCaches(from: first, turnCaches: [:], replyPresentation: true)
            for variant in cases().filter({ ["tools_running", "mid_turn_edit", "terminal_completed"].contains($0.name) }) {
                let next = imported(variant)
                var classified: [UUID] = []
                let warm = AgentTranscriptProjectionBuilder.buildWithCaches(
                    from: next, turnCaches: prior.updatedTurnCaches, replyPresentation: true,
                    onReplyClassification: { classified.append($0) }
                )
                let cold = AgentTranscriptProjectionBuilder.buildWithCaches(
                    from: next, turnCaches: [:], replyPresentation: true
                )
                XCTAssertEqual(warm.projection, cold.projection, variant.name)
                XCTAssertEqual(classified, [next.turns[0].id], variant.name)
                classified = []
                let reused = AgentTranscriptProjectionBuilder.buildWithCaches(
                    from: next, turnCaches: warm.updatedTurnCaches, replyPresentation: true,
                    onReplyClassification: { classified.append($0) }
                )
                XCTAssertEqual(reused.projection, cold.projection, variant.name)
                XCTAssertEqual(classified, next.turns[0].isCompleted ? [] : [next.turns[0].id], variant.name)
            }
        }
    }
#endif
