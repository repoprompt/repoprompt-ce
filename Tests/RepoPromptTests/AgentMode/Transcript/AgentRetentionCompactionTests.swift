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
    /// attached `MentionTextView`, scrolling the attached transcript `NSScrollView`, and switching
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
        private static let deltaByteLength = 128
        private static let latencyBudgetMS = 100.0
        private static let busyIntervalBudgetMS = 250.0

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
        private static func fixedDeltaPayload(sessionIndex: Int, deltaIndex: Int) -> String {
            let prefix = String(format: "[S%d-D%04d] ", sessionIndex, deltaIndex)
            let padLength = deltaByteLength - prefix.utf8.count - 1
            precondition(padLength > 0)
            let body = String(repeating: "x", count: padLength) + "\n"
            let payload = prefix + body
            precondition(payload.utf8.count == deltaByteLength)
            return payload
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
            @ObservedObject var promptManager: PromptViewModel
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
            private var realizedWindowIDs: Set<ObjectIdentifier> = []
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
                    if let window = view.window {
                        realizedWindowIDs.insert(ObjectIdentifier(window))
                    }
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
                realizedWindowIDs.removeAll()
                nativeContentChangeSerial = 0
                signalWaiters()
            }

            func attachedViews(for rowID: UUID, in window: NSWindow) -> [CodeBlockTextView] {
                natives.values.compactMap { witness in
                    guard witness.rowID == rowID, let view = witness.view, view.window === window else { return nil }
                    return view
                }
            }

            func hasAnyAttachedTranscriptView(in window: NSWindow) -> Bool {
                realizedWindowIDs.contains(ObjectIdentifier(window))
                    || natives.values.contains { $0.view?.window === window }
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

            private static func parseLastDeltaIndex(in text: String, sessionIndex: Int) -> Int? {
                let utf8 = text.utf8
                guard utf8.count >= 11 else { return nil }
                // Each delta is 128 UTF-8 bytes; inspect the final 512 bytes so trailing whitespace
                // or a partial boundary still captures the most recently committed token in O(1).
                let startOffset = max(0, utf8.count - 512)
                let sliceStart = utf8.index(utf8.startIndex, offsetBy: startOffset)
                let tailBytes = Array(utf8[sliceStart...])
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

        private static func findComposerTextView(in root: NSView?) -> MentionTextView? {
            guard let root else { return nil }
            if let textView = root as? MentionTextView, textView.isEditable {
                return textView
            }
            for subview in root.subviews {
                if let found = findComposerTextView(in: subview) {
                    return found
                }
            }
            return nil
        }

        private static func findTranscriptScrollView(
            in root: NSView?,
            excluding composerTextView: NSView?
        ) -> NSScrollView? {
            var candidates: [NSScrollView] = []
            func walk(_ view: NSView) {
                if let scrollView = view as? NSScrollView {
                    let containsComposer = composerTextView.map { $0.isDescendant(of: scrollView) } ?? false
                    if !containsComposer {
                        candidates.append(scrollView)
                    }
                }
                for subview in view.subviews {
                    walk(subview)
                }
            }
            if let root {
                walk(root)
            }
            return candidates.max(by: { $0.bounds.height < $1.bounds.height })
        }

        // MARK: - Probes (main-thread busy intervals, scheduler delay, CPU/RSS)

        private final class MainThreadResponsivenessProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var observer: CFRunLoopObserver?
            private var busyStartNanos: UInt64?
            private var busyIntervalsMS: [Double] = []
            private var schedulerDelaysMS: [Double] = []
            private var timer: DispatchSourceTimer?
            private let probeQueue = DispatchQueue(label: "com.repoprompt.m10d.sched-probe", qos: .userInteractive)
            private var isStopped = false

            struct Report {
                let busyIntervalCount: Int
                let maxBusyIntervalMS: Double
                let busyIntervalsAtOrOver250MS: Int
                let schedulerDelayP95MS: Double
                let schedulerDelayMaxMS: Double
            }

            deinit {
                _ = stop()
            }

            func start() {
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

            private func handleRunLoopActivity(_ activity: CFRunLoopActivity) {
                let now = DispatchTime.now().uptimeNanoseconds
                lock.withLock {
                    guard !isStopped else { return }
                    if activity.contains(.beforeWaiting) {
                        if let start = busyStartNanos {
                            let elapsedMS = Double(now &- start) / 1_000_000.0
                            busyIntervalsMS.append(elapsedMS)
                            busyStartNanos = nil
                        }
                    } else if busyStartNanos == nil {
                        busyStartNanos = now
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
                    if let start = busyStartNanos {
                        let now = DispatchTime.now().uptimeNanoseconds
                        busyIntervalsMS.append(Double(now &- start) / 1_000_000.0)
                        busyStartNanos = nil
                    }
                    let maxBusy = busyIntervalsMS.max() ?? 0
                    let over250 = busyIntervalsMS.count { $0 >= 250.0 }
                    return Report(
                        busyIntervalCount: busyIntervalsMS.count,
                        maxBusyIntervalMS: maxBusy,
                        busyIntervalsAtOrOver250MS: over250,
                        schedulerDelayP95MS: AgentM10DResponsivenessDiagnosticsTests.percentile(schedulerDelaysMS, 0.95),
                        schedulerDelayMaxMS: schedulerDelaysMS.max() ?? 0
                    )
                }
            }
        }

        /// Generates deterministic off-MainActor input arrival timestamps before MainActor admission
        /// so `inputLatenciesMS` captures both MainActor queue wait and hosted-view commit time.
        private final class BackgroundInputPacer: @unchecked Sendable {
            private let queue = DispatchQueue(label: "com.repoprompt.m10d.input-pacer", qos: .userInteractive)
            private let lock = NSLock()
            private var timer: DispatchSourceTimer?
            private var stopped = false
            private var inFlight = false
            private var step = 0
            private var busyTicks = 0
            private var stopContinuation: CheckedContinuation<Void, Never>?

            var inputPacerBusyTicks: Int {
                lock.withLock { busyTicks }
            }

            func start(
                intervalMS: Int,
                handler: @escaping @MainActor (_ step: Int, _ arrivalNanos: UInt64) async -> Void
            ) {
                let source = DispatchSource.makeTimerSource(queue: queue)
                source.schedule(
                    deadline: .now() + .milliseconds(intervalMS),
                    repeating: .milliseconds(intervalMS),
                    leeway: .milliseconds(1)
                )
                source.setEventHandler { [weak self] in
                    guard let self else { return }
                    let currentStep: Int? = lock.withLock {
                        guard !self.stopped else { return nil }
                        guard !self.inFlight else {
                            self.busyTicks += 1
                            return nil
                        }
                        self.inFlight = true
                        let s = self.step
                        self.step += 1
                        return s
                    }
                    guard let currentStep else { return }
                    let arrivalNanos = DispatchTime.now().uptimeNanoseconds
                    DispatchQueue.main.async {
                        Task { @MainActor in
                            await handler(currentStep, arrivalNanos)
                            let waiter: CheckedContinuation<Void, Never>? = self.lock.withLock {
                                self.inFlight = false
                                if self.stopped {
                                    let c = self.stopContinuation
                                    self.stopContinuation = nil
                                    return c
                                }
                                return nil
                            }
                            waiter?.resume()
                        }
                    }
                }
                timer = source
                source.resume()
            }

            func stopAndDrain() async {
                let activeTimer = lock.withLock { () -> DispatchSourceTimer? in
                    stopped = true
                    let t = timer
                    timer = nil
                    return t
                }
                activeTimer?.cancel()
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let shouldResumeImmediately = lock.withLock { () -> Bool in
                        if !inFlight {
                            return true
                        }
                        stopContinuation = continuation
                        return false
                    }
                    if shouldResumeImmediately {
                        continuation.resume()
                    }
                }
            }
        }

        private static func currentProcessCPUSeconds() -> Double {
            var usage = rusage()
            guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
            let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
            let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
            return user + sys
        }

        private static func currentProcessFootprintBytes() -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
                }
            }
            guard kr == KERN_SUCCESS else { return 0 }
            return info.phys_footprint
        }

        private nonisolated static func percentile(_ values: [Double], _ p: Double) -> Double {
            guard !values.isEmpty else { return 0 }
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

            @MainActor
            func commitHostedLayout() async {
                await AgentM10DResponsivenessDiagnosticsTests.awaitMainRunLoopProbe()
                if host.needsLayout {
                    host.layoutSubtreeIfNeeded()
                }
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

        @MainActor
        private final class HarnessLoopState {
            var done = false
            var activeHarness: ViewModelHarness?
            var activeTabID: UUID?
            var isShowingCompanionTab = false
            var allowTabSwitch = true
            var visibleIndex = 0
            var inputLatenciesMS: [Double] = []
            var eventLatenciesMS: [Double] = []
            var hostedInputAttempts = 0
            var detachedInputTicks = 0
            var visibleEventArrivals = 0
            var typingCommits = 0
            var scrollCommits = 0
            var tabSwitchCommits = 0
            var pendingArrivals: [(deltaIndex: Int, arrivalNanos: UInt64)] = []
            var pendingEpoch = 0
            var peakFootprint: UInt64 = 0

            func recordVisibleArrival(deltaIndex: Int, arrivalNanos: UInt64) {
                visibleEventArrivals += 1
                pendingArrivals.append((deltaIndex, arrivalNanos))
            }

            func logWitnessCoverage(scenario: String, run: Int, pacerBusyTicks: Int) {
                let unwitnessedInputs = hostedInputAttempts - inputLatenciesMS.count
                let unwitnessedVisibleEvents = visibleEventArrivals - eventLatenciesMS.count
                let fields = [
                    "M10D_COVERAGE scenario=\(scenario) run=\(run)",
                    "hostedInputAttempts=\(hostedInputAttempts) unwitnessedInputs=\(unwitnessedInputs)",
                    "detachedInputTicks=\(detachedInputTicks) pacerBusyTicks=\(pacerBusyTicks)",
                    "visibleEventArrivals=\(visibleEventArrivals) unwitnessedVisibleEvents=\(unwitnessedVisibleEvents)"
                ]
                print(fields.joined(separator: " "))
            }

            func clearPendingArrivals() {
                guard !pendingArrivals.isEmpty else { return }
                pendingArrivals.removeAll(keepingCapacity: true)
                pendingEpoch &+= 1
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
                deferredInitialAgentSystemWorkspaceRefresh: true,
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
                    id: UUID(uuidString: "99999999-0000-4000-8000-000000000001")!,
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
                // Join Default workspace startup outside any timed window so it cannot race
                // with the seeded workspace switch and cancel initial persisted hydration.
                await manager.awaitInitialWorkspaceActivationCompletion()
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
            viewModel.setAgentModeActive(true)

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
            loopState.hostedInputAttempts += 1
            defer {
                loopState.peakFootprint = max(loopState.peakFootprint, Self.currentProcessFootprintBytes())
            }
            let vm = harness.viewModel
            let activePresentedTabID = loopState.isShowingCompanionTab ? companionTabID : tabID
            let marker = "m10d-input-\(step)"

            // Alternate typing and scroll, with deterministic single-tab or rotating switches.
            let isSwitchAway = loopState.allowTabSwitch && rotateTabAction == nil && !loopState.isShowingCompanionTab
                && step % tabSwitchPeriod == (tabSwitchPeriod - 1)
            let isSwitchBack = rotateTabAction == nil && loopState.isShowingCompanionTab
            let isRotate = loopState.allowTabSwitch && rotateTabAction != nil && step % tabSwitchPeriod == (tabSwitchPeriod - 1)
            let switchedTabID: UUID?
            if isRotate, let rotateTabAction {
                switchedTabID = rotateTabAction()
            } else if isSwitchAway {
                loopState.isShowingCompanionTab = true
                loopState.clearPendingArrivals()
                switchedTabID = companionTabID
            } else if isSwitchBack {
                loopState.isShowingCompanionTab = false
                switchedTabID = tabID
            } else {
                switchedTabID = nil
            }

            if let switchedTabID {
                let previousDraft = Self.findComposerTextView(in: harness.window.contentView)?.string
                let targetDraft = vm.sessions[switchedTabID]?.draftText ?? ""
                harness.promptManager.setActiveComposeTabID(switchedTabID)
                vm.prepareQuietTranscriptDisplay()
                await harness.commitHostedLayout()
                // Distinct drafts identify the target in the attached native composer.
                guard let previousDraft, previousDraft != targetDraft,
                      let composer = Self.findComposerTextView(in: harness.window.contentView),
                      composer.window === harness.window, composer.string == targetDraft,
                      vm.currentTabID == switchedTabID else { return }
                loopState.tabSwitchCommits += 1
            } else if step % 2 == 0 {
                guard let composer = Self.findComposerTextView(in: harness.window.contentView),
                      composer.window === harness.window, composer.string != marker else { return }
                composer.string = marker
                composer.didChangeText()
                await harness.commitHostedLayout()
                guard composer.window === harness.window, composer.string == marker,
                      vm.sessions[activePresentedTabID]?.draftText == marker else { return }
                loopState.typingCommits += 1
            } else {
                guard let composer = Self.findComposerTextView(in: harness.window.contentView),
                      composer.window === harness.window,
                      let scrollView = Self.findTranscriptScrollView(in: harness.window.contentView, excluding: composer),
                      scrollView.window === harness.window,
                      let documentView = scrollView.documentView else { return }
                let clipView = scrollView.contentView
                let before = clipView.bounds.origin
                let minY = documentView.bounds.minY
                let maxY = max(minY, documentView.bounds.maxY - clipView.bounds.height)
                let bottomY = documentView.isFlipped ? maxY : minY
                let awayFromBottomY = documentView.isFlipped ? max(minY, bottomY - 24) : min(maxY, bottomY + 24)
                let targetY = abs(before.y - bottomY) > 1 ? bottomY : awayFromBottomY
                guard abs(before.y - targetY) > 1 else { return }
                clipView.scroll(to: NSPoint(x: before.x, y: targetY))
                scrollView.reflectScrolledClipView(clipView)
                await harness.commitHostedLayout()
                let committedY = clipView.bounds.origin.y
                guard scrollView.window === harness.window, abs(committedY - before.y) > 1,
                      abs(committedY - targetY) <= 1 else { return }
                loopState.scrollCommits += 1
            }
            let observedAt = DispatchTime.now().uptimeNanoseconds
            let latencyMS = Double(observedAt &- arrivalNanos) / 1_000_000.0
            loopState.inputLatenciesMS.append(latencyMS)
        }

        private func finishHostedWitness(
            _ witnessTask: Task<Void, Never>,
            pacer: BackgroundInputPacer,
            loopState: HarnessLoopState,
            recorder: HostedRenderWitnessRecorder
        ) async {
            loopState.done = true
            recorder.signalWaiters()
            await pacer.stopAndDrain()
            await witnessTask.value
        }

        private struct RunMetrics {
            let runIndex: Int
            let isWarmup: Bool
            let inputLatenciesMS: [Double]
            let eventLatenciesMS: [Double]
            let loadCompletionMS: Double
            let busyReport: MainThreadResponsivenessProbe.Report
            let cpuSeconds: Double
            let peakFootprintBytes: UInt64
            let typingCommits: Int
            let scrollCommits: Int
            let tabSwitchCommits: Int
        }

        private static func logRun(_ scenario: String, _ metrics: RunMetrics) {
            let inputP95 = percentile(metrics.inputLatenciesMS, 0.95)
            let eventP95 = percentile(metrics.eventLatenciesMS, 0.95)
            let peakMB = Double(metrics.peakFootprintBytes) / (1024.0 * 1024.0)
            print(
                String(
                    format: "M10D_RUN scenario=%@ run=%d warmup=%@ hostedInputCount=%d hostedInputP95MS=%.2f hostedEventCount=%d hostedEventP95MS=%.2f commits=T%d/S%d/B%d loadMS=%.2f maxBusyMS=%.2f busyOver250=%d schedP95MS=%.2f schedMaxMS=%.2f cpuS=%.3f peakFootprintMiB=%.1f",
                    scenario,
                    metrics.runIndex,
                    metrics.isWarmup ? "true" : "false",
                    metrics.inputLatenciesMS.count,
                    inputP95,
                    metrics.eventLatenciesMS.count,
                    eventP95,
                    metrics.typingCommits,
                    metrics.scrollCommits,
                    metrics.tabSwitchCommits,
                    metrics.loadCompletionMS,
                    metrics.busyReport.maxBusyIntervalMS,
                    metrics.busyReport.busyIntervalsAtOrOver250MS,
                    metrics.busyReport.schedulerDelayP95MS,
                    metrics.busyReport.schedulerDelayMaxMS,
                    metrics.cpuSeconds,
                    peakMB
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
            let medianPeakMB = median(measured.map { Double($0.peakFootprintBytes) / (1024.0 * 1024.0) })
            print(
                String(
                    format: "M10D_SUMMARY scenario=%@ runs=%d pooledHostedInputN=%d pooledHostedInputP95MS=%.2f pooledHostedEventN=%d pooledHostedEventP95MS=%.2f medianLoadMS=%.2f maxBusyMS=%.2f totalBusyOver250=%d maxSchedP95MS=%.2f medianCPUS=%.3f medianPeakFootprintMiB=%.1f",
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
                    medianPeakMB
                )
            )
        }

        // MARK: - Scenario 1: Large saved transcript (1,000-turn fixture)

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
                    recorder: recorder
                )
                let companionTabID = Self.companionTabID
                let loopState = HarnessLoopState()
                loopState.activeHarness = harness
                loopState.activeTabID = harness.tabIDs[0]
                loopState.peakFootprint = Self.currentProcessFootprintBytes()
                let probe = MainThreadResponsivenessProbe()
                let pacer = BackgroundInputPacer()
                let cpuStart = Self.currentProcessCPUSeconds()
                probe.start()

                pacer.start(intervalMS: 50) { step, arrivalNanos in
                    guard !loopState.done else { return }
                    if let activeHarness = loopState.activeHarness, let tabID = loopState.activeTabID {
                        await self.performHostedInputStep(
                            step: step,
                            arrivalNanos: arrivalNanos,
                            harness: activeHarness,
                            tabID: tabID,
                            companionTabID: companionTabID,
                            tabSwitchPeriod: 20,
                            loopState: loopState
                        )
                    } else {
                        loopState.detachedInputTicks += 1
                        loopState.peakFootprint = max(loopState.peakFootprint, Self.currentProcessFootprintBytes())
                    }
                }

                let loadStart = DispatchTime.now().uptimeNanoseconds
                let restored = await harness.viewModel.ensureSessionReady(tabID: harness.tabIDs[0])
                if loopState.isShowingCompanionTab {
                    loopState.isShowingCompanionTab = false
                    harness.promptManager.setActiveComposeTabID(harness.tabIDs[0])
                }
                harness.viewModel.prepareQuietTranscriptDisplay()
                let restoredRealizedView = await harness.awaitHostedTranscriptRealization()
                let loadEnd = DispatchTime.now().uptimeNanoseconds
                let loadMS = Double(loadEnd &- loadStart) / 1_000_000.0

                // Capture restored invariants during the timed window; assert after `probe.stop()` so
                // XCTest failure symbolication can never perturb latency or RSS measurements.
                let restoredTurnCount = restored.transcript.turns.count
                let restoredHasWorkingBlocks = !restored.transcriptProjection.workingBlocks.isEmpty
                let restoredHasArchivedBlocks = !restored.archivedTranscriptSnapshot.blocks.isEmpty

                // Exercise steady hosted typing, scrolling, and tab switching on the restored 1,000-turn view.
                try? await Task.sleep(for: .milliseconds(1000))

                // Close/detach presentation and reattach a second hosted view onto the persisted workspace.
                let originalBinding = restored.persistentSessionBindingIdentity
                loopState.activeHarness = nil
                loopState.isShowingCompanionTab = false
                await harness.teardown()
                let reattached = try await makeViewModelHarness(
                    storageDir: dir,
                    sessionCount: 1,
                    seedSessions: [runSession],
                    persistSeeds: false,
                    workspaceID: harness.workspace.id,
                    existingTabIDs: harness.tabIDs,
                    recorder: recorder
                )
                loopState.activeHarness = reattached
                loopState.activeTabID = reattached.tabIDs[0]
                let reattachedSession = await reattached.viewModel.ensureSessionReady(tabID: reattached.tabIDs[0])
                if loopState.isShowingCompanionTab {
                    loopState.isShowingCompanionTab = false
                    reattached.promptManager.setActiveComposeTabID(reattached.tabIDs[0])
                }
                reattached.viewModel.prepareQuietTranscriptDisplay()
                let reattachedRealizedView = await reattached.awaitHostedTranscriptRealization()
                let reattachedTurnCount = reattachedSession.transcript.turns.count
                let reattachedHasWorkingBlocks = !reattachedSession.transcriptProjection.workingBlocks.isEmpty

                // Exercise steady hosted typing, scrolling, and tab switching on the reattached 1,000-turn view.
                try? await Task.sleep(for: .milliseconds(1000))

                loopState.done = true
                recorder.signalWaiters()
                await pacer.stopAndDrain()
                loopState.peakFootprint = max(loopState.peakFootprint, Self.currentProcessFootprintBytes())
                let report = probe.stop()
                let cpuSeconds = Self.currentProcessCPUSeconds() - cpuStart

                await reattached.teardown()
                Self.releaseFreedMallocPagesOutsideTiming()

                loopState.logWitnessCoverage(scenario: "scenario1_large_saved_1000", run: run, pacerBusyTicks: pacer.inputPacerBusyTicks)
                XCTAssertEqual(restoredTurnCount, 1000)
                XCTAssertTrue(restoredHasWorkingBlocks)
                XCTAssertTrue(restoredHasArchivedBlocks)
                XCTAssertTrue(restoredRealizedView, "Scenario 1 must realize restored transcript views in the hosted NSWindow")
                XCTAssertEqual(reattachedTurnCount, 1000)
                XCTAssertTrue(reattachedHasWorkingBlocks)
                XCTAssertNotNil(originalBinding)
                XCTAssertTrue(reattachedRealizedView, "Scenario 1 reattached host must realize transcript views in its NSWindow")
                XCTAssertGreaterThan(loopState.typingCommits, 0, "Scenario 1 must witness hosted typing commits")
                XCTAssertGreaterThan(loopState.scrollCommits, 0, "Scenario 1 must witness hosted scroll commits")
                XCTAssertGreaterThan(loopState.tabSwitchCommits, 0, "Scenario 1 must witness hosted tab-switch commits")

                let metrics = RunMetrics(
                    runIndex: run,
                    isWarmup: isWarmup,
                    inputLatenciesMS: loopState.inputLatenciesMS,
                    eventLatenciesMS: [],
                    loadCompletionMS: loadMS,
                    busyReport: report,
                    cpuSeconds: cpuSeconds,
                    peakFootprintBytes: loopState.peakFootprint,
                    typingCommits: loopState.typingCommits,
                    scrollCommits: loopState.scrollCommits,
                    tabSwitchCommits: loopState.tabSwitchCommits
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
                harness.viewModel.prepareQuietTranscriptDisplay()
                await harness.commitHostedLayout()
                let companionTabID = Self.companionTabID

                let loopState = HarnessLoopState()
                loopState.peakFootprint = Self.currentProcessFootprintBytes()
                let probe = MainThreadResponsivenessProbe()
                let pacer = BackgroundInputPacer()
                let cpuStart = Self.currentProcessCPUSeconds()
                probe.start()

                session.runState = .running
                let runID = UUID()
                session.installRunID(runID)
                _ = session.beginRunAttempt(source: "m10d.scenario2")
                session.appendItem(.user("Stream 3000 fixed 128-byte deltas", sequenceIndex: session.nextSequenceIndex))

                // Deterministic off-MainActor UI input driver (10Hz: typing / scroll / single tab switch)
                pacer.start(intervalMS: 100) { step, arrivalNanos in
                    guard !loopState.done else { return }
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

                // Hosted-view commit witness: scores pending deltas only once an attached
                // CodeBlockTextView in `harness.window` commits `[S0-D<d>]` after layout.
                let witnessTask = Task { @MainActor in
                    var lastNativeSerial = recorder.nativeContentChangeSerial
                    var cursor = 0
                    var trackedEpoch = loopState.pendingEpoch
                    while !Task.isCancelled {
                        let isFinalPass = loopState.done
                        if loopState.pendingEpoch != trackedEpoch {
                            trackedEpoch = loopState.pendingEpoch
                            cursor = 0
                        }
                        let nativeUpdated = recorder.nativeContentChangeSerial != lastNativeSerial
                        if nativeUpdated {
                            lastNativeSerial = recorder.nativeContentChangeSerial
                        }
                        if nativeUpdated || isFinalPass, cursor < loopState.pendingArrivals.count {
                            await harness.commitHostedLayout()
                            if loopState.pendingEpoch != trackedEpoch {
                                trackedEpoch = loopState.pendingEpoch
                                cursor = 0
                                continue
                            }
                            let observedAt = DispatchTime.now().uptimeNanoseconds
                            if let streamingItemID = session.items.last(where: { $0.kind == .assistant })?.id,
                               let committedDelta = recorder.highestCommittedDeltaIndex(
                                   for: streamingItemID,
                                   sessionIndex: 0,
                                   in: harness.window
                               )
                            {
                                while cursor < loopState.pendingArrivals.count {
                                    let pending = loopState.pendingArrivals[cursor]
                                    if committedDelta >= pending.deltaIndex {
                                        loopState.eventLatenciesMS.append(Double(observedAt &- pending.arrivalNanos) / 1_000_000.0)
                                        cursor += 1
                                    } else {
                                        break
                                    }
                                }
                            }
                        } else if !isFinalPass {
                            await recorder.waitForNativeContentChange(since: lastNativeSerial)
                        }
                        // The bounded final watermark wait owns the deadline. Give its
                        // result one last scoring pass without waiting on missing deltas.
                        if isFinalPass {
                            break
                        }
                    }
                }

                // Controlled replay at 100 deltas/s for 30s = 3,000 deltas.
                let streamStartNanos = DispatchTime.now().uptimeNanoseconds
                for deltaIndex in 0 ..< Self.totalDeltasPerSession {
                    let targetNanos = streamStartNanos + UInt64(deltaIndex) * 10_000_000 // 10ms cadence
                    let now = DispatchTime.now().uptimeNanoseconds
                    if targetNanos > now {
                        try? await Task.sleep(for: .nanoseconds(Int64(targetNanos - now)))
                    }
                    let payload = Self.fixedDeltaPayload(sessionIndex: 0, deltaIndex: deltaIndex)
                    let arrival = DispatchTime.now().uptimeNanoseconds
                    if !loopState.isShowingCompanionTab {
                        loopState.recordVisibleArrival(deltaIndex: deltaIndex, arrivalNanos: arrival)
                    }
                    harness.viewModel.streamRuntime.enqueueAssistantDelta(payload, session: session)
                }

                // Ensure the streamed tab stays visible during terminal save and final commit witness.
                loopState.allowTabSwitch = false
                if loopState.isShowingCompanionTab {
                    loopState.isShowingCompanionTab = false
                    harness.promptManager.setActiveComposeTabID(harness.tabIDs[0])
                }

                // Terminal completion and durable save (keep UI input driver running through save).
                harness.viewModel.streamRuntime.flushPendingAssistantDelta(session)
                harness.viewModel.streamRuntime.endActiveAssistantSegment(session)
                session.runState = .completed
                AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: .saveSession)
                harness.viewModel.prepareQuietTranscriptDisplay()
                session.saveDebounceTask?.cancel()
                await harness.viewModel.persistenceRuntime.waitForInFlightSave(sessionID: runSession.id)

                let saveResult = await harness.viewModel.persistenceRuntime.flushSaveRequired(
                    for: harness.tabIDs[0],
                    workspaceID: harness.workspace.id
                )

                let finalWatermarkCommitted = await harness.awaitFinalWatermark(
                    itemID: session.items.last(where: { $0.kind == .assistant })?.id,
                    sessionIndex: 0,
                    deltaIndex: Self.totalDeltasPerSession - 1
                )
                await finishHostedWitness(witnessTask, pacer: pacer, loopState: loopState, recorder: recorder)
                if case let .failure(error) = saveResult {
                    _ = probe.stop()
                    await harness.teardown()
                    return XCTFail("Expected saved result in Scenario 2, got failure: \(error.message)")
                }
                loopState.peakFootprint = max(loopState.peakFootprint, Self.currentProcessFootprintBytes())
                let report = probe.stop()
                let cpuSeconds = Self.currentProcessCPUSeconds() - cpuStart
                let perf = session.transcriptPerformanceSnapshot
                print(
                    String(
                        format: "M10D_PERF scenario=scenario2 run=%d refreshReq=%d incAttempt=%d incOk=%d incFall=%d maxImportMS=%.1f maxSanitizeMS=%.1f projBuilds=%d projReuseOk=%d projReuseFall=%d maxProjMS=%.1f",
                        run,
                        perf.refreshRequestCount,
                        perf.incrementalImportAttemptCount,
                        perf.incrementalImportSuccessCount,
                        perf.incrementalImportFallbackCount,
                        perf.maxImportDurationMS ?? 0,
                        perf.maxSanitizeDurationMS ?? 0,
                        perf.projectionBuildCount,
                        perf.projectionReuseSuccessCount,
                        perf.projectionReuseFallbackCount,
                        perf.maxProjectionBuildDurationMS ?? 0
                    )
                )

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

                let expectedBytes = Self.totalDeltasPerSession * Self.deltaByteLength
                let liveAssistantText = try XCTUnwrap(session.items.last(where: { $0.kind == .assistant })?.text)
                XCTAssertEqual(liveAssistantText.utf8.count, expectedBytes)
                XCTAssertTrue(liveAssistantText.hasPrefix("[S0-D0000] "))
                XCTAssertTrue(liveAssistantText.contains(String(format: "[S0-D%04d] ", Self.totalDeltasPerSession - 1)))
                XCTAssertEqual(session.transcript.turns.count, 301)

                let readBack = try await AgentSessionDataService.shared.loadAgentSession(
                    id: runSession.id,
                    for: harness.workspace
                )
                let persisted = try XCTUnwrap(readBack)
                let persistedTranscript = try XCTUnwrap(persisted.transcript)
                XCTAssertEqual(persistedTranscript.turns.count, 301)
                let persistedAssistant = persistedTranscript.turns.last?.allActivities
                    .last(where: { $0.itemKind == .assistant })?.text ?? ""
                XCTAssertEqual(persistedAssistant.utf8.count, expectedBytes)
                await harness.teardown()
                Self.releaseFreedMallocPagesOutsideTiming()

                let metrics = RunMetrics(
                    runIndex: run,
                    isWarmup: isWarmup,
                    inputLatenciesMS: loopState.inputLatenciesMS,
                    eventLatenciesMS: loopState.eventLatenciesMS,
                    loadCompletionMS: 0,
                    busyReport: report,
                    cpuSeconds: cpuSeconds,
                    peakFootprintBytes: loopState.peakFootprint,
                    typingCommits: loopState.typingCommits,
                    scrollCommits: loopState.scrollCommits,
                    tabSwitchCommits: loopState.tabSwitchCommits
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
                var sessions: [AgentTabSession] = []
                for idx in 0 ..< sessionCount {
                    let s = await harness.viewModel.ensureSessionReady(tabID: harness.tabIDs[idx])
                    XCTAssertEqual(s.transcript.turns.count, 300)
                    sessions.append(s)
                }
                harness.promptManager.setActiveComposeTabID(harness.tabIDs[0])
                harness.viewModel.prepareQuietTranscriptDisplay()
                await harness.commitHostedLayout()

                // Inject a deterministic 1.0s save suspension on session #1 during the terminal save phase.
                let delayedSessionID = runSeedIDs[1]
                let saveDelayEntered = TestReleaseFence(name: "m10d-s3-save-delay-\(run)")
                let saveDelayClock = ContinuousClock()
                var delayArmed = false
                var saveReleaseDeadline: ContinuousClock.Instant?
                var sessionsSavedBeforeDeadline: Set<UUID> = []
                if exerciseLifetimeAndDelay {
                    let workspace = harness.workspace
                    harness.viewModel.test_setAgentSessionSaver { sessionPayload, _, _ in
                        let isArmed = delayArmed
                        if isArmed, sessionPayload.id == delayedSessionID {
                            if saveReleaseDeadline == nil {
                                saveReleaseDeadline = saveDelayClock.now.advanced(by: .seconds(1))
                            }
                            await saveDelayEntered.enterAndWait()
                        }
                        let savedURL = try await AgentSessionDataService.shared.saveAgentSession(
                            sessionPayload,
                            for: workspace,
                            preparation: .alreadyCanonicalTranscript
                        )
                        if isArmed, sessionPayload.id != delayedSessionID,
                           let saveReleaseDeadline, saveDelayClock.now < saveReleaseDeadline
                        {
                            sessionsSavedBeforeDeadline.insert(sessionPayload.id)
                        }
                        return savedURL
                    }
                }

                let loopState = HarnessLoopState()
                loopState.peakFootprint = Self.currentProcessFootprintBytes()
                let probe = MainThreadResponsivenessProbe()
                let pacer = BackgroundInputPacer()
                let cpuStart = Self.currentProcessCPUSeconds()
                probe.start()

                var originalRunIDs: [UUID] = []
                var originalAttemptIDs: [UUID] = []
                for (idx, session) in sessions.enumerated() {
                    session.runState = .running
                    let runID = UUID()
                    session.installRunID(runID)
                    let attempt = session.beginRunAttempt(source: "m10d.scenario3.\(idx)")
                    originalRunIDs.append(runID)
                    originalAttemptIDs.append(attempt.attemptID)
                    session.appendItem(.user("Concurrent stream \(idx)", sequenceIndex: session.nextSequenceIndex))
                }

                pacer.start(intervalMS: 100) { step, arrivalNanos in
                    guard !loopState.done else { return }
                    let visibleTabID = harness.tabIDs[loopState.visibleIndex]
                    let otherTabID = harness.tabIDs[(loopState.visibleIndex + 1) % sessionCount]
                    let rotateAction: (() -> UUID)? = if exerciseLifetimeAndDelay {
                        {
                            loopState.visibleIndex = (loopState.visibleIndex + 1) % sessionCount
                            loopState.clearPendingArrivals()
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

                let witnessTask = Task { @MainActor in
                    var lastNativeSerial = recorder.nativeContentChangeSerial
                    var cursor = 0
                    var trackedVisibleIndex = loopState.visibleIndex
                    var trackedEpoch = loopState.pendingEpoch
                    while !Task.isCancelled {
                        let isFinalPass = loopState.done
                        let idx = loopState.visibleIndex
                        if idx != trackedVisibleIndex || loopState.pendingEpoch != trackedEpoch {
                            trackedVisibleIndex = idx
                            trackedEpoch = loopState.pendingEpoch
                            cursor = 0
                        }
                        let visibleSession = sessions[idx]
                        let nativeUpdated = recorder.nativeContentChangeSerial != lastNativeSerial
                        if nativeUpdated {
                            lastNativeSerial = recorder.nativeContentChangeSerial
                        }
                        if nativeUpdated || isFinalPass, cursor < loopState.pendingArrivals.count {
                            await harness.commitHostedLayout()
                            if loopState.visibleIndex != idx || loopState.pendingEpoch != trackedEpoch {
                                trackedVisibleIndex = loopState.visibleIndex
                                trackedEpoch = loopState.pendingEpoch
                                cursor = 0
                                continue
                            }
                            let observedAt = DispatchTime.now().uptimeNanoseconds
                            if let streamingItemID = visibleSession.items.last(where: { $0.kind == .assistant })?.id,
                               let committedDelta = recorder.highestCommittedDeltaIndex(
                                   for: streamingItemID,
                                   sessionIndex: idx,
                                   in: harness.window
                               )
                            {
                                while cursor < loopState.pendingArrivals.count, loopState.visibleIndex == idx {
                                    let pending = loopState.pendingArrivals[cursor]
                                    if committedDelta >= pending.deltaIndex {
                                        loopState.eventLatenciesMS.append(Double(observedAt &- pending.arrivalNanos) / 1_000_000.0)
                                        cursor += 1
                                    } else {
                                        break
                                    }
                                }
                            }
                        } else if !isFinalPass {
                            await recorder.waitForNativeContentChange(since: lastNativeSerial)
                        }
                        // The bounded final watermark wait owns the deadline. Give its
                        // result one last scoring pass without waiting on missing deltas.
                        if isFinalPass {
                            break
                        }
                    }
                }

                let streamStartNanos = DispatchTime.now().uptimeNanoseconds
                for deltaIndex in 0 ..< Self.totalDeltasPerSession {
                    let targetNanos = streamStartNanos + UInt64(deltaIndex) * 10_000_000
                    let now = DispatchTime.now().uptimeNanoseconds
                    if targetNanos > now {
                        try? await Task.sleep(for: .nanoseconds(Int64(targetNanos - now)))
                    }
                    // Mid-stream detach/reattach on the lifetime leg at 15s mark.
                    if exerciseLifetimeAndDelay, deltaIndex == Self.totalDeltasPerSession / 2 {
                        harness.viewModel.detachRunPresentation()
                        harness.viewModel.synchronizeRunPresentationAttachments(previous: [:])
                        harness.promptManager.setActiveComposeTabID(harness.tabIDs[loopState.visibleIndex])
                        harness.viewModel.prepareQuietTranscriptDisplay()
                        await harness.commitHostedLayout()
                        // Original ownership must remain intact across presentation detach/reattach.
                        for idx in 0 ..< sessionCount {
                            XCTAssertEqual(sessions[idx].runID, originalRunIDs[idx])
                            XCTAssertEqual(sessions[idx].activeRunAttemptID, originalAttemptIDs[idx])
                        }
                    }
                    let arrival = DispatchTime.now().uptimeNanoseconds
                    for idx in 0 ..< sessionCount {
                        let payload = Self.fixedDeltaPayload(sessionIndex: idx, deltaIndex: deltaIndex)
                        if idx == loopState.visibleIndex, !loopState.isShowingCompanionTab {
                            loopState.recordVisibleArrival(deltaIndex: deltaIndex, arrivalNanos: arrival)
                        }
                        harness.viewModel.streamRuntime.enqueueAssistantDelta(payload, session: sessions[idx])
                    }
                }

                loopState.allowTabSwitch = false
                if loopState.isShowingCompanionTab {
                    loopState.isShowingCompanionTab = false
                    harness.promptManager.setActiveComposeTabID(harness.tabIDs[loopState.visibleIndex])
                }

                for (idx, session) in sessions.enumerated() {
                    harness.viewModel.streamRuntime.flushPendingAssistantDelta(session)
                    harness.viewModel.streamRuntime.endActiveAssistantSegment(session)
                    session.runState = .completed
                    AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: .saveSession)
                    session.saveDebounceTask?.cancel()
                    await harness.viewModel.persistenceRuntime.waitForInFlightSave(sessionID: runSeedIDs[idx])
                }
                harness.viewModel.prepareQuietTranscriptDisplay()

                if exerciseLifetimeAndDelay {
                    delayArmed = true
                    let delayedSaveTask = Task { @MainActor in
                        await harness.viewModel.persistenceRuntime.flushSaveRequired(
                            for: harness.tabIDs[1],
                            workspaceID: harness.workspace.id
                        )
                    }
                    let entered = await saveDelayEntered.waitUntilEntered(timeout: 5)
                    XCTAssertTrue(entered)
                    let releaseDeadline = saveReleaseDeadline
                    // Release independently of the other writes, even if they serialize behind this save.
                    let releaseTask = Task.detached {
                        if let releaseDeadline {
                            try? await saveDelayClock.sleep(until: releaseDeadline, tolerance: .zero)
                        }
                        saveDelayEntered.release()
                    }
                    let independentIndices = [0, 2, 3]
                    for idx in independentIndices {
                        let res = await harness.viewModel.persistenceRuntime.flushSaveRequired(
                            for: harness.tabIDs[idx],
                            workspaceID: harness.workspace.id
                        )
                        if case let .failure(error) = res {
                            await releaseTask.value
                            _ = await delayedSaveTask.value
                            await finishHostedWitness(witnessTask, pacer: pacer, loopState: loopState, recorder: recorder)
                            _ = probe.stop()
                            await harness.teardown()
                            return XCTFail("Independent session \(idx) failed to save: \(error.message)")
                        }
                    }
                    XCTAssertEqual(
                        sessionsSavedBeforeDeadline,
                        Set(independentIndices.map { runSeedIDs[$0] }),
                        "Each independent session must finish saving before the one-second suspension ends."
                    )
                    await releaseTask.value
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
                let finalWatermarkCommitted = await harness.awaitFinalWatermark(
                    itemID: sessions[finalVisibleIdx].items.last(where: { $0.kind == .assistant })?.id,
                    sessionIndex: finalVisibleIdx,
                    deltaIndex: Self.totalDeltasPerSession - 1
                )
                await finishHostedWitness(witnessTask, pacer: pacer, loopState: loopState, recorder: recorder)
                loopState.peakFootprint = max(loopState.peakFootprint, Self.currentProcessFootprintBytes())
                let report = probe.stop()
                let cpuSeconds = Self.currentProcessCPUSeconds() - cpuStart

                loopState.logWitnessCoverage(scenario: scenarioLabel, run: run, pacerBusyTicks: pacer.inputPacerBusyTicks)
                XCTAssertTrue(finalWatermarkCommitted, "\(scenarioLabel) final watermark did not commit within five seconds")
                XCTAssertGreaterThan(loopState.eventLatenciesMS.count, 0, "\(scenarioLabel) must score hosted event commits")
                XCTAssertGreaterThan(loopState.typingCommits, 0)
                XCTAssertGreaterThan(loopState.scrollCommits, 0)
                XCTAssertGreaterThan(loopState.tabSwitchCommits, 0)

                // Check the durable turn and byte totals and boundary markers for all four sessions.
                let expectedBytes = Self.totalDeltasPerSession * Self.deltaByteLength
                for idx in 0 ..< sessionCount {
                    let readBack = try await AgentSessionDataService.shared.loadAgentSession(
                        id: runSeedIDs[idx],
                        for: harness.workspace
                    )
                    let persisted = try XCTUnwrap(readBack, "Missing persisted session \(idx)")
                    let persistedTranscript = try XCTUnwrap(persisted.transcript, "Missing persisted transcript \(idx)")
                    XCTAssertEqual(persistedTranscript.turns.count, 301)
                    let persistedAssistant = persistedTranscript.turns.last?.allActivities
                        .last(where: { $0.itemKind == .assistant })?.text ?? ""
                    XCTAssertEqual(persistedAssistant.utf8.count, expectedBytes)
                    XCTAssertTrue(persistedAssistant.hasPrefix("[S\(idx)-D0000] "))
                    XCTAssertTrue(persistedAssistant.contains(String(format: "[S%d-D%04d] ", idx, Self.totalDeltasPerSession - 1)))
                }
                await harness.teardown()
                Self.releaseFreedMallocPagesOutsideTiming()

                let metrics = RunMetrics(
                    runIndex: run,
                    isWarmup: isWarmup,
                    inputLatenciesMS: loopState.inputLatenciesMS,
                    eventLatenciesMS: loopState.eventLatenciesMS,
                    loadCompletionMS: 0,
                    busyReport: report,
                    cpuSeconds: cpuSeconds,
                    peakFootprintBytes: loopState.peakFootprint,
                    typingCommits: loopState.typingCommits,
                    scrollCommits: loopState.scrollCommits,
                    tabSwitchCommits: loopState.tabSwitchCommits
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
