import Foundation
@testable import RepoPromptFileSystem
@testable import RepoPromptWorkspaceContext
import XCTest

final class WorkspaceSearchDecodedContentCacheTests: XCTestCase {
    func testRepeatedScanReusesNativeTextWithinBudgetAndEvictsWhenFull() async throws {
        let text = String(repeating: "needle 🚀\n", count: 256)
        let bytes = text.utf8.count
        let cache = WorkspaceSearchDecodedContentCache(maxEntryCount: 8, maxEstimatedCost: bytes * 3)
        let root = UUID()
        let keys = (0 ..< 4).map { i in
            WorkspaceSearchContentCacheKey(rootID: root, fileID: UUID(), standardizedRelativePath: "file-\(i)")
        }
        for key in keys.prefix(3) {
            _ = try await load(text, for: key, into: cache)
        }
        for key in keys.prefix(3) {
            let cached = await cache.cachedSnapshot(for: key, invalidationEpoch: 0)
            XCTAssertEqual(cached?.content?.utf8.count, bytes)
        }
        _ = try await load(text, for: keys[3], into: cache)
        let oldest = await cache.cachedSnapshot(for: keys[0], invalidationEpoch: 0)
        let newest = await cache.cachedSnapshot(for: keys[3], invalidationEpoch: 0)
        XCTAssertNil(oldest)
        XCTAssertEqual(newest?.content, text)
        let invalidated = await cache.cachedSnapshot(for: keys[3], invalidationEpoch: 1)
        XCTAssertNil(invalidated)
    }

    func testScanLargerThanEntryBudgetStillReusesFilesInPathOrder() async throws {
        let cache = WorkspaceSearchDecodedContentCache(maxEntryCount: 40)
        let root = UUID()
        let keys = (0 ..< 50).map { i in
            WorkspaceSearchContentCacheKey(rootID: root, fileID: UUID(), standardizedRelativePath: "file-\(i)")
        }
        func scan() async throws -> [UInt64] {
            var revisions: [UInt64] = []
            for key in keys {
                let revision = try await load("text", for: key, into: cache)
                revisions.append(revision)
            }
            return revisions
        }
        let first = try await scan()
        let second = try await scan()
        let reused = zip(first, second).count(where: { $0.0 == $0.1 })
        XCTAssertGreaterThan(reused, keys.count / 4)
        XCTAssertLessThanOrEqual(reused, 40)
        // Returning to a narrow scope should still find recently read files.
        for key in keys.suffix(10) {
            let cached = await cache.cachedSnapshot(for: key, invalidationEpoch: 0)
            XCTAssertEqual(cached?.content, "text")
        }
    }

    func testConcurrentReadsOfSameVersionShareThePublishedRevision() async throws {
        let cache = WorkspaceSearchDecodedContentCache()
        let key = WorkspaceSearchContentCacheKey(rootID: UUID(), fileID: UUID(), standardizedRelativePath: "file")
        let file = Self.snapshot("same")
        let watched = try await cache.snapshot(for: key, fingerprint: nil, invalidationEpoch: 0) {
            _ = try await cache.snapshot(for: key, fingerprint: file.fingerprint, invalidationEpoch: 0) { file }
            return file
        }
        let retained = await cache.cachedSnapshot(for: key, invalidationEpoch: 0)
        XCTAssertEqual(watched?.content, "same")
        XCTAssertEqual(watched?.revision, retained?.revision)
        #if DEBUG
            let stats = await cache.snapshotForTesting()
            XCTAssertEqual(stats.acceptedLoadCount, 1)
        #endif
    }

    func testLateWatchedReadCannotOverwriteConcurrentValidatedEntry() async throws {
        let cache = WorkspaceSearchDecodedContentCache()
        let key = WorkspaceSearchContentCacheKey(rootID: UUID(), fileID: UUID(), standardizedRelativePath: "file")
        let old = Self.snapshot("old", fileNumber: 1)
        let current = Self.snapshot("new", fileNumber: 2)
        let late = try await cache.snapshot(for: key, fingerprint: nil, invalidationEpoch: 0) {
            _ = try await cache.snapshot(for: key, fingerprint: current.fingerprint, invalidationEpoch: 0) { current }
            return old
        }
        XCTAssertNil(late)
        let retained = await cache.cachedSnapshot(for: key, invalidationEpoch: 0)
        XCTAssertEqual(retained?.content, "new")
    }

    func testEvictionCannotLetAnOlderWatchedReadPublishAfterItsReplacement() async throws {
        let cache = WorkspaceSearchDecodedContentCache(maxEntryCount: 2)
        let root = UUID()
        let key = WorkspaceSearchContentCacheKey(rootID: root, fileID: UUID(), standardizedRelativePath: "file")
        let current = Self.snapshot("new", fileNumber: 2)
        let late = try await cache.snapshot(for: key, fingerprint: nil, invalidationEpoch: 0) {
            _ = try await cache.snapshot(for: key, fingerprint: current.fingerprint, invalidationEpoch: 0) { current }
            for path in ["second", "third"] {
                let other = WorkspaceSearchContentCacheKey(rootID: root, fileID: UUID(), standardizedRelativePath: path)
                _ = try await cache.snapshot(for: other, fingerprint: nil, invalidationEpoch: 0) { Self.snapshot("other") }
            }
            let evicted = await cache.cachedSnapshot(for: key, invalidationEpoch: 0)
            XCTAssertNil(evicted)
            return Self.snapshot("old")
        }
        XCTAssertNil(late)
        let retained = await cache.cachedSnapshot(for: key, invalidationEpoch: 0)
        XCTAssertNil(retained)
    }

    func testStrictRetryDoesNotJoinAReadFencedByACompetingResult() async throws {
        let cache = WorkspaceSearchDecodedContentCache()
        let key = WorkspaceSearchContentCacheKey(rootID: UUID(), fileID: UUID(), standardizedRelativePath: "file")
        let requested = Self.snapshot("new", fileNumber: 2)
        let entered = expectation(description: "Strict read started")
        let retryEntered = expectation(description: "Retry started a fresh validated read")
        let barrier = AsyncStream<Void>.makeStream()
        defer { barrier.continuation.finish() }
        let first = Task {
            try await cache.snapshot(for: key, fingerprint: requested.fingerprint, invalidationEpoch: 0) {
                entered.fulfill()
                for await _ in barrier.stream {}
                return requested
            }
        }
        await fulfillment(of: [entered], timeout: 5)
        let competing = try await cache.snapshot(for: key, fingerprint: nil, invalidationEpoch: 0) {
            Self.snapshot("old")
        }
        XCTAssertEqual(competing?.content, "old")
        let retry = Task {
            try await cache.snapshot(for: key, fingerprint: requested.fingerprint, invalidationEpoch: 0) {
                retryEntered.fulfill()
                return requested
            }
        }
        await fulfillment(of: [retryEntered], timeout: 5)
        barrier.continuation.finish()
        let retired = try await first.value
        let result = try await retry.value
        XCTAssertNil(retired)
        XCTAssertEqual(result?.content, "new")
        let cached = await cache.cachedSnapshot(for: key, invalidationEpoch: 0)
        XCTAssertEqual(cached?.revision, result?.revision)
    }

    func testWatchedReadInvalidatedInFlightIsNeverPublished() async throws {
        let cache = WorkspaceSearchDecodedContentCache()
        let key = WorkspaceSearchContentCacheKey(rootID: UUID(), fileID: UUID(), standardizedRelativePath: "file")
        let invalidated = try await cache.snapshot(for: key, fingerprint: nil, invalidationEpoch: 0) {
            await cache.invalidate(key, through: 0)
            return Self.snapshot("invalidated")
        }
        XCTAssertNil(invalidated)
        let cached = await cache.cachedSnapshot(for: key, invalidationEpoch: 0)
        XCTAssertNil(cached)
    }

    private func load(
        _ text: String,
        for key: WorkspaceSearchContentCacheKey,
        into cache: WorkspaceSearchDecodedContentCache
    ) async throws -> UInt64 {
        let snapshot = Self.snapshot(text)
        let entry = try await cache.snapshot(for: key, fingerprint: snapshot.fingerprint, invalidationEpoch: 0) { snapshot }
        return try XCTUnwrap(entry).revision
    }

    private static func snapshot(_ text: String, fileNumber: UInt64 = 1) -> ValidatedFileContentSnapshot {
        let fingerprint = FileContentFingerprint(
            deviceID: 1, fileNumber: fileNumber, byteSize: Int64(text.utf8.count), modificationSeconds: 0,
            modificationNanoseconds: 0, statusChangeSeconds: 0, statusChangeNanoseconds: 0
        )
        return ValidatedFileContentSnapshot(
            content: text, detectedEncodingRawValue: String.Encoding.utf8.rawValue,
            modificationDate: fingerprint.modificationDate, fingerprint: fingerprint
        )
    }
}
