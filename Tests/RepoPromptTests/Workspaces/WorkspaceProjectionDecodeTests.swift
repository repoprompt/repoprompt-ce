import AppKit
import Combine
import Foundation
import Observation
import os
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFileSystem
@testable import RepoPromptFoundation
import RepoPromptSecureStorage
import RepoPromptSettingsCore
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

final class WorkspaceComposeTabSelectionTests: XCTestCase {
    func testActivationRestoresSavedSelectionAndRefreshPreservesLocalSelectionUntilRemoval() {
        let older = ComposeTabState(name: "Older")
        let selected = ComposeTabState(name: "New chat")
        var workspace = WorkspaceModel(name: "Workspace", repoPaths: [], composeTabs: [older, selected], activeComposeTabID: older.id)
        let local = WorkspaceComposeTabSelection(workspaceID: workspace.id, tabID: selected.id)

        XCTAssertEqual(WorkspaceComposeTabSelection.resolve(in: workspace), older.id)
        XCTAssertEqual(WorkspaceComposeTabSelection.resolve(in: workspace, preserving: local), selected.id)
        let otherWorkspace = WorkspaceComposeTabSelection(workspaceID: UUID(), tabID: selected.id)
        XCTAssertEqual(WorkspaceComposeTabSelection.resolve(in: workspace, preserving: otherWorkspace), older.id)

        workspace.composeTabs = [older]
        workspace.stashedTabs = [StashedTab(tab: selected)]
        workspace.activeComposeTabID = selected.id
        XCTAssertEqual(WorkspaceComposeTabSelection.resolve(in: workspace, preserving: local), older.id)

        workspace.composeTabs = []
        XCTAssertNil(WorkspaceComposeTabSelection.resolve(in: workspace, preserving: local))
    }
}

#if DEBUG
    @MainActor
    final class WorkspaceProjectionDecodeTests: XCTestCase {
        typealias Diagnostics = WorkspaceProjectionDecodeDiagnostics

        func testWorkspacePresetCodablePreservesComparisonPortFilenameBytes() throws {
            let paths = ["/repo/file ", "relative\n", " ", "/repo/caf\u{e9}", "/repo/cafe\u{301}"]
            let preset = WorkspacePreset(name: "Exact stored paths", selectedFilePaths: paths)
            let restored = try JSONDecoder().decode(WorkspacePreset.self, from: JSONEncoder().encode(preset))
            XCTAssertEqual(restored.selectedFilePaths.map { Array($0.utf8) }, paths.map { Array($0.utf8) })
            XCTAssertFalse(WorkspaceManagerViewModel.isPresetSelectionDirty(
                presetPaths: [restored.selectedFilePaths[0]], selectionPaths: [(absolute: paths[0], relative: "file ")]
            ))
            XCTAssertTrue(WorkspaceManagerViewModel.isPresetSelectionDirty(
                presetPaths: [restored.selectedFilePaths[0]], selectionPaths: [(absolute: "/repo/file", relative: "file")]
            ))
        }

        func testDirtyBytesAtSameURLProduceCurrentIsolatedValues() throws {
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let first = try fixture.bytes(revision: 1)
            let second = try fixture.bytes(revision: 2)
            var left = try fixture.decode(first)
            let right = try fixture.decode(first)
            left.composeTabs[0].promptText = "local edit"
            left.composeTabs[0].selection = StoredSelection(selectedPaths: ["local selection"])
            left.presets[0].selectedFilePaths.removeAll()
            XCTAssertTrue(right == fixture.model(revision: 1), "Another consumer must retain its complete value")
            XCTAssertTrue(try fixture.decode(first) == right, "Local mutation must not affect a subsequent decode")
            XCTAssertTrue(try fixture.decode(second) == fixture.model(revision: 2), "Dirty bytes at the same URL must win")
        }

        func testDecodeFailureRetainsValueAndCorrectionUsesCurrentBytes() throws {
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            var current = try fixture.decode(fixture.bytes(revision: 1))
            XCTAssertThrowsError(current = try fixture.decode(Data("{".utf8)))
            XCTAssertTrue(current == fixture.model(revision: 1))
            current = try fixture.decode(fixture.bytes(revision: 2))
            XCTAssertTrue(current == fixture.model(revision: 2))
        }

        func testScopedRecordingIsBoundedAndPrivacySafe() throws {
            let recorder = Diagnostics.Recorder()
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let bytes = try fixture.bytes(revision: 1)
            let context = Diagnostics.Context(
                recorder: recorder, contentOrdinal: 1, consumerOrdinal: 1,
                revision: 1, schemaVersion: 1, onMainActor: true
            )
            XCTAssertThrowsError(try Diagnostics.contextTaskLocal.withValue(context) {
                try fixture.decode(Data("{PRIVATE_PAYLOAD_AND_PATH".utf8))
            })
            XCTAssertNil(Diagnostics.context, "Throwing must restore the task-local scope")
            try Diagnostics.contextTaskLocal.withValue(context) {
                for _ in 0 ..< Diagnostics.Recorder.maximumSamples + 1 {
                    // The digest cache must not turn repeat decodes into hits:
                    // this test measures per-decode work, so decode fresh.
                    WorkspaceFileDecodeCache.shared.removeAllForTesting()
                    _ = try fixture.decode(bytes)
                }
            }
            let snapshot = recorder.snapshot()
            XCTAssertEqual(snapshot.samples.count, Diagnostics.Recorder.maximumSamples)
            XCTAssertEqual(snapshot.droppedCount, 2)
            XCTAssertFalse(try XCTUnwrap(snapshot.samples.first).succeeded)
            let success = try XCTUnwrap(snapshot.samples.last)
            XCTAssertTrue(success.succeeded)
            XCTAssertEqual(success.inputBytes, bytes.count)
            XCTAssertEqual(success.normalizationCount, 2)
            XCTAssertEqual(success.normalizationMutationCount, 0)
            XCTAssertEqual(success.mainActorNanoseconds, success.wallNanoseconds)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(success)) as? [String: Any])
            XCTAssertEqual(Set(json.keys), Set([
                "contentOrdinal", "consumerOrdinal", "revision", "schemaVersion", "normalizationVersion",
                "inputBytes", "succeeded", "wallNanoseconds", "mainActorNanoseconds", "normalizationCount",
                "normalizationMutationCount", "normalizationNanoseconds"
            ]))
            XCTAssertTrue(json.values.allSatisfy { $0 is NSNumber }, "Only numeric/boolean fields may be exported")
            _ = try fixture.decode(bytes)
            XCTAssertEqual(recorder.snapshot().droppedCount, 2, "Unscoped work must not enter an expired recorder")
        }

        func testLegacyNormalizationRecordsBothPassesWithoutChangingBehavior() throws {
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            var legacy = fixture.model(revision: 1)
            legacy.composeTabs = []
            legacy.activeComposeTabID = nil
            let bytes = try JSONEncoder().encode(legacy)
            let recorder = Diagnostics.Recorder()
            let decoded = try Diagnostics.contextTaskLocal.withValue(.init(
                recorder: recorder, contentOrdinal: 1, consumerOrdinal: 1,
                revision: 1, schemaVersion: 1, onMainActor: true
            )) { try fixture.decode(bytes) }
            XCTAssertEqual(decoded.composeTabs.count, 1)
            XCTAssertEqual(decoded.activeComposeTabID, decoded.composeTabs[0].id)
            XCTAssertTrue(decoded.normalizationRequiresSave)
            let sample = try XCTUnwrap(recorder.snapshot().samples.first)
            XCTAssertEqual(sample.normalizationCount, 2)
            XCTAssertEqual(sample.normalizationMutationCount, 1)
        }

        func testMeasurementMatrix() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["RPCE_RUN_SCALE_TESTS"] == "1",
                "Opt-in diagnostic: see docs/testing.md#workspace-projection-decode-diagnostics"
            )
            try WorkspaceProjectionDecodeMatrix.run()
        }
    }

    /// Synthetic persisted structures, built/encoded outside measurement. No actual files are read.
    struct WorkspaceProjectionDecodeFixture {
        enum Workload: String, CaseIterable, Codable {
            case ordinary, busy, large

            var dimensions: (tabs: Int, stashed: Int, paths: Int, presets: Int, promptBytes: Int) {
                switch self {
                case .ordinary: (2, 0, 20, 2, 2048)
                case .busy: (10, 5, 100, 10, 8192)
                case .large: (25, 20, 250, 20, 16384)
                }
            }
        }

        let workload: Workload
        /// Deliberately nonexistent, identical for every revision, never passed to a disk loader.
        private let fileURL = URL(fileURLWithPath: "/synthetic-workspace-projection/workspace.json")

        func model(revision: Int) -> WorkspaceModel {
            let dimensions = workload.dimensions
            let date = Date(timeIntervalSince1970: 100)
            let paths = (0 ..< dimensions.paths).map { "/synthetic-root/folder\($0 / 10)/file\($0).swift" }
            let folders = (0 ..< max(1, dimensions.paths / 10)).map { "/synthetic-root/folder\($0)" }
            let selection = StoredSelection(
                selectedPaths: paths, manualCodemapPaths: Array(paths.prefix(2)),
                slices: [paths[0]: [LineRange(start: 1, end: 10, description: "synthetic slice")]]
            )
            let tabs = (0 ..< dimensions.tabs + dimensions.stashed).map { index in
                ComposeTabState(
                    id: Self.id(index + 10), name: "Tab \(index)", lastModified: date,
                    selection: selection, expandedFolders: folders,
                    promptText: String(repeating: "p", count: dimensions.promptBytes - 1) + String(revision)
                )
            }
            let presets = (0 ..< dimensions.presets).map { index in
                WorkspacePreset(
                    id: Self.id(index + 100),
                    name: "Preset \(index)",
                    selectedFilePaths: paths,
                    expandedFolders: folders,
                    lastUpdated: date
                )
            }
            return WorkspaceModel(
                id: Self.id(1), dateModified: date, name: "Synthetic", repoPaths: ["/synthetic-root"],
                presets: presets, lastUsed: date, currentPromptText: "Revision \(revision)",
                composeTabs: Array(tabs.prefix(dimensions.tabs)), activeComposeTabID: tabs[0].id,
                stashedTabs: tabs.suffix(dimensions.stashed).enumerated().map { index, tab in
                    StashedTab(id: Self.id(index + 200), tab: tab, stashedAt: date)
                }
            )
        }

        func bytes(revision: Int) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try encoder.encode(model(revision: revision))
        }

        func decode(_ bytes: Data) throws -> WorkspaceModel {
            try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(documentBytes: bytes, fileURL: fileURL)
        }

        private static func id(_ ordinal: Int) -> UUID {
            UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", ordinal))!
        }
    }

    /// Regression coverage for the digest-keyed decode cache behind
    /// `WorkspaceManagerViewModel.decodeDomainWorkspaceProjection` /
    /// `WorkspaceFileDecodeCache.decodeWorkspace(documentBytes:)`.
    ///
    /// The decode output is a pure function of the document bytes, so identical
    /// payloads (the same workspace projected into N windows, or a file whose
    /// metadata changed without content changes) must decode once process-wide.
    @MainActor
    final class WorkspaceDigestDecodeCacheTests: XCTestCase {
        private var savedLimits: (maxEntries: Int, maxInputBytes: Int)?
        private var savedDecodedByteLimit: Int?

        override func setUp() async throws {
            let cache = WorkspaceFileDecodeCache.shared
            savedLimits = cache.decodeCacheLimitsForTesting()
            savedDecodedByteLimit = cache.decodedByteLimitForTesting()
            cache.removeAllForTesting()
        }

        override func tearDown() async throws {
            let cache = WorkspaceFileDecodeCache.shared
            if let savedLimits {
                cache.setDecodeCacheLimitsForTesting(
                    maxEntries: savedLimits.maxEntries,
                    maxInputBytes: savedLimits.maxInputBytes
                )
            }
            if let savedDecodedByteLimit {
                cache.setDecodedByteLimitForTesting(savedDecodedByteLimit)
            }
            cache.removeAllForTesting()
        }

        /// A second decode of identical bytes must hit the cache and return an
        /// equal model — including across different file URLs (content, not
        /// location, is the key).
        func testIdenticalBytesDecodeOnceAndReturnEqualModels() throws {
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let bytes = try fixture.bytes(revision: 1)
            let otherURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("other-\(UUID().uuidString).json")

            let first = try fixture.decode(bytes)
            let second = try fixture.decode(bytes)
            let third = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: bytes, fileURL: otherURL
            )

            XCTAssertEqual(first, fixture.model(revision: 1))
            XCTAssertEqual(second, first)
            XCTAssertEqual(third, first)

            let stats = WorkspaceFileDecodeCache.shared.digestDecodeStatsForTesting()
            XCTAssertEqual(stats.misses, 1)
            XCTAssertEqual(stats.hits, 2)
            XCTAssertEqual(stats.entries, 1)
        }

        /// Cache hits must return an independent value: mutating a decoded
        /// model must not corrupt the cached copy served to other consumers.
        func testCacheHitIsIsolatedFromCallerMutation() throws {
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let bytes = try fixture.bytes(revision: 1)

            var first = try fixture.decode(bytes)
            first.name = "caller-mutated"
            first.composeTabs[0].promptText = "caller edit"

            let second = try fixture.decode(bytes)
            XCTAssertEqual(second, fixture.model(revision: 1))
            XCTAssertNotEqual(second.name, "caller-mutated")
        }

        /// Changed bytes must miss the cache and decode fresh content.
        func testChangedBytesMissCache() throws {
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let rev1 = try fixture.bytes(revision: 1)
            let rev2 = try fixture.bytes(revision: 2)

            _ = try fixture.decode(rev1)
            let afterFirst = WorkspaceFileDecodeCache.shared.digestDecodeStatsForTesting()

            let second = try fixture.decode(rev2)
            XCTAssertEqual(second, fixture.model(revision: 2))

            let stats = WorkspaceFileDecodeCache.shared.digestDecodeStatsForTesting()
            XCTAssertEqual(stats.misses, afterFirst.misses + 1)
            XCTAssertEqual(stats.entries, 2)
        }

        func testWaitingWindowCanCancelBeforeTheActiveDecodeBatchFinishes() async throws {
            let mutex = AsyncMutex()
            let preparation = WorkspaceDocumentPreparation(decodeMutex: mutex)
            let active = expectation(description: "another window holds the batch slot")
            let queued = expectation(description: "second window awaits the same slot")
            let cancelled = expectation(description: "second window leaves before the active batch finishes")
            let (hold, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let owner = Task {
                try await mutex.withLock {
                    active.fulfill()
                    for await _ in hold {}
                }
            }
            await fulfillment(of: [active], timeout: 5)
            await mutex.setDidEnqueueWaiterForTesting { queued.fulfill() }
            let waiter = Task {
                do {
                    _ = try await preparation.decode([])
                    XCTFail("A waiting window must not bypass the active batch")
                } catch is CancellationError {
                    cancelled.fulfill()
                }
            }
            await fulfillment(of: [queued], timeout: 5)
            waiter.cancel()
            await fulfillment(of: [cancelled], timeout: 5)
            await mutex.setDidEnqueueWaiterForTesting(nil)
            release.finish()
            try await owner.value
            try await waiter.value
            let remaining = await mutex.queuedWaiterCountForTesting
            XCTAssertEqual(remaining, 0)
        }

        func testSessionSaveReadReusesUnchangedDocumentAndObservesTheNextRevision() async throws {
            let cache = WorkspaceFileDecodeCache.shared
            cache.removeAllForTesting()
            let fileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("session-save-\(UUID().uuidString)/workspace.json")
            var model = WorkspaceModel(name: "Before", repoPaths: ["/synthetic/repo"])
            let first = try DomainWorkspaceAuthorityClient.document(for: model, fileURL: fileURL)
            let baseline = cache.digestDecodeStatsForTesting()
            for _ in 0 ..< 3 {
                let workspace = try await cache.documentPreparation.sessionWorkspace(from: first)
                XCTAssertEqual(workspace.name, "Before")
                XCTAssertEqual(workspace.registeredDocumentURL, fileURL.standardizedFileURL)
            }
            let reused = cache.digestDecodeStatsForTesting()
            XCTAssertEqual(reused.misses - baseline.misses, 1, "An unchanged document decodes once")
            XCTAssertEqual(reused.hits - baseline.hits, 2)

            model.name = "After"
            let second = try DomainWorkspaceAuthorityClient.document(for: model, fileURL: fileURL)
            let updated = try await cache.documentPreparation.sessionWorkspace(from: second)
            XCTAssertEqual(updated.name, "After")
        }

        func testWorkspaceDocumentPreparationDecodesBatchOffMainThreadWithKnownDigest() async throws {
            let cache = WorkspaceFileDecodeCache.shared
            cache.removeAllForTesting()

            let baseURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("startup-decode-\(UUID().uuidString)", isDirectory: true)
            var records: [DomainWorkspaceSnapshot] = []
            var expectedValidIDs: Set<UUID> = []

            for index in 0 ..< 11 {
                let model = WorkspaceModel(
                    id: UUID(),
                    name: "Workspace \(index)",
                    repoPaths: ["/synthetic/repo-\(index)"]
                )
                let fileURL = baseURL.appendingPathComponent("\(model.id.uuidString).json")
                let document = try DomainWorkspaceAuthorityClient.document(for: model, fileURL: fileURL)
                expectedValidIDs.insert(model.id)
                records.append(DomainWorkspaceSnapshot(
                    document: document,
                    revisions: .init(workingRevision: 1, savedRevision: 1, dirtyRevision: nil),
                    health: .writable,
                    contexts: []
                ))
            }

            let corruptID = UUID()
            let corruptFileURL = baseURL.appendingPathComponent("\(corruptID.uuidString).json")
            let corruptDocument = DomainWorkspaceDocument(
                workspaceID: corruptID,
                fileURL: corruptFileURL,
                documentBytes: Data("{corrupt".utf8),
                metadata: DomainWorkspaceMetadata(
                    workspaceID: corruptID,
                    schemaVersion: 1,
                    dateModified: Date(timeIntervalSince1970: 1),
                    lastUsed: Date(timeIntervalSince1970: 1),
                    name: "Corrupt",
                    repoPaths: [],
                    color: nil,
                    customStoragePath: nil,
                    isSystemWorkspace: false,
                    isHiddenInMenus: false,
                    consolidatedIntoWorkspaceID: nil,
                    isEphemeral: false,
                    isSavedWorkspace: false,
                    activeContextID: nil,
                    contexts: []
                )
            )
            records.append(DomainWorkspaceSnapshot(
                document: corruptDocument,
                revisions: .init(workingRevision: 1, savedRevision: 1, dirtyRevision: nil),
                health: .writable,
                contexts: []
            ))

            let firstCatalog = try await cache.documentPreparation.decode(records)
            XCTAssertFalse(firstCatalog.wasOnMainThread)
            XCTAssertEqual(Set(firstCatalog.models.keys), expectedValidIDs)
            XCTAssertEqual(firstCatalog.failedIDs, [corruptID])

            let statsBeforeSecond = cache.digestDecodeStatsForTesting()
            let secondCatalog = try await cache.documentPreparation.decode(records)
            let statsAfterSecond = cache.digestDecodeStatsForTesting()

            XCTAssertEqual(Set(secondCatalog.models.keys), expectedValidIDs)
            XCTAssertEqual(secondCatalog.failedIDs, [corruptID])
            XCTAssertEqual(
                statsAfterSecond.hits - statsBeforeSecond.hits,
                expectedValidIDs.count,
                "Second decode should hit the process-wide digest cache using DomainWorkspaceDocument.contentDigest"
            )

            // Even when two revisions appear together, keep the last successful
            // record in input order, just like the serial path.
            // Indices 1 and 12 belong to different workers at every supported width.
            let repeatedID = records[1].document.workspaceID
            let updated = WorkspaceModel(id: repeatedID, name: "Updated", repoPaths: [])
            let last = try DomainWorkspaceSnapshot(
                document: DomainWorkspaceAuthorityClient.document(for: updated, fileURL: records[1].document.fileURL),
                revisions: .init(workingRevision: 2, savedRevision: 2, dirtyRevision: nil),
                health: .writable,
                contexts: []
            )
            let refreshed = try await cache.documentPreparation.decode(records + [last])
            XCTAssertEqual(refreshed.models[repeatedID]?.name, "Updated")
            XCTAssertEqual(refreshed.failedIDs, [corruptID])
        }

        func testRecoveryBackupBlockBannerSuppressesNoOpInvalidationsWhenUnblocked() throws {
            _ = try WorkspaceTestProcessSandbox.validate()
            let files = WorkspaceFilesViewModel()
            let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
            let api = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keys),
                keyManager: keys,
                loadStoredDataOnInit: false,
                antigravityRuntimeInstalledProvider: { false },
                antigravityCLIInstalledProvider: { false },
                devinRuntimeInstalledProvider: { false }
            )
            defer { api.prepareForWindowClose() }
            let prompt = PromptViewModel(
                fileManager: files,
                apiSettingsViewModel: api,
                windowID: -1,
                settingsManager: WindowSettingsManager(windowID: -1)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: files,
                promptViewModel: prompt,
                performInitialWorkspaceActivation: false
            )
            defer { manager.prepareForWindowClose() }

            let invalidations = OSAllocatedUnfairLock(initialState: 0)
            @MainActor func observeActiveBlock() -> WorkspaceRecoveryBackupBlock? {
                withObservationTracking {
                    WorkspaceRecoveryBackupBlockBanner.activeBlock(in: manager)
                } onChange: {
                    invalidations.withLock { $0 += 1 }
                }
            }

            XCTAssertNil(observeActiveBlock())
            XCTAssertEqual(invalidations.withLock { $0 }, 0)

            // Active workspace changes while no recovery block exists must never invalidate the banner.
            let firstID = UUID()
            let secondID = UUID()
            manager.setActiveWorkspaceID(firstID)
            manager.setActiveWorkspaceID(secondID)
            manager.setActiveWorkspaceID(nil)
            XCTAssertNil(WorkspaceRecoveryBackupBlockBanner.activeBlock(in: manager))
            XCTAssertEqual(
                invalidations.withLock { $0 },
                0,
                "Recovery backup banner must not invalidate when the active block stays nil"
            )

            // Setting a real block for the active workspace must invalidate once; repeating it must not re-invalidate.
            let draft = WorkspaceModel(id: firstID, name: "Blocked", repoPaths: [])
            let block = WorkspaceRecoveryBackupBlock(
                workspaceID: firstID,
                reason: "writeFailed",
                phase: .working,
                draft: draft,
                draftStateVersion: 1,
                baseDigest: nil
            )
            manager.setActiveWorkspaceID(firstID)
            manager.setRecoveryBackupBlock(block, for: firstID)
            XCTAssertEqual(invalidations.withLock { $0 }, 1)
            XCTAssertEqual(observeActiveBlock(), block)
            manager.setRecoveryBackupBlock(block, for: firstID)
            XCTAssertEqual(invalidations.withLock { $0 }, 1)

            // Switching to an unblocked workspace invalidates once and clears the banner.
            manager.setActiveWorkspaceID(secondID)
            XCTAssertNil(WorkspaceRecoveryBackupBlockBanner.activeBlock(in: manager))
            XCTAssertEqual(invalidations.withLock { $0 }, 2)
        }

        /// Decode failures must not be cached: a later decode of the same bad
        /// bytes throws again rather than serving a cached result.
        func testFailedDecodeIsNotCached() throws {
            let bad = Data("{".utf8)
            let fileURL = URL(fileURLWithPath: "/tmp/x.json")
            XCTAssertThrowsError(
                try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: bad, fileURL: fileURL
                )
            )
            let stats = WorkspaceFileDecodeCache.shared.digestDecodeStatsForTesting()
            XCTAssertEqual(stats.entries, 0)
            XCTAssertThrowsError(
                try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: bad, fileURL: fileURL
                )
            )
            XCTAssertEqual(
                WorkspaceFileDecodeCache.shared.digestDecodeStatsForTesting().entries, 0
            )
        }

        /// The cache must stay bounded: with a small entry limit, decoding more
        /// distinct documents evicts the least-recently-used entries.
        func testEntryBoundEvictsLeastRecentlyUsed() throws {
            let cache = WorkspaceFileDecodeCache.shared
            cache.setDecodeCacheLimitsForTesting(maxEntries: 2, maxInputBytes: .max)
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)

            _ = try fixture.decode(fixture.bytes(revision: 1))
            _ = try fixture.decode(fixture.bytes(revision: 2))
            _ = try fixture.decode(fixture.bytes(revision: 3))

            var stats = cache.digestDecodeStatsForTesting()
            XCTAssertEqual(stats.entries, 2)

            // Rev. 1 was evicted; rev. 2 and 3 remain cached.
            _ = try fixture.decode(fixture.bytes(revision: 1))
            stats = cache.digestDecodeStatsForTesting()
            XCTAssertEqual(stats.entries, 2)
        }

        /// The byte bound holds even when many documents are cached.
        func testInputByteBoundIsEnforced() throws {
            let cache = WorkspaceFileDecodeCache.shared
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let bytes = try fixture.bytes(revision: 1)
            cache.setDecodeCacheLimitsForTesting(
                maxEntries: 1000, maxInputBytes: bytes.count * 3
            )

            for revision in 1 ... 6 {
                _ = try fixture.decode(fixture.bytes(revision: revision))
            }

            let stats = cache.digestDecodeStatsForTesting()
            XCTAssertLessThanOrEqual(stats.inputBytes, bytes.count * 3)
            XCTAssertLessThanOrEqual(stats.entries, 3)
        }

        /// Minimal documents missing persisted identities are decoded with
        /// synthesized `UUID()`/`Date()` fallbacks. Those results must NOT be
        /// memoized: two independent decodes of identical minimal bytes (two
        /// different files) must still receive independent identities.
        func testSynthesizedIdentitiesAreNeverCached() async throws {
            let minimal = Data(#"{"name":"Legacy","repoPaths":[]}"#.utf8)
            let fileURL = URL(fileURLWithPath: "/tmp/minimal-a.json")
            let otherURL = URL(fileURLWithPath: "/tmp/minimal-b.json")

            let first = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: minimal, fileURL: fileURL
            )
            let second = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: minimal, fileURL: otherURL
            )

            // Each decode synthesizes a fresh workspace identity — including
            // under a detached task, proving the recorder binding holds for
            // non-main-actor decodes.
            XCTAssertNotEqual(first.id, second.id)
            XCTAssertNotEqual(
                first.composeTabs.first?.id, second.composeTabs.first?.id
            )

            let detached = try await Task.detached {
                try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: minimal, fileURL: fileURL
                )
            }.value
            XCTAssertNotEqual(detached.id, first.id)
            XCTAssertNotEqual(detached.id, second.id)

            let stats = WorkspaceFileDecodeCache.shared.digestDecodeStatsForTesting()
            XCTAssertEqual(stats.entries, 0)
            XCTAssertEqual(stats.hits, 0)
            XCTAssertEqual(stats.misses, 3)
        }

        /// Two concurrent cold misses on the same bytes must converge to a
        /// single cache entry charged once — the storeDecoded replacement path.
        func testConcurrentColdMissesConvergeToSingleEntry() async throws {
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let bytes = try fixture.bytes(revision: 1)
            let expected = fixture.model(revision: 1)
            let fileURL = URL(fileURLWithPath: "/tmp/concurrent.json")

            async let left = Task.detached {
                try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: bytes, fileURL: fileURL
                )
            }.value
            async let right = Task.detached {
                try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: bytes, fileURL: fileURL
                )
            }.value
            let results = try await [left, right]

            XCTAssertEqual(results[0], expected)
            XCTAssertEqual(results[1], expected)

            let stats = WorkspaceFileDecodeCache.shared.digestDecodeStatsForTesting()
            XCTAssertEqual(stats.entries, 1)
            XCTAssertEqual(stats.inputBytes, bytes.count)
        }

        /// Each synthesis site must independently keep a decode out of the
        /// cache — a single marker is enough, so the combined minimal-document
        /// test alone cannot prove every site is marked. Strip one field at a
        /// time from otherwise complete bytes and verify no entry is created.
        func testEachSynthesisSiteIndependentlyPreventsCaching() throws {
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let fullBytes = try fixture.bytes(revision: 1)
            let fileURL = URL(fileURLWithPath: "/tmp/stripped.json")

            func decodedJSON(_ bytes: Data) throws -> [String: Any] {
                try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            }

            // (a) Workspace `dateModified` fallback — timestamp-only synthesis
            // with otherwise valid compose invariants (proves admission depends
            // on synthesis, not on normalizationRequiresSave).
            var workspaceJSON = try decodedJSON(fullBytes)
            workspaceJSON.removeValue(forKey: "dateModified")
            // (b) A preset's `id` fallback.
            var presetIDJSON = try decodedJSON(fullBytes)
            var presetsByID = try XCTUnwrap(presetIDJSON["presets"] as? [[String: Any]])
            presetsByID[0].removeValue(forKey: "id")
            presetIDJSON["presets"] = presetsByID
            // (c) A preset's `lastUpdated` fallback.
            var presetDateJSON = try decodedJSON(fullBytes)
            var presetsByDate = try XCTUnwrap(presetDateJSON["presets"] as? [[String: Any]])
            presetsByDate[0].removeValue(forKey: "lastUpdated")
            presetDateJSON["presets"] = presetsByDate
            // (d) Empty `composeTabs` — normalization synthesizes a tab.
            var noTabsJSON = try decodedJSON(fullBytes)
            noTabsJSON.removeValue(forKey: "composeTabs")
            noTabsJSON.removeValue(forKey: "activeComposeTabID")
            // (e) A tab's `id` fallback.
            var tabIDJSON = try decodedJSON(fullBytes)
            var tabsByID = try XCTUnwrap(tabIDJSON["composeTabs"] as? [[String: Any]])
            tabsByID[0].removeValue(forKey: "id")
            tabIDJSON["composeTabs"] = tabsByID
            // (f) A tab's `lastModified` fallback.
            var tabDateJSON = try decodedJSON(fullBytes)
            var tabsByDate = try XCTUnwrap(tabDateJSON["composeTabs"] as? [[String: Any]])
            tabsByDate[0].removeValue(forKey: "lastModified")
            tabDateJSON["composeTabs"] = tabsByDate

            let cases = [workspaceJSON, presetIDJSON, presetDateJSON, noTabsJSON, tabIDJSON, tabDateJSON]
            for (index, json) in cases.enumerated() {
                WorkspaceFileDecodeCache.shared.removeAllForTesting()
                let stripped = try JSONSerialization.data(withJSONObject: json)
                _ = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: stripped, fileURL: fileURL
                )
                _ = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: stripped, fileURL: fileURL
                )
                let stats = WorkspaceFileDecodeCache.shared.digestDecodeStatsForTesting()
                XCTAssertEqual(stats.entries, 0, "case \(index) must never enter the digest cache")
                XCTAssertEqual(stats.hits, 0, "case \(index) must never hit")
                XCTAssertEqual(stats.misses, 2)
            }
        }

        /// Storing the same digest twice (the concurrent cold-miss path) must
        /// converge to one entry charged once.
        func testReplacementStoreChargesEntryOnce() throws {
            let cache = WorkspaceFileDecodeCache.shared
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let model = fixture.model(revision: 1)
            let bytes = try fixture.bytes(revision: 1)

            cache.storeDecodedForTesting(
                workspace: model, normalizationRequiresSave: false,
                digest: "duplicate-digest", inputByteCount: bytes.count
            )
            cache.storeDecodedForTesting(
                workspace: model, normalizationRequiresSave: false,
                digest: "duplicate-digest", inputByteCount: bytes.count
            )

            let stats = cache.digestDecodeStatsForTesting()
            XCTAssertEqual(stats.entries, 1)
            XCTAssertEqual(stats.orderCount, 1)
            XCTAssertEqual(stats.inputBytes, bytes.count)
        }

        /// Re-loading the same workspace file after its fingerprint changes must
        /// prune superseded keys for that path instead of retaining every historical
        /// `WorkspaceModel` generation in `cachedWorkspacesByKey`.
        func testLoadWorkspacePrunesSupersededFingerprintForSamePath() throws {
            let cache = WorkspaceFileDecodeCache.shared
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("decode-cache-prune-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let fileURL = dir.appendingPathComponent("workspace.json")

            let rev1Bytes = try fixture.bytes(revision: 1)
            try rev1Bytes.write(to: fileURL, options: .atomic)
            let first = try cache.loadWorkspace(at: fileURL)
            XCTAssertFalse(first.cacheHit)
            XCTAssertEqual(cache.fileCacheStatsForTesting().entries, 1)

            // Mutate file size and mtime so the metadata key changes.
            var rev2Model = fixture.model(revision: 2)
            rev2Model.composeTabs[0].promptText += String(repeating: "x", count: 512)
            let rev2Bytes = try JSONEncoder().encode(rev2Model)
            try rev2Bytes.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(10)],
                ofItemAtPath: fileURL.path
            )

            let second = try cache.loadWorkspace(at: fileURL)
            XCTAssertFalse(second.cacheHit)
            XCTAssertNotEqual(first.cacheKey, second.cacheKey)
            let fileStats = cache.fileCacheStatsForTesting()
            XCTAssertEqual(fileStats.entries, 1, "Superseded fingerprint for the same path must be pruned on insert")
            XCTAssertEqual(fileStats.orderCount, 1)
        }

        /// Combined decoded-heap-cost LRU must bound BOTH `cachedWorkspacesByKey`
        /// and `cachedDecodesByDigest` even when raw JSON input bytes fit comfortably
        /// inside the input-byte budget.
        func testCombinedDecodedByteBudgetBoundsBothFileAndDigestTiers() throws {
            let cache = WorkspaceFileDecodeCache.shared
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("decode-cache-budget-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            func makeTabHeavyWorkspace(seed: Int) -> WorkspaceModel {
                let tabs = (0 ..< 25).map { idx -> ComposeTabState in
                    let slices = Dictionary(uniqueKeysWithValues: (0 ..< 10).map { fileIdx in
                        ("src/file_\(idx)_\(fileIdx).swift", [LineRange(start: 1, end: 20), LineRange(start: 30, end: 50)])
                    })
                    return ComposeTabState(
                        name: "Tab-\(seed)-\(idx)",
                        selection: StoredSelection(selectedPaths: ["src/a_\(idx).swift"], slices: slices),
                        promptText: "Prompt \(seed)-\(idx)"
                    )
                }
                return WorkspaceModel(name: "Heavy-\(seed)", repoPaths: ["/tmp/repo-\(seed)"], composeTabs: tabs)
            }

            let model1 = makeTabHeavyWorkspace(seed: 1)
            let bytes1 = try JSONEncoder().encode(model1)
            let singleCost = WorkspaceFileDecodeCache.estimatedDecodedHeapBytes(for: model1, inputByteCount: bytes1.count)
            XCTAssertGreaterThan(singleCost, bytes1.count, "Decoded heap cost should reflect expanded tab/slice structures")

            // Allow room for at most one heavy workspace across both tiers combined.
            let budget = singleCost + singleCost / 2
            cache.setDecodeCacheLimitsForTesting(maxEntries: 100, maxInputBytes: .max)
            cache.setDecodedByteLimitForTesting(budget)

            let fileURL = dir.appendingPathComponent("workspace.json")
            try bytes1.write(to: fileURL, options: .atomic)
            _ = try cache.loadWorkspace(at: fileURL)

            let model2 = makeTabHeavyWorkspace(seed: 2)
            let bytes2 = try JSONEncoder().encode(model2)
            _ = try WorkspaceFileDecodeCache.decodeWorkspace(documentBytes: bytes2)

            XCTAssertLessThanOrEqual(cache.combinedDecodedBytesForTesting(), budget)
            let totalEntries = cache.fileCacheStatsForTesting().entries + cache.digestDecodeStatsForTesting().entries
            XCTAssertLessThanOrEqual(totalEntries, 1)
        }

        func testOversizedLegacyWorkspaceRetainsTabIdentityUntilNormalizationFinishes() throws {
            let cache = WorkspaceFileDecodeCache.shared
            cache.setDecodedByteLimitForTesting(1)
            var legacy = WorkspaceProjectionDecodeFixture(workload: .ordinary).model(revision: 1)
            legacy.composeTabs = []
            legacy.activeComposeTabID = nil
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("normalization-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("workspace.json")
            try JSONEncoder().encode(legacy).write(to: url, options: .atomic)

            var first = try cache.loadWorkspace(at: url)
            var competitor = try cache.loadWorkspace(at: url)
            let id = try XCTUnwrap(first.workspace.activeComposeTabID)
            XCTAssertNotEqual(competitor.workspace.activeComposeTabID, id)
            XCTAssertTrue(first.normalizationRequiresSave)
            XCTAssertEqual(cache.combinedDecodedBytesForTesting(), 0)
            let claimID = try XCTUnwrap(cache.claimNormalizationSave(for: &first))
            XCTAssertNil(cache.claimNormalizationSave(for: &competitor))
            XCTAssertEqual(competitor.workspace.activeComposeTabID, id)
            XCTAssertTrue(competitor.cacheHit)
            let second = try cache.loadWorkspace(at: url)
            XCTAssertEqual(second.cacheKey, first.cacheKey)
            XCTAssertEqual(second.workspace.activeComposeTabID, id)
            XCTAssertEqual(second.workspace.composeTabs.map(\.id), [id])
            cache.finishNormalizationSave(for: first.cacheKey, claimID: claimID)
            XCTAssertFalse(cache.isNormalizationSaveClaimed(for: first.cacheKey, claimID: claimID))
            XCTAssertEqual(cache.combinedDecodedBytesForTesting(), 0)
            let after = try cache.loadWorkspace(at: url)
            XCTAssertFalse(after.cacheHit)
            XCTAssertNotEqual(after.workspace.activeComposeTabID, id)
        }

        /// Evicting LRU entries under tight cache limits must not drop an active
        /// normalization-save claim, and `finishNormalizationSave` must reclaim its
        /// file-cache accounting cleanly.
        func testEvictionPreservesScheduledNormalizationSaveClaim() throws {
            let cache = WorkspaceFileDecodeCache.shared
            let fixture = WorkspaceProjectionDecodeFixture(workload: .ordinary)
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("decode-cache-norm-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let fileURL = dir.appendingPathComponent("workspace.json")

            let rev1Bytes = try fixture.bytes(revision: 1)
            try rev1Bytes.write(to: fileURL, options: .atomic)
            var loaded = try cache.loadWorkspace(at: fileURL)
            let claimID = try XCTUnwrap(cache.claimNormalizationSave(for: &loaded))

            cache.setDecodeCacheLimitsForTesting(maxEntries: 2, maxInputBytes: .max)
            _ = try fixture.decode(fixture.bytes(revision: 2))
            _ = try fixture.decode(fixture.bytes(revision: 3))

            XCTAssertTrue(cache.isNormalizationSaveClaimed(for: loaded.cacheKey, claimID: claimID))
            cache.invalidate(url: fileURL)
            var reloaded = try cache.loadWorkspace(at: fileURL)
            XCTAssertEqual(reloaded.cacheKey, loaded.cacheKey)
            let replacement = try XCTUnwrap(cache.claimNormalizationSave(for: &reloaded))
            cache.finishNormalizationSave(for: loaded.cacheKey, claimID: claimID)
            XCTAssertFalse(cache.isNormalizationSaveClaimed(for: loaded.cacheKey, claimID: claimID))
            XCTAssertTrue(cache.isNormalizationSaveClaimed(for: reloaded.cacheKey, claimID: replacement))
            cache.finishNormalizationSave(for: reloaded.cacheKey, claimID: replacement)
            XCTAssertFalse(cache.isNormalizationSaveClaimed(for: reloaded.cacheKey, claimID: replacement))
            XCTAssertEqual(cache.fileCacheStatsForTesting().entries, 0)
            XCTAssertEqual(cache.fileCacheStatsForTesting().decodedBytes, 0)
        }

        @MainActor
        func testDocumentPreparationDigestAndProjectionReuseKnownDigestCache() async throws {
            let cache = WorkspaceFileDecodeCache.shared
            cache.removeAllForTesting()
            defer { cache.removeAllForTesting() }
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("doc-prep-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let fileURL = dir.appendingPathComponent("workspace.json")

            let workspace = WorkspaceModel(
                name: "OffMainPrep",
                repoPaths: ["/tmp/repo"],
                composeTabs: [ComposeTabState(name: "T1", promptText: "hello")]
            )
            let preparedDoc = try await cache.documentPreparation.document(for: workspace, fileURL: fileURL)
            let preparedDigest = try await cache.documentPreparation.digest(for: workspace)
            XCTAssertEqual(preparedDigest, preparedDoc.contentDigest)
            XCTAssertEqual(preparedDigest, try DomainWorkspaceAuthorityClient.documentDigest(for: workspace))

            // A distinct test key makes falling back to a second hash of the same bytes observable.
            let key = DomainContentDigest.sha256(Data(UUID().uuidString.utf8))
            let tagged = try DomainWorkspaceDocument.decode(
                documentBytes: preparedDoc.documentBytes, fileURL: fileURL, precomputedContentDigest: key
            )
            let first = try await cache.documentPreparation.projection(from: tagged)
            XCTAssertEqual(first.id, workspace.id)
            let statsAfterFirst = cache.digestDecodeStatsForTesting()
            XCTAssertEqual(statsAfterFirst.misses, 1)

            // Subsequent projection via DomainWorkspaceDocument overload must hit the known-digest cache.
            let second = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(tagged)
            let third = try await cache.documentPreparation.projection(from: tagged)
            XCTAssertEqual(second.id, workspace.id)
            XCTAssertEqual(third.id, workspace.id)
            let statsAfterWarm = cache.digestDecodeStatsForTesting()
            XCTAssertEqual(statsAfterWarm.misses, 1)
            XCTAssertEqual(statsAfterWarm.hits, statsAfterFirst.hits + 2)
            _ = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(preparedDoc)
            XCTAssertEqual(cache.digestDecodeStatsForTesting().misses, 2)
        }
    }
#endif

#if DEBUG
    /// #335: a single unreadable compose tab must not collapse the workspace into a fresh `T1`, and a
    /// lossy decode must preserve the original document before anything can save over it.
    final class WorkspaceComposeTabsLossyDecodeTests: XCTestCase {
        private var temporaryRoot: URL!

        override func setUp() async throws {
            WorkspaceFileDecodeCache.shared.removeAllForTesting()
            temporaryRoot = FileManager.default.temporaryDirectory
                .resolvingSymlinksInPath()
                .appendingPathComponent("lossy-compose-tabs-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        }

        override func tearDown() async throws {
            WorkspaceFileDecodeCache.shared.removeAllForTesting()
            try? FileManager.default.removeItem(at: temporaryRoot)
        }

        func testCleanDocumentDecodesAllTabsWithoutLossFlag() throws {
            let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: cleanDocument())
            XCTAssertEqual(decoded.composeTabs.map(\.name), ["Alpha", "Beta", "Gamma"])
            XCTAssertEqual(decoded.composeTabsDroppedDuringDecode, 0)
            XCTAssertFalse(decoded.composeTabsDecodeWasLossy)
        }

        func testSingleUnreadableTabIsDroppedWhileSiblingsAndActiveTabSurvive() throws {
            let decoded = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: document(mutating: { $0 = corruptingTab(at: 1, in: $0) })
            )
            XCTAssertEqual(decoded.composeTabs.map(\.name), ["Alpha", "Gamma"])
            XCTAssertEqual(decoded.composeTabsDroppedDuringDecode, 1)
            XCTAssertTrue(decoded.composeTabsDecodeWasLossy)
            XCTAssertEqual(decoded.activeComposeTabID, Self.tabID(0), "The surviving active tab keeps its identity")
            XCTAssertFalse(decoded.normalizationRequiresSave)
        }

        func testUnreadableArrayStillFallsBackToSingleTabButIsFlagged() throws {
            let decoded = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: document(mutating: { $0["composeTabs"] = "not-an-array" })
            )
            XCTAssertEqual(decoded.composeTabs.count, 1)
            XCTAssertEqual(decoded.composeTabs[0].name, "T1")
            XCTAssertTrue(decoded.composeTabsDecodeWasLossy)
        }

        func testLossFlagIsTransientAndDoesNotAffectEqualityOrEncoding() throws {
            var decoded = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: document(mutating: { $0 = corruptingTab(at: 2, in: $0) })
            )
            let reencoded = try JSONDecoder().decode(WorkspaceModel.self, from: JSONEncoder().encode(decoded))
            XCTAssertFalse(reencoded.composeTabsDecodeWasLossy)
            XCTAssertEqual(reencoded.composeTabs.map(\.name), ["Alpha", "Beta"])
            decoded.composeTabsDroppedDuringDecode = 0
            XCTAssertEqual(reencoded, decoded)
        }

        func testLossyFileLoadPreservesOriginalBytesOnceAndSkipsNormalizationWriteback() throws {
            let original = try document(mutating: { $0["composeTabs"] = "not-an-array" })
            let fileURL = temporaryRoot.appendingPathComponent("workspace.json")
            try original.write(to: fileURL)

            let first = try WorkspaceManagerViewModel.loadWorkspaceFromFileResult(
                at: fileURL, scheduleNormalizationWriteback: true
            )
            XCTAssertTrue(first.workspace.composeTabsDecodeWasLossy)
            XCTAssertTrue(first.normalizationRequiresSave, "Normalization synthesized T1")
            XCTAssertNil(first.normalizationSaveTask, "A lossy decode must not write itself back")

            let backupURL = WorkspaceUnreadableDocumentBackup.backupURL(for: fileURL, documentBytes: original)
            XCTAssertEqual(try Data(contentsOf: backupURL), original)
            XCTAssertEqual(try Data(contentsOf: fileURL), original, "The original file is untouched")

            // A second load (cache cleared) finds the existing backup and does not add another.
            WorkspaceFileDecodeCache.shared.removeAllForTesting()
            let second = try WorkspaceManagerViewModel.loadWorkspaceFromFileResult(
                at: fileURL, scheduleNormalizationWriteback: true
            )
            XCTAssertNil(second.normalizationSaveTask)
            XCTAssertEqual(try backupFiles().count, 1)
            XCTAssertEqual(try Data(contentsOf: fileURL), original)
        }

        func testCleanFileLoadWritesNoBackup() throws {
            let original = try cleanDocument()
            let fileURL = temporaryRoot.appendingPathComponent("workspace.json")
            try original.write(to: fileURL)
            _ = try WorkspaceManagerViewModel.loadWorkspaceFromFileResult(
                at: fileURL, scheduleNormalizationWriteback: false
            )
            XCTAssertEqual(try backupFiles().count, 0)
        }

        func testDomainProjectionDecodePreservesOriginalBytesForExistingDocument() throws {
            let original = try document(mutating: { $0 = corruptingTab(at: 0, in: $0) })
            let fileURL = temporaryRoot.appendingPathComponent("workspace.json")
            try original.write(to: fileURL)

            let projected = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: original, fileURL: fileURL
            )
            XCTAssertEqual(projected.composeTabs.map(\.name), ["Beta", "Gamma"])
            XCTAssertEqual(try backupFiles().count, 1)
            XCTAssertEqual(
                try Data(contentsOf: WorkspaceUnreadableDocumentBackup.backupURL(for: fileURL, documentBytes: original)),
                original
            )

            // Projections whose workspace directory does not exist (synthetic, deleted) write nothing.
            let missingURL = temporaryRoot.appendingPathComponent("missing").appendingPathComponent("workspace.json")
            _ = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(documentBytes: original, fileURL: missingURL)
            XCTAssertFalse(FileManager.default.fileExists(atPath: missingURL.deletingLastPathComponent().path))
        }

        func testProjectionOfJournalBytesIsPreservedEvenWhenCanonicalDocumentIsMissing() throws {
            let original = try document(mutating: { $0 = corruptingTab(at: 1, in: $0) })
            let fileURL = temporaryRoot.appendingPathComponent("workspace.json")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

            _ = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(documentBytes: original, fileURL: fileURL)
            let backupURL = WorkspaceUnreadableDocumentBackup.backupURL(for: fileURL, documentBytes: original)
            XCTAssertEqual(try Data(contentsOf: backupURL), original)
            XCTAssertTrue(backupURL.lastPathComponent.contains(DomainContentDigest.sha256(original)), "Full-digest locator")
        }

        // MARK: - Replacement guard (#335 follow-up)

        func testGuardRefusesReplacingUnreadableOriginalUntilBackupSucceeds() throws {
            let original = try document(mutating: { $0 = corruptingTab(at: 1, in: $0) })
            let reduced = try JSONEncoder().encode(JSONDecoder().decode(WorkspaceModel.self, from: original))
            let fileURL = temporaryRoot.appendingPathComponent("workspace.json")
            try original.write(to: fileURL)
            // Occupy the backup locator with a directory: publication must fail without removing it.
            let backupURL = WorkspaceUnreadableDocumentBackup.backupURL(for: fileURL, documentBytes: original)
            try FileManager.default.createDirectory(at: backupURL, withIntermediateDirectories: false)

            XCTAssertThrowsError(try WorkspaceUnreadableDocumentBackup.replaceDocument(reduced, at: fileURL)) { error in
                XCTAssertTrue(error is WorkspaceRecoveryBackupBlockedError)
            }
            XCTAssertEqual(try Data(contentsOf: fileURL), original, "The unreadable original is untouched")
            var isDirectory: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path, isDirectory: &isDirectory))
            XCTAssertTrue(isDirectory.boolValue, "A conflicting entry is never removed")

            try FileManager.default.removeItem(at: backupURL)
            try WorkspaceUnreadableDocumentBackup.replaceDocument(reduced, at: fileURL)
            XCTAssertEqual(try Data(contentsOf: fileURL), reduced)
            XCTAssertEqual(try Data(contentsOf: backupURL), original, "The backup was published before the replacement")
        }

        func testGuardDoesNotBackUpCleanDocumentsOrOrdinaryTabRemoval() throws {
            let clean = try cleanDocument()
            var model = try JSONDecoder().decode(WorkspaceModel.self, from: clean)
            model.composeTabs.removeLast()
            let withoutGamma = try JSONEncoder().encode(model)
            let fileURL = temporaryRoot.appendingPathComponent("workspace.json")
            try clean.write(to: fileURL)

            try WorkspaceUnreadableDocumentBackup.replaceDocument(withoutGamma, at: fileURL)
            XCTAssertEqual(try Data(contentsOf: fileURL), withoutGamma)
            XCTAssertEqual(try backupFiles().count, 0)
        }

        func testDiskWriterReceiptCarriesTheRecoveryBackupRefusalToTheCaller() async throws {
            let original = try document(mutating: { $0["composeTabs"] = "not-an-array" })
            let reduced = try JSONEncoder().encode(JSONDecoder().decode(WorkspaceModel.self, from: original))
            let fileURL = temporaryRoot.appendingPathComponent("workspace.json")
            try original.write(to: fileURL)
            let backupURL = WorkspaceUnreadableDocumentBackup.backupURL(for: fileURL, documentBytes: original)
            try FileManager.default.createDirectory(at: backupURL, withIntermediateDirectories: false)
            let writer = WorkspaceDiskWriter(
                policy: WorkspaceAppDiskWritePolicy(),
                backend: WorkspaceDiskWriteBackend(
                    queuedAtomicWrite: { data, url in try WorkspaceUnreadableDocumentBackup.replaceDocument(data, at: url) },
                    normalizationAtomicWrite: { data, url in try WorkspaceUnreadableDocumentBackup.replaceDocument(data, at: url) }
                )
            )

            let receipt = await writer.enqueueWorkspaceAwaitingReceipt(data: reduced, url: fileURL, metadata: nil)
            XCTAssertNotNil(WorkspaceManagerViewModel.recoveryBackupBlock(in: receipt))
            XCTAssertEqual(try Data(contentsOf: fileURL), original)

            try FileManager.default.removeItem(at: backupURL)
            let retried = await writer.enqueueWorkspaceAwaitingReceipt(data: reduced, url: fileURL, metadata: nil)
            guard case .written = retried else { return XCTFail("Expected a durable write, got \(retried)") }
            XCTAssertNil(WorkspaceManagerViewModel.recoveryBackupBlock(in: retried))
            XCTAssertEqual(try Data(contentsOf: backupURL), original)
        }

        // MARK: - Fixtures

        private static func tabID(_ ordinal: Int) -> UUID {
            UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", ordinal + 1))!
        }

        private func model() -> WorkspaceModel {
            let date = Date(timeIntervalSince1970: 100)
            let tabs = ["Alpha", "Beta", "Gamma"].enumerated().map { index, name in
                ComposeTabState(id: Self.tabID(index), name: name, lastModified: date, promptText: "prompt \(index)")
            }
            return WorkspaceModel(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                dateModified: date,
                name: "Lossy Fixture",
                repoPaths: ["/synthetic-root"],
                lastUsed: date,
                composeTabs: tabs,
                activeComposeTabID: tabs[0].id
            )
        }

        private func cleanDocument() throws -> Data {
            try document(mutating: { _ in })
        }

        private func document(mutating mutate: (inout [String: Any]) -> Void) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            var object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: encoder.encode(model())) as? [String: Any]
            )
            mutate(&object)
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }

        /// Replaces one tab's `promptText` with a number, which the tab decoder rejects.
        private func corruptingTab(at index: Int, in object: [String: Any]) -> [String: Any] {
            var object = object
            var tabs = object["composeTabs"] as? [[String: Any]] ?? []
            tabs[index]["promptText"] = 42
            object["composeTabs"] = tabs
            return object
        }

        private func backupFiles() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: temporaryRoot, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(WorkspaceUnreadableDocumentBackup.fileNamePrefix) }
        }
    }

    /// Task 0 of the #335 follow-up: a save refused for a missing recovery backup keeps the latest
    /// draft through reconciliation; newer canonical contents merge at compose-tab level, and a
    /// conflicting change fails closed instead of being overwritten.
    @MainActor
    final class WorkspaceRecoveryBackupBlockTests: XCTestCase {
        static let draftMarker = "RECOVERY-BLOCKED-DRAFT"

        func testPeerEditOnAnotherTabMergesAndRetrySavesBoth() async throws {
            let fixture = try await BlockedWindowFixture.make(testCase: self, probe: DraftRefusalProbe())
            let manager = fixture.manager
            try await fixture.blockDraft(promptText: Self.draftMarker)

            fixture.probe.setRefusing(false)
            try await fixture.publishPeer { peer in
                peer.composeTabs.append(ComposeTabState(id: UUID(), name: "Peer tab", lastModified: Date(), promptText: "peer"))
            }

            let local = try XCTUnwrap(manager.workspace(withID: fixture.workspaceID))
            XCTAssertEqual(local.composeTabs.first?.name, Self.draftMarker, "The draft's tab is kept")
            XCTAssertTrue(local.composeTabs.contains { $0.name == "Peer tab" }, "The peer's new tab is merged in")
            XCTAssertNotNil(manager.recoveryBackupBlocks[fixture.workspaceID], "Saving stays blocked until a save succeeds")
            // The merged draft descends from the newer canonical contents, so it is journaled as
            // working state instead of failing every commit with a stale baseline.
            let deadline = Date().addingTimeInterval(10)
            var journaled: WorkspaceModel?
            while Date() < deadline {
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
                journaled = try snapshot.map { try JSONDecoder().decode(WorkspaceModel.self, from: $0.document.documentBytes) }
                if journaled?.composeTabs.first?.name == Self.draftMarker { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertEqual(journaled?.composeTabs.first?.name, Self.draftMarker)
            XCTAssertTrue(journaled?.composeTabs.contains { $0.name == "Peer tab" } ?? false)

            // Seeing the working bytes in the authority doesn't mean this window
            // has consumed the commit. Exercise a later catalog projection before
            // retrying the save, which deliberately refuses a stale write baseline.
            await manager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: fixture.workspaceID)
            let catalog = await fixture.runtime.workspaceStore.snapshot()
            let caughtUp = await fixture.bridge.waitUntilProjected(through: catalog.publicationSequence, timeout: .seconds(10))
            XCTAssertTrue(caughtUp, "The bridge must consume the working commit without an explicit reload")
            let merged = try XCTUnwrap(catalog.workspaces.first { $0.document.workspaceID == fixture.workspaceID })
            let baseline = try XCTUnwrap(manager.fullDocumentWriteBaseline(workspaceID: fixture.workspaceID))
            XCTAssertEqual(baseline.contentDigest, merged.document.contentDigest)
            XCTAssertEqual(baseline.workingRevision, merged.revisions.workingRevision)
            let generation = fixture.bridge.projectionObservationStateForTesting.generation
            let refreshed = await fixture.bridge.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            let projection = await DomainWorkspaceProjectionObserver(bridge: fixture.bridge).waitForProjection(
                afterGeneration: generation, through: catalog.publicationSequence, requireCatalogApplication: true,
                timeout: .seconds(10)
            )
            _ = try XCTUnwrap(projection, "Expected the merged draft to survive a subsequent catalog application")
            XCTAssertNotNil(manager.fullDocumentWriteBaseline(workspaceID: fixture.workspaceID))
            XCTAssertEqual(manager.recoveryBackupBlocks[fixture.workspaceID]?.phase, .saved)
            XCTAssertEqual(
                manager.workspace(withID: fixture.workspaceID)?.composeTabs.first?.name, Self.draftMarker,
                "A later projection never replaces the held draft"
            )

            let retried = await manager.retryRecoveryBackupBlockedSave(workspaceID: fixture.workspaceID)
            XCTAssertTrue(retried)
            XCTAssertNil(manager.recoveryBackupBlocks[fixture.workspaceID])
            let saved = try fixture.savedModel()
            XCTAssertEqual(saved.composeTabs.first?.name, Self.draftMarker)
            XCTAssertTrue(saved.composeTabs.contains { $0.name == "Peer tab" }, "Retry never drops the peer's edit")
        }

        func testConflictingPeerEditFailsClosedUntilTheDraftIsDiscarded() async throws {
            let fixture = try await BlockedWindowFixture.make(testCase: self, probe: DraftRefusalProbe())
            let manager = fixture.manager
            try await fixture.blockDraft(promptText: Self.draftMarker)

            let peerDocument = try await fixture.publishPeer { peer in
                peer.composeTabs[0].name = "peer publication"
            }

            let block = try XCTUnwrap(manager.recoveryBackupBlocks[fixture.workspaceID])
            XCTAssertTrue(block.isConflicted)
            XCTAssertEqual(manager.workspace(withID: fixture.workspaceID)?.composeTabs.first?.name, Self.draftMarker)
            XCTAssertTrue(WorkspaceRecoveryBackupBlockBanner.message(for: block).contains("won't overwrite"))

            fixture.probe.setRefusing(false)
            let retried = await manager.retryRecoveryBackupBlockedSave(workspaceID: fixture.workspaceID)
            XCTAssertFalse(retried, "A conflicted draft is never saved over the newer contents")
            XCTAssertEqual(try Data(contentsOf: peerDocument.fileURL), peerDocument.documentBytes)

            manager.discardRecoveryBlockedDraft(workspaceID: fixture.workspaceID)
            let refreshed = await fixture.bridge.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            XCTAssertNil(manager.recoveryBackupBlocks[fixture.workspaceID])
            XCTAssertEqual(manager.workspace(withID: fixture.workspaceID)?.composeTabs.first?.name, "peer publication")
        }

        func testWorkingCommitDoesNotClearASavedPhaseBlock() {
            let window = WindowState()
            addTeardownBlock { @MainActor in
                window.beginClose()
                await window.tearDown()
            }
            let manager = window.workspaceManager
            let workspaceID = UUID()
            let draft = WorkspaceModel(name: "Phases", repoPaths: [NSTemporaryDirectory()])
            manager.recordRecoveryBackupBlockForTesting(workspaceID: workspaceID, draft: draft, stateVersion: 3, phase: .saved)
            manager.applyRecoveryBackupCommitForTesting(workspaceID: workspaceID, stateVersion: 3, committedPhase: .working)
            XCTAssertNotNil(manager.recoveryBackupBlocks[workspaceID], "A journaled working copy is not the saved document")
            manager.applyRecoveryBackupCommitForTesting(workspaceID: workspaceID, stateVersion: 2, committedPhase: .saved)
            XCTAssertNotNil(manager.recoveryBackupBlocks[workspaceID], "An older save does not cover the blocked draft")
            manager.applyRecoveryBackupCommitForTesting(workspaceID: workspaceID, stateVersion: 3, committedPhase: .saved)
            XCTAssertNil(manager.recoveryBackupBlocks[workspaceID])

            manager.recordRecoveryBackupBlockForTesting(workspaceID: workspaceID, draft: draft, stateVersion: 4, phase: .working)
            manager.applyRecoveryBackupCommitForTesting(workspaceID: workspaceID, stateVersion: 4, committedPhase: .working)
            XCTAssertNil(manager.recoveryBackupBlocks[workspaceID])
        }

        func testUnknownBaseNeverComesFromTheProjectedDraftAndFailsClosed() async throws {
            let fixture = try await BlockedWindowFixture.make(testCase: self, probe: DraftRefusalProbe())
            let manager = fixture.manager
            let gate = CaptureGate()
            manager.recoveryBackupBaseCaptureGateForTesting = { [gate] in await gate.hold() }
            defer {
                manager.recoveryBackupBaseCaptureGateForTesting = nil
                gate.release()
            }
            try await fixture.blockDraft(promptText: Self.draftMarker, waitForBase: false)
            XCTAssertEqual(manager.recoveryBackupBlocks[fixture.workspaceID]?.phase, .working)
            let deadline = Date().addingTimeInterval(10)
            while !gate.isHolding, Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            // A reconciliation while the write baseline still matches may project the window's own
            // draft; it must not become the merge base.
            let refreshed = await fixture.bridge.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            XCTAssertNil(manager.recoveryBackupBlocks[fixture.workspaceID]?.base)

            try await fixture.publishPeer { peer in
                peer.composeTabs[0].name = "peer rename"
            }
            let block = try XCTUnwrap(manager.recoveryBackupBlocks[fixture.workspaceID])
            XCTAssertTrue(block.isConflicted, "An unknown base never lets newer contents silently win")
            XCTAssertEqual(manager.workspace(withID: fixture.workspaceID)?.composeTabs.first?.name, Self.draftMarker)
            gate.release()
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertTrue(manager.recoveryBackupBlocks[fixture.workspaceID]?.isConflicted ?? false)
        }

        func testSavedDocumentRefusalRecordsTheSavedPhaseFromTheTypedLocation() async throws {
            let fixture = try await BlockedWindowFixture.make(testCase: self, probe: DraftRefusalProbe(savedDocumentOnly: true))
            try await fixture.blockDraft(promptText: Self.draftMarker)
            XCTAssertEqual(fixture.manager.recoveryBackupBlocks[fixture.workspaceID]?.phase, .saved)
        }

        func testMergeKeepsAnUnambiguousLocalReorderAndFailsClosedOnConflictingOrders() {
            let a = UUID(), b = UUID(), c = UUID()
            XCTAssertEqual(WorkspaceRecoveryDraftMerge.mergedTabOrder(base: [a, b], draft: [b, a], canonical: [a, b, c]), [b, a, c])
            XCTAssertEqual(WorkspaceRecoveryDraftMerge.mergedTabOrder(base: [a, b], draft: [a, b], canonical: [b, a, c]), [b, a, c])
            XCTAssertNil(WorkspaceRecoveryDraftMerge.mergedTabOrder(base: [a, b, c], draft: [b, a, c], canonical: [a, c, b]))

            let date = Date(timeIntervalSince1970: 1)
            func tab(_ id: UUID, _ name: String) -> ComposeTabState {
                ComposeTabState(id: id, name: name, lastModified: date, promptText: "")
            }
            let id = UUID()
            func model(_ tabs: [ComposeTabState]) -> WorkspaceModel {
                WorkspaceModel(id: id, dateModified: date, name: "W", repoPaths: [], lastUsed: date, composeTabs: tabs, activeComposeTabID: nil)
            }
            let result = WorkspaceRecoveryDraftMerge.merge(
                base: model([tab(a, "A"), tab(b, "B")]),
                draft: model([tab(b, "B"), tab(a, "A")]),
                canonical: model([tab(a, "A"), tab(b, "B"), tab(c, "C")])
            )
            guard case let .merged(merged) = result else { return XCTFail("Expected a merge, got \(result)") }
            XCTAssertEqual(merged.composeTabs.map(\.id), [b, a, c], "The local reorder survives the peer's new tab")
        }

        func testAppEncodedDocumentsSkipTheGuardDecode() throws {
            let model = WorkspaceModel(name: "Encoded \(UUID().uuidString)", repoPaths: ["/r"])
            let document = try DomainWorkspaceAuthorityClient.document(
                for: model,
                fileURL: URL(fileURLWithPath: "/tmp/encoded-\(UUID().uuidString)/workspace.json")
            )
            let before = WorkspaceUnreadableDocumentBackup.lossyDecodeCountForTesting.withLock { $0 }
            XCTAssertFalse(WorkspaceUnreadableDocumentBackup.documentRequiresPreservation(document.documentBytes))
            XCTAssertEqual(WorkspaceUnreadableDocumentBackup.lossyDecodeCountForTesting.withLock { $0 }, before)
        }

        /// End to end with the real app guard and a really corrupted tab (no probe).
        func testRealGuardRefusesDiscardingCorruptedTabUntilBackupSucceeds() async throws {
            let root = FileManager.default.temporaryDirectory
                .resolvingSymlinksInPath()
                .appendingPathComponent("real-guard-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let storage = root.appendingPathComponent("storage", isDirectory: true)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "real-guard",
                storageDirectory: root.appendingPathComponent("authority", isDirectory: true),
                workspaceStorageDirectory: storage,
                eventDirectory: root.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: root.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil,
                durableReplacementGuard: WorkspaceUnreadableDocumentBackup.durableReplacementGuard
            ))
            try await runtime.start()
            addTeardownBlock {
                _ = await runtime.shutdown()
                try? FileManager.default.removeItem(at: root)
            }
            let date = Date(timeIntervalSince1970: 100)
            let model = WorkspaceModel(
                id: UUID(),
                dateModified: date,
                name: "Corrupted",
                repoPaths: [root.path],
                lastUsed: date,
                composeTabs: ["Alpha", "Beta"].map { ComposeTabState(id: UUID(), name: $0, lastModified: date, promptText: $0) },
                activeComposeTabID: nil
            )
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(model)) as? [String: Any])
            var tabs = try XCTUnwrap(object["composeTabs"] as? [[String: Any]])
            tabs[1]["promptText"] = 42
            object["composeTabs"] = tabs
            let original = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            let fileURL = storage.appendingPathComponent("Corrupted-\(model.id.uuidString)/workspace.json")
            let originalDocument = try DomainWorkspaceDocument.decode(documentBytes: original, fileURL: fileURL)
            func run(_ command: DomainWorkspaceCommand) async -> DomainCommandOutcome {
                await runtime.workspaceStore.execute(.init(operationID: UUID(), origin: .appPresentation(windowID: 1), command: command))
            }
            let created = await run(.createWorkspace(originalDocument))
            XCTAssertEqual(created.disposition, .applied)
            let reduced = try JSONEncoder().encode(JSONDecoder().decode(WorkspaceModel.self, from: original))
            let reducedDocument = try DomainWorkspaceDocument.decode(documentBytes: reduced, fileURL: fileURL)
            let replaced = await run(.replaceWorkingDocument(reducedDocument))
            XCTAssertEqual(replaced.disposition, .applied)

            let locator = WorkspaceUnreadableDocumentBackup.backupURL(for: fileURL, documentBytes: original)
            try FileManager.default.createDirectory(at: locator, withIntermediateDirectories: false)
            let refused = await run(.saveWorkspaceDocument(workspaceID: model.id))
            XCTAssertEqual(refused.errorCode, .recoveryBackupRequired)
            XCTAssertEqual(try Data(contentsOf: fileURL), original)

            try FileManager.default.removeItem(at: locator)
            let saved = await run(.saveWorkspaceDocument(workspaceID: model.id))
            XCTAssertEqual(saved.disposition, .applied)
            XCTAssertEqual(try Data(contentsOf: fileURL), reduced)
            XCTAssertEqual(try Data(contentsOf: locator), original)
        }
    }

    @MainActor
    private final class CaptureGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var isHolding = false

        func hold() async {
            guard !released else { return }
            isHolding = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    /// Simulates "this window's saves are blocked": refuses every durable replacement carrying the
    /// draft marker. The real discarded-bytes policy is covered end to end above.
    private final class DraftRefusalProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var refusing = true
        private let savedDocumentOnly: Bool

        init(savedDocumentOnly: Bool = false) {
            self.savedDocumentOnly = savedDocumentOnly
        }

        func setRefusing(_ value: Bool) {
            lock.withLock { refusing = value }
        }

        func protect(_ replacement: DomainDurableReplacement) throws {
            guard lock.withLock({ refusing }),
                  !savedDocumentOnly || replacement.location == .savedDocument,
                  String(decoding: replacement.replacementBytes, as: UTF8.self)
                  .contains(WorkspaceRecoveryBackupBlockTests.draftMarker)
            else { return }
            throw WorkspaceRecoveryBackupBlockedError(reason: "writeFailed(\"temp_open_failed_28\")")
        }
    }

    @MainActor
    private struct BlockedWindowFixture {
        let window: WindowState
        let runtime: MCPDomainRuntime
        let bridge: DomainWorkspacePresentationBridge
        let probe: DraftRefusalProbe
        let workspaceID: UUID
        let fileURL: URL
        let before: WorkspaceModel
        let beforeRevision: UInt64
        let beforeDigest: String

        var manager: WorkspaceManagerViewModel {
            window.workspaceManager
        }

        static func make(testCase: XCTestCase, probe: DraftRefusalProbe) async throws -> Self {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("recovery-blocked-draft-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "recovery-blocked-draft",
                storageDirectory: root.appendingPathComponent("authority", isDirectory: true),
                workspaceStorageDirectory: root.appendingPathComponent("storage", isDirectory: true),
                eventDirectory: root.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: root.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil,
                durableReplacementGuard: DomainDurableReplacementGuard { try probe.protect($0) }
            ))
            try await runtime.start()
            let previousStoragePath = UserDefaults.standard.string(forKey: "GlobalCustomStorageURL")
            UserDefaults.standard.set(root.appendingPathComponent("storage").path, forKey: "GlobalCustomStorageURL")
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState(domainRuntime: runtime)
            WindowStatesManager.shared.registerWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            testCase.addTeardownBlock { @MainActor in
                window.beginClose()
                await window.domainWorkspacePresentationBridgeForTesting?.stopAndJoinForTesting()
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
                _ = await runtime.shutdown()
                await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
                if let previousStoragePath {
                    UserDefaults.standard.set(previousStoragePath, forKey: "GlobalCustomStorageURL")
                } else {
                    UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
                }
                try? FileManager.default.removeItem(at: root)
            }
            let manager = window.workspaceManager
            await manager.awaitInitialized()
            let creation = try manager.createPersistentWorkspace(name: "Recovery Blocked", repoPaths: [root.path])
            let created = try await creation.publishedWorkspace()
            let switched = await manager.switchWorkspace(to: created, saveState: false, reason: "recoveryBackupBlockTest")
            XCTAssertTrue(switched.didSwitch)
            let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
            let refreshed = await bridge.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            // A peer journals a benign working edit, so the window's draft commit discards durable
            // working bytes and the probe can refuse it (a clean journal discards nothing).
            let cleanValue = await runtime.workspaceStore.canonicalWorkspaceSnapshot(created.id)
            let clean = try XCTUnwrap(cleanValue)
            var benign = try JSONDecoder().decode(WorkspaceModel.self, from: clean.document.documentBytes)
            benign.composeTabs[0].name = "benign working edit"
            let benignOutcome = try await DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -990)
                .replaceWorkingFailClosed(benign, fileURL: clean.document.fileURL, expectedWorkspaceRevision: clean.revisions.workingRevision)
            XCTAssertEqual(benignOutcome.disposition, .applied)
            let benignRefresh = await bridge.refreshForAgentAdmission()
            XCTAssertTrue(benignRefresh)
            XCTAssertEqual(manager.workspace(withID: created.id)?.composeTabs.first?.name, "benign working edit")
            let snapshotValue = await runtime.workspaceStore.canonicalWorkspaceSnapshot(created.id)
            let snapshot = try XCTUnwrap(snapshotValue)
            return try Self(
                window: window,
                runtime: runtime,
                bridge: bridge,
                probe: probe,
                workspaceID: created.id,
                fileURL: snapshot.document.fileURL,
                before: JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes),
                beforeRevision: snapshot.revisions.workingRevision,
                beforeDigest: snapshot.document.contentDigest
            )
        }

        /// Renames the first tab (a field no view model mirrors back) and saves; the probe
        /// refuses it, so nothing durable changes.
        func blockDraft(promptText: String, waitForBase: Bool = true) async throws {
            var draft = try XCTUnwrap(manager.workspace(withID: workspaceID))
            draft.composeTabs[0].name = promptText
            let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == workspaceID })
            manager.workspaces[index] = draft
            let canonicalBefore = try Data(contentsOf: fileURL)
            do {
                _ = try await manager.saveWorkspaceToFileAsync(draft, source: "recoveryBackupBlockTest")
                XCTFail("The save must be refused while the recovery backup cannot be made")
            } catch {}
            XCTAssertNotNil(manager.recoveryBackupBlocks[workspaceID])
            XCTAssertEqual(try Data(contentsOf: fileURL), canonicalBefore)
            guard waitForBase else { return }
            let deadline = Date().addingTimeInterval(10)
            while manager.recoveryBackupBlocks[workspaceID]?.base == nil, Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertNotNil(manager.recoveryBackupBlocks[workspaceID]?.base, "The draft's base is captured")
        }

        /// Another writer edits the authority's current contents and saves them.
        @discardableResult
        func publishPeer(_ mutate: (inout WorkspaceModel) -> Void) async throws -> DomainWorkspaceDocument {
            let currentValue = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            let current = try XCTUnwrap(currentValue)
            var peer = try JSONDecoder().decode(WorkspaceModel.self, from: current.document.documentBytes)
            mutate(&peer)
            let peerDocument = try DomainWorkspaceAuthorityClient.document(for: peer, fileURL: fileURL)
            let peerClient = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -991)
            let peerSave = try await peerClient.saveFailClosed(
                peerDocument,
                expectedWorkspaceRevision: current.revisions.workingRevision,
                expectedContentDigest: current.document.contentDigest
            )
            XCTAssertEqual(peerSave.saved?.disposition, .applied)
            let refreshed = await bridge.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            return peerDocument
        }

        func savedModel() throws -> WorkspaceModel {
            try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: fileURL))
        }
    }

    /// App-side policy edges from the #1619 review.
    final class WorkspaceRecoveryBackupPolicyTests: XCTestCase {
        private var root: URL!

        override func setUp() async throws {
            WorkspaceFileDecodeCache.shared.removeAllForTesting()
            root = FileManager.default.temporaryDirectory
                .resolvingSymlinksInPath()
                .appendingPathComponent("recovery-policy-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        override func tearDown() async throws {
            try? FileManager.default.removeItem(at: root)
        }

        func testWorkspaceIndexIsNotRoutedThroughThePreservationPolicy() throws {
            let indexURL = root.appendingPathComponent("workspacesIndex.json")
            try Data("[not a workspace]".utf8).write(to: indexURL)
            try WorkspaceUnreadableDocumentBackup.replaceDocument(Data("[]".utf8), at: indexURL)
            XCTAssertEqual(try Data(contentsOf: indexURL), Data("[]".utf8))
            XCTAssertTrue(try backups().isEmpty)
        }

        func testUnreadableOriginalIsNeverRenamedOver() throws {
            let fileURL = root.appendingPathComponent("workspace.json")
            let original = try corruptedDocument()
            try original.write(to: fileURL)
            XCTAssertEqual(chmod(fileURL.path, 0), 0)
            defer { chmod(fileURL.path, 0o600) }
            XCTAssertThrowsError(try WorkspaceUnreadableDocumentBackup.replaceDocument(Data("{}".utf8), at: fileURL)) {
                XCTAssertEqual(WorkspaceRecoveryBackupReason(raw: ($0 as? WorkspaceRecoveryBackupBlockedError)?.reason ?? "").kind, .unreadableOriginal)
            }
            XCTAssertEqual(chmod(fileURL.path, 0o600), 0)
            XCTAssertEqual(try Data(contentsOf: fileURL), original)
        }

        func testSameIDStashedCopyDoesNotHideAnUnreadableComposedTab() throws {
            let tabID = UUID()
            let date = Date(timeIntervalSince1970: 100)
            let olderValid = ComposeTabState(id: tabID, name: "Alpha", lastModified: date, promptText: "old")
            var model = WorkspaceModel(
                id: UUID(), dateModified: date, name: "Stash", repoPaths: ["/r"], lastUsed: date,
                composeTabs: [olderValid, ComposeTabState(id: UUID(), name: "Beta", lastModified: date, promptText: "b")],
                activeComposeTabID: nil
            )
            model.stashedTabs = [StashedTab(tab: olderValid, stashedAt: date)]
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(model)) as? [String: Any])
            var tabs = try XCTUnwrap(object["composeTabs"] as? [[String: Any]])
            tabs[0]["promptText"] = 42
            object["composeTabs"] = tabs
            let original = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            let reduced = try JSONEncoder().encode(JSONDecoder().decode(WorkspaceModel.self, from: original))
            let fileURL = root.appendingPathComponent("workspace.json")
            try original.write(to: fileURL)
            let locator = WorkspaceUnreadableDocumentBackup.backupURL(for: fileURL, documentBytes: original)
            try FileManager.default.createDirectory(at: locator, withIntermediateDirectories: false)

            XCTAssertThrowsError(try WorkspaceUnreadableDocumentBackup.replaceDocument(reduced, at: fileURL))
            XCTAssertEqual(try Data(contentsOf: fileURL), original)
        }

        func testUnreadableStashCountsAsALossyDecode() throws {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(
                WorkspaceModel(name: "Stash", repoPaths: ["/r"])
            )) as? [String: Any])
            object["stashedTabs"] = "not-an-array"
            let bytes = try JSONSerialization.data(withJSONObject: object)
            XCTAssertTrue(try JSONDecoder().decode(WorkspaceModel.self, from: bytes).composeTabsDecodeWasLossy)
            XCTAssertTrue(WorkspaceUnreadableDocumentBackup.documentRequiresPreservation(bytes))
        }

        func testBannerReasonsAreReadableAndGuidanceMatchesTheCause() {
            let diskFull = WorkspaceRecoveryBackupReason(raw: #"recoveryBackupRequired(location: "saved_document", reason: "writeFailed(\"temp_open_failed_28\")")"#)
            XCTAssertEqual(diskFull.kind, .diskFull)
            XCTAssertTrue(diskFull.guidance.contains("disk space"))
            let conflict = WorkspaceRecoveryBackupReason(raw: "conflictingEntry(\"workspace.unreadable-x.json\")")
            XCTAssertEqual(conflict.kind, .conflictingEntry)
            XCTAssertFalse(conflict.guidance.contains("disk space"))
            let block = WorkspaceRecoveryBackupBlock(
                workspaceID: UUID(), reason: #"writeFailed("temp_open_failed_13")"#, phase: .saved,
                draft: WorkspaceModel(name: "W", repoPaths: []), draftStateVersion: 0, baseDigest: nil
            )
            let message = WorkspaceRecoveryBackupBlockBanner.message(for: block)
            XCTAssertTrue(message.contains("permission"))
            XCTAssertFalse(message.contains("writeFailed"), "Raw diagnostics are not shown")
            XCTAssertTrue(message.contains("kept only in this window"))
        }

        @MainActor
        func testLegacySaveReportsNonRecoveryWriteFailures() async throws {
            let window = WindowState()
            addTeardownBlock { @MainActor in
                window.beginClose()
                await window.tearDown()
            }
            let manager = window.workspaceManager
            await manager.awaitInitialized()
            let workspace = WorkspaceModel(name: "Legacy Save", repoPaths: [root.path])
            let fileURL = try await manager.saveWorkspaceToFileAsync(workspace, baseRoot: root, metadata: nil)
            let directory = fileURL.deletingLastPathComponent()
            XCTAssertEqual(chmod(directory.path, 0o555), 0)
            defer { chmod(directory.path, 0o755) }
            do {
                _ = try await manager.saveWorkspaceToFileAsync(workspace, baseRoot: root, metadata: nil)
                XCTFail("A failed write must not be reported as a successful save")
            } catch {}
        }

        private func corruptedDocument() throws -> Data {
            let date = Date(timeIntervalSince1970: 100)
            let model = WorkspaceModel(
                id: UUID(), dateModified: date, name: "C", repoPaths: ["/r"], lastUsed: date,
                composeTabs: [ComposeTabState(id: UUID(), name: "A", lastModified: date, promptText: "a")],
                activeComposeTabID: nil
            )
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(model)) as? [String: Any])
            var tabs = try XCTUnwrap(object["composeTabs"] as? [[String: Any]])
            tabs[0]["promptText"] = 42
            object["composeTabs"] = tabs
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }

        private func backups() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(WorkspaceUnreadableDocumentBackup.fileNamePrefix) }
        }
    }
#endif

/// Pins the workspace/session colour palette, which external readers (the Agents Map) copy by id
/// and reference hex.
final class WorkspaceColorPaletteTests: XCTestCase {
    private struct Row {
        let id: String
        let name: String
        let light: UInt32
        let dark: UInt32
        /// The live system colour the app renders; nil for the fixed legacy `magenta`.
        let system: NSColor?
    }

    /// The documented contract table (`docs/architecture/workspace-colors.md`), in menu order.
    private let contract: [Row] = [
        Row(id: "red", name: "Red", light: 0xFF383C, dark: 0xFF4245, system: .systemRed),
        Row(id: "orange", name: "Orange", light: 0xFF8D28, dark: 0xFF9230, system: .systemOrange),
        Row(id: "yellow", name: "Yellow", light: 0xFFCC00, dark: 0xFFD600, system: .systemYellow),
        Row(id: "green", name: "Green", light: 0x34C759, dark: 0x30D158, system: .systemGreen),
        Row(id: "lime", name: "Mint", light: 0x00C8B3, dark: 0x00DAC3, system: .systemMint),
        Row(id: "teal", name: "Teal", light: 0x00C3D0, dark: 0x00D2E0, system: .systemTeal),
        Row(id: "aqua", name: "Cyan", light: 0x00C0E8, dark: 0x3CD3FE, system: .systemCyan),
        Row(id: "blue", name: "Blue", light: 0x0088FF, dark: 0x0091FF, system: .systemBlue),
        Row(id: "indigo", name: "Indigo", light: 0x6155F5, dark: 0x6D7CFF, system: .systemIndigo),
        Row(id: "violet", name: "Purple", light: 0xCB30E0, dark: 0xDB34F2, system: .systemPurple),
        Row(id: "pink", name: "Pink", light: 0xFF2D55, dark: 0xFF375F, system: .systemPink),
        Row(id: "brown", name: "Brown", light: 0xAC7F5E, dark: 0xB78A66, system: .systemBrown),
        Row(id: "grey", name: "Gray", light: 0x8E8E93, dark: 0x98989D, system: .systemGray),
        Row(id: "magenta", name: "Magenta", light: 0xC23BB0, dark: 0xE15FD0, system: nil)
    ]

    private var offered: [Row] {
        contract.filter { $0.id != "magenta" }
    }

    func testPaletteMatchesDocumentedIdsNamesAndOrder() {
        XCTAssertEqual(WorkspaceColor.allCases.map(\.rawValue), contract.map(\.id))
        XCTAssertEqual(WorkspaceColor.allCases.map(\.displayName), contract.map(\.name))
        XCTAssertEqual(Set(WorkspaceColor.allCases.map(\.id)).count, 14)
        XCTAssertEqual(WorkspaceColor.blue.accessibilityLabel, "Workspace color: Blue")
        XCTAssertEqual(WorkspaceColor.grey.accessibilityLabel, "Workspace color: Gray")
        for row in contract {
            let color = WorkspaceColor(rawValue: row.id)
            XCTAssertEqual(color?.lightHex, row.light, row.id)
            XCTAssertEqual(color?.darkHex, row.dark, row.id)
        }
    }

    func testPaletteIsSupersetOfAgentsMapIds() {
        let mapIDs: Set = ["red", "orange", "yellow", "green", "aqua", "blue", "violet", "magenta", "grey"]
        XCTAssertTrue(mapIDs.isSubset(of: Set(WorkspaceColor.allCases.map(\.rawValue))))
    }

    /// Palette colours render the live Apple system colour (so they track macOS retunes, dark mode
    /// and Increase Contrast); only the legacy `magenta` renders its fixed reference hex.
    func testRenderedColorUsesLiveSystemColorPerAppearance() throws {
        let appearances = try [
            XCTUnwrap(NSAppearance(named: .aqua)),
            XCTUnwrap(NSAppearance(named: .darkAqua)),
            XCTUnwrap(NSAppearance(named: .accessibilityHighContrastAqua)),
            XCTUnwrap(NSAppearance(named: .accessibilityHighContrastDarkAqua))
        ]
        for row in contract {
            let color = try XCTUnwrap(WorkspaceColor(rawValue: row.id))
            if let system = row.system {
                for appearance in appearances {
                    XCTAssertEqual(
                        rendered(color.nsColor, in: appearance),
                        rendered(system, in: appearance),
                        "\(row.id) \(appearance.name.rawValue)"
                    )
                }
            } else {
                XCTAssertEqual(rendered(color.nsColor, in: appearances[0]), row.light, "\(row.id) light")
                XCTAssertEqual(rendered(color.nsColor, in: appearances[1]), row.dark, "\(row.id) dark")
            }
        }
    }

    func testResolveNormalizesAndTreatsUnknownOrEmptyAsNone() {
        XCTAssertEqual(WorkspaceColor.resolve("  Blue "), .blue)
        XCTAssertEqual(WorkspaceColor.resolve("GREY"), .grey)
        XCTAssertEqual(WorkspaceColor.resolve("magenta"), .magenta, "legacy ids keep resolving")
        XCTAssertNil(WorkspaceColor.resolve("gray"), "only the persisted id spelling is accepted")
        XCTAssertNil(WorkspaceColor.resolve("chartreuse"))
        XCTAssertNil(WorkspaceColor.resolve("   "))
        XCTAssertNil(WorkspaceColor.resolve(nil))
    }

    /// The pickers: None then the Apple palette in declaration order, exactly one selected option
    /// for every selection, and unique ids. The legacy `magenta` is listed only while selected.
    func testPickerOptionsListNoneThenPaletteWithExactlyOneSelected() {
        for selection in [nil] + WorkspaceColor.allCases.map(Optional.some) {
            let options = WorkspaceColorPickerOption.options(selection: selection)
            let expected = offered + (selection == .magenta ? contract.filter { $0.id == "magenta" } : [])
            XCTAssertEqual(options.count, expected.count + 1)
            XCTAssertEqual(options.map(\.color), [nil] + expected.map { WorkspaceColor(rawValue: $0.id) })
            XCTAssertEqual(options.map(\.label), ["None"] + expected.map(\.name))
            XCTAssertEqual(options.filter(\.isSelected).map(\.color), [selection])
            XCTAssertEqual(Set(options.map(\.id)).count, options.count)
        }
        XCTAssertEqual(WorkspaceColor.pickerColors().count, 13)
        XCTAssertFalse(WorkspaceColor.pickerColors().contains(.magenta))
    }

    private func rendered(_ color: NSColor, in appearance: NSAppearance) -> UInt32? {
        var hex: UInt32?
        appearance.performAsCurrentDrawingAppearance {
            guard let srgb = color.usingColorSpace(.sRGB) else { return }
            let r = UInt32((srgb.redComponent * 255).rounded())
            let g = UInt32((srgb.greenComponent * 255).rounded())
            let b = UInt32((srgb.blueComponent * 255).rounded())
            hex = (r << 16) | (g << 8) | b
        }
        return hex
    }
}

/// Pins the `workspace.json` `color` key: optional, raw id, tolerant of unknown values.
final class WorkspaceModelColorCodingTests: XCTestCase {
    func testColorRoundTripsUnderTopLevelColorKey() throws {
        let workspace = WorkspaceModel(name: "Colored", repoPaths: ["/tmp/colored"], color: "teal")
        let data = try JSONEncoder().encode(workspace)

        XCTAssertEqual(try topLevelObject(data)["color"] as? String, "teal")
        let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: data)
        XCTAssertEqual(decoded.color, "teal")
        XCTAssertEqual(decoded.workspaceColor, .teal)
        XCTAssertEqual(decoded, workspace)
    }

    func testLegacyDocumentWithoutColorDecodesToNoneAndReencodesWithoutKey() throws {
        let legacy = WorkspaceModel(name: "Legacy", repoPaths: [])
        var object = try topLevelObject(JSONEncoder().encode(legacy))
        object.removeValue(forKey: "color")
        let legacyData = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: legacyData)
        XCTAssertNil(decoded.color)
        XCTAssertNil(decoded.workspaceColor)
        XCTAssertFalse(try topLevelObject(JSONEncoder().encode(decoded)).keys.contains("color"))
    }

    func testUnknownIdIsPreservedOnReencodeButRendersAsNone() throws {
        let decoded = try decodeWorkspace(color: "chartreuse")
        XCTAssertEqual(decoded.color, "chartreuse")
        XCTAssertNil(decoded.workspaceColor)
        XCTAssertEqual(try topLevelObject(JSONEncoder().encode(decoded))["color"] as? String, "chartreuse")
    }

    func testDecodeNormalizesCaseAndWhitespaceAndDropsEmptyOrMistypedValues() throws {
        XCTAssertEqual(try decodeWorkspace(color: "  Blue ").color, "blue")
        XCTAssertNil(try decodeWorkspace(color: "").color)
        XCTAssertNil(try decodeWorkspace(color: "   ").color)
        XCTAssertNil(try decodeWorkspace(color: 7).color, "a mistyped value must not fail the workspace decode")
    }

    private func decodeWorkspace(color: Any) throws -> WorkspaceModel {
        var object = try topLevelObject(JSONEncoder().encode(WorkspaceModel(name: "Fixture", repoPaths: [])))
        object["color"] = color
        return try JSONDecoder().decode(
            WorkspaceModel.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
    }

    private func topLevelObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
