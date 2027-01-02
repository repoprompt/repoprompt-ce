import RepoPromptAgentRuntime
#if DEBUG
    import AppKit
    import Darwin
    import Foundation
    import MCP
    import RepoPromptDesignSystem
    import RepoPromptDomainRuntime
    import RepoPromptSecureStorage
    import RepoPromptSettingsCore
    import SwiftUI
    @_spi(TestSupport) @testable import RepoPromptApp
    import XCTest

    @MainActor
    final class AgentRetentionCompactionTests: XCTestCase {
        func testMixedActivitySummaryKeepsTheLastActualUserInteractionDate() throws {
            let start = Date(timeIntervalSince1970: 1000)
            let request = AgentChatItem(timestamp: start, kind: .user, text: "Request", sequenceIndex: 0)
            let answer = AgentChatItem(timestamp: start.addingTimeInterval(1), kind: .toolResult, text: "answer", toolName: "ask_user", toolResultJSON: #"{"response":"answer"}"#, sequenceIndex: 1)
            let otherResult = AgentChatItem(timestamp: start.addingTimeInterval(2), kind: .toolResult, text: "file", toolName: "read_file", toolResultJSON: #"{"response":"not a user answer"}"#, sequenceIndex: 2)
            let assistant = AgentChatItem(timestamp: start.addingTimeInterval(3), kind: .assistant, text: "Conclusion", sequenceIndex: 3)

            var transcript = AgentTranscriptIO.buildTranscript(from: [request, answer, otherResult, assistant], terminalState: .completed)
            transcript.turns[0].retentionTier = .condensed
            let retained = AgentTranscriptCompactor.compact(transcript)

            XCTAssertEqual(try XCTUnwrap(retained.turns.first?.summary).lastUserInteractionAt, answer.timestamp)
        }

        func testFullReconciliationPreservesPayloadsAndMeasuresRetentionScan() {
            // Keep the larger timing workloads opt-in without changing the correctness oracle.
            let resultCounts = ProcessInfo.processInfo.environment["RPCE_RUN_SCALE_TESTS"] == "1"
                ? [128, 1000, 4000, 16000]
                : [128]
            for resultCount in resultCounts {
                assertFullReconciliation(resultCount: resultCount, runState: .idle)
            }
        }

        func testActiveFullReconciliationPreservesPayloadsAndSynchronization() {
            assertFullReconciliation(resultCount: 128, runState: .running)
        }

        func testCompactionPrunesPayloadsAndRepairsDuplicateOwnershipWithoutChangingSurvivingRevisions() throws {
            for isActive in [false, true] {
                let session = AgentModeViewModel.TabSession(tabID: id(900_000))
                let sourceItems = fixture(resultCount: 3)
                session.setItemsSilently(sourceItems, reason: .persistedSessionHydration)
                session.runState = isActive ? .running : .idle
                session.appendItem(.user("Synthetic steering", sequenceIndex: session.nextSequenceIndex))
                let pendingInvocationID = id(600_000)
                session.appendItem(.toolCall(
                    name: "read_file", invocationID: pendingInvocationID,
                    argsJSON: #"{"path":"synthetic.swift"}"#, sequenceIndex: session.nextSequenceIndex
                ))
                let steeringItem = session.items[5]
                let pendingCall = session.items[6]
                let keptItem = try compacted(sourceItems[1])
                var duplicate = keptItem
                duplicate.sequenceIndex = 2
                duplicate.toolInvocationID = id(600_001)
                let retainedPayload = try XCTUnwrap(session.ephemeralToolResultPayloadByItemID[keptItem.id])
                let retainedRevision = try XCTUnwrap(session.ephemeralToolResultPayloadRevisionByItemID[keptItem.id])
                let sourceRevision = session.sourceItemsRevision
                let scannedBefore = session.test_fullRetentionPayloadMapScannedItemCount
                let refreshGeneration = session.derivedTranscriptRefreshGeneration
                let refreshTask = Task<Void, Never> {}
                session.derivedTranscriptRefreshTask = refreshTask
                session.pendingDerivedTranscriptRefreshReason = .liveMutation
                session.nextSequenceIndex = 100
                var sourceNotifications = 0
                session.onSourceItemsChanged = { _, _ in sourceNotifications += 1 }

                session.setItemsSilentlyForRetentionCompaction([
                    sourceItems[0], keptItem, keptItem, duplicate, steeringItem, pendingCall
                ])

                XCTAssertEqual(session.items.count, 5, "Exact duplicate must be dropped, distinct duplicate rekeyed")
                XCTAssertEqual(session.items[1], keptItem)
                let repairedDuplicate = session.items[2]
                XCTAssertNotEqual(repairedDuplicate.id, keptItem.id)
                XCTAssertEqual(repairedDuplicate, duplicate.replacingID(repairedDuplicate.id))
                XCTAssertEqual(session.liveItemIDs, Set(session.items.map(\.id)))
                XCTAssertEqual(session.liveItemIDs.count, session.items.count)
                XCTAssertEqual(session.ephemeralToolResultPayloadByItemID, [keptItem.id: retainedPayload])
                XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID, [keptItem.id: retainedRevision])
                XCTAssertNil(session.ephemeralToolResultPayloadByItemID[repairedDuplicate.id])
                XCTAssertEqual(session.sourceItemsRevision, sourceRevision + 1)
                XCTAssertEqual(session.nextSequenceIndex, 100, "Pruning must not rewind the sequence allocator")
                XCTAssertEqual(session.test_fullRetentionPayloadMapScannedItemCount, scannedBefore)
                XCTAssertEqual(sourceNotifications, 0)
                XCTAssertNil(session.derivedTranscriptSyncState)
                XCTAssertEqual(session.derivedTranscriptRefreshGeneration, refreshGeneration + 1)
                XCTAssertNil(session.pendingDerivedTranscriptRefreshReason)
                XCTAssertNil(session.derivedTranscriptRefreshTask)
                XCTAssertTrue(refreshTask.isCancelled)
                XCTAssertEqual(session.indexedToolItemIndices(invocationID: id(200_000)), isActive ? [1] : [])
                XCTAssertEqual(session.indexedToolItemIndices(invocationID: id(600_001)), isActive ? [2] : [])
                XCTAssertEqual(session.indexedToolItemIndices(invocationID: pendingInvocationID), [4])
                let signature = AgentModeViewModel.TabSession.canonicalToolInvocationSignature(
                    toolName: pendingCall.toolName, argsJSON: pendingCall.toolArgsJSON
                )
                XCTAssertEqual(session.indexedToolItemIndices(signature: signature, pendingCallsOnly: true), [4])
                session.testAssertSourceItemDerivedStateIsConsistent()
            }
        }

        func testOrdinaryReplacementStillRebuildsPayloadsAndAdvancesTheirRevisions() throws {
            let reasons: [AgentModeViewModel.TabSession.SilentItemReplacementReason] = [
                .persistedSessionHydration, .routeActivation, .testOverride
            ]
            for reason in reasons {
                let session = AgentModeViewModel.TabSession(tabID: id(900_000))
                let sourceItems = fixture(resultCount: 2)
                session.setItemsSilently(sourceItems, reason: .persistedSessionHydration)
                let nextPayloadRevision = try XCTUnwrap(session.ephemeralToolResultPayloadRevisionByItemID.values.max()) + 1
                let keptRevision = session.ephemeralToolResultPayloadRevisionByItemID[sourceItems[1].id]
                try session.setItemsSilentlyForRetentionCompaction([sourceItems[0], compacted(sourceItems[1])])
                XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID[sourceItems[1].id], keptRevision)
                var replacement = sourceItems[1]
                let raw = #"{"status":"success","output":"synthetic replacement payload","exit_code":0}"#
                replacement.text = raw
                replacement.toolResultJSON = raw
                let scannedBefore = session.test_fullRetentionPayloadMapScannedItemCount
                let sourceRevision = session.sourceItemsRevision

                session.setItemsSilently([sourceItems[0], replacement, replacement], reason: reason)

                XCTAssertEqual(session.items, [sourceItems[0], replacement])
                XCTAssertEqual(session.ephemeralToolResultPayloadByItemID, [replacement.id: raw])
                XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID, [replacement.id: nextPayloadRevision])
                XCTAssertEqual(session.test_fullRetentionPayloadMapScannedItemCount - scannedBefore, 2)
                XCTAssertEqual(session.sourceItemsRevision, sourceRevision + 1)
                XCTAssertEqual(session.nextSequenceIndex, sourceItems.count)
                XCTAssertNil(session.derivedTranscriptSyncState)
                session.testAssertSourceItemDerivedStateIsConsistent()
            }
        }

        func testAssistantToolBoundaryPreservesCompactedPayload() throws {
            let viewModel = makeViewModel()
            let session = try compactedSession(in: viewModel)
            let result = session.items[1]
            let payload = try XCTUnwrap(viewModel.rawToolResultPayloadForRendering(tabID: session.tabID, itemID: result.id))
            let revision = session.ephemeralToolResultPayloadRevisionByItemID[result.id]
            XCTAssertTrue(viewModel.streamRuntime.applyAssistantDelta("Synthetic next-tool preamble", session: session))
            XCTAssertEqual(session.items.last?.isStreaming, true)

            viewModel.streamRuntime.endActiveAssistantSegment(session)

            XCTAssertEqual(session.items.last?.isStreaming, false)
            XCTAssertEqual(viewModel.rawToolResultPayloadForRendering(tabID: session.tabID, itemID: result.id), payload)
            XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID[result.id], revision)
        }

        func testTerminalCommitBarrierPreservesCompactedPayload() async throws {
            let viewModel = makeViewModel()
            let session = try compactedSession(in: viewModel)
            session.selectedAgent = .claudeCode
            session.installRunID(UUID())
            let ownership = session.beginRunAttempt(source: "retained-payload-terminal-test")
            let result = session.items[1]
            let payload = try XCTUnwrap(viewModel.rawToolResultPayloadForRendering(tabID: session.tabID, itemID: result.id))
            let revision = session.ephemeralToolResultPayloadRevisionByItemID[result.id]
            XCTAssertTrue(viewModel.streamRuntime.applyAssistantDelta("Synthetic final response", session: session))
            session.appendItem(.toolCall(
                name: "read_file", invocationID: id(700_001),
                argsJSON: #"{"path":"synthetic.swift"}"#, sequenceIndex: session.nextSequenceIndex
            ))
            defer { session.saveDebounceTask?.cancel() }

            await viewModel.runService.test_publishNaturalCompletion(session)

            let commit = try XCTUnwrap(session.lastTerminalCommitRevision)
            XCTAssertEqual(commit.ownership, ownership)
            XCTAssertEqual(commit.terminalState, .completed)
            XCTAssertEqual(session.runState, .completed)
            XCTAssertFalse(session.items.contains { $0.isStreaming || $0.kind == .toolCall })
            XCTAssertEqual(viewModel.rawToolResultPayloadForRendering(tabID: session.tabID, itemID: result.id), payload)
            XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID[result.id], revision)
        }

        func testSilentRepairReasonsPreserveCompactedPayloads() throws {
            for reason in [
                AgentModeViewModel.TabSession.SilentItemReplacementReason.pendingToolFinalizationRepair,
                .codexCommandStatusReconciliation, .retentionCompaction
            ] {
                let session = try compactedSession(in: makeViewModel())
                let payloads = session.ephemeralToolResultPayloadByItemID
                let revisions = session.ephemeralToolResultPayloadRevisionByItemID

                session.setItemsSilently(session.items, reason: reason)

                XCTAssertEqual(session.ephemeralToolResultPayloadByItemID, payloads, reason.rawValue)
                XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID, revisions, reason.rawValue)
            }
        }

        private func compactedSession(in viewModel: AgentModeViewModel) throws -> AgentModeViewModel.TabSession {
            let session = AgentModeViewModel.TabSession(tabID: id(900_000))
            session.runState = .running
            let sourceItems = fixture(resultCount: 2)
            session.setItemsSilently(sourceItems, reason: .persistedSessionHydration)
            let compactedItems = try sourceItems.map { item in
                item.kind == .toolResult ? try compacted(item) : item
            }
            session.setItemsSilentlyForRetentionCompaction(compactedItems)
            viewModel.test_installLiveSession(session)
            return session
        }

        func testPendingToolRepairRefreshesChangedPayloadsAndPrunesRemovedRows() throws {
            try assertRepairRefreshesChangedPayloadsAndPrunesRemovedRows(reason: .pendingToolFinalizationRepair)
        }

        func testBatchAndCodexRepairsRefreshChangedPayloadsAndPruneRemovedRows() throws {
            try assertRepairRefreshesChangedPayloadsAndPrunesRemovedRows(reason: nil)
            try assertRepairRefreshesChangedPayloadsAndPrunesRemovedRows(reason: .codexCommandStatusReconciliation)
        }

        private func assertRepairRefreshesChangedPayloadsAndPrunesRemovedRows(
            reason: AgentModeViewModel.TabSession.SilentItemReplacementReason?
        ) throws {
            let session = AgentModeViewModel.TabSession(tabID: id(900_000))
            var sourceItems = fixture(resultCount: 3)
            let runningPayload = #"{"status":"running","output":"synthetic partial output"}"#
            sourceItems[2].text = runningPayload
            sourceItems[2].toolResultJSON = runningPayload
            session.setItemsSilently(sourceItems, reason: .persistedSessionHydration)
            var workingItems = sourceItems
            workingItems[1] = try compacted(sourceItems[1])
            session.setItemsSilentlyForRetentionCompaction(workingItems)
            let keptID = sourceItems[1].id
            let runningID = sourceItems[2].id
            let removedID = sourceItems[3].id
            let keptPayload = try XCTUnwrap(session.ephemeralToolResultPayloadByItemID[keptID])
            let keptRevision = try XCTUnwrap(session.ephemeralToolResultPayloadRevisionByItemID[keptID])
            XCTAssertEqual(session.ephemeralToolResultPayloadByItemID[runningID], runningPayload)
            XCTAssertNotNil(session.ephemeralToolResultPayloadByItemID[removedID])
            workingItems.removeAll { $0.id == removedID }
            XCTAssertEqual(AgentTranscriptIO.finalizePendingToolCalls(
                in: &workingItems, terminalState: .cancelled,
                includeExplicitRepoPromptToolCalls: true, nonToolBoundary: 8
            ), 1)
            let repairedResult = try XCTUnwrap(workingItems.first { $0.id == runningID })

            if let reason {
                session.setItemsSilently(workingItems, reason: reason)
            } else {
                XCTAssertTrue(session.mutateItemsBatch { $0 = workingItems })
            }

            XCTAssertEqual(session.ephemeralToolResultPayloadByItemID[keptID], keptPayload)
            XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID[keptID], keptRevision)
            XCTAssertNotEqual(session.ephemeralToolResultPayloadByItemID[runningID], runningPayload)
            XCTAssertEqual(
                session.ephemeralToolResultPayloadByItemID[runningID],
                AgentToolResultPersistencePolicy.retainedEphemeralRawPayload(for: repairedResult)
            )
            XCTAssertNil(session.ephemeralToolResultPayloadByItemID[removedID])
            XCTAssertNil(session.ephemeralToolResultPayloadRevisionByItemID[removedID])
            session.testAssertSourceItemDerivedStateIsConsistent()
        }

        func testSaveReconciliationPreservesCompletedToolPayload() async throws {
            try await assertSavePreservesCompletedToolPayload(repairPendingTool: false)
        }

        func testSavePendingToolRepairPreservesOtherCompletedToolPayload() async throws {
            try await assertSavePreservesCompletedToolPayload(repairPendingTool: true)
        }

        private func assertSavePreservesCompletedToolPayload(repairPendingTool: Bool) async throws {
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            WindowStatesManager.shared.registerWindowState(window)
            defer {
                WindowStatesManager.shared.unregisterWindowState(window)
                GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            }
            let workspace = window.workspaceManager.createWorkspace(
                name: "Retained tool save", repoPaths: [], ephemeral: true
            )
            await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "retainedToolSaveTests")
            let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace, syncPromptText: true)
            let tabID = try XCTUnwrap(activeWorkspace.activeComposeTabID)
            let viewModel = window.agentModeViewModel
            let session = await viewModel.ensureSessionReady(tabID: tabID)
            _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: session, updateWorkspaceMetadata: true
            ))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.hasLoadedPersistedState = true
            viewModel.test_setCurrentTabIDOverride(tabID)
            defer {
                viewModel.test_setCurrentTabIDOverride(nil)
                session.saveDebounceTask?.cancel()
                session.derivedTranscriptRefreshTask?.cancel()
            }
            var saves = 0
            viewModel.test_setAgentSessionSaver { _, _, _ in
                saves += 1
                return FileManager.default.temporaryDirectory.appendingPathComponent("retained-tool-save.json")
            }
            session.selectedAgent = .codexExec
            session.runState = .completed
            let sourceItems = fixture(resultCount: 2)
            session.setItemsSilently(sourceItems, reason: .persistedSessionHydration)
            let completedItem = try compacted(sourceItems[1])
            let payload = try XCTUnwrap(session.ephemeralToolResultPayloadByItemID[completedItem.id])
            let revision = try XCTUnwrap(session.ephemeralToolResultPayloadRevisionByItemID[completedItem.id])
            let secondResultID = sourceItems[2].id
            let secondPayload = try XCTUnwrap(session.ephemeralToolResultPayloadByItemID[secondResultID])
            let secondRevision = try XCTUnwrap(session.ephemeralToolResultPayloadRevisionByItemID[secondResultID])
            if repairPendingTool {
                let compactedItems = try sourceItems.map { item in
                    item.kind == .toolResult ? try compacted(item) : item
                }
                session.setItemsSilentlyForRetentionCompaction(compactedItems)
                viewModel.refreshDerivedTranscriptState(for: session, publishActivePresentation: false)
                var pendingItems = session.items
                pendingItems.append(.toolCall(
                    name: "read_file", invocationID: id(700_000),
                    argsJSON: #"{"path":"synthetic.swift"}"#, sequenceIndex: session.nextSequenceIndex
                ))
                // Do not notify live refresh: save itself must own the pending-tool repair.
                session.setItemsSilentlyForRetentionCompaction(pendingItems)
                XCTAssertTrue(session.items.contains { $0.kind == .toolCall })
            } else {
                // One result is already summary-only; the other forces save-time sanitization.
                var mixedItems = sourceItems
                mixedItems[1] = completedItem
                session.setItemsSilentlyForRetentionCompaction(mixedItems)
            }
            XCTAssertEqual(viewModel.rawToolResultPayloadForRendering(tabID: tabID, itemID: completedItem.id), payload)
            let itemsBeforeSave = session.items
            session.isDirty = true

            await viewModel.persistenceRuntime.flushSave(for: tabID)

            XCTAssertEqual(saves, 1, "The regression must exercise the real save boundary")
            XCTAssertNotEqual(session.items, itemsBeforeSave, "Save must repair or reconcile the fixture")
            XCTAssertFalse(session.items.contains { $0.kind == .toolCall })
            XCTAssertEqual(viewModel.rawToolResultPayloadForRendering(tabID: tabID, itemID: completedItem.id), payload)
            XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID[completedItem.id], revision)
            XCTAssertEqual(viewModel.rawToolResultPayloadForRendering(tabID: tabID, itemID: secondResultID), secondPayload)
            XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID[secondResultID], secondRevision)
            session.testAssertSourceItemDerivedStateIsConsistent()
        }

        private func assertFullReconciliation(resultCount: Int, runState: AgentSessionRunState) {
            let viewModel = makeViewModel()
            let session = AgentModeViewModel.TabSession(tabID: id(900_000))
            let sourceItems = fixture(resultCount: resultCount)
            session.setItemsSilently(sourceItems, reason: .persistedSessionHydration)
            session.runState = runState
            let payloads = session.ephemeralToolResultPayloadByItemID
            let revisions = session.ephemeralToolResultPayloadRevisionByItemID
            let sourceRevision = session.sourceItemsRevision
            let scannedBefore = session.test_fullRetentionPayloadMapScannedItemCount
            let start = ContinuousClock.now

            viewModel.refreshDerivedTranscriptState(for: session, publishActivePresentation: false)

            let duration = start.duration(to: .now)
            let scanned = session.test_fullRetentionPayloadMapScannedItemCount - scannedBefore
            print("RETENTION_COMPACTION_MEASUREMENT results=\(resultCount) source_items=\(sourceItems.count) run_state=\(runState.rawValue) duration=\(duration) scanned=\(scanned)")
            XCTAssertEqual(payloads.count, resultCount)
            XCTAssertNotEqual(session.items, sourceItems, "Fixture must reconcile, not take a no-op path")
            XCTAssertEqual(session.sourceItemsRevision, sourceRevision + 1)
            XCTAssertEqual(session.test_incrementalRetentionCompactionCount, 0)
            XCTAssertEqual(scanned, 0, "Full retention reconciliation must not rebuild a payload map it discards")
            let retainedIDs = Set(session.items.map(\.id))
            XCTAssertEqual(session.ephemeralToolResultPayloadByItemID, payloads.filter { retainedIDs.contains($0.key) })
            XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID, revisions.filter { retainedIDs.contains($0.key) })
            XCTAssertEqual(session.liveItemIDs, retainedIDs)
            XCTAssertEqual(session.nextSequenceIndex, sourceItems.count)
            XCTAssertEqual(session.derivedTranscriptSyncState?.sourceItemsRevision, session.sourceItemsRevision)
            session.testAssertSourceItemDerivedStateIsConsistent()
        }

        private func compacted(_ item: AgentChatItem) throws -> AgentChatItem {
            let sanitized = try XCTUnwrap(AgentToolResultPersistencePolicy.sanitizedToolResult(for: item))
            var result = item
            result.text = sanitized.text
            result.toolResultJSON = sanitized.resultJSON
            result.toolIsError = sanitized.toolIsError
            return result
        }

        private func fixture(resultCount: Int) -> [AgentChatItem] {
            let timestamp = Date(timeIntervalSince1970: 1000)
            var items = [AgentChatItem(id: id(1), timestamp: timestamp, kind: .user, text: "Synthetic request", sequenceIndex: 0)]
            for index in 0 ..< resultCount {
                let raw = "{\"status\":\"success\",\"output\":\"synthetic retained payload \(index)\",\"exit_code\":0}"
                items.append(AgentChatItem(
                    id: id(index + 2), timestamp: timestamp, kind: .toolResult, text: raw,
                    toolName: "read_file", toolInvocationID: id(index + 200_000),
                    toolResultJSON: raw, toolIsError: false, sequenceIndex: index + 1
                ))
            }
            items.append(AgentChatItem(
                id: id(resultCount + 2), timestamp: timestamp, kind: .assistant,
                text: "Synthetic completed response. This fixture contains no production transcript or personal data.",
                sequenceIndex: resultCount + 1
            ))
            return items
        }

        private func makeViewModel() -> AgentModeViewModel {
            AgentModeViewModel(
                testWindowID: -992,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    preconditionFailure("Retention tests must not start a provider")
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
        }

        private func id(_ value: Int) -> UUID {
            UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))!
        }
    }

    // MARK: - Transcript pipeline timing (diagnostic)

    /// Transcript pipeline timing diagnostic — not an acceptance gate.
    ///
    /// Measures, per synthetic session size: legacy-item import (`AgentTranscriptIO.buildTranscript`
    /// with `compact: false`), compaction/retention (`AgentTranscriptCompactor.compact`), full
    /// projection (`AgentTranscriptProjectionBuilder.build`), the default tail window
    /// (`tailWindowedProjection`), and the persistence pipeline
    /// (`AgentTranscriptPolicyPipeline.persistedTranscript`). Each stage is one wall-clock sample
    /// (monotonic `DispatchTime`), no warmup, in whatever build configuration the test bundle uses
    /// (debug/unoptimized for `make dev-test`), so numbers are only comparable on the same machine,
    /// configuration and fixture parameters. Results are printed as machine-readable
    /// `TRANSCRIPT_TIMING` and `TRANSCRIPT_BYTES` lines that carry the fixture parameters.
    ///
    /// Opt-in through the existing scale-test flag; see
    /// docs/testing.md#agent-transcript-pipeline-timing-diagnostics for the exact command.
    /// When enabled it measures 50, 150, 300 and 1000 turns. There is deliberately no wall-clock
    /// assertion until an acceptance threshold is added: import and compaction are currently
    /// super-linear in turn count, so any bound today would only restate the current numbers.
    ///
    /// Self-contained: depends only on pre-existing transcript APIs, so it can be copied onto
    /// another revision for a controlled before/after comparison.
    final class AgentTranscriptProjectionTimingDiagnostics: XCTestCase {
        private static let turnCounts = [50, 150, 300, 1000]
        private static let toolCallsPerTurn = 4
        /// User request + assistant opener + call/result per tool + assistant conclusion.
        private static let itemsPerTurn = 3 + toolCallsPerTurn * 2
        private static let toolResultLineCount = 24

        func testTranscriptPipelineTimingAcrossSessionSizes() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["RPCE_RUN_SCALE_TESTS"] == "1",
                "Opt-in diagnostic: see docs/testing.md#agent-transcript-pipeline-timing-diagnostics"
            )
            for turnCount in Self.turnCounts {
                try measurePipeline(turnCount: turnCount)
            }
        }

        private func measurePipeline(turnCount: Int) throws {
            let fixture = Self.makeFixture(turnCount: turnCount)

            var raw: AgentTranscript!
            let importSeconds = Self.measure {
                raw = AgentTranscriptIO.buildTranscript(
                    from: fixture.items,
                    terminalState: .completed,
                    nextSequenceIndex: fixture.nextSequenceIndex,
                    compact: false
                )
            }
            var compacted: AgentTranscript!
            let compactSeconds = Self.measure {
                compacted = AgentTranscriptCompactor.compact(raw)
            }
            var projection: AgentTranscriptProjection!
            let projectionSeconds = Self.measure {
                projection = AgentTranscriptProjectionBuilder.build(from: compacted)
            }
            var window: AgentTranscriptProjection!
            let windowSeconds = Self.measure {
                window = AgentTranscriptProjectionBuilder.tailWindowedProjection(
                    from: projection,
                    transcript: compacted,
                    isExpanded: false
                )
            }
            var persisted: AgentTranscriptPolicyPipeline.Result!
            let persistSeconds = Self.measure {
                persisted = AgentTranscriptPolicyPipeline.persistedTranscript(from: compacted)
            }

            let encodedRawBytes = try JSONEncoder().encode(raw).count
            let encodedCompactedBytes = try JSONEncoder().encode(compacted).count
            let encodedPersistedBytes = try JSONEncoder().encode(persisted.transcript).count
            let tierCounts = Dictionary(grouping: compacted.turns, by: { "\($0.retentionTier)" }).mapValues(\.count)
            let tierSummary = tierCounts.keys.sorted().map { "\($0):\(tierCounts[$0] ?? 0)" }.joined(separator: ",")
            let fixtureFields = "turns=\(turnCount) itemsPerTurn=\(Self.itemsPerTurn)"
                + " toolCallsPerTurn=\(Self.toolCallsPerTurn) toolResultPayloadBytes=\(fixture.averageToolResultBytes)"
                + " items=\(fixture.items.count)"
            print(
                "TRANSCRIPT_TIMING \(fixtureFields)"
                    + " importMS=\(Self.ms(importSeconds)) compactMS=\(Self.ms(compactSeconds))"
                    + " projectionMS=\(Self.ms(projectionSeconds)) windowMS=\(Self.ms(windowSeconds))"
                    + " persistMS=\(Self.ms(persistSeconds))"
                    + " workingUnits=\(projection.workingUnitCount) visibleBlocks=\(window.workingBlocks.count)"
                    + " fullBlocks=\(projection.workingBlocks.count) archivedBlocks=\(projection.archivedBlocks.count)"
                    + " tiers=\(tierSummary)"
            )
            print(
                "TRANSCRIPT_BYTES \(fixtureFields)"
                    + " rawFullDetailBytes=\(AgentTranscriptCompactor.retainedFullDetailBytes(for: raw))"
                    + " retainedFullDetailBytes=\(AgentTranscriptCompactor.retainedFullDetailBytes(for: compacted))"
                    + " encodedRawBytes=\(encodedRawBytes) encodedCompactedBytes=\(encodedCompactedBytes)"
                    + " encodedPersistedBytes=\(encodedPersistedBytes)"
            )

            // Fixture contracts: every synthetic user request becomes a turn, compaction keeps every
            // turn addressable, and both projections render something.
            XCTAssertEqual(raw.turns.count, turnCount)
            XCTAssertEqual(compacted.turns.count, turnCount)
            XCTAssertFalse(projection.workingBlocks.isEmpty)
            XCTAssertFalse(window.workingBlocks.isEmpty)
        }

        // MARK: Synthetic fixture

        struct Fixture {
            let items: [AgentChatItem]
            let nextSequenceIndex: Int
            let averageToolResultBytes: Int
        }

        /// Deterministic variant of `makeFixture(turnCount:)` with stable UUIDs and timestamps so
        /// baseline and candidate responsiveness/resource runs process identical payloads.
        static func makeDeterministicFixture(turnCount: Int) -> Fixture {
            var items: [AgentChatItem] = []
            items.reserveCapacity(turnCount * itemsPerTurn)
            var sequenceIndex = 0
            var toolResultBytes = 0
            let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
            func deterministicID(turn: Int, ordinal: Int) -> UUID {
                let hi = UInt64(turn + 1)
                let lo = UInt64(ordinal + 1)
                let bytes: uuid_t = (
                    0x4D, 0x31, 0x30, 0x44,
                    UInt8((hi >> 24) & 0xFF), UInt8((hi >> 16) & 0xFF),
                    UInt8((hi >> 8) & 0xFF), UInt8(hi & 0xFF),
                    0x80, 0x00,
                    UInt8((lo >> 40) & 0xFF), UInt8((lo >> 32) & 0xFF),
                    UInt8((lo >> 24) & 0xFF), UInt8((lo >> 16) & 0xFF),
                    UInt8((lo >> 8) & 0xFF), UInt8(lo & 0xFF)
                )
                return UUID(uuid: bytes)
            }
            func append(_ item: AgentChatItem) {
                items.append(item)
                sequenceIndex += 1
            }
            let toolNames = ["read_file", "file_search", "apply_edits", "bash"]
            for turn in 0 ..< turnCount {
                let turnTime = baseTime.addingTimeInterval(Double(turn) * 10)
                append(AgentChatItem(
                    id: deterministicID(turn: turn, ordinal: 0),
                    timestamp: turnTime,
                    kind: .user,
                    text: "Turn \(turn): investigate the transcript scroll regression in module \(turn % 17) and propose a fix.",
                    sequenceIndex: sequenceIndex
                ))
                append(AgentChatItem(
                    id: deterministicID(turn: turn, ordinal: 1),
                    timestamp: turnTime.addingTimeInterval(1),
                    kind: .assistant,
                    text: "I'll start by reading the relevant files for turn \(turn) and searching for the scroll anchor code paths.",
                    sequenceIndex: sequenceIndex
                ))
                for call in 0 ..< toolCallsPerTurn {
                    let toolName = toolNames[call % toolNames.count]
                    let invocationID = deterministicID(turn: turn, ordinal: 100 + call)
                    let resultJSON = toolResultJSON(turn: turn, call: call)
                    toolResultBytes += resultJSON.utf8.count
                    append(AgentChatItem(
                        id: deterministicID(turn: turn, ordinal: 10 + call * 2),
                        timestamp: turnTime.addingTimeInterval(2 + Double(call)),
                        kind: .toolCall,
                        text: "",
                        toolName: toolName,
                        toolInvocationID: invocationID,
                        toolArgsJSON: "{\"path\":\"Sources/Module\(turn % 17)/File\(call).swift\",\"start_line\":\(call * 40 + 1),\"limit\":40}",
                        sequenceIndex: sequenceIndex
                    ))
                    append(AgentChatItem(
                        id: deterministicID(turn: turn, ordinal: 11 + call * 2),
                        timestamp: turnTime.addingTimeInterval(2.5 + Double(call)),
                        kind: .toolResult,
                        text: resultJSON,
                        toolName: toolName,
                        toolInvocationID: invocationID,
                        toolResultJSON: resultJSON,
                        toolIsError: false,
                        sequenceIndex: sequenceIndex
                    ))
                }
                append(AgentChatItem(
                    id: deterministicID(turn: turn, ordinal: 99),
                    timestamp: turnTime.addingTimeInterval(8),
                    kind: .assistant,
                    text: """
                    ## Turn \(turn) conclusion

                    The anchor drift comes from height changes above the viewport in module \(turn % 17).
                    - Preserve the anchor row offset across relayout.
                    - Keep following only within the bottom threshold.

                    ```swift
                    let adjustment = model.layoutDidChange(from: old, to: new, clipOriginY: origin)
                    ```
                    """,
                    sequenceIndex: sequenceIndex
                ))
            }
            let toolResultCount = max(1, turnCount * toolCallsPerTurn)
            return Fixture(
                items: items,
                nextSequenceIndex: sequenceIndex,
                averageToolResultBytes: toolResultBytes / toolResultCount
            )
        }

        /// Each turn: user request, assistant opener, `toolCallsPerTurn` tool call/result pairs with
        /// ~1.5 KB JSON results, and a markdown assistant conclusion.
        private static func makeFixture(turnCount: Int) -> Fixture {
            var items: [AgentChatItem] = []
            items.reserveCapacity(turnCount * itemsPerTurn)
            var sequenceIndex = 0
            var toolResultBytes = 0
            func append(_ item: AgentChatItem) {
                items.append(item)
                sequenceIndex += 1
            }
            let toolNames = ["read_file", "file_search", "apply_edits", "bash"]
            for turn in 0 ..< turnCount {
                append(.user(
                    "Turn \(turn): investigate the transcript scroll regression in module \(turn % 17) and propose a fix.",
                    sequenceIndex: sequenceIndex
                ))
                append(.assistant(
                    "I'll start by reading the relevant files for turn \(turn) and searching for the scroll anchor code paths.",
                    sequenceIndex: sequenceIndex
                ))
                for call in 0 ..< toolCallsPerTurn {
                    let toolName = toolNames[call % toolNames.count]
                    let invocationID = UUID()
                    let resultJSON = toolResultJSON(turn: turn, call: call)
                    toolResultBytes += resultJSON.utf8.count
                    append(.toolCall(
                        name: toolName,
                        invocationID: invocationID,
                        argsJSON: "{\"path\":\"Sources/Module\(turn % 17)/File\(call).swift\",\"start_line\":\(call * 40 + 1),\"limit\":40}",
                        sequenceIndex: sequenceIndex
                    ))
                    append(.toolResult(
                        name: toolName,
                        invocationID: invocationID,
                        resultJSON: resultJSON,
                        isError: false,
                        sequenceIndex: sequenceIndex
                    ))
                }
                append(.assistant(
                    """
                    ## Turn \(turn) conclusion

                    The anchor drift comes from height changes above the viewport in module \(turn % 17).
                    - Preserve the anchor row offset across relayout.
                    - Keep following only within the bottom threshold.

                    ```swift
                    let adjustment = model.layoutDidChange(from: old, to: new, clipOriginY: origin)
                    ```
                    """,
                    sequenceIndex: sequenceIndex
                ))
            }
            let toolResultCount = max(1, turnCount * toolCallsPerTurn)
            return Fixture(
                items: items,
                nextSequenceIndex: sequenceIndex,
                averageToolResultBytes: toolResultBytes / toolResultCount
            )
        }

        private static func toolResultJSON(turn: Int, call: Int) -> String {
            let lines = (0 ..< toolResultLineCount).map { line in
                "\(call * 40 + line + 1): let value\(line) = compute(turn: \(turn), call: \(call), line: \(line))"
            }
            let content = lines.joined(separator: "\\n")
            return "{\"path\":\"Sources/Module\(turn % 17)/File\(call).swift\",\"content\":\"\(content)\",\"total_lines\":400}"
        }

        private static func measure(_ work: () -> Void) -> TimeInterval {
            let start = DispatchTime.now().uptimeNanoseconds
            work()
            return TimeInterval(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        }

        private static func ms(_ seconds: TimeInterval) -> String {
            String(format: "%.1f", seconds * 1000)
        }
    }

    /// Opt-in M10-D (#1809) hosted-view responsiveness diagnostic for input, provider-event,
    /// lifetime, and resource budgets.
    ///
    /// Input timestamps are captured off-MainActor before MainActor admission, then applied to the
    /// hosted `AgentModeDetailWithSidebarView` inside an `NSWindow`/`NSHostingView` (typing in the
    /// tab-bound `AttachmentAwareTextView`, scrolling the attached transcript `NSScrollView`, and switching
    /// tabs via `PromptViewModel.activeComposeTabID`), scoring completion after `layoutSubtreeIfNeeded`
    /// and a main-run-loop commit with the updated native view state verified. Missed input
    /// witnesses, detached input ticks, and visible events without a sampled witness are
    /// reported separately from the scored latency samples.
    ///
    /// Provider-event latency timestamps delta arrival at ingress and witnesses the highest committed
    /// `[S<s>-D<d>]` sequence watermark actually present in an attached native `CodeBlockTextView`
    /// (`view.window === window`) via `AgentTranscriptTailRenderProbe.sink` after `NSHostingView`
    /// layout commit. This measures hosted AppKit/NSHostingView commit latency without claiming
    /// physical display scanout latency.
    ///
    /// Run through conductor with its scale-test flag:
    /// `RPCE_RUN_SCALE_TESTS=1 ./conductor test --filter RepoPromptTests.AgentM10DResponsivenessDiagnosticsTests --full-log`
    /// Direct test execution also accepts `RPCE_RUN_M10D_RESPONSIVENESS=1`.
    @MainActor
    final class AgentM10DResponsivenessDiagnosticsTests: XCTestCase {
        private static let warmupRuns = 1
        private static let measuredRuns = 5
        private static let deltasPerSecond = 100
        private static let streamDurationSeconds = 30
        private static let totalDeltasPerSession = deltasPerSecond * streamDurationSeconds // 3,000
        private static let streamInputCount = 10 * streamDurationSeconds
        private static let restoreInputsPerVisit = 44
        private nonisolated static let deltaByteLength = 128
        private static let latencyBudgetMS = 100.0
        private nonisolated static let busyIntervalBudgetMS = 250.0

        private var tempDirectories: [URL] = []

        override func tearDown() {
            AgentTranscriptTailRenderProbe.sink = nil
            for dir in tempDirectories {
                try? FileManager.default.removeItem(at: dir)
            }
            tempDirectories.removeAll()
            super.tearDown()
        }

        private func requireOptIn() throws {
            let env = ProcessInfo.processInfo.environment
            try XCTSkipUnless(
                env["RPCE_RUN_SCALE_TESTS"] == "1" || env["RPCE_RUN_M10D_RESPONSIVENESS"] == "1",
                "Opt-in M10-D responsiveness harness (run conductor with RPCE_RUN_SCALE_TESTS=1)"
            )
        }

        private func makeTempDirectory(_ label: String) throws -> URL {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("M10D-\(label)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            tempDirectories.append(url)
            return url
        }

        /// Fixed 128-UTF-8-byte text delta carrying a deterministic watermark token `[S<s>-D<d>]`.
        private nonisolated static func fixedDeltaPayload(sessionIndex: Int, deltaIndex: Int) -> String {
            let prefix = String(format: "[S%d-D%04d] ", sessionIndex, deltaIndex)
            let padLength = deltaByteLength - prefix.utf8.count - 1
            precondition(padLength > 0)
            let body = String(repeating: "x", count: padLength) + "\n"
            let payload = prefix + body
            precondition(payload.utf8.count == deltaByteLength)
            return payload
        }

        private struct ReplayTick {
            let index: Int
            let target: UInt64
            let arrival: UInt64
            let payloads: [String]
        }

        /// Submit every arrival independently from a single producer. If the main queue stalls,
        /// later events must already be queued there, not waiting for the test to pull the
        /// preceding tick through an actor-crossing iterator. The FIFO fence joins all work.
        @concurrent
        private nonisolated static func produceTicks(
            start: UInt64, count: Int, frequency: Int, sessions: Int,
            consume: @escaping @MainActor @Sendable (ReplayTick) -> Void
        ) async {
            for index in 0 ..< count {
                let target = start + UInt64(index) * 1_000_000_000 / UInt64(frequency)
                let payloads = (0 ..< sessions).map { fixedDeltaPayload(sessionIndex: $0, deltaIndex: index) }
                let now = DispatchTime.now().uptimeNanoseconds
                if target > now {
                    do { try await Task.sleep(nanoseconds: target - now) } catch { break }
                }
                guard !Task.isCancelled else { break }
                let tick = ReplayTick(index: index, target: target, arrival: DispatchTime.now().uptimeNanoseconds, payloads: payloads)
                DispatchQueue.main.async { consume(tick) }
            }
            await withCheckedContinuation { done in
                DispatchQueue.main.async { done.resume() }
            }
        }

        private func verifyReplay(
            _ session: AgentTabSession, seed: AgentSession, index: Int, request: String, workspace: WorkspaceModel,
            count: Int
        ) async throws {
            let readBack = try await AgentSessionDataService.shared.loadAgentSession(id: seed.id, for: workspace)
            let saved = try XCTUnwrap(readBack)
            XCTAssertEqual(saved.id, seed.id)
            let persisted = try XCTUnwrap(saved.transcript)
            let priorIDs = try XCTUnwrap(seed.transcript).turns.map(\.id)
            let expected = (0 ..< count).map { Self.fixedDeltaPayload(sessionIndex: index, deltaIndex: $0) }.joined()
            let live = try XCTUnwrap(session.items.last(where: { $0.kind == .assistant }))
            XCTAssertTrue(live.text.utf8.elementsEqual(expected.utf8), "Live text mismatch in session \(index)")
            for (source, transcript) in [("live", session.transcript), ("saved", persisted)] {
                let label = "\(source) session \(index)"
                XCTAssertEqual(transcript.turns.count, priorIDs.count + 1, label)
                XCTAssertTrue(transcript.turns.dropLast().map(\.id) == priorIDs, "Changed history in \(label)")
                let turn = try XCTUnwrap(transcript.turns.last)
                XCTAssertEqual(turn.request?.text, request, label)
                XCTAssertEqual(turn.terminalState, .completed, label)
                let activities = turn.allActivities
                XCTAssertEqual(activities.map(\.id), [live.id], label)
                let reply = try XCTUnwrap(activities.last)
                XCTAssertEqual(reply.itemKind, .assistant, label)
                XCTAssertFalse(reply.isStreaming, label)
                XCTAssertTrue(reply.text.utf8.elementsEqual(expected.utf8), "Reordered, lost or duplicated bytes in \(label)")
            }
        }

        private static func makeSavedCompactedSession(
            turnCount: Int,
            sessionID: UUID,
            name: String
        ) -> AgentSession {
            autoreleasepool {
                let fixture = AgentTranscriptProjectionTimingDiagnostics.makeDeterministicFixture(turnCount: turnCount)
                let transcript = AgentTranscriptIO.buildTranscript(
                    from: fixture.items,
                    terminalState: .completed,
                    nextSequenceIndex: fixture.nextSequenceIndex,
                    compact: true
                )
                return AgentSession(id: sessionID, name: name, transcript: transcript)
            }
        }

        /// Releases already-freed `libmalloc` magazine pages back to the kernel outside the timed
        /// measurement window so fast candidate runs and slower baseline runs share an identical
        /// starting VM state rather than comparing unpurged seed-fixture allocator magazines.
        private static func releaseFreedMallocPagesOutsideTiming() {
            autoreleasepool {}
            malloc_zone_pressure_relief(nil, 0)
        }

        // MARK: - Hosted View & Native Commit Witness

        private final class HostedCountingView: NSHostingView<AnyView> {
            var layoutCount = 0

            override func layout() {
                layoutCount += 1
                super.layout()
            }
        }

        private struct HostedAgentModeRootView: View {
            let composition: WindowStateComposition
            let promptManager: PromptViewModel
            let windowID: Int
            let login: CodexManagedLoginAction

            var body: some View {
                AgentModeDetailWithSidebarView(
                    agentModeVM: composition.agentModeViewModel,
                    runtimeVM: composition.agentModeViewModel.ui.runtimeMetrics.runtimeVM,
                    statusPillsUI: composition.agentModeViewModel.ui.statusPills,
                    contextBuilderAgentVM: composition.contextBuilderAgentViewModel,
                    oracleViewModel: composition.oracleViewModel,
                    promptManager: promptManager,
                    workspaceSearchService: composition.workspaceSearchService,
                    selectionCoordinator: composition.selectionCoordinator,
                    stressHarness: nil,
                    windowID: windowID,
                    currentTabID: promptManager.activeComposeTabID,
                    codexManagedLoginAction: login
                )
                .environment(\.agentWindowIsFocused, false)
                .environment(\.windowIsPresentationVisible, true)
            }
        }

        @MainActor
        private final class HostedRenderWitnessRecorder {
            final class NativeWitness {
                weak var view: CodeBlockTextView?
                let rowID: UUID

                init(_ view: CodeBlockTextView, rowID: UUID) {
                    self.view = view
                    self.rowID = rowID
                }
            }

            private var natives: [ObjectIdentifier: NativeWitness] = [:]
            private(set) var nativeContentChangeSerial: UInt64 = 0
            private var contentWaiters: [CheckedContinuation<Void, Never>] = []

            func signalWaiters() {
                guard !contentWaiters.isEmpty else { return }
                let waiters = contentWaiters
                contentWaiters.removeAll(keepingCapacity: true)
                for waiter in waiters {
                    waiter.resume()
                }
            }

            func waitForNativeContentChange(since serial: UInt64) async {
                guard nativeContentChangeSerial == serial else { return }
                await withCheckedContinuation { continuation in
                    if nativeContentChangeSerial != serial {
                        continuation.resume()
                    } else {
                        contentWaiters.append(continuation)
                    }
                }
            }

            func receive(_ event: AgentTranscriptTailRenderProbe.Event) {
                switch event {
                case .block, .footer, .body:
                    break
                case let .native(boundary, scope, view):
                    let key = ObjectIdentifier(view)
                    if let scope, natives[key]?.view !== view || natives[key]?.rowID != scope {
                        natives[key] = NativeWitness(view, rowID: scope)
                    }
                    // Only count actual native storage mutations or new view attachments — never
                    // `.size` / `.ensureLayout`, which would self-trigger the witness loop.
                    if boundary == .make || boundary == .replacement {
                        nativeContentChangeSerial &+= 1
                        signalWaiters()
                    }
                }
            }

            func reset() {
                natives.removeAll()
                nativeContentChangeSerial = 0
                signalWaiters()
            }

            func attachedViews(for rowID: UUID, in window: NSWindow) -> [CodeBlockTextView] {
                natives.values.compactMap { witness in
                    guard witness.rowID == rowID, let view = witness.view, view.window === window,
                          !view.isHiddenOrHasHiddenAncestor else { return nil }
                    return view
                }
            }

            func hasAnyAttachedTranscriptView(in window: NSWindow) -> Bool {
                natives.values.contains { $0.view?.window === window && $0.view?.isHiddenOrHasHiddenAncestor == false }
            }

            /// Only the native transcript rows identify the correct scroll container. The window
            /// also hosts a scrollable composer and can contain other, taller scroll views.
            func transcriptScrollView(in window: NSWindow) -> NSScrollView? {
                for witness in natives.values {
                    guard let row = witness.view, row.window === window, !row.isHiddenOrHasHiddenAncestor else { continue }
                    if let scroll = row.enclosingScrollView, scroll.window === window,
                       let document = scroll.documentView, document.bounds.height > scroll.contentView.bounds.height + 1
                    {
                        return scroll
                    }
                }
                return nil
            }

            /// Scans only the tail UTF-8 bytes of each attached `CodeBlockTextView` for `rowID` in
            /// `window` to extract the highest committed `[S<s>-D<d>]` delta index in O(1).
            func highestCommittedDeltaIndex(for rowID: UUID, sessionIndex: Int, in window: NSWindow) -> Int? {
                var highest: Int?
                for view in attachedViews(for: rowID, in: window) {
                    if let parsed = Self.parseLastDeltaIndex(in: view.string, sessionIndex: sessionIndex) {
                        highest = max(highest ?? parsed, parsed)
                    }
                }
                return highest
            }

            static func parseLastDeltaIndex(in text: String, sessionIndex: Int) -> Int? {
                // Counting UTF-8 or advancing from the start can walk the entire bridged NSTextView
                // string. Read four deltas from the end so a partial marker can follow a complete one.
                let tailBytes = Array(text.utf8.suffix(512))
                let sessionByte = UInt8(ascii: "0") &+ UInt8(sessionIndex)
                let openBracket = UInt8(ascii: "[")
                let letterS = UInt8(ascii: "S")
                let dash = UInt8(ascii: "-")
                let letterD = UInt8(ascii: "D")
                let closeBracket = UInt8(ascii: "]")
                let zero = UInt8(ascii: "0")
                let nine = UInt8(ascii: "9")

                // Pattern: [ S <sessionByte> - D d0 d1 d2 d3 ]  (10 bytes)
                guard tailBytes.count >= 10 else { return nil }
                var idx = tailBytes.count - 10
                while idx >= 0 {
                    if tailBytes[idx] == openBracket,
                       tailBytes[idx + 1] == letterS,
                       tailBytes[idx + 2] == sessionByte,
                       tailBytes[idx + 3] == dash,
                       tailBytes[idx + 4] == letterD,
                       tailBytes[idx + 9] == closeBracket
                    {
                        let d0 = tailBytes[idx + 5]
                        let d1 = tailBytes[idx + 6]
                        let d2 = tailBytes[idx + 7]
                        let d3 = tailBytes[idx + 8]
                        if d0 >= zero, d0 <= nine,
                           d1 >= zero, d1 <= nine,
                           d2 >= zero, d2 <= nine,
                           d3 >= zero, d3 <= nine
                        {
                            return Int(d0 - zero) * 1000
                                + Int(d1 - zero) * 100
                                + Int(d2 - zero) * 10
                                + Int(d3 - zero)
                        }
                    }
                    idx -= 1
                }
                return nil
            }
        }

        // MARK: - Probes (main-thread busy intervals, scheduler delay, CPU/RSS)

        private final class MainThreadResponsivenessProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var observer: CFRunLoopObserver?
            private var busyStart: (wall: UInt64, cpu: UInt64)?
            private var busyIntervals: [(wallMS: Double, cpuMS: Double)] = []
            private var schedulerDelaysMS: [Double] = []
            private var peakFootprint: UInt64 = 0
            private var peakRSS: UInt64 = 0
            private var timer: DispatchSourceTimer?
            private let probeQueue = DispatchQueue(label: "com.repoprompt.m10d.sched-probe", qos: .userInteractive)
            private var isStopped = false

            struct Report {
                let peakFootprint: UInt64
                let peakRSS: UInt64
                let busyIntervalCount: Int
                let maxBusyIntervalMS: Double
                let cpuInLongestIntervalMS: Double
                let maxBusyThreadCPUMS: Double
                let busyIntervalsAtOrOver250MS: Int
                let busyIntervalsWith250MSCPU: Int
                let schedulerDelayP95MS: Double
                let schedulerDelayMaxMS: Double
            }

            deinit {
                _ = stop()
            }

            func start() {
                busyStart = (DispatchTime.now().uptimeNanoseconds, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))
                let activities: CFRunLoopActivity = [.afterWaiting, .beforeSources, .beforeWaiting]
                let unmanaged = Unmanaged.passUnretained(self)
                var context = CFRunLoopObserverContext(
                    version: 0,
                    info: unmanaged.toOpaque(),
                    retain: nil,
                    release: nil,
                    copyDescription: nil
                )
                let obs = CFRunLoopObserverCreate(
                    kCFAllocatorDefault,
                    activities.rawValue,
                    true,
                    0,
                    { _, activity, info in
                        guard let info else { return }
                        let probe = Unmanaged<MainThreadResponsivenessProbe>.fromOpaque(info).takeUnretainedValue()
                        probe.handleRunLoopActivity(activity)
                    },
                    &context
                )
                if let obs {
                    observer = obs
                    CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
                }

                let source = DispatchSource.makeTimerSource(queue: probeQueue)
                source.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(1))
                source.setEventHandler { [weak self] in
                    guard let self else { return }
                    // Sample memory on the existing probe queue even while the UI can't accept input.
                    let memory = AgentM10DResponsivenessDiagnosticsTests.currentProcessMemory()
                    lock.withLock {
                        guard !self.isStopped else { return }
                        self.peakFootprint = max(self.peakFootprint, memory.footprint)
                        self.peakRSS = max(self.peakRSS, memory.rss)
                    }
                    let dispatchedAt = DispatchTime.now().uptimeNanoseconds
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        let arrivedAt = DispatchTime.now().uptimeNanoseconds
                        let delayMS = Double(arrivedAt &- dispatchedAt) / 1_000_000.0
                        lock.withLock {
                            if !self.isStopped {
                                self.schedulerDelaysMS.append(delayMS)
                            }
                        }
                    }
                }
                timer = source
                source.resume()
            }

            /// Wall time between waits includes preemption and blocking. Keep the CPU time
            /// on the main thread over the very same interval to separate those from active work.
            private func endBusyInterval() {
                guard let start = busyStart else { return }
                let elapsed = DispatchTime.now().uptimeNanoseconds - start.wall
                let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start.cpu
                busyIntervals.append((Double(elapsed) / 1_000_000, Double(cpu) / 1_000_000))
                busyStart = nil
            }

            private func handleRunLoopActivity(_ activity: CFRunLoopActivity) {
                lock.withLock {
                    guard !isStopped else { return }
                    if activity.contains(.beforeWaiting) {
                        endBusyInterval()
                    } else if busyStart == nil {
                        busyStart = (DispatchTime.now().uptimeNanoseconds, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))
                    }
                }
            }

            func stop() -> Report {
                timer?.cancel()
                timer = nil
                if let observer {
                    CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
                    self.observer = nil
                }
                return lock.withLock {
                    isStopped = true
                    endBusyInterval()
                    let longest = busyIntervals.max { $0.wallMS < $1.wallMS }
                    let over250 = busyIntervals.count { $0.wallMS >= AgentM10DResponsivenessDiagnosticsTests.busyIntervalBudgetMS }
                    return Report(
                        peakFootprint: peakFootprint,
                        peakRSS: peakRSS,
                        busyIntervalCount: busyIntervals.count,
                        maxBusyIntervalMS: longest?.wallMS ?? 0,
                        cpuInLongestIntervalMS: longest?.cpuMS ?? 0,
                        maxBusyThreadCPUMS: busyIntervals.map(\.cpuMS).max() ?? 0,
                        busyIntervalsAtOrOver250MS: over250,
                        busyIntervalsWith250MSCPU: busyIntervals.count { $0.cpuMS >= AgentM10DResponsivenessDiagnosticsTests.busyIntervalBudgetMS },
                        schedulerDelayP95MS: AgentM10DResponsivenessDiagnosticsTests.percentile(schedulerDelaysMS, 0.95),
                        schedulerDelayMaxMS: schedulerDelaysMS.max() ?? 0
                    )
                }
            }
        }

        /// The scripted input count is independent of app speed. Only the detached
        /// interval has no fixed length, and its ticks never enter the latency sample.
        @MainActor
        private final class BackgroundInputPacer {
            private enum PacerError: Error { case overflow }

            private var producer: Task<Void, Never>?
            private var driver: Task<(busy: Int, lag: [Double]), Never>?
            private(set) var inputPacerBusyTicks = 0
            private(set) var lagMS: [Double] = []

            func start(
                at start: UInt64,
                intervalMS: Int,
                count: Int?,
                handler: @escaping @MainActor (_ step: Int, _ arrivalNanos: UInt64) async -> Void
            ) {
                let first = start + 50_000_000
                let period = UInt64(intervalMS) * 1_000_000
                let (ticks, sink) = AsyncThrowingStream<UInt64, Error>.makeStream(bufferingPolicy: .bufferingOldest(1024))
                producer = Task.detached(priority: .userInitiated) {
                    defer { sink.finish() }
                    for step in 0 ..< (count ?? Int.max) {
                        let target = first + UInt64(step) * period
                        let now = DispatchTime.now().uptimeNanoseconds
                        if target > now {
                            do { try await Task.sleep(nanoseconds: target - now) } catch { return }
                        }
                        guard !Task.isCancelled else { return }
                        if case .dropped = sink.yield(DispatchTime.now().uptimeNanoseconds) {
                            sink.finish(throwing: PacerError.overflow)
                            return
                        }
                    }
                }
                driver = Task { @MainActor in
                    var lag: [Double] = []
                    var busyTicks = 0
                    var lastCompletion: UInt64 = 0
                    do {
                        for try await arrival in ticks {
                            let step = lag.count
                            let target = first + UInt64(step) * period
                            lag.append(Double(max(target, arrival) - target) / 1_000_000)
                            if arrival < lastCompletion { busyTicks += 1 }
                            await handler(step, arrival)
                            lastCompletion = DispatchTime.now().uptimeNanoseconds
                        }
                    } catch {
                        XCTFail("Input replay lost an arrival: \(error)")
                    }
                    if let count { XCTAssertEqual(lag.count, count, "Incomplete input script") }
                    return (busyTicks, lag)
                }
            }

            func drain(stopDetachedTicks: Bool = false) async {
                if stopDetachedTicks { producer?.cancel() }
                await producer?.value
                producer = nil
                if let result = await driver?.value {
                    inputPacerBusyTicks += result.busy
                    lagMS += result.lag
                }
                driver = nil
            }

            deinit {
                producer?.cancel()
                driver?.cancel()
            }
        }

        private static func currentProcessCPUSeconds() -> Double {
            var usage = rusage()
            guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
            let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
            let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
            return user + sys
        }

        private nonisolated static func currentProcessMemory() -> (footprint: UInt64, rss: UInt64) {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
                }
            }
            guard kr == KERN_SUCCESS else { return (0, 0) }
            return (info.phys_footprint, info.resident_size)
        }

        private nonisolated static func percentile(_ values: [Double], _ p: Double) -> Double {
            guard !values.isEmpty else { return .nan }
            let sorted = values.sorted()
            let rank = Int(ceil(p * Double(sorted.count))) - 1
            return sorted[max(0, min(sorted.count - 1, rank))]
        }

        private static func median(_ values: [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            let mid = sorted.count / 2
            if sorted.count.isMultiple(of: 2) {
                return (sorted[mid - 1] + sorted[mid]) / 2.0
            }
            return sorted[mid]
        }

        /// Yields until the main run loop executes a scheduled block after layout/commit.
        private static func awaitMainRunLoopProbe() async {
            await withCheckedContinuation { continuation in
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    continuation.resume()
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }

        private struct ViewModelHarness {
            let composition: WindowStateComposition
            let viewModel: AgentModeViewModel
            let promptManager: PromptViewModel
            let workspaceManager: WorkspaceManagerViewModel
            let workspace: WorkspaceModel
            let storageDir: URL
            let tabIDs: [UUID]
            let sessionIDs: [UUID]
            let window: NSWindow
            let host: HostedCountingView
            let recorder: HostedRenderWitnessRecorder

            /// Use the runtime preparation step while the replay still owns the run.
            /// The full terminal barrier would start persistence before the scripted save hold.
            @MainActor
            func finishReplay(_ session: AgentTabSession, runID: UUID, ownership: AgentRunOwnership) async -> Bool {
                let scope = viewModel.runtimeSessionStore
                guard session.runState == .running,
                      session.isCurrentRunAttemptForCurrentBinding(ownership, expectedRunID: runID),
                      let sessionID = session.activeAgentSessionID,
                      case let .unique(writer) = scope.resolveWriter(sessionID: sessionID),
                      writer.scope === scope, writer.session === session
                else { return false }

                viewModel.streamRuntime.flushPendingAssistantDelta(session)
                viewModel.streamRuntime.endActiveAssistantSegment(session)
                guard let publish = await scope.observation.prepareTerminalPublicationAsync(for: session, terminalState: .completed),
                      writer.isCurrent, session.runState == .running,
                      session.isCurrentRunAttemptForCurrentBinding(ownership, expectedRunID: runID)
                else { return false }

                session.runState = .completed
                guard session.endRunAttempt(ifCurrent: ownership, source: "m10d.terminal") else { return false }
                publish()
                scope.presentation.bindingChanged(session)
                return true
            }

            @MainActor
            func commitHostedLayout() async {
                await AgentM10DResponsivenessDiagnosticsTests.awaitMainRunLoopProbe()
                if host.needsLayout {
                    host.layoutSubtreeIfNeeded()
                }
            }

            @MainActor
            func composer(for tabID: UUID) -> AttachmentAwareTextView? {
                guard promptManager.activeComposeTabID == tabID, viewModel.currentTabID == tabID else { return nil }
                func find(in root: NSView) -> AttachmentAwareTextView? {
                    if let editor = root as? AttachmentAwareTextView, editor.window === window,
                       editor.isEditable, !editor.isHiddenOrHasHiddenAncestor,
                       let field = editor.delegate as? CustomTextField.Coordinator, field.isActive,
                       field.nativeEditorIdentity == AnyHashable(tabID),
                       field.connectedNativeEditor?.snapshot(matching: AnyHashable(tabID))?.text == editor.string
                    {
                        return editor
                    }
                    for child in root.subviews {
                        if let editor = find(in: child) { return editor }
                    }
                    return nil
                }
                return find(in: host)
            }

            /// Tab identity and its draft can arrive in separate AppKit updates. Count the
            /// original arrival through the first verified layout, including those updates.
            @MainActor
            func awaitComposer(tabID: UUID, text: String) async -> Bool {
                let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                repeat {
                    await commitHostedLayout()
                    guard host.window === window else { return false }
                    if composer(for: tabID)?.string == text, viewModel.draftRuntime.text(for: tabID) == text {
                        return true
                    }
                } while !Task.isCancelled && ContinuousClock.now < deadline
                return false
            }

            @MainActor
            func awaitHostedTranscriptRealization(timeoutSeconds: Double = 1.0) async -> Bool {
                let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
                while ProcessInfo.processInfo.systemUptime < deadline {
                    await commitHostedLayout()
                    if recorder.hasAnyAttachedTranscriptView(in: window) {
                        return true
                    }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                return recorder.hasAnyAttachedTranscriptView(in: window)
            }

            @MainActor
            func awaitStableViewportForControl() async throws -> Bool {
                // Only the untimed control needs a stationary starting point. The timed
                // cases must still expose scrolls that compete with an in-flight restore.
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                // A revision or layout pass can reassert the last row even when the
                // clip and document rects stay unchanged throughout restoration.
                var previous: (scroll: ObjectIdentifier, visible: NSRect, document: NSRect, revision: Int, layouts: Int)?
                var changedAt = ContinuousClock.now
                repeat {
                    await commitHostedLayout()
                    if let scroll = recorder.transcriptScrollView(in: window), let document = scroll.documentView,
                       !scroll.documentVisibleRect.isEmpty
                    {
                        let viewport = (
                            ObjectIdentifier(scroll), scroll.documentVisibleRect, document.bounds,
                            viewModel.activeTranscriptPresentationRevision, host.layoutCount
                        )
                        if let previous, previous == viewport {
                            if changedAt.duration(to: .now) >= AgentModeChatDetailView.BottomReveal.deadline { return true }
                        } else {
                            previous = viewport
                            changedAt = .now
                        }
                    } else {
                        previous = nil
                    }
                    try await Task.sleep(for: AgentModeChatDetailView.BottomReveal.revealDelay)
                } while ContinuousClock.now < deadline
                return false
            }

            @MainActor
            func awaitFinalWatermark(itemID: UUID?, sessionIndex: Int, deltaIndex: Int) async -> Bool {
                guard let itemID else { return false }
                let deadline = ProcessInfo.processInfo.systemUptime + 5.0
                while !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline {
                    await commitHostedLayout()
                    if recorder.highestCommittedDeltaIndex(for: itemID, sessionIndex: sessionIndex, in: window) == deltaIndex {
                        return true
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return false
            }

            @MainActor
            func teardown() async {
                window.contentView = nil
                window.close()
                for session in viewModel.sessions.values {
                    session.saveDebounceTask?.cancel()
                }
                composition.domainWorkspacePresentationBridge?.stop()
                await composition.mcpServer.unregisterDomainRoutingWindow()
                composition.mcpServer.stopServiceObservation()
                await promptManager.gitViewModel.shutdownForWindowClose()
                await viewModel.prepareForWindowClose()
                await viewModel.test_retireAndCancelFixture()
                workspaceManager.prepareForWindowClose()
                workspaceManager.activeWorkspace = nil
                workspaceManager.workspaces = []
                for tabID in Array(viewModel.sessions.keys) {
                    viewModel.test_removeSession(tabID: tabID)
                }
                recorder.reset()
                await AgentM10DResponsivenessDiagnosticsTests.awaitMainRunLoopProbe()
            }
        }

        private var nextWindowID = 100

        private enum InputAction: String, CaseIterable {
            case typing, scroll, tabSwitch
        }

        private struct InputSamples {
            var attempts: [InputAction: Int] = [:]
            var latencies: [InputAction: [Double]] = [:]
            var waitBeforeDispatchMS: [InputAction: [Double]] = [:]
            var dispatchToCommitMS: [InputAction: [Double]] = [:]
            var rejections: [String: Int] = [:]

            var total: Int {
                attempts.values.reduce(0, +)
            }

            var all: [Double] {
                InputAction.allCases.flatMap { latencies[$0] ?? [] }
            }

            mutating func reject(_ reason: String) {
                rejections[reason, default: 0] += 1
            }
        }

        @MainActor
        private final class HarnessLoopState {
            var done = false
            var isShowingCompanionTab = false
            var visibleIndex = 0
            var input = InputSamples()
            var eventLatenciesMS: [Double] = []
            var detachedInputTicks = 0
            var visibleEventArrivals = 0
            var visibleBySession: [Int: Int] = [:]
            var typingCommits: Int {
                input.latencies[.typing]?.count ?? 0
            }

            var scrollCommits: Int {
                input.latencies[.scroll]?.count ?? 0
            }

            var tabSwitchCommits: Int {
                input.latencies[.tabSwitch]?.count ?? 0
            }

            var pendingArrivals: [(deltaIndex: Int, arrivalNanos: UInt64)] = []
            var nextUnscored = 0
            var visibility: [(since: UInt64, index: Int?)] = [(0, 0)]
            var producerLagMS: [Double] = []
            var admissionMS: [Double] = []
            var admittedAfterSwitch = 0
            var pendingAtSwitch = 0
            var inputLagMS: [Double] = []
            var lastArrival: UInt64 = 0
            var lastAdmission: UInt64 = 0
            var drained: UInt64 = 0
            var saveStarted: UInt64 = 0
            var settled: UInt64 = 0
            var started: UInt64 = 0

            func selectStream(_ index: Int?) {
                visibility.append((DispatchTime.now().uptimeNanoseconds, index))
                pendingAtSwitch += pendingArrivals.count - nextUnscored
                pendingArrivals.removeAll(keepingCapacity: true)
                nextUnscored = 0
            }

            func record(_ tick: ReplayTick) {
                let admitted = DispatchTime.now().uptimeNanoseconds
                lastArrival = tick.arrival
                lastAdmission = admitted
                producerLagMS.append(Double(max(tick.arrival, tick.target) - tick.target) / 1_000_000)
                admissionMS.append(Double(admitted - tick.arrival) / 1_000_000)
                // The main actor may consume a tick after the user has switched tabs. Charge
                // eligibility at ingress and never let a later visit witness an earlier epoch.
                guard let epoch = visibility.lastIndex(where: { $0.since <= tick.arrival }),
                      let slot = visibility[epoch].index else { return }
                visibleEventArrivals += 1
                visibleBySession[slot, default: 0] += 1
                guard epoch == visibility.count - 1 else {
                    admittedAfterSwitch += 1
                    return
                }
                pendingArrivals.append((tick.index, tick.arrival))
            }

            func witness(through index: Int, at now: UInt64) {
                while nextUnscored < pendingArrivals.count {
                    let pending = pendingArrivals[nextUnscored]
                    guard pending.deltaIndex <= index else { break }
                    eventLatenciesMS.append(Double(now - pending.arrivalNanos) / 1_000_000)
                    nextUnscored += 1
                }
            }

            func logWitnessCoverage(scenario: String, run: Int, pacerBusyTicks: Int) {
                let hostedInputAttempts = input.total
                let unwitnessedInputs = hostedInputAttempts - input.all.count
                XCTAssertEqual(hostedInputAttempts, inputLagMS.count)
                let inputLag = AgentM10DResponsivenessDiagnosticsTests.percentile(inputLagMS, 0.95)
                for action in InputAction.allCases {
                    let samples = input.latencies[action] ?? []
                    let p95 = AgentM10DResponsivenessDiagnosticsTests.percentile(samples, 0.95)
                    print("M10D_INPUT scenario=\(scenario) run=\(run) action=\(action.rawValue) attempts=\(input.attempts[action] ?? 0) committed=\(samples.count) p95MS=\(String(format: "%.2f", p95))")
                }
                for (reason, count) in input.rejections.sorted(by: { $0.key < $1.key }) {
                    print("M10D_MISS scenario=\(scenario) run=\(run) reason=\(reason) count=\(count)")
                }
                if !admissionMS.isEmpty {
                    guard drained <= saveStarted, saveStarted <= settled else {
                        return XCTFail("Required saves must start after script drain and before durable settlement")
                    }
                    let lag = AgentM10DResponsivenessDiagnosticsTests.percentile(producerLagMS, 0.95)
                    let delay = AgentM10DResponsivenessDiagnosticsTests.percentile(admissionMS, 0.95)
                    func elapsed(_ nanos: UInt64) -> String {
                        String(format: "%.2f", Double(nanos - started) / 1_000_000)
                    }
                    let fields = [
                        "M10D_INGRESS scenario=\(scenario) run=\(run) ticks=\(admissionMS.count)",
                        "producerP95MS=\(String(format: "%.2f", lag)) admissionP95MS=\(String(format: "%.2f", delay))",
                        "lastArrivalMS=\(elapsed(lastArrival)) lastAdmissionMS=\(elapsed(lastAdmission))",
                        "drainedMS=\(elapsed(drained)) saveStartedMS=\(elapsed(saveStarted)) settledMS=\(elapsed(settled))"
                    ]
                    print(fields.joined(separator: " "))
                }
                let unwitnessedVisibleEvents = visibleEventArrivals - eventLatenciesMS.count
                let finalPending = pendingArrivals.count - nextUnscored
                XCTAssertEqual(unwitnessedVisibleEvents, admittedAfterSwitch + pendingAtSwitch + finalPending)
                let fields = [
                    "M10D_COVERAGE scenario=\(scenario) run=\(run)",
                    "hostedInputAttempts=\(hostedInputAttempts) unwitnessedInputs=\(unwitnessedInputs)",
                    "detachedInputTicks=\(detachedInputTicks) pacerBusyTicks=\(pacerBusyTicks)",
                    "visibleEventArrivals=\(visibleEventArrivals) unwitnessedVisibleEvents=\(unwitnessedVisibleEvents)",
                    "offscreenTicks=\(admissionMS.count - visibleEventArrivals) inputProducerP95MS=\(String(format: "%.2f", inputLag))",
                    "admittedAfterSwitch=\(admittedAfterSwitch) pendingAtSwitch=\(pendingAtSwitch) finalPending=\(finalPending)"
                ]
                print(fields.joined(separator: " "))
            }
        }

        private static func makeRunSession(from template: AgentSession, run: Int, slot: Int) -> AgentSession {
            let uuidString = String(format: "10000000-0000-4000-8%03d-00000000%04d", run, slot)
            let sessionID = UUID(uuidString: uuidString)!
            return AgentSession(id: sessionID, name: template.name, transcript: template.transcript)
        }

        private func makeViewModelHarness(
            storageDir: URL,
            sessionCount: Int,
            seedSessions: [AgentSession],
            persistSeeds: Bool = true,
            activateImmediately: Bool = true,
            workspaceID: UUID = UUID(),
            existingTabIDs: [UUID]? = nil,
            recorder: HostedRenderWitnessRecorder
        ) async throws -> ViewModelHarness {
            precondition(seedSessions.count == sessionCount)
            _ = NSApplication.shared
            GlobalSettingsStore.installApplicationModelIdentityPolicy()
            let oldAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(oldAutoStart, commit: false) }

            let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
            let windowID = nextWindowID
            nextWindowID += 1
            let composition = WindowStateCompositionFactory.make(
                windowID: windowID,
                sharedMCPService: MCPService(),
                domainRuntime: nil,
                keyManager: keyManager,
                loadStoredAPISettingsDataOnInit: false,
                automaticProviderModelDiscoveryEnabled: false,
                agentModeViewModelFactory: { winID, prompt, manager, _ in
                    let vm = AgentModeViewModel(
                        testWindowID: winID,
                        testWorkspacePath: storageDir.path,
                        shouldManageCodexTooling: false,
                        codexControllerFactory: { _, _, _, _, _, _ in
                            preconditionFailure("M10-D harness must not launch a live Codex provider")
                        }
                    )
                    vm.promptManager = prompt
                    vm.workspaceManager = manager
                    vm.test_setupObservers()
                    return vm
                }
            )
            let manager = composition.workspaceManager
            let prompt = composition.promptManager
            let viewModel = composition.agentModeViewModel

            let tabIDs = existingTabIDs ?? (0 ..< sessionCount).map { _ in UUID() }
            var tabs = zip(tabIDs, seedSessions).enumerated().map { index, pair in
                ComposeTabState(
                    id: pair.0,
                    name: "M10D Session \(index)",
                    activeAgentSessionID: pair.1.id
                )
            }
            if sessionCount == 1 {
                tabs.append(ComposeTabState(
                    id: Self.companionTabID,
                    name: "M10D Companion Tab",
                    activeAgentSessionID: nil
                ))
            }
            let workspace = WorkspaceModel(
                id: workspaceID,
                name: "M10D Responsiveness",
                repoPaths: [],
                customStoragePath: storageDir,
                ephemeralFlag: false,
                composeTabs: tabs,
                activeComposeTabID: tabIDs[0]
            )
            if persistSeeds {
                for seed in seedSessions {
                    _ = try await AgentSessionDataService.shared.saveAgentSession(
                        seed,
                        for: workspace,
                        preparation: .alreadyCanonicalTranscript
                    )
                }
            }
            manager.workspaces = [workspace]
            manager.activeWorkspace = workspace
            prompt.loadComposeTabsFromWorkspace(workspace)
            await viewModel.handleWorkspaceSwitch(workspace)
            prompt.setActiveComposeTabID(tabIDs[0])
            if activateImmediately { viewModel.setAgentModeActive(true) }
            // A matching blank field cannot distinguish a new binding from the previous one.
            if sessionCount == 1 {
                viewModel.storeDraftText(for: Self.companionTabID, "m10d-companion")
            }

            let login = CodexManagedLoginAction(
                ownerID: ObjectIdentifier(viewModel),
                browser: { _ in preconditionFailure("M10-D harness must not start login") },
                deviceCode: { _ in preconditionFailure("M10-D harness must not start login") }
            )
            let rootView = HostedAgentModeRootView(
                composition: composition,
                promptManager: prompt,
                windowID: windowID,
                login: login
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let host = HostedCountingView(rootView: AnyView(rootView))
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 1000, height: 800)
            host.autoresizingMask = [.width, .height]
            window.contentView = host
            // Never order the window or activate the app; let the main RunLoop commit initial
            // hosted layout so view-hierarchy construction does not chain into a single synchronous block.
            await Self.awaitMainRunLoopProbe()
            if host.needsLayout {
                host.layoutSubtreeIfNeeded()
            }

            return ViewModelHarness(
                composition: composition,
                viewModel: viewModel,
                promptManager: prompt,
                workspaceManager: manager,
                workspace: workspace,
                storageDir: storageDir,
                tabIDs: tabIDs,
                sessionIDs: seedSessions.map(\.id),
                window: window,
                host: host,
                recorder: recorder
            )
        }

        private static let companionTabID = UUID(uuidString: "99999999-0000-4000-8000-000000000001")!

        private func performHostedInputStep(
            step: Int,
            arrivalNanos: UInt64,
            harness: ViewModelHarness,
            tabID: UUID,
            companionTabID: UUID,
            tabSwitchPeriod: Int = 10,
            rotateTabAction: (() -> UUID)? = nil,
            loopState: HarnessLoopState
        ) async {
            let vm = harness.viewModel
            let dispatchNanos = DispatchTime.now().uptimeNanoseconds
            let activePresentedTabID = loopState.isShowingCompanionTab ? companionTabID : tabID
            let marker = "m10d-input-\(step)"

            // Alternate typing and scroll, with deterministic single-tab or rotating switches.
            let isSwitchAway = rotateTabAction == nil && !loopState.isShowingCompanionTab
                && step % tabSwitchPeriod == (tabSwitchPeriod - 1)
            let isSwitchBack = rotateTabAction == nil && loopState.isShowingCompanionTab
            let isRotate = rotateTabAction != nil && step % tabSwitchPeriod == (tabSwitchPeriod - 1)
            let switchedTabID: UUID?
            if isRotate, let rotateTabAction {
                switchedTabID = rotateTabAction()
            } else if isSwitchAway {
                loopState.isShowingCompanionTab = true
                switchedTabID = companionTabID
            } else if isSwitchBack {
                loopState.isShowingCompanionTab = false
                switchedTabID = tabID
            } else {
                switchedTabID = nil
            }

            let action: InputAction = switchedTabID != nil ? .tabSwitch : (step.isMultiple(of: 2) ? .typing : .scroll)
            loopState.input.attempts[action, default: 0] += 1
            if let switchedTabID {
                let previousDraft = harness.composer(for: activePresentedTabID)?.string
                let targetDraft = vm.draftRuntime.text(for: switchedTabID)
                loopState.selectStream(harness.tabIDs.firstIndex(of: switchedTabID))
                harness.promptManager.setActiveComposeTabID(switchedTabID)
                vm.syncTranscriptUIState()
                let reachedTarget = await harness.awaitComposer(tabID: switchedTabID, text: targetDraft)
                guard let previousDraft else { return loopState.input.reject("switchSourceMissing") }
                guard previousDraft != targetDraft else { return loopState.input.reject("switchDraftUnchanged") }
                guard reachedTarget else { return loopState.input.reject("switchDestinationMissing") }
            } else if action == .typing {
                guard let composer = harness.composer(for: activePresentedTabID) else { return loopState.input.reject("typingEditorMissing") }
                guard harness.window.firstResponder === composer || harness.window.makeFirstResponder(composer),
                      harness.window.firstResponder === composer else { return loopState.input.reject("typingFocusMissing") }
                guard composer.string != marker else { return loopState.input.reject("typingUnchanged") }
                composer.insertText(marker, replacementRange: NSRange(location: 0, length: composer.string.utf16.count))
                guard await harness.awaitComposer(tabID: activePresentedTabID, text: marker) else {
                    return loopState.input.reject("typingDraftMismatch")
                }
            } else {
                guard vm.currentTabID == activePresentedTabID,
                      let scrollView = harness.recorder.transcriptScrollView(in: harness.window),
                      let documentView = scrollView.documentView else { return loopState.input.reject("scrollTranscriptMissing") }
                let clip = scrollView.contentView
                let before = clip.bounds.origin
                /// The clip and document can have different coordinate origins. Keep the
                /// target 24 points from the bottom or at the bottom, even as the tail grows.
                func target(_ distance: CGFloat) -> NSPoint {
                    var bounds = clip.bounds
                    let end = documentView.isFlipped ? clip.documentRect.maxY - bounds.height : clip.documentRect.minY
                    bounds.origin.y = end + (documentView.isFlipped ? -distance : distance)
                    return clip.constrainBoundsRect(bounds).origin
                }
                let distance: CGFloat = abs(before.y - target(0).y) > 1 ? 0 : 24
                let requested = target(distance)
                guard abs(before.y - requested.y) > 1 else { return loopState.input.reject("scrollNoRange") }
                // The native transcript distinguishes a live scroll from a programmatic
                // position change. Keep the exact offset even in an offscreen window.
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
                clip.scroll(to: requested)
                scrollView.reflectScrolledClipView(clip)
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
                guard abs(clip.bounds.origin.y - requested.y) <= 1 else { return loopState.input.reject("scrollNotApplied") }
                await harness.commitHostedLayout()
                let committedY = clip.bounds.origin.y
                guard vm.currentTabID == activePresentedTabID, scrollView.window === harness.window,
                      scrollView.documentView === documentView, abs(committedY - before.y) > 1,
                      abs(committedY - requested.y) <= 1 || abs(committedY - target(distance).y) <= 1
                else {
                    return loopState.input.reject("scrollTargetMissed")
                }
            }
            let observedAt = DispatchTime.now().uptimeNanoseconds
            loopState.input.latencies[action, default: []].append(Double(observedAt - arrivalNanos) / 1_000_000)
            loopState.input.waitBeforeDispatchMS[action, default: []].append(Double(dispatchNanos - arrivalNanos) / 1_000_000)
            loopState.input.dispatchToCommitMS[action, default: []].append(Double(observedAt - dispatchNanos) / 1_000_000)
        }

        private func watchStream(
            harness: ViewModelHarness,
            sessions: [AgentTabSession],
            loopState: HarnessLoopState
        ) -> Task<Void, Never> {
            Task { @MainActor in
                let recorder = harness.recorder
                var serial = recorder.nativeContentChangeSerial
                while !Task.isCancelled {
                    if !loopState.done { await recorder.waitForNativeContentChange(since: serial) }
                    let finalPass = loopState.done
                    serial = recorder.nativeContentChangeSerial
                    let epoch = loopState.visibility.count
                    if let idx = loopState.visibility.last?.index, loopState.nextUnscored < loopState.pendingArrivals.count {
                        await harness.commitHostedLayout()
                        if epoch == loopState.visibility.count, harness.viewModel.currentTabID == harness.tabIDs[idx],
                           let itemID = sessions[idx].items.last(where: { $0.kind == .assistant })?.id,
                           let watermark = recorder.highestCommittedDeltaIndex(for: itemID, sessionIndex: idx, in: harness.window)
                        {
                            loopState.witness(through: watermark, at: DispatchTime.now().uptimeNanoseconds)
                        }
                    }
                    if finalPass { break }
                }
            }
        }

        private func replayStream(
            harness: ViewModelHarness,
            sessions: [AgentTabSession],
            loopState: HarnessLoopState,
            pacer: BackgroundInputPacer,
            atMidpoint: (@MainActor @Sendable () -> Void)? = nil
        ) async {
            await Self.produceTicks(
                start: loopState.started, count: Self.totalDeltasPerSession,
                frequency: Self.deltasPerSecond, sessions: sessions.count
            ) { tick in
                loopState.record(tick)
                if tick.index == Self.totalDeltasPerSession / 2 { atMidpoint?() }
                for (session, payload) in zip(sessions, tick.payloads) {
                    harness.viewModel.streamRuntime.enqueueAssistantDelta(payload, session: session)
                }
            }
            // A terminal save cannot end the resource sample before the same fixed input
            // script has been serviced. Record the drain separately from delta admission.
            await pacer.drain()
            loopState.drained = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(loopState.input.total, Self.streamInputCount)
            XCTAssertFalse(loopState.isShowingCompanionTab)
        }

        private func finishHostedWitness(
            _ witnessTask: Task<Void, Never>,
            pacer: BackgroundInputPacer,
            loopState: HarnessLoopState,
            recorder: HostedRenderWitnessRecorder
        ) async {
            loopState.done = true
            recorder.signalWaiters()
            await pacer.drain()
            loopState.inputLagMS = pacer.lagMS
            await witnessTask.value
        }

        /// Counters cover the same interval as resource sampling. Duration maxima are
        /// the existing session-lifetime high-water marks and can include hydration.
        private struct StreamCounters {
            let perf: AgentTranscriptPerformanceSnapshot
            let flushes: UInt64

            @MainActor init(_ session: AgentTabSession) {
                perf = session.transcriptPerformanceSnapshot
                flushes = session.assistantDeltaFlushGeneration
            }

            func log(since before: Self, scenario: String, run: Int, slot: Int, visible: Int) {
                func ms(_ duration: Double?) -> String {
                    duration.map { String(format: "%.1f", $0) } ?? "nan"
                }
                let initial = before.perf
                let fields = [
                    "M10D_PERF scenario=\(scenario) run=\(run) slot=\(slot) visibleTicks=\(visible)",
                    "flushes=\(flushes - before.flushes) refreshReq=\(perf.refreshRequestCount - initial.refreshRequestCount)",
                    "coalesced=\(perf.refreshCoalescedCount - initial.refreshCoalescedCount)",
                    "incAttempt=\(perf.incrementalImportAttemptCount - initial.incrementalImportAttemptCount)",
                    "incOk=\(perf.incrementalImportSuccessCount - initial.incrementalImportSuccessCount)",
                    "incFall=\(perf.incrementalImportFallbackCount - initial.incrementalImportFallbackCount)",
                    "projBuilds=\(perf.projectionBuildCount - initial.projectionBuildCount)",
                    "projPublished=\(perf.projectionPublishCount - initial.projectionPublishCount)",
                    "projReuseOk=\(perf.projectionReuseSuccessCount - initial.projectionReuseSuccessCount)",
                    "projReuseFall=\(perf.projectionReuseFallbackCount - initial.projectionReuseFallbackCount)",
                    "maxImportMS=\(ms(perf.maxImportDurationMS)) maxSanitizeMS=\(ms(perf.maxSanitizeDurationMS))",
                    "maxProjMS=\(ms(perf.maxProjectionBuildDurationMS)) maxRefreshMS=\(ms(perf.maxRefreshTotalDurationMS))"
                ]
                print(fields.joined(separator: " "))
            }
        }

        private struct RunMetrics {
            let runIndex: Int
            let isWarmup: Bool
            var inputLatenciesMS: [Double] {
                input.all
            }

            let eventLatenciesMS: [Double]
            let loadCompletionMS: Double
            let busyReport: MainThreadResponsivenessProbe.Report
            let cpuSeconds: Double
            let input: InputSamples
            let visibleEventArrivals: Int
        }

        private static func logRun(_ scenario: String, _ metrics: RunMetrics) {
            XCTAssertGreaterThan(metrics.cpuSeconds, 0)
            XCTAssertGreaterThan(metrics.busyReport.peakRSS, 0)
            XCTAssertGreaterThan(metrics.busyReport.peakFootprint, 0)
            XCTAssertGreaterThan(metrics.busyReport.busyIntervalCount, 0)
            XCTAssertTrue(metrics.busyReport.schedulerDelayP95MS.isFinite)
            let inputP95 = percentile(metrics.inputLatenciesMS, 0.95)
            let eventP95 = percentile(metrics.eventLatenciesMS, 0.95)
            let peakMB = Double(metrics.busyReport.peakFootprint) / (1024.0 * 1024.0)
            let rssMB = Double(metrics.busyReport.peakRSS) / (1024.0 * 1024.0)
            print(
                String(
                    format: "M10D_RUN scenario=%@ run=%d warmup=%@ hostedInputCount=%d hostedInputP95MS=%.2f hostedEventCount=%d hostedEventP95MS=%.2f commits=T%d/S%d/B%d loadMS=%.2f maxBusyMS=%.2f cpuInLongestMS=%.2f maxBusyThreadCPUMS=%.2f busyOver250=%d cpuOver250=%d schedP95MS=%.2f schedMaxMS=%.2f cpuS=%.3f peakFootprintMiB=%.1f peakRSSMiB=%.1f",
                    scenario,
                    metrics.runIndex,
                    metrics.isWarmup ? "true" : "false",
                    metrics.inputLatenciesMS.count,
                    inputP95,
                    metrics.eventLatenciesMS.count,
                    eventP95,
                    metrics.input.latencies[.typing]?.count ?? 0,
                    metrics.input.latencies[.scroll]?.count ?? 0,
                    metrics.input.latencies[.tabSwitch]?.count ?? 0,
                    metrics.loadCompletionMS,
                    metrics.busyReport.maxBusyIntervalMS,
                    metrics.busyReport.cpuInLongestIntervalMS,
                    metrics.busyReport.maxBusyThreadCPUMS,
                    metrics.busyReport.busyIntervalsAtOrOver250MS,
                    metrics.busyReport.busyIntervalsWith250MSCPU,
                    metrics.busyReport.schedulerDelayP95MS,
                    metrics.busyReport.schedulerDelayMaxMS,
                    metrics.cpuSeconds,
                    peakMB,
                    rssMB
                )
            )
        }

        private static func logSummary(_ scenario: String, measured: [RunMetrics]) {
            let pooledInput = measured.flatMap(\.inputLatenciesMS)
            let pooledEvent = measured.flatMap(\.eventLatenciesMS)
            let pooledInputP95 = percentile(pooledInput, 0.95)
            let pooledEventP95 = percentile(pooledEvent, 0.95)
            let medianLoadMS = median(measured.map(\.loadCompletionMS))
            let maxBusyMS = measured.map(\.busyReport.maxBusyIntervalMS).max() ?? 0
            let totalBusyOver250 = measured.reduce(0) { $0 + $1.busyReport.busyIntervalsAtOrOver250MS }
            let maxSchedP95 = measured.map(\.busyReport.schedulerDelayP95MS).max() ?? 0
            let medianCPU = median(measured.map(\.cpuSeconds))
            let medianPeakMB = median(measured.map { Double($0.busyReport.peakFootprint) / (1024.0 * 1024.0) })
            let medianRSS = median(measured.map { Double($0.busyReport.peakRSS) / (1024.0 * 1024.0) })
            for action in InputAction.allCases {
                let attempts = measured.reduce(0) { $0 + ($1.input.attempts[action] ?? 0) }
                let scored = measured.flatMap { $0.input.latencies[action] ?? [] }
                let queued = measured.flatMap { $0.input.waitBeforeDispatchMS[action] ?? [] }
                let applied = measured.flatMap { $0.input.dispatchToCommitMS[action] ?? [] }
                let fields = [
                    "M10D_ACTION_SUMMARY scenario=\(scenario) action=\(action.rawValue) attempts=\(attempts) committed=\(scored.count)",
                    "p95MS=\(String(format: "%.2f", percentile(scored, 0.95)))",
                    "queueP95MS=\(String(format: "%.2f", percentile(queued, 0.95)))",
                    "dispatchToCommitP95MS=\(String(format: "%.2f", percentile(applied, 0.95)))"
                ]
                print(fields.joined(separator: " "))
            }
            // Missing arrivals can be the slowest. Bound the p95 from above by treating
            // every missed witness as slower than every measured one. Never impute zero.
            for (kind, observed, eligible) in [
                ("input", pooledInput, measured.reduce(0) { $0 + $1.input.total }),
                ("event", pooledEvent, measured.reduce(0) { $0 + $1.visibleEventArrivals })
            ] where eligible > 0 {
                let rank = Int(ceil(0.95 * Double(eligible)))
                let sorted = observed.sorted()
                let missing = eligible - observed.count
                let lower = rank > missing ? sorted[rank - missing - 1] : 0
                let upper = rank <= observed.count ? sorted[rank - 1] : Double.infinity
                let outcome = upper <= latencyBudgetMS ? "met" : (lower > latencyBudgetMS ? "missed" : "inconclusive")
                let fields = [
                    "M10D_COVERAGE_BOUND scenario=\(scenario) kind=\(kind) eligible=\(eligible) committed=\(observed.count)",
                    "lowerP95MS=\(String(format: "%.2f", lower)) upperP95MS=\(String(format: "%.2f", upper)) outcome=\(outcome)"
                ]
                print(fields.joined(separator: " "))
                if outcome == "inconclusive" {
                    XCTFail("\(scenario) lacks enough verified \(kind) commits to decide the 100 ms p95 budget")
                }
            }
            print(
                String(
                    format: "M10D_SUMMARY scenario=%@ runs=%d pooledHostedInputN=%d pooledHostedInputP95MS=%.2f pooledHostedEventN=%d pooledHostedEventP95MS=%.2f medianLoadMS=%.2f maxBusyMS=%.2f totalBusyOver250=%d maxSchedP95MS=%.2f medianCPUS=%.3f medianPeakFootprintMiB=%.1f medianPeakRSSMiB=%.1f",
                    scenario,
                    measured.count,
                    pooledInput.count,
                    pooledInputP95,
                    pooledEvent.count,
                    pooledEventP95,
                    medianLoadMS,
                    maxBusyMS,
                    totalBusyOver250,
                    maxSchedP95,
                    medianCPU,
                    medianPeakMB,
                    medianRSS
                )
            )
        }

        /// Exercise the actual editor and transcript without a 30-second replay.
        func testHostedInputWitnessVerifiesEditorScrollAndTabBinding() async throws {
            try requireOptIn()
            let recorder = HostedRenderWitnessRecorder()
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            defer { AgentTranscriptTailRenderProbe.sink = nil }
            let seed = Self.makeSavedCompactedSession(turnCount: 12, sessionID: UUID(), name: "Witness fixture")
            let harness = try await makeViewModelHarness(
                storageDir: makeTempDirectory("Witness"), sessionCount: 1, seedSessions: [seed], recorder: recorder
            )
            let tabID = harness.tabIDs[0]
            let session = await harness.viewModel.ensureSessionReady(tabID: tabID)
            harness.viewModel.syncTranscriptUIState()
            let realized = await harness.awaitHostedTranscriptRealization()
            XCTAssertTrue(realized)
            XCTAssertNil(harness.composer(for: Self.companionTabID))
            let state = HarnessLoopState()
            for step in 0 ... 5 {
                if step == 1 || step == 3 {
                    let settled = try await harness.awaitStableViewportForControl()
                    XCTAssertTrue(settled, "The control needs a stationary scrollable transcript")
                }
                await performHostedInputStep(
                    step: step, arrivalNanos: DispatchTime.now().uptimeNanoseconds,
                    harness: harness, tabID: tabID, companionTabID: Self.companionTabID,
                    tabSwitchPeriod: 5, loopState: state
                )
                if step == 1 || step == 3 {
                    let document = recorder.transcriptScrollView(in: harness.window)?.documentView as? AppKitTranscriptDocumentView
                    XCTAssertEqual(document?.followState.isFollowingLiveBottom, step == 3, "Scrolling up must detach and returning to the bottom must resume following")
                }
                if step == 4 {
                    XCTAssertEqual(harness.composer(for: Self.companionTabID)?.string, "m10d-companion")
                    XCTAssertNil(harness.composer(for: tabID))
                }
            }
            XCTAssertEqual(harness.composer(for: tabID)?.string, "m10d-input-2")
            XCTAssertEqual(state.input.rejections, [:])
            XCTAssertEqual(state.typingCommits, 2)
            XCTAssertEqual(state.scrollCommits, 2)
            XCTAssertEqual(state.tabSwitchCommits, 2)

            // Check that a single coalesced native transcript update really covers the
            // preceding deltas. A working composer alone says nothing about this probe.
            session.runState = .running
            let runID = UUID()
            session.installRunID(runID)
            let ownership = session.beginRunAttempt(source: "m10d.witness")
            session.appendItem(.user("Witness", sequenceIndex: session.nextSequenceIndex))
            let witness = watchStream(harness: harness, sessions: [session], loopState: state)
            for index in 0 ..< 3 {
                let arrival = DispatchTime.now().uptimeNanoseconds
                let delta = Self.fixedDeltaPayload(sessionIndex: 0, deltaIndex: index)
                state.record(ReplayTick(index: index, target: arrival, arrival: arrival, payloads: [delta]))
                harness.viewModel.streamRuntime.enqueueAssistantDelta(delta, session: session)
            }
            guard await harness.finishReplay(session, runID: runID, ownership: ownership) else {
                state.done = true
                recorder.signalWaiters()
                await witness.value
                await harness.teardown()
                return XCTFail("The control lost the active run during terminal preparation")
            }
            XCTAssertEqual(session.runState, .completed)
            XCTAssertNil(session.activeRunOwnership)
            let final = await harness.awaitFinalWatermark(
                itemID: session.items.last(where: { $0.kind == .assistant })?.id, sessionIndex: 0, deltaIndex: 2
            )
            state.done = true
            recorder.signalWaiters()
            await witness.value
            XCTAssertTrue(final)
            XCTAssertEqual(state.eventLatenciesMS.count, 3)
            session.saveDebounceTask?.cancel()
            await harness.viewModel.persistenceRuntime.waitForInFlightSave(sessionID: seed.id)
            let result = await harness.viewModel.persistenceRuntime.flushSaveRequired(for: tabID, workspaceID: harness.workspace.id)
            if case let .failure(error) = result { XCTFail("Control save failed: \(error.message)") }
            try await verifyReplay(session, seed: seed, index: 0, request: "Witness", workspace: harness.workspace, count: 3)
            await harness.teardown()
        }

        func testHostedInputWitnessRejectsRunReplacementDuringTerminalPreparation() async throws {
            try requireOptIn()
            let seed = Self.makeSavedCompactedSession(turnCount: 12, sessionID: UUID(), name: "Terminal fixture")
            let harness = try await makeViewModelHarness(
                storageDir: makeTempDirectory("Terminal"), sessionCount: 1, seedSessions: [seed], recorder: HostedRenderWitnessRecorder()
            )
            let tabID = harness.tabIDs[0]
            let session = await harness.viewModel.ensureSessionReady(tabID: tabID)
            await session.derivedTranscriptRefreshTask?.value
            session.runState = .running
            let runID = UUID()
            session.installRunID(runID)
            let ownership = session.beginRunAttempt(source: "m10d.terminal")
            let replacement = UUID()
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: tabID) { isMain in
                XCTAssertFalse(isMain)
                await MainActor.run { session.installRunID(replacement) }
            }
            let published = await harness.finishReplay(session, runID: runID, ownership: ownership)
            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: tabID, nil)

            XCTAssertEqual(session.runID, replacement, "The replay must use the runtime's off-main terminal preparation")
            XCTAssertFalse(published)
            XCTAssertEqual(session.runState, .running)
            XCTAssertEqual(session.activeRunOwnership, ownership)

            // A retry can keep the same run ID while changing attempts before the drain.
            let superseded = session.beginRunAttempt(source: "m10d.superseded")
            let successor = session.beginRunAttempt(source: "m10d.successor")
            session.pendingAssistantDelta = "Successor text"
            let stale = await harness.finishReplay(session, runID: replacement, ownership: superseded)
            XCTAssertFalse(stale)
            XCTAssertEqual(session.runID, replacement)
            XCTAssertEqual(session.activeRunOwnership, successor)
            XCTAssertEqual(session.pendingAssistantDelta, "Successor text")
            XCTAssertEqual(session.runState, .running)
            await harness.teardown()
        }

        func testHostedInputWitnessReadsTheLastCompleteWatermarkForItsSession() {
            func read(_ text: String) -> Int? {
                HostedRenderWitnessRecorder.parseLastDeltaIndex(in: text, sessionIndex: 2)
            }

            XCTAssertEqual(read("[S2-D0042]"), 42)
            XCTAssertNil(read("[S2-D0042"))
            XCTAssertNil(read("[S1-D0042] [S2-D0x43]"))
            XCTAssertEqual(read("[S2-D0042] [S2-D0043] [S3-D0044] [S2-D0045"), 43)

            let boundary = "[S2-D0042]" + String(repeating: "é", count: 251)
            XCTAssertEqual(read("prior" + boundary), 42)
            XCTAssertNil(read(boundary + "x"))
        }

        func testDelayedWatermarkCannotScoreAnEarlierTabVisit() {
            let state = HarnessLoopState()
            state.record(ReplayTick(index: 1, target: 1, arrival: 1, payloads: []))
            state.selectStream(1)
            state.selectStream(0)
            // This event reached the producer before either switch but missed admission.
            state.record(ReplayTick(index: 2, target: 2, arrival: 2, payloads: []))
            let now = DispatchTime.now().uptimeNanoseconds
            state.record(ReplayTick(index: 3, target: now, arrival: now, payloads: []))
            state.witness(through: 3, at: now + 12_000_000)
            state.witness(through: 3, at: now + 20_000_000)
            XCTAssertEqual(state.visibleEventArrivals, 3)
            XCTAssertEqual(state.pendingAtSwitch, 1)
            XCTAssertEqual(state.admittedAfterSwitch, 1)
            XCTAssertEqual(state.eventLatenciesMS, [12])
            XCTAssertTrue(Self.percentile(state.input.all, 0.95).isNaN)
        }

        func testReplayCatchUpPreservesEveryTickAndInputInOrder() async throws {
            try requireOptIn()
            // Every deadline has already elapsed. No clock race or real-time waits are
            // needed to force backlog on both independent producers.
            let start = DispatchTime.now().uptimeNanoseconds - 1_000_000_000
            let pacer = BackgroundInputPacer()
            var steps: [Int] = []
            pacer.start(at: start, intervalMS: 100, count: 6) { step, _ in
                steps.append(step)
                await Task.yield()
            }
            var ticks: [ReplayTick] = []
            await Self.produceTicks(start: start, count: 60, frequency: 100, sessions: 4) { ticks.append($0) }
            await pacer.drain()
            XCTAssertEqual(steps, Array(0 ..< 6))
            XCTAssertEqual(ticks.map(\.index), Array(0 ..< 60))
            XCTAssertEqual(ticks.last?.target, start + 590_000_000)
            for tick in ticks {
                XCTAssertEqual(tick.payloads, (0 ..< 4).map { Self.fixedDeltaPayload(sessionIndex: $0, deltaIndex: tick.index) })
            }
        }

        // MARK: - Scenario 1: Large saved transcript (1,000-turn fixture)

        /// A scroll requires a document. Preserve its arrival and the ordered backlog
        /// while the first layout is pending, then drain before teardown.
        private func restoreWithInput(
            _ harness: ViewModelHarness, state: HarnessLoopState
        ) async -> (session: AgentTabSession, realized: Bool, readyMS: Double, loadMS: Double, busyTicks: Int) {
            let tabID = harness.tabIDs[0]
            state.isShowingCompanionTab = false
            let pacer = BackgroundInputPacer()
            let start = DispatchTime.now().uptimeNanoseconds
            let activation = Task { @MainActor in
                harness.viewModel.setAgentModeActive(true)
                let session = await harness.viewModel.ensureSessionReady(tabID: tabID)
                let ready = DispatchTime.now().uptimeNanoseconds
                harness.viewModel.syncTranscriptUIState()
                let realized = await harness.awaitHostedTranscriptRealization()
                let end = DispatchTime.now().uptimeNanoseconds
                return (session, realized, Double(ready - start) / 1_000_000, Double(end - start) / 1_000_000)
            }
            pacer.start(at: start, intervalMS: 50, count: Self.restoreInputsPerVisit) { step, arrival in
                if step == 1 { _ = await activation.value }
                await self.performHostedInputStep(
                    step: step, arrivalNanos: arrival, harness: harness, tabID: tabID,
                    companionTabID: Self.companionTabID, tabSwitchPeriod: 20, loopState: state
                )
            }
            let (session, realized, readyMS, loadMS) = await activation.value
            await pacer.drain()
            state.inputLagMS += pacer.lagMS
            return (session, realized, readyMS, loadMS, pacer.inputPacerBusyTicks)
        }

        func testScenario1LargeSavedTranscript1000Turns() async throws {
            try requireOptIn()
            let seedSessionID = try XCTUnwrap(UUID(uuidString: "10000000-0000-4000-8000-000000000001"))
            let seedSession = Self.makeSavedCompactedSession(
                turnCount: 1000,
                sessionID: seedSessionID,
                name: "M10D 1000-turn session"
            )
            XCTAssertEqual(seedSession.transcript?.turns.count, 1000)
            Self.releaseFreedMallocPagesOutsideTiming()

            let recorder = HostedRenderWitnessRecorder()
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            defer { AgentTranscriptTailRenderProbe.sink = nil }

            var measured: [RunMetrics] = []
            for run in 0 ..< (Self.warmupRuns + Self.measuredRuns) {
                let isWarmup = run < Self.warmupRuns
                let dir = try makeTempDirectory("S1-\(run)")
                let runSession = Self.makeRunSession(from: seedSession, run: run, slot: 1)
                let harness = try await makeViewModelHarness(
                    storageDir: dir,
                    sessionCount: 1,
                    seedSessions: [runSession],
                    activateImmediately: false,
                    recorder: recorder
                )
                let loopState = HarnessLoopState()
                let probe = MainThreadResponsivenessProbe()
                let cpuStart = Self.currentProcessCPUSeconds()
                probe.start()

                let initial = await restoreWithInput(harness, state: loopState)
                let restoredTurnCount = initial.session.transcript.turns.count
                let restoredTurnIDs = initial.session.transcript.turns.map(\.id)
                let restoredHasWorkingBlocks = !initial.session.transcriptProjection.workingBlocks.isEmpty
                let restoredHasArchivedBlocks = !initial.session.archivedTranscriptSnapshot.blocks.isEmpty
                let originalBinding = initial.session.persistentSessionBindingIdentity

                // Count the unattached interval independently. No queued input from the
                // first host may be silently discarded or applied to its replacement.
                let detachedPacer = BackgroundInputPacer()
                detachedPacer.start(at: DispatchTime.now().uptimeNanoseconds, intervalMS: 50, count: nil) { _, _ in
                    loopState.detachedInputTicks += 1
                }
                await harness.teardown()
                let reattached = try await makeViewModelHarness(
                    storageDir: dir,
                    sessionCount: 1,
                    seedSessions: [runSession],
                    persistSeeds: false,
                    activateImmediately: false,
                    workspaceID: harness.workspace.id,
                    existingTabIDs: harness.tabIDs,
                    recorder: recorder
                )
                await detachedPacer.drain(stopDetachedTicks: true)
                let second = await restoreWithInput(reattached, state: loopState)
                let reattachedTurnCount = second.session.transcript.turns.count
                let reattachedHasWorkingBlocks = !second.session.transcriptProjection.workingBlocks.isEmpty
                let reattachedSessionID = second.session.activeAgentSessionID
                let report = probe.stop()
                let cpuSeconds = Self.currentProcessCPUSeconds() - cpuStart

                let expectedIDs = try XCTUnwrap(runSession.transcript).turns.map(\.id)
                XCTAssertTrue(restoredTurnIDs == expectedIDs, "First host changed the saved turn order")
                XCTAssertTrue(second.session.transcript.turns.map(\.id) == expectedIDs, "Reattachment changed the saved turn order")
                await reattached.teardown()
                Self.releaseFreedMallocPagesOutsideTiming()

                loopState.logWitnessCoverage(scenario: "scenario1_large_saved_1000", run: run, pacerBusyTicks: initial.busyTicks + second.busyTicks)
                XCTAssertEqual(loopState.input.total, 2 * Self.restoreInputsPerVisit)
                XCTAssertEqual(restoredTurnCount, 1000)
                XCTAssertTrue(restoredHasWorkingBlocks)
                XCTAssertTrue(restoredHasArchivedBlocks)
                XCTAssertTrue(initial.realized, "Scenario 1 must realize restored transcript views in the hosted NSWindow")
                XCTAssertEqual(reattachedTurnCount, 1000)
                XCTAssertTrue(reattachedHasWorkingBlocks)
                XCTAssertNotNil(originalBinding)
                XCTAssertEqual(reattachedSessionID, runSession.id)
                print(String(
                    format: "M10D_RESTORE scenario=scenario1_large_saved_1000 run=%d readyMS=%.2f reattachReadyMS=%.2f reattachMS=%.2f",
                    run, initial.readyMS, second.readyMS, second.loadMS
                ))
                XCTAssertTrue(second.realized, "Scenario 1 reattached host must realize transcript views in its NSWindow")
                XCTAssertGreaterThan(loopState.typingCommits, 0, "Scenario 1 must witness hosted typing commits")
                XCTAssertGreaterThan(loopState.scrollCommits, 0, "Scenario 1 must witness hosted scroll commits")
                XCTAssertGreaterThan(loopState.tabSwitchCommits, 0, "Scenario 1 must witness hosted tab-switch commits")

                let metrics = RunMetrics(
                    runIndex: run,
                    isWarmup: isWarmup,
                    eventLatenciesMS: [],
                    loadCompletionMS: initial.loadMS,
                    busyReport: report,
                    cpuSeconds: cpuSeconds,
                    input: loopState.input,
                    visibleEventArrivals: loopState.visibleEventArrivals
                )
                Self.logRun("scenario1_large_saved_1000", metrics)
                if !isWarmup { measured.append(metrics) }
            }

            Self.logSummary("scenario1_large_saved_1000", measured: measured)
            let pooledInputP95 = Self.percentile(measured.flatMap(\.inputLatenciesMS), 0.95)
            let busyOver250 = measured.reduce(0) { $0 + $1.busyReport.busyIntervalsAtOrOver250MS }
            XCTAssertLessThanOrEqual(pooledInputP95, Self.latencyBudgetMS, "Scenario 1 hosted input-to-commit p95 exceeded 100ms")
            XCTAssertEqual(busyOver250, 0, "Scenario 1 had uninterrupted main-thread busy interval >= 250ms")
        }

        // MARK: - Scenario 2: Single active stream (300-turn start, 100 deltas/s x 30s)

        func testScenario2SingleActiveStream300Turns30s() async throws {
            try requireOptIn()
            let seedSessionID = try XCTUnwrap(UUID(uuidString: "20000000-0000-4000-8000-000000000001"))
            let seedSession = Self.makeSavedCompactedSession(
                turnCount: 300,
                sessionID: seedSessionID,
                name: "M10D 300-turn stream"
            )
            XCTAssertEqual(seedSession.transcript?.turns.count, 300)
            Self.releaseFreedMallocPagesOutsideTiming()

            let recorder = HostedRenderWitnessRecorder()
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            defer { AgentTranscriptTailRenderProbe.sink = nil }

            var measured: [RunMetrics] = []
            for run in 0 ..< (Self.warmupRuns + Self.measuredRuns) {
                let isWarmup = run < Self.warmupRuns
                let dir = try makeTempDirectory("S2-\(run)")
                let runSession = Self.makeRunSession(from: seedSession, run: run, slot: 2)
                let harness = try await makeViewModelHarness(
                    storageDir: dir,
                    sessionCount: 1,
                    seedSessions: [runSession],
                    recorder: recorder
                )
                let session = await harness.viewModel.ensureSessionReady(tabID: harness.tabIDs[0])
                XCTAssertEqual(session.transcript.turns.count, 300)
                guard session.transcript.turns.count == 300 else {
                    await harness.teardown()
                    return
                }
                harness.viewModel.syncTranscriptUIState()
                await harness.commitHostedLayout()
                let companionTabID = Self.companionTabID

                let loopState = HarnessLoopState()
                let probe = MainThreadResponsivenessProbe()
                let pacer = BackgroundInputPacer()
                session.runState = .running
                let runID = UUID()
                session.installRunID(runID)
                let ownership = session.beginRunAttempt(source: "m10d.scenario2")
                let request = "Stream 3000 fixed 128-byte deltas"
                session.appendItem(.user(request, sequenceIndex: session.nextSequenceIndex))

                let before = StreamCounters(session)
                let cpuStart = Self.currentProcessCPUSeconds()
                probe.start()
                loopState.started = DispatchTime.now().uptimeNanoseconds
                pacer.start(at: loopState.started, intervalMS: 100, count: Self.streamInputCount) { step, arrivalNanos in
                    await self.performHostedInputStep(
                        step: step,
                        arrivalNanos: arrivalNanos,
                        harness: harness,
                        tabID: harness.tabIDs[0],
                        companionTabID: companionTabID,
                        tabSwitchPeriod: 40,
                        loopState: loopState
                    )
                }

                let witnessTask = watchStream(harness: harness, sessions: [session], loopState: loopState)
                await replayStream(harness: harness, sessions: [session], loopState: loopState, pacer: pacer)

                // Terminal completion and durable save.
                guard await harness.finishReplay(session, runID: runID, ownership: ownership) else {
                    await finishHostedWitness(witnessTask, pacer: pacer, loopState: loopState, recorder: recorder)
                    _ = probe.stop()
                    await harness.teardown()
                    return XCTFail("The replay lost the active run during terminal preparation")
                }
                session.saveDebounceTask?.cancel()
                await harness.viewModel.persistenceRuntime.waitForInFlightSave(sessionID: runSession.id)

                loopState.saveStarted = DispatchTime.now().uptimeNanoseconds
                let saveResult = await harness.viewModel.persistenceRuntime.flushSaveRequired(
                    for: harness.tabIDs[0],
                    workspaceID: harness.workspace.id
                )

                // Stop resource accounting at durable settlement, before waiting for the final layout.
                loopState.settled = DispatchTime.now().uptimeNanoseconds
                let cpuSeconds = Self.currentProcessCPUSeconds() - cpuStart
                let report = probe.stop()
                let after = StreamCounters(session)
                let finalWatermarkCommitted = await harness.awaitFinalWatermark(
                    itemID: session.items.last(where: { $0.kind == .assistant })?.id,
                    sessionIndex: 0,
                    deltaIndex: Self.totalDeltasPerSession - 1
                )
                await finishHostedWitness(witnessTask, pacer: pacer, loopState: loopState, recorder: recorder)
                if case let .failure(error) = saveResult {
                    await harness.teardown()
                    return XCTFail("Expected saved result in Scenario 2, got failure: \(error.message)")
                }
                after.log(since: before, scenario: "scenario2_single_stream_30s", run: run, slot: 0, visible: loopState.visibleBySession[0] ?? 0)

                loopState.logWitnessCoverage(scenario: "scenario2_single_stream_30s", run: run, pacerBusyTicks: pacer.inputPacerBusyTicks)
                XCTAssertTrue(finalWatermarkCommitted, "Scenario 2 final watermark did not commit within five seconds")
                // Report the eligible and unwitnessed arrivals alongside sampled latency.
                XCTAssertGreaterThan(
                    loopState.eventLatenciesMS.count,
                    Self.totalDeltasPerSession / 2,
                    "Hosted view must commit streamed delta watermarks in Scenario 2"
                )
                XCTAssertGreaterThan(loopState.typingCommits, 0)
                XCTAssertGreaterThan(loopState.scrollCommits, 0)
                XCTAssertGreaterThan(loopState.tabSwitchCommits, 0)

                XCTAssertEqual(loopState.admissionMS.count, Self.totalDeltasPerSession)
                try await verifyReplay(
                    session, seed: runSession, index: 0, request: request, workspace: harness.workspace, count: Self.totalDeltasPerSession
                )
                await harness.teardown()
                Self.releaseFreedMallocPagesOutsideTiming()

                let metrics = RunMetrics(
                    runIndex: run,
                    isWarmup: isWarmup,
                    eventLatenciesMS: loopState.eventLatenciesMS,
                    loadCompletionMS: 0,
                    busyReport: report,
                    cpuSeconds: cpuSeconds,
                    input: loopState.input,
                    visibleEventArrivals: loopState.visibleEventArrivals
                )
                Self.logRun("scenario2_single_stream_30s", metrics)
                if !isWarmup { measured.append(metrics) }
            }

            Self.logSummary("scenario2_single_stream_30s", measured: measured)
            let pooledInputP95 = Self.percentile(measured.flatMap(\.inputLatenciesMS), 0.95)
            let pooledEventP95 = Self.percentile(measured.flatMap(\.eventLatenciesMS), 0.95)
            let busyOver250 = measured.reduce(0) { $0 + $1.busyReport.busyIntervalsAtOrOver250MS }
            XCTAssertLessThanOrEqual(pooledInputP95, Self.latencyBudgetMS, "Scenario 2 hosted input-to-commit p95 exceeded 100ms")
            XCTAssertLessThanOrEqual(pooledEventP95, Self.latencyBudgetMS, "Scenario 2 hosted event-to-commit p95 exceeded 100ms")
            XCTAssertEqual(busyOver250, 0, "Scenario 2 had uninterrupted main-thread busy interval >= 250ms")
        }

        // MARK: - Scenario 3A & 3B: Concurrent streams (4 x 300-turn x 100 deltas/s x 30s)

        func testScenario3ConcurrentStreamsRetainedAndLifetime() async throws {
            try requireOptIn()
            try await runScenario3(scenarioLabel: "scenario3a_concurrent_retained", exerciseLifetimeAndDelay: false)
            try await runScenario3(scenarioLabel: "scenario3b_concurrent_lifetime", exerciseLifetimeAndDelay: true)
        }

        private func runScenario3(scenarioLabel: String, exerciseLifetimeAndDelay: Bool) async throws {
            let sessionCount = 4
            let seedIDs = try (0 ..< sessionCount).map {
                try XCTUnwrap(UUID(uuidString: String(format: "30000000-0000-4000-8000-00000000000%d", $0 + 1)))
            }
            let baseSeed = Self.makeSavedCompactedSession(
                turnCount: 300,
                sessionID: seedIDs[0],
                name: "M10D Concurrent 0"
            )
            let seedSessions = seedIDs.enumerated().map { idx, id in
                AgentSession(id: id, name: "M10D Concurrent \(idx)", transcript: baseSeed.transcript)
            }
            Self.releaseFreedMallocPagesOutsideTiming()

            let recorder = HostedRenderWitnessRecorder()
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            defer { AgentTranscriptTailRenderProbe.sink = nil }

            var measured: [RunMetrics] = []
            for run in 0 ..< (Self.warmupRuns + Self.measuredRuns) {
                let isWarmup = run < Self.warmupRuns
                let dir = try makeTempDirectory("\(scenarioLabel)-\(run)")
                let runSeeds = (0 ..< sessionCount).map { idx in
                    Self.makeRunSession(from: seedSessions[idx], run: run, slot: (exerciseLifetimeAndDelay ? 20 : 10) + idx)
                }
                let runSeedIDs = runSeeds.map(\.id)
                let harness = try await makeViewModelHarness(
                    storageDir: dir,
                    sessionCount: sessionCount,
                    seedSessions: runSeeds,
                    recorder: recorder
                )
                var loaded: [AgentTabSession] = []
                for idx in 0 ..< sessionCount {
                    let s = await harness.viewModel.ensureSessionReady(tabID: harness.tabIDs[idx])
                    XCTAssertEqual(s.transcript.turns.count, 300)
                    loaded.append(s)
                }
                let sessions = loaded
                harness.promptManager.setActiveComposeTabID(harness.tabIDs[0])
                harness.viewModel.syncTranscriptUIState()
                await harness.commitHostedLayout()

                // Inject a deterministic 1.0s save suspension on session #1 during the terminal save phase.
                let delayedSessionID = runSeedIDs[1]
                let saveDelayEntered = TestReleaseFence(name: "m10d-s3-save-delay-\(run)")
                @MainActor final class SaveDelay {
                    var armed = false
                    var start: UInt64?
                    var release: Task<UInt64, Never>?
                    var saved: [UUID: UInt64] = [:]
                }
                let saveDelay = SaveDelay()
                if exerciseLifetimeAndDelay {
                    let workspace = harness.workspace
                    harness.viewModel.test_setAgentSessionSaver { sessionPayload, _, _ in
                        let isArmed = saveDelay.armed
                        if isArmed, sessionPayload.id == delayedSessionID {
                            if saveDelay.start == nil {
                                saveDelay.start = DispatchTime.now().uptimeNanoseconds
                                let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                                // Start the hold at the actual write, independent of the driver's
                                // chance to run and independent of the other three saves.
                                saveDelay.release = Task.detached {
                                    try? await ContinuousClock().sleep(until: deadline, tolerance: .zero)
                                    let end = DispatchTime.now().uptimeNanoseconds
                                    saveDelayEntered.release()
                                    return end
                                }
                            }
                            await saveDelayEntered.enterAndWait()
                        }
                        let savedURL = try await AgentSessionDataService.shared.saveAgentSession(
                            sessionPayload,
                            for: workspace,
                            preparation: .alreadyCanonicalTranscript
                        )
                        if isArmed, saveDelay.saved[sessionPayload.id] == nil {
                            saveDelay.saved[sessionPayload.id] = DispatchTime.now().uptimeNanoseconds
                        }
                        return savedURL
                    }
                }

                let loopState = HarnessLoopState()
                let probe = MainThreadResponsivenessProbe()
                let pacer = BackgroundInputPacer()
                var originalRuns: [(id: UUID, ownership: AgentRunOwnership)] = []
                for (idx, session) in sessions.enumerated() {
                    session.runState = .running
                    let runID = UUID()
                    session.installRunID(runID)
                    let attempt = session.beginRunAttempt(source: "m10d.scenario3.\(idx)")
                    originalRuns.append((runID, attempt))
                    session.appendItem(.user("Concurrent stream \(idx)", sequenceIndex: session.nextSequenceIndex))
                }

                let startingCounters = sessions.map { StreamCounters($0) }
                let cpuStart = Self.currentProcessCPUSeconds()
                probe.start()
                loopState.started = DispatchTime.now().uptimeNanoseconds
                let driveInput: @MainActor (Int, UInt64) async -> Void = { step, arrivalNanos in
                    let visibleTabID = harness.tabIDs[loopState.visibleIndex]
                    let otherTabID = harness.tabIDs[(loopState.visibleIndex + 1) % sessionCount]
                    let rotateAction: (() -> UUID)? = if exerciseLifetimeAndDelay {
                        {
                            loopState.visibleIndex = (loopState.visibleIndex + 1) % sessionCount
                            return harness.tabIDs[loopState.visibleIndex]
                        }
                    } else {
                        nil
                    }
                    await self.performHostedInputStep(
                        step: step,
                        arrivalNanos: arrivalNanos,
                        harness: harness,
                        tabID: visibleTabID,
                        companionTabID: otherTabID,
                        tabSwitchPeriod: 40,
                        rotateTabAction: rotateAction,
                        loopState: loopState
                    )
                }

                pacer.start(at: loopState.started, intervalMS: 100, count: Self.streamInputCount, handler: driveInput)
                let witnessTask = watchStream(harness: harness, sessions: sessions, loopState: loopState)
                await replayStream(harness: harness, sessions: sessions, loopState: loopState, pacer: pacer) {
                    guard exerciseLifetimeAndDelay else { return }
                    let before = harness.viewModel.runPresentationAttachments
                    loopState.selectStream(nil)
                    harness.viewModel.detachRunPresentation()
                    let detached = harness.viewModel.runPresentationAttachments.isEmpty
                    harness.viewModel.synchronizeRunPresentationAttachments(previous: [:])
                    harness.promptManager.setActiveComposeTabID(harness.tabIDs[loopState.visibleIndex])
                    loopState.selectStream(loopState.visibleIndex)
                    let after = harness.viewModel.runPresentationAttachments
                    XCTAssertTrue(detached)
                    for session in sessions {
                        let key = ObjectIdentifier(session)
                        XCTAssertNotNil(before[key])
                        XCTAssertNotNil(after[key])
                        XCTAssertNotEqual(before[key], after[key])
                    }
                    harness.viewModel.syncTranscriptUIState()
                }

                if exerciseLifetimeAndDelay { await harness.commitHostedLayout() }
                for (idx, session) in sessions.enumerated() {
                    let run = originalRuns[idx]
                    XCTAssertEqual(session.runID, run.id)
                    XCTAssertEqual(session.activeRunOwnership, run.ownership)
                    guard await harness.finishReplay(session, runID: run.id, ownership: run.ownership) else {
                        await finishHostedWitness(witnessTask, pacer: pacer, loopState: loopState, recorder: recorder)
                        _ = probe.stop()
                        await harness.teardown()
                        return XCTFail("The replay lost the active run during terminal preparation")
                    }
                    session.saveDebounceTask?.cancel()
                    await harness.viewModel.persistenceRuntime.waitForInFlightSave(sessionID: runSeedIDs[idx])
                }

                loopState.saveStarted = DispatchTime.now().uptimeNanoseconds
                if exerciseLifetimeAndDelay {
                    saveDelay.armed = true
                    let delayedSaveTask = Task { @MainActor in
                        await harness.viewModel.persistenceRuntime.flushSaveRequired(
                            for: harness.tabIDs[1],
                            workspaceID: harness.workspace.id
                        )
                    }
                    let entered = await saveDelayEntered.waitUntilEntered(timeout: 5)
                    XCTAssertTrue(entered)
                    if let start = saveDelay.start {
                        pacer.start(at: start, intervalMS: 100, count: 10) { step, arrival in
                            await driveInput(Self.streamInputCount + step, arrival)
                        }
                    } else {
                        saveDelayEntered.release()
                    }
                    // Start all three before awaiting any of them. Serializing them in the
                    // test would charge a slow first write to both independent siblings.
                    let independentIndices = [0, 2, 3]
                    let independent = independentIndices.map { idx in
                        Task { @MainActor in
                            await harness.viewModel.persistenceRuntime.flushSaveRequired(
                                for: harness.tabIDs[idx],
                                workspaceID: harness.workspace.id
                            )
                        }
                    }
                    for (idx, task) in zip(independentIndices, independent) {
                        if case let .failure(error) = await task.value {
                            XCTFail("Independent session \(idx) failed to save: \(error.message)")
                        }
                    }
                    let delayedRes = await delayedSaveTask.value
                    if case let .failure(error) = delayedRes {
                        await finishHostedWitness(witnessTask, pacer: pacer, loopState: loopState, recorder: recorder)
                        _ = probe.stop()
                        await harness.teardown()
                        return XCTFail("Suspended session 1 failed to settle after release: \(error.message)")
                    }
                } else {
                    for idx in 0 ..< sessionCount {
                        let res = await harness.viewModel.persistenceRuntime.flushSaveRequired(
                            for: harness.tabIDs[idx],
                            workspaceID: harness.workspace.id
                        )
                        if case let .failure(error) = res {
                            await finishHostedWitness(witnessTask, pacer: pacer, loopState: loopState, recorder: recorder)
                            _ = probe.stop()
                            await harness.teardown()
                            return XCTFail("Session \(idx) failed to save: \(error.message)")
                        }
                    }
                }

                let finalVisibleIdx = loopState.visibleIndex
                // Stop resource accounting at durable settlement, before waiting for the final layout.
                loopState.settled = DispatchTime.now().uptimeNanoseconds
                let cpuSeconds = Self.currentProcessCPUSeconds() - cpuStart
                let report = probe.stop()
                let endingCounters = sessions.map { StreamCounters($0) }
                let finalWatermarkCommitted = await harness.awaitFinalWatermark(
                    itemID: sessions[finalVisibleIdx].items.last(where: { $0.kind == .assistant })?.id,
                    sessionIndex: finalVisibleIdx,
                    deltaIndex: Self.totalDeltasPerSession - 1
                )
                await finishHostedWitness(witnessTask, pacer: pacer, loopState: loopState, recorder: recorder)
                if exerciseLifetimeAndDelay {
                    XCTAssertEqual(loopState.input.total, Self.streamInputCount + 10)
                    let start = try XCTUnwrap(saveDelay.start)
                    let release = try XCTUnwrap(saveDelay.release)
                    let end = await release.value
                    XCTAssertGreaterThanOrEqual(end - start, 1_000_000_000)
                    var fields = ["M10D_SAVE scenario=\(scenarioLabel) run=\(run)", "holdMS=\(String(format: "%.2f", Double(end - start) / 1_000_000))"]
                    for (idx, id) in runSeedIDs.enumerated() {
                        let saved = try XCTUnwrap(saveDelay.saved[id])
                        fields.append("session\(idx)MS=\(String(format: "%.2f", Double(saved - start) / 1_000_000))")
                        if id == delayedSessionID {
                            XCTAssertGreaterThanOrEqual(saved, end)
                        } else {
                            XCTAssertLessThan(saved, start + 1_000_000_000, "Independent session \(idx) missed the one-second save deadline")
                        }
                    }
                    print(fields.joined(separator: " "))
                }
                loopState.logWitnessCoverage(scenario: scenarioLabel, run: run, pacerBusyTicks: pacer.inputPacerBusyTicks)
                XCTAssertTrue(finalWatermarkCommitted, "\(scenarioLabel) final watermark did not commit within five seconds")
                XCTAssertGreaterThan(loopState.eventLatenciesMS.count, 0, "\(scenarioLabel) must score hosted event commits")
                XCTAssertGreaterThan(loopState.typingCommits, 0)
                XCTAssertGreaterThan(loopState.scrollCommits, 0)
                XCTAssertGreaterThan(loopState.tabSwitchCommits, 0)

                // A matching byte count and terminal watermark alone can hide duplicated or reordered deltas.
                XCTAssertEqual(loopState.admissionMS.count, Self.totalDeltasPerSession)
                for idx in 0 ..< sessionCount {
                    endingCounters[idx].log(
                        since: startingCounters[idx], scenario: scenarioLabel, run: run, slot: idx, visible: loopState.visibleBySession[idx] ?? 0
                    )
                    try await verifyReplay(
                        sessions[idx], seed: runSeeds[idx], index: idx, request: "Concurrent stream \(idx)",
                        workspace: harness.workspace, count: Self.totalDeltasPerSession
                    )
                }
                await harness.teardown()
                Self.releaseFreedMallocPagesOutsideTiming()

                let metrics = RunMetrics(
                    runIndex: run,
                    isWarmup: isWarmup,
                    eventLatenciesMS: loopState.eventLatenciesMS,
                    loadCompletionMS: 0,
                    busyReport: report,
                    cpuSeconds: cpuSeconds,
                    input: loopState.input,
                    visibleEventArrivals: loopState.visibleEventArrivals
                )
                Self.logRun(scenarioLabel, metrics)
                if !isWarmup { measured.append(metrics) }
            }

            Self.logSummary(scenarioLabel, measured: measured)
            let pooledInputP95 = Self.percentile(measured.flatMap(\.inputLatenciesMS), 0.95)
            let pooledEventP95 = Self.percentile(measured.flatMap(\.eventLatenciesMS), 0.95)
            let busyOver250 = measured.reduce(0) { $0 + $1.busyReport.busyIntervalsAtOrOver250MS }
            XCTAssertLessThanOrEqual(pooledInputP95, Self.latencyBudgetMS, "\(scenarioLabel) hosted input-to-commit p95 exceeded 100ms")
            XCTAssertLessThanOrEqual(pooledEventP95, Self.latencyBudgetMS, "\(scenarioLabel) hosted event-to-commit p95 exceeded 100ms")
            XCTAssertEqual(busyOver250, 0, "\(scenarioLabel) had uninterrupted main-thread busy interval >= 250ms")
        }
    }

    /// The Codex fresh-thread recovery notice is an ordinary `.system` row that retention
    /// demotion discards. These tests pin the typed `recoveryDiagnostics` summary carrier:
    /// the notice must be captured before trimming, survive every tier transition and
    /// Codable round-trip, and render exactly once through the compacted projections,
    /// `get_log`, and history.
    final class AgentTranscriptRecoveryDiagnosticTests: XCTestCase {
        private let noticeText =
            "Codex couldn't resume the previous thread because its history was too large to load. Started a fresh thread."

        func testRecoveryDiagnosticKindIsBackwardCompatibleAndCannotImpersonateRequests() throws {
            let data = try JSONEncoder().encode(makeDiagnostic())
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            for kind in [nil, "futureNotice", "user"] as [String?] {
                var legacy = object
                legacy["itemKind"] = kind
                let decoded = try JSONDecoder().decode(
                    AgentTranscriptRecoveryDiagnostic.self,
                    from: JSONSerialization.data(withJSONObject: legacy)
                )
                XCTAssertEqual(decoded.itemKind, .system)
                XCTAssertEqual(decoded.text, noticeText)
            }
        }

        // MARK: - Defect A: summary-carried diagnostic survives demotion

        func testZeroToolTurnDiagnosticSurvivesDemotionAcrossSerialization() throws {
            try assertDiagnosticSurvivesDemotion(includeTools: false)
        }

        func testToolBearingTurnDiagnosticSurvivesDemotionAcrossSerialization() throws {
            try assertDiagnosticSurvivesDemotion(includeTools: true)
        }

        /// A demoted turn that keeps its conclusion activity is *not* structurally
        /// compacted; the notice must still project exactly once.
        private func assertDiagnosticSurvivesDemotion(includeTools: Bool) throws {
            let transcript = recoveryTranscript(includeTools: includeTools)
            let fullTurn = try XCTUnwrap(transcript.turns.first)
            let diagnosticActivity = try XCTUnwrap(fullTurn.allActivities.first { $0.itemKind == .system })
            let expectedDiagnostic = try XCTUnwrap(diagnosticActivity.recoveryDiagnostic)
            XCTAssertEqual(expectedDiagnostic.id, diagnosticActivity.id)
            XCTAssertEqual(expectedDiagnostic.sequenceIndex, diagnosticActivity.sequenceIndex)

            var current = transcript
            for tier in [AgentTranscriptRetentionTier.condensed, .summary, .archived] {
                current.turns[0].retentionTier = tier
                current = AgentTranscriptCompactor.compact(current)
                let turn = try XCTUnwrap(current.turns.first)

                // The conclusion row is retained, so the structurally-compacted predicate
                // stays false at every tier.
                XCTAssertFalse(turn.isStructurallyCompacted, "tier \(tier)")
                let conclusionID = try XCTUnwrap(turn.conclusionActivityID)
                XCTAssertTrue(turn.allActivities.contains { $0.id == conclusionID }, "tier \(tier)")

                // The notice row itself is trimmed; only the typed record remains.
                XCTAssertFalse(turn.allActivities.contains { $0.id == diagnosticActivity.id }, "tier \(tier)")
                XCTAssertEqual(
                    turn.summary?.recoveryDiagnostics,
                    [expectedDiagnostic],
                    "tier \(tier)"
                )

                let decoded = try JSONDecoder().decode(
                    AgentTranscript.self,
                    from: JSONEncoder().encode(current)
                )
                XCTAssertEqual(
                    decoded.turns.first?.summary?.recoveryDiagnostics,
                    [expectedDiagnostic],
                    "tier \(tier) round-trip"
                )

                let projection = AgentTranscriptProjectionBuilder.build(from: current)
                let noticeRows = (projection.workingRows + projection.archivedRows)
                    .filter { $0.text == noticeText }
                XCTAssertEqual(noticeRows.count, 1, "tier \(tier) projection")
                XCTAssertEqual(noticeRows.first?.kind, .system)
                XCTAssertEqual(noticeRows.first?.id, expectedDiagnostic.id)
                XCTAssertEqual(noticeRows.first?.recoveryDiagnostic, expectedDiagnostic)

                let xml = AgentTranscriptIO.buildSpartanLogXML(from: current)
                XCTAssertEqual(
                    xml.components(separatedBy: noticeText).count - 1,
                    1,
                    "tier \(tier) get_log"
                )
            }
        }

        /// A fully collapsed turn (no retained activities at all) still renders the notice
        /// exactly once through both the block projection and the spartan log.
        func testStructurallyCompactedTurnEmitsDiagnosticExactlyOnce() throws {
            var transcript = recoveryTranscript(includeTools: false)
            transcript.turns[0].retentionTier = .summary
            var compacted = AgentTranscriptCompactor.compact(transcript)
            var turn = try XCTUnwrap(compacted.turns.first)
            // Simulate the fully-collapsed edge: no activities, no conclusion.
            turn.responseSpans[0].activities = []
            turn.conclusionActivityID = nil
            compacted.turns[0] = turn
            XCTAssertTrue(turn.isStructurallyCompacted)

            let projection = AgentTranscriptProjectionBuilder.build(from: compacted)
            let allRows = projection.workingRows + projection.archivedRows
            let noticeRows = allRows.filter { $0.text == noticeText }
            XCTAssertEqual(noticeRows.count, 1)

            // Fixed placement contract: request → diagnostics → conclusion, shared by the
            // row projection, block builders, and history get_session.
            let requestIndex = allRows.firstIndex { $0.kind == .user }
            let noticeIndex = allRows.firstIndex { $0.id == turn.summary?.recoveryDiagnostics?.first?.id }
            let conclusionIndex = allRows.lastIndex { $0.kind == .assistant }
            XCTAssertTrue(try XCTUnwrap(requestIndex) < XCTUnwrap(noticeIndex))
            XCTAssertTrue(try XCTUnwrap(noticeIndex) < XCTUnwrap(conclusionIndex))

            let xml = AgentTranscriptIO.buildSpartanLogXML(from: compacted)
            XCTAssertEqual(xml.components(separatedBy: noticeText).count - 1, 1)
        }

        // MARK: - Defect B: export rewrites only the generated summary row

        /// The same transcript carries a full-tier turn (genuine `.system` notice in the
        /// working rows) and an archived turn (generated middle-summary row plus the same
        /// notice rebuilt from the diagnostic). Export must leave the notice text untouched
        /// on both while still rewriting the synthetic summary row.
        func testExportRewritesSyntheticSummaryRowButNotRecoveryDiagnostic() throws {
            var transcript = recoveryTranscript(includeTools: true)
            // Second turn: archived demotion of the same shape.
            let archivedSource = recoveryTranscript(includeTools: true)
            var archivedTranscript = archivedSource
            archivedTranscript.turns[0].retentionTier = .archived
            var archivedTurn = try XCTUnwrap(
                AgentTranscriptCompactor.compact(archivedTranscript).turns.first
            )
            // Re-seat the archived turn after the full turn so both survive in one export.
            let sequenceBase = transcript.nextSequenceIndex
            archivedTurn.request?.sequenceIndex += sequenceBase
            for spanIndex in archivedTurn.responseSpans.indices {
                for activityIndex in archivedTurn.responseSpans[spanIndex].activities.indices {
                    archivedTurn.responseSpans[spanIndex].activities[activityIndex].sequenceIndex += sequenceBase
                }
            }
            if var diagnostics = archivedTurn.summary?.recoveryDiagnostics {
                for index in diagnostics.indices {
                    diagnostics[index].sequenceIndex += sequenceBase
                }
                archivedTurn.summary?.recoveryDiagnostics = diagnostics
            }
            transcript.turns.append(archivedTurn)

            // buildForkTranscriptXML exports with no cutoff, covering both turns' rows.
            let xml = AgentTranscriptIO.buildForkTranscriptXML(from: transcript)

            // The genuine notice rows keep their verbatim text in both turns.
            XCTAssertEqual(xml.components(separatedBy: noticeText).count - 1, 2)
            // The archived turn's generated middle-summary row is rewritten to handoff
            // summary text: its verbatim "1 tool called" form must not appear, while the
            // handoff rendering still names the tool.
            let summary = try XCTUnwrap(archivedTurn.summary)
            XCTAssertEqual(summary.middleSummaryText?.contains("tool called"), true)
            XCTAssertFalse(xml.contains("tool called"))
            XCTAssertTrue(xml.contains("read_file"))
        }

        // MARK: - Defect A: history get_session and search

        /// `get_session`'s default roles exclude `system` rows and its summary entry is gated
        /// on `isStructurallyCompacted`. The diagnostic must still surface — under the
        /// "summary" role — for a demoted turn that retains its conclusion, and it must stay
        /// searchable through the summary contract.
        func testHistoryExposesDiagnosticForDemotedTurnThatRetainedConclusion() async throws {
            var transcript = recoveryTranscript(includeTools: false)
            transcript.turns[0].retentionTier = .summary
            let compacted = AgentTranscriptCompactor.compact(transcript)
            let turn = try XCTUnwrap(compacted.turns.first)
            XCTAssertFalse(turn.isStructurallyCompacted)

            let sessionID = UUID()
            let scanner = try seededScanner(sessionID: sessionID, transcript: compacted)

            let reply = try await HistoryMCPToolService.execute(
                args: [
                    "op": .string("get_session"),
                    "session_id": .string(sessionID.uuidString),
                    "turn_start": .int(0),
                    "turn_end": .int(0)
                ],
                scanner: scanner
            )
            guard case let .getSession(getSession) = reply else {
                return XCTFail("Expected get_session reply, got \(reply)")
            }
            let noticeEntries = getSession.turns
                .flatMap(\.entries)
                .filter { $0.text.contains("too large to load") }
            XCTAssertEqual(noticeEntries.count, 1)
            XCTAssertEqual(noticeEntries.first?.role, "summary")

            let searchReply = try await HistoryMCPToolService.execute(
                args: [
                    "op": .string("search"),
                    "query": .string("too large to load")
                ],
                scanner: scanner
            )
            guard case let .search(search) = searchReply else {
                return XCTFail("Expected search reply, got \(searchReply)")
            }
            let matches = search.results.filter { $0.snippet.contains("too large to load") }
            XCTAssertEqual(matches.count, 1)
            XCTAssertEqual(matches.first?.source, "summary")
            XCTAssertEqual(matches.first?.role, "system")
        }

        /// A full-tier turn keeps its live `.system` row *and* carries the summary record;
        /// search must match the live row once, not once per carrier.
        func testFullTierSearchMatchesLiveRowWithoutSummaryDuplicate() async throws {
            let transcript = recoveryTranscript(includeTools: false)
            let turn = try XCTUnwrap(transcript.turns.first)
            XCTAssertEqual(turn.retentionTier, .full)
            XCTAssertNotNil(turn.summary?.recoveryDiagnostics)

            let sessionID = UUID()
            let scanner = try seededScanner(sessionID: sessionID, transcript: transcript)

            let searchReply = try await HistoryMCPToolService.execute(
                args: [
                    "op": .string("search"),
                    "query": .string("too large to load")
                ],
                scanner: scanner
            )
            guard case let .search(search) = searchReply else {
                return XCTFail("Expected search reply, got \(searchReply)")
            }
            let matches = search.results.filter { $0.snippet.contains("too large to load") }
            XCTAssertEqual(matches.count, 1)
            XCTAssertEqual(matches.first?.source, "activity")
            XCTAssertEqual(matches.first?.role, "system")
        }

        /// A fully collapsed turn (no activities at all) takes the pre-existing summary-entry
        /// path as well; the diagnostic is still emitted exactly once.
        func testHistoryExposesDiagnosticForStructurallyCompactedTurn() async throws {
            var transcript = recoveryTranscript(includeTools: false)
            transcript.turns[0].retentionTier = .summary
            var compacted = AgentTranscriptCompactor.compact(transcript)
            var turn = try XCTUnwrap(compacted.turns.first)
            turn.responseSpans[0].activities = []
            turn.conclusionActivityID = nil
            compacted.turns[0] = turn
            XCTAssertTrue(turn.isStructurallyCompacted)

            let sessionID = UUID()
            let scanner = try seededScanner(sessionID: sessionID, transcript: compacted)

            let reply = try await HistoryMCPToolService.execute(
                args: [
                    "op": .string("get_session"),
                    "session_id": .string(sessionID.uuidString),
                    "turn_start": .int(0),
                    "turn_end": .int(0)
                ],
                scanner: scanner
            )
            guard case let .getSession(getSession) = reply else {
                return XCTFail("Expected get_session reply, got \(reply)")
            }
            let noticeEntries = getSession.turns
                .flatMap(\.entries)
                .filter { $0.text.contains("too large to load") }
            XCTAssertEqual(noticeEntries.count, 1)
            XCTAssertEqual(noticeEntries.first?.role, "summary")
        }

        /// Recovery diagnostics must not displace the conclusion within the per-turn cap.
        func testGetSessionCapsCompactedDiagnosticsAndSummaryAtPerTurnEntryLimit() async throws {
            try await assertGetSessionPreservesConclusionAtEntryLimit(structurallyCompacted: true)
        }

        func testGetSessionCapsDemotedDiagnosticsAndConclusionAtPerTurnEntryLimit() async throws {
            try await assertGetSessionPreservesConclusionAtEntryLimit(structurallyCompacted: false)
        }

        private func assertGetSessionPreservesConclusionAtEntryLimit(structurallyCompacted: Bool) async throws {
            var transcript = recoveryTranscript(includeTools: false)
            transcript.turns[0].retentionTier = .summary
            var compacted = AgentTranscriptCompactor.compact(transcript)
            var turn = try XCTUnwrap(compacted.turns.first)
            if structurallyCompacted {
                turn.responseSpans[0].activities = []
                turn.conclusionActivityID = nil
            }
            var summary = try XCTUnwrap(turn.summary)
            summary.compactConclusionText = "Compacted conclusion."
            summary.recoveryDiagnostics = (0 ..< AgentTranscriptRecoveryDiagnostic.maximumPerTurn).map { index in
                AgentTranscriptRecoveryDiagnostic(
                    sequenceIndex: index,
                    reason: "resumeFrameTooLarge",
                    outcome: AgentTranscriptRecoveryDiagnostic.freshThreadStartedOutcome,
                    text: noticeText
                )
            }
            turn.summary = summary
            compacted.turns[0] = turn
            XCTAssertEqual(turn.isStructurallyCompacted, structurallyCompacted)
            XCTAssertEqual(turn.summary?.normalizedRecoveryDiagnostics.count, 20)

            let sessionID = UUID()
            let scanner = try seededScanner(sessionID: sessionID, transcript: compacted)

            let reply = try await HistoryMCPToolService.execute(
                args: [
                    "op": .string("get_session"),
                    "session_id": .string(sessionID.uuidString),
                    "turn_start": .int(0),
                    "turn_end": .int(0)
                ],
                scanner: scanner
            )
            guard case let .getSession(getSession) = reply else {
                return XCTFail("Expected get_session reply, got \(reply)")
            }
            let rendered = try XCTUnwrap(getSession.turns.first)
            XCTAssertEqual(rendered.entries.count, 20)
            XCTAssertEqual(
                rendered.entries.count(where: { $0.text.contains("too large to load") }),
                19
            )
            XCTAssertEqual(rendered.entries.last?.role, structurallyCompacted ? "summary" : "assistant")
            XCTAssertEqual(rendered.entries.last?.text, structurallyCompacted ? "Compacted conclusion." : "Done.")
            XCTAssertEqual(rendered.entriesOmitted, 1)
            XCTAssertTrue(rendered.truncated)
        }

        // MARK: - Helpers

        private func makeDiagnostic() -> AgentTranscriptRecoveryDiagnostic {
            AgentTranscriptRecoveryDiagnostic(
                reason: "resumeFrameTooLarge",
                outcome: AgentTranscriptRecoveryDiagnostic.freshThreadStartedOutcome,
                previousConversationID: "01936F84-AAAA-4AAA-8AAA-AAAAAAAAAAAA",
                replacementConversationID: "01936F85-BBBB-4BBB-8BBB-BBBBBBBBBBBB",
                text: noticeText
            )
        }

        /// user → [tool call/result] → system recovery notice → assistant conclusion.
        private func recoveryTranscript(includeTools: Bool) -> AgentTranscript {
            var items: [AgentChatItem] = [
                .user("ship the fix", sequenceIndex: 0)
            ]
            var sequence = 1
            if includeTools {
                let invocation = UUID()
                items.append(.toolCall(
                    name: "read_file",
                    invocationID: invocation,
                    argsJSON: #"{"path":"a.swift"}"#,
                    sequenceIndex: sequence
                ))
                sequence += 1
                items.append(.toolResult(
                    name: "read_file",
                    invocationID: invocation,
                    resultJSON: #"{"ok":true}"#,
                    isError: false,
                    sequenceIndex: sequence
                ))
                sequence += 1
            }
            items.append(.system(
                noticeText,
                sequenceIndex: sequence,
                recoveryDiagnostic: makeDiagnostic()
            ))
            sequence += 1
            items.append(.assistant("Done.", sequenceIndex: sequence))
            return AgentTranscriptIO.importLegacyItems(items, terminalState: .completed)
        }

        /// Writes a workspace + session file + metadata index under a fresh temp
        /// `applicationSupport` root and returns a scanner pointed at it.
        private func seededScanner(
            sessionID: UUID,
            transcript: AgentTranscript
        ) throws -> HistorySessionScanner {
            let appSupport = FileManager.default.temporaryDirectory
                .appendingPathComponent("RecoveryDiagnosticTests-\(UUID().uuidString)", isDirectory: true)
            let workspaceDir = appSupport
                .appendingPathComponent("Workspaces", isDirectory: true)
                .appendingPathComponent("Workspace-Recovery", isDirectory: true)
            let agentSessionsDir = workspaceDir
                .appendingPathComponent("AgentSessions", isDirectory: true)
            try FileManager.default.createDirectory(
                at: agentSessionsDir,
                withIntermediateDirectories: true
            )
            let session = AgentSession(id: sessionID, name: "Recovery session", transcript: transcript)
            try JSONEncoder().encode(session).write(
                to: agentSessionsDir.appendingPathComponent("AgentSession-\(sessionID.uuidString).json")
            )
            let date = Date(timeIntervalSinceReferenceDate: 1000)
            let index = AgentSessionMetadataIndex(entries: [
                AgentSessionMetadataRecord(
                    id: sessionID,
                    filename: "AgentSession-\(sessionID.uuidString).json",
                    workspaceID: nil,
                    composeTabID: nil,
                    name: "Recovery session",
                    savedAt: date,
                    lastUserMessageAt: nil,
                    itemCount: 0,
                    transcriptProjectionCounts: nil,
                    hasUnknownConversationContent: false,
                    agentKindRaw: nil,
                    agentModelRaw: nil,
                    agentReasoningEffortRaw: nil,
                    lastRunStateRaw: nil,
                    autoEditEnabled: true,
                    parentSessionID: nil,
                    isMCPOriginated: true,
                    serializationVersion: nil,
                    observedFileSize: nil,
                    observedFileModificationDate: date,
                    lastIndexedAt: date
                )
            ])
            try JSONEncoder().encode(index).write(
                to: agentSessionsDir.appendingPathComponent("AgentSessionIndex.json")
            )
            return HistorySessionScanner(applicationSupportRoot: appSupport, scanCacheTTL: 0)
        }
    }
#endif
