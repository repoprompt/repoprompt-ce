import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptSettingsCore
import XCTest

final class AgentSessionMetadataIndexCodecAndPerformanceTests: XCTestCase {
    func testSparseEncodingOmitsDefaultKeysAndRoundTripsLosslessly() throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let defaultRecord = AgentSessionMetadataRecord(
            id: UUID(),
            filename: "AgentSession-default.json",
            workspaceID: UUID(),
            composeTabID: UUID(),
            name: "Default Session",
            savedAt: now,
            lastUserMessageAt: nil,
            itemCount: 3,
            transcriptProjectionCounts: nil,
            hasUnknownConversationContent: false,
            agentKindRaw: nil,
            agentModelRaw: nil,
            agentReasoningEffortRaw: nil,
            acpModelParameterSelections: [],
            lastRunStateRaw: nil,
            autoEditEnabled: true,
            autoWakeOnOversightUpdates: false,
            agentSessionLinkAutoWakeTargetSessionIDs: [],
            routineWakeIntervalEnabled: false,
            routineWakeIntervalSeconds: AgentSessionLinkRoutineWakeInterval.defaultSeconds,
            periodicIdleWakeEnabled: false,
            periodicIdleWakeIntervalSeconds: AgentSessionLinkPeriodicWakeInterval.defaultSeconds,
            parentSessionID: nil,
            isMCPOriginated: false,
            worktreeBindingSummaries: [],
            activeWorktreeMergeSummaries: [],
            serializationVersion: nil,
            observedFileSize: nil,
            observedFileModificationDate: nil,
            lastIndexedAt: now,
            keyPaths: [],
            coveredTurnDurationSeconds: 0,
            interActiveIntervalGapSeconds: [],
            toolCallCount: 0,
            transcriptTurnCount: 0
        )

        let encodedDefault = try JSONEncoder().encode(defaultRecord)
        let rawObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedDefault) as? [String: Any])

        let expectedOmittedKeys = [
            "hasUnknownConversationContent",
            "acpModelParameterSelections",
            "autoEditEnabled",
            "autoWakeOnOversightUpdates",
            "agentSessionLinkAutoWakeTargetSessionIDs",
            "routineWakeIntervalEnabled",
            "routineWakeIntervalSeconds",
            "periodicIdleWakeEnabled",
            "periodicIdleWakeIntervalSeconds",
            "isMCPOriginated",
            "worktreeBindingSummaries",
            "activeWorktreeMergeSummaries",
            "lastIndexedAt",
            "keyPaths",
            "coveredTurnDurationSeconds",
            "interActiveIntervalGapSeconds",
            "toolCallCount",
            "transcriptTurnCount"
        ]
        for key in expectedOmittedKeys {
            XCTAssertNil(rawObject[key], "Default-valued field '\(key)' should be omitted from sparse index JSON")
        }

        let decodedDefault = try JSONDecoder().decode(AgentSessionMetadataRecord.self, from: encodedDefault)
        XCTAssertEqual(decodedDefault, defaultRecord)

        let targetWakeID = UUID()
        let nonDefaultRecord = AgentSessionMetadataRecord(
            id: UUID(),
            filename: "AgentSession-rich.json",
            workspaceID: UUID(),
            composeTabID: UUID(),
            name: "Rich Session",
            savedAt: now,
            lastUserMessageAt: now.addingTimeInterval(60),
            itemCount: 12,
            transcriptProjectionCounts: nil,
            hasUnknownConversationContent: true,
            agentKindRaw: AgentProviderKind.codexExec.rawValue,
            agentModelRaw: "gpt-5",
            agentReasoningEffortRaw: "high",
            acpModelParameterSelections: [
                ACPModelParameterSelection(
                    providerID: .openCode,
                    baseModelRaw: "gpt-5",
                    kind: .thinking,
                    configID: "mode",
                    valueRaw: "fast"
                )
            ],
            lastRunStateRaw: "idle",
            autoEditEnabled: false,
            autoWakeOnOversightUpdates: true,
            agentSessionLinkAutoWakeTargetSessionIDs: [targetWakeID],
            routineWakeIntervalEnabled: true,
            routineWakeIntervalSeconds: 1800,
            periodicIdleWakeEnabled: true,
            periodicIdleWakeIntervalSeconds: 600,
            parentSessionID: UUID(),
            createdByOverseerSessionID: UUID(),
            ownedSubagentOf: UUID(),
            organizationalParentID: UUID(),
            delegationScopeID: UUID(),
            isMCPOriginated: true,
            worktreeBindingSummaries: [],
            activeWorktreeMergeSummaries: [],
            serializationVersion: 3,
            observedFileSize: 4096,
            observedFileModificationDate: now.addingTimeInterval(10),
            lastIndexedAt: now.addingTimeInterval(30),
            firstActivityAt: now,
            lastActivityAt: now.addingTimeInterval(90),
            keyPaths: ["Sources/App.swift"],
            coveredTurnDurationSeconds: 45,
            interActiveIntervalGapSeconds: [12, 30],
            toolCallCount: 7,
            originWorkflowID: "wf-1",
            originWorkflowDisplayName: "Review",
            lastRunStartedAt: now.addingTimeInterval(5),
            transcriptTurnCount: 4
        )

        let encodedRich = try JSONEncoder().encode(nonDefaultRecord)
        let decodedRich = try JSONDecoder().decode(AgentSessionMetadataRecord.self, from: encodedRich)
        XCTAssertEqual(decodedRich, nonDefaultRecord)
    }

    func testSortedPredicateAndCanonicalOrdering() throws {
        let baseDate = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func makeRecord(id: UUID, savedAt: Date, lastUserMessageAt: Date? = nil) -> AgentSessionMetadataRecord {
            AgentSessionMetadataRecord(
                id: id,
                filename: "AgentSession-\(id.uuidString).json",
                workspaceID: nil,
                composeTabID: nil,
                name: "S",
                savedAt: savedAt,
                lastUserMessageAt: lastUserMessageAt,
                itemCount: 1,
                transcriptProjectionCounts: nil,
                hasUnknownConversationContent: false,
                agentKindRaw: nil,
                agentModelRaw: nil,
                agentReasoningEffortRaw: nil,
                lastRunStateRaw: nil,
                autoEditEnabled: true,
                parentSessionID: nil,
                isMCPOriginated: false,
                serializationVersion: nil,
                observedFileSize: nil,
                observedFileModificationDate: nil,
                lastIndexedAt: savedAt
            )
        }

        let oldest = makeRecord(id: UUID(), savedAt: baseDate)
        let middle = makeRecord(id: UUID(), savedAt: baseDate.addingTimeInterval(60))
        let newest = makeRecord(id: UUID(), savedAt: baseDate.addingTimeInterval(120))

        let first = try makeRecord(
            id: XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")),
            savedAt: newest.savedAt, lastUserMessageAt: middle.savedAt
        )
        let second = try makeRecord(
            id: XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002")),
            savedAt: newest.savedAt, lastUserMessageAt: middle.savedAt
        )
        XCTAssertEqual(
            [second, oldest, middle, first, newest].sortedForAgentSessionMetadataIndex().map(\.id),
            [newest.id, first.id, second.id, middle.id, oldest.id]
        )
        XCTAssertTrue([newest, middle, oldest].isSortedForAgentSessionMetadataIndex())
        XCTAssertFalse([oldest, newest, middle].isSortedForAgentSessionMetadataIndex())
        XCTAssertEqual(
            [oldest, newest, middle].sortedForAgentSessionMetadataIndex().map(\.id),
            [newest.id, middle.id, oldest.id]
        )
    }

    func testConcurrentColdReadsAndConcurrentInsertsPreserveAllSortedEntriesOnDisk() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionIndexPerf-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = AgentSessionWorkspaceDescriptor(
            id: UUID(),
            name: "Concurrent Index",
            customStoragePath: root
        )
        let service = AgentSessionDataService()

        let baseDate = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let sessions = (0 ..< 8).map { offset in
            AgentSession(
                id: UUID(),
                workspaceID: workspace.id,
                name: "Session \(offset)",
                savedAt: baseDate.addingTimeInterval(Double(offset * 10)),
                itemCount: offset,
                lastUserMessageAt: baseDate.addingTimeInterval(Double(offset * 10)),
                autoEditEnabled: true
            )
        }

        // Save all 8 sessions concurrently to exercise off-actor index encode + serialized disk commits.
        try await withThrowingTaskGroup(of: URL.self) { group in
            for session in sessions {
                group.addTask {
                    try await service.saveAgentSession(session, for: workspace, preparation: .alreadyCanonicalTranscript)
                }
            }
            for try await _ in group {}
        }

        let folder = root.appendingPathComponent("AgentSessions", isDirectory: true)
        let diskIndex = try JSONDecoder().decode(
            AgentSessionMetadataIndex.self,
            from: Data(contentsOf: folder.appendingPathComponent("AgentSessionIndex.json"))
        )
        let expectedOrder = sessions.reversed().map(\.id)
        XCTAssertEqual(diskIndex.entries.map(\.id), expectedOrder)
        XCTAssertTrue(diskIndex.entries.isSortedForAgentSessionMetadataIndex())

        // Clear memory cache and fire concurrent cold reads to exercise single-flight off-actor decode.
        await service.test_clearMetadataIndexCache(forAgentSessionsFolder: folder)
        let readResults = try await withThrowingTaskGroup(of: [UUID].self) { group in
            for _ in 0 ..< 6 {
                group.addTask {
                    let result = try await service.fastMetadataRecordsIfAvailable(for: workspace)
                    return result?.records.map(\.id) ?? []
                }
            }
            var collected: [[UUID]] = []
            for try await ids in group {
                collected.append(ids)
            }
            return collected
        }
        for ids in readResults {
            XCTAssertEqual(ids, expectedOrder)
        }
    }

    func testIncrementalMetadataIndexEncodingReusesUnchangedEntriesAndRoundTrips() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionIndexIncremental-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = AgentSessionWorkspaceDescriptor(
            id: UUID(),
            name: "Incremental Index",
            customStoragePath: root
        )
        let service = AgentSessionDataService()
        let baseDate = Date(timeIntervalSinceReferenceDate: 800_000_000)

        var sessions = (0 ..< 10).map { offset in
            AgentSession(
                id: UUID(),
                workspaceID: workspace.id,
                name: "Session \(offset)",
                savedAt: baseDate.addingTimeInterval(Double(offset * 10)),
                itemCount: offset,
                lastUserMessageAt: baseDate.addingTimeInterval(Double(offset * 10)),
                autoEditEnabled: true
            )
        }
        for session in sessions {
            _ = try await service.saveAgentSession(session, for: workspace, preparation: .alreadyCanonicalTranscript)
        }

        let countAfterInitialSaves = await service.metadataIndexRecordEncodeCountForTestingSnapshot()
        XCTAssertGreaterThan(countAfterInitialSaves, 0)

        // Update only one session; incremental encoding must re-encode only that 1 record.
        sessions[3].name = "Session 3 Updated"
        sessions[3].itemCount = 42
        sessions[3].savedAt = baseDate.addingTimeInterval(500)
        _ = try await service.saveAgentSession(sessions[3], for: workspace, preparation: .alreadyCanonicalTranscript)

        let countAfterSingleUpdate = await service.metadataIndexRecordEncodeCountForTestingSnapshot()
        XCTAssertEqual(
            countAfterSingleUpdate - countAfterInitialSaves,
            1,
            "Updating one session must re-encode only that single metadata record"
        )

        let folder = root.appendingPathComponent("AgentSessions", isDirectory: true)
        let diskIndex = try JSONDecoder().decode(
            AgentSessionMetadataIndex.self,
            from: Data(contentsOf: folder.appendingPathComponent("AgentSessionIndex.json"))
        )
        XCTAssertEqual(diskIndex.entries.count, 10)
        XCTAssertEqual(diskIndex.entries.first(where: { $0.id == sessions[3].id })?.name, "Session 3 Updated")
        XCTAssertEqual(diskIndex.entries.first(where: { $0.id == sessions[3].id })?.itemCount, 42)
        XCTAssertTrue(diskIndex.entries.isSortedForAgentSessionMetadataIndex())

        // Deleting a session must prune the removed entry cleanly and leave remaining cached entries intact.
        let countBeforeDelete = await service.metadataIndexRecordEncodeCountForTestingSnapshot()
        try await service.deleteAgentSession(id: sessions[5].id, for: workspace)
        let countAfterDelete = await service.metadataIndexRecordEncodeCountForTestingSnapshot()
        XCTAssertEqual(
            countAfterDelete - countBeforeDelete,
            0,
            "Deleting one session must reuse cached encodings for all remaining sessions"
        )
        let postDeleteIndex = try JSONDecoder().decode(
            AgentSessionMetadataIndex.self,
            from: Data(contentsOf: folder.appendingPathComponent("AgentSessionIndex.json"))
        )
        let cachedIDs = await service.cachedEncodingIDs(in: folder)
        XCTAssertEqual(cachedIDs, Set(postDeleteIndex.entries.map(\.id)))
        XCTAssertEqual(postDeleteIndex.entries.count, 9)
        XCTAssertNil(postDeleteIndex.entries.first(where: { $0.id == sessions[5].id }))
        XCTAssertTrue(postDeleteIndex.entries.isSortedForAgentSessionMetadataIndex())
    }

    func testDuplicateIndexRowsCannotHideADeletedEncoding() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DuplicateIndexRows-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspaceID = UUID()
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func record(_ name: String) -> AgentSessionMetadataRecord {
            let session = AgentSession(
                id: UUID(), workspaceID: workspaceID, name: name, savedAt: now,
                itemCount: 0, lastUserMessageAt: nil, autoEditEnabled: true
            )
            return AgentSessionMetadataRecord.record(
                from: session,
                fileURL: folder.appendingPathComponent("AgentSession-\(session.id).json"),
                observedFileSize: nil, observedFileModificationDate: nil, lastIndexedAt: now
            )
        }
        let keep = record("Retain 日本語")
        let removed = record("Delete")
        let initial = record("First deletion")
        let index = AgentSessionMetadataIndex(
            generatedAt: now, lastReconciledAt: now, entries: [keep, keep, removed, initial]
        )
        let file = folder.appendingPathComponent("AgentSessionIndex.json")
        try JSONEncoder().encode(index).write(to: file)
        let service = AgentSessionDataService()
        try await service.pruneMetadataRecords(matching: { $0.id == initial.id }, folder: folder)
        let warmKeys = await service.cachedEncodingIDs(in: folder)
        XCTAssertEqual(warmKeys, [keep.id, removed.id])
        let before = await service.metadataIndexRecordEncodeCountForTestingSnapshot()

        // Both remaining rows hit the cache but refer to a single key.
        try await service.pruneMetadataRecords(matching: { $0.id == removed.id }, folder: folder)
        let remaining = await service.cachedEncodingIDs(in: folder)
        let after = await service.metadataIndexRecordEncodeCountForTestingSnapshot()
        XCTAssertEqual(remaining, [keep.id])
        XCTAssertEqual(after, before)
        let saved = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: Data(contentsOf: file))
        XCTAssertEqual(saved.entries, [keep, keep])
        XCTAssertEqual(saved.lastReconciledAt, now)
    }

    func testDefaultMetadataIndexUpdateDelayScalesWithEntryCount() {
        XCTAssertEqual(AgentSessionDataService.defaultMetadataIndexUpdateDelayNanoseconds(entryCount: 0), 5_000_000_000)
        XCTAssertEqual(AgentSessionDataService.defaultMetadataIndexUpdateDelayNanoseconds(entryCount: 249), 5_000_000_000)
        XCTAssertEqual(AgentSessionDataService.defaultMetadataIndexUpdateDelayNanoseconds(entryCount: 250), 15_000_000_000)
        XCTAssertEqual(AgentSessionDataService.defaultMetadataIndexUpdateDelayNanoseconds(entryCount: 999), 15_000_000_000)
        XCTAssertEqual(AgentSessionDataService.defaultMetadataIndexUpdateDelayNanoseconds(entryCount: 1000), 30_000_000_000)
        XCTAssertEqual(AgentSessionDataService.defaultMetadataIndexUpdateDelayNanoseconds(entryCount: 2499), 30_000_000_000)
        XCTAssertEqual(AgentSessionDataService.defaultMetadataIndexUpdateDelayNanoseconds(entryCount: 2500), 45_000_000_000)
    }

    func testFlushPendingMetadataIndexUpdatesPersistsCoalescedRowsAndPassesEntryCount() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionIndexFlush-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = AgentSessionWorkspaceDescriptor(
            id: UUID(),
            name: "Flush Coalesced",
            customStoragePath: root
        )
        let observedCounts = LockedBox<[Int]>([])
        let gateEntered = expectation(description: "Coalescing window opened")
        let service = AgentSessionDataService(metadataIndexUpdateDelayForEntryCount: { count in
            observedCounts.mutate { $0.append(count) }
            gateEntered.fulfill()
            try await Task.sleep(nanoseconds: 60_000_000_000)
        })

        var first = AgentSession(id: UUID(), workspaceID: workspace.id, name: "First", savedAt: Date(), itemCount: 1, autoEditEnabled: true)
        let second = AgentSession(id: UUID(), workspaceID: workspace.id, name: "Second", savedAt: Date(), itemCount: 1, autoEditEnabled: true)
        let folder = try await service.saveAgentSession(first, for: workspace, preparation: .alreadyCanonicalTranscript)
            .deletingLastPathComponent()
        _ = try await service.saveAgentSession(second, for: workspace, preparation: .alreadyCanonicalTranscript)

        first.name = "First Updated During Coalescing"
        first.itemCount = 9
        _ = try await service.saveAgentSession(first, for: workspace, preparation: .alreadyCanonicalTranscript)
        await fulfillment(of: [gateEntered], timeout: 5)
        XCTAssertEqual(observedCounts.value, [2])

        let indexURL = folder.appendingPathComponent("AgentSessionIndex.json")
        let beforeFlush = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: Data(contentsOf: indexURL))
        XCTAssertEqual(beforeFlush.entries.first(where: { $0.id == first.id })?.name, "First")

        await service.flushPendingMetadataIndexUpdates()

        let afterFlush = try JSONDecoder().decode(AgentSessionMetadataIndex.self, from: Data(contentsOf: indexURL))
        XCTAssertEqual(afterFlush.entries.first(where: { $0.id == first.id })?.name, "First Updated During Coalescing")
        XCTAssertEqual(afterFlush.entries.first(where: { $0.id == first.id })?.itemCount, 9)
        let remainingTask = await service.test_pendingMetadataIndexUpdate(forAgentSessionsFolder: folder)
        XCTAssertNil(remainingTask)
    }

    func testUnchangedReconciliationPreservesTranscriptMetricsAndSkipsDiskRewrite() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionIndexNoOpReconcile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = AgentSessionWorkspaceDescriptor(
            id: UUID(),
            name: "No-op Reconcile",
            customStoragePath: root
        )
        let service = AgentSessionDataService()
        let baseDate = Date(timeIntervalSinceReferenceDate: 800_000_000)

        let turn = AgentTranscriptTurn(
            id: UUID(),
            retentionTier: .summary,
            summary: AgentTranscriptTurnSummary(
                requestText: nil,
                conclusionText: nil,
                compactConclusionText: nil,
                middleSummaryText: "Edited file",
                toolCount: 3,
                notableToolNames: ["apply_edits"],
                keyPaths: ["Sources/Example.swift"],
                compactedActivityCount: 3,
                hadWarning: false,
                hadError: false,
                lastUserInteractionAt: baseDate.addingTimeInterval(30)
            ),
            startedAt: baseDate,
            completedAt: baseDate.addingTimeInterval(30)
        )
        let session = AgentSession(
            id: UUID(),
            workspaceID: workspace.id,
            name: "With Transcript Metrics",
            savedAt: baseDate.addingTimeInterval(30),
            transcript: AgentTranscript(turns: [turn]),
            itemCount: 1,
            lastUserMessageAt: baseDate,
            autoEditEnabled: true
        )
        let folder = try await service.saveAgentSession(session, for: workspace, preparation: .alreadyCanonicalTranscript)
            .deletingLastPathComponent()

        let writesBeforeReconcile = await service.test_metadataIndexWriteCount(forAgentSessionsFolder: folder)
        XCTAssertEqual(writesBeforeReconcile, 1)

        // Trigger background startup reconciliation on an unchanged folder.
        _ = try await service.indexedAgentSessionMetadataRecords(for: workspace)
        await service.test_waitForMetadataIndexReconciliation(forAgentSessionsFolder: folder)

        let writesAfterReconcile = await service.test_metadataIndexWriteCount(forAgentSessionsFolder: folder)
        XCTAssertEqual(
            writesAfterReconcile,
            writesBeforeReconcile,
            "Reconciling an unchanged folder must not rewrite AgentSessionIndex.json"
        )
        let records = try await service.indexedAgentSessionMetadataRecords(for: workspace)
        let record = try XCTUnwrap(records.first(where: { $0.id == session.id }))
        XCTAssertEqual(record.keyPaths, ["Sources/Example.swift"])
        XCTAssertEqual(record.toolCallCount, 3)
        XCTAssertEqual(record.transcriptTurnCount, 1)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        storage = initial
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func mutate(_ transform: (inout Value) -> Void) {
        lock.lock()
        transform(&storage)
        lock.unlock()
    }
}

private extension AgentSessionDataService {
    func cachedEncodingIDs(in folder: URL) -> Set<UUID> {
        guard let state = metadataIndexStates[canonicalMetadataFolderKey(folder)] else { return [] }
        return Set(state.encodedEntriesByID.keys)
    }
}
