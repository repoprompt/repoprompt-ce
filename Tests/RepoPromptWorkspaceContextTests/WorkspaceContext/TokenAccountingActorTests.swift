import Foundation
import os
import RepoPromptFileSystem
@testable import RepoPromptWorkspaceContext
@testable import RepoPromptWorkspaceContextTestSupport
import XCTest

final class TokenAccountingActorTests: XCTestCase {
    private static let hangGuardTimeout: Duration = .seconds(30)

    private enum TestFailure: Error, CustomStringConvertible {
        case timedOut(String)

        var description: String {
            switch self {
            case let .timedOut(detail): "Timed out waiting for: \(detail)"
            }
        }
    }

    /// Lock-backed deterministic per-marker token counter gate with synchronous `openAllGatesNow()`
    /// for safe `defer` cleanup and zero polling loops.
    private final class ControllableTokenCounter: Sendable {
        struct Snapshot {
            let enteredMarkers: [String]
            let prioritiesByMarker: [String: TaskPriority]
            let completedMarkers: Set<String>
            let cancelledMarkers: Set<String>
            let activeCount: Int
            let invocationCount: Int
        }

        private struct GateEntry {
            var isOpen = false
            var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        }

        private struct State {
            var gatesByMarker: [String: GateEntry] = [:]
            var allGatesOpen = false
            var enteredMarkers: [String] = []
            var prioritiesByMarker: [String: TaskPriority] = [:]
            var completedMarkers: Set<String> = []
            var cancelledMarkers: Set<String> = []
            var activeCount = 0
            var invocationCount = 0
            var stateWaiters: [UUID: (predicate: @Sendable (Snapshot) -> Bool, continuation: CheckedContinuation<Void, Error>)] = [:]

            var snapshot: Snapshot {
                Snapshot(
                    enteredMarkers: enteredMarkers,
                    prioritiesByMarker: prioritiesByMarker,
                    completedMarkers: completedMarkers,
                    cancelledMarkers: cancelledMarkers,
                    activeCount: activeCount,
                    invocationCount: invocationCount
                )
            }

            mutating func drainSatisfiedWaiters() -> [CheckedContinuation<Void, Error>] {
                let snap = snapshot
                var matched: [CheckedContinuation<Void, Error>] = []
                for (id, waiter) in stateWaiters where waiter.predicate(snap) {
                    matched.append(waiter.continuation)
                    stateWaiters.removeValue(forKey: id)
                }
                return matched
            }
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func snapshot() -> Snapshot {
            state.withLock { $0.snapshot }
        }

        func openGate(forMarker marker: String) {
            let (gateWaiters, stateWaiters) = state.withLock { current -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Error>]) in
                var entry = current.gatesByMarker[marker] ?? GateEntry()
                entry.isOpen = true
                let pending = Array(entry.waiters.values)
                entry.waiters.removeAll()
                current.gatesByMarker[marker] = entry
                return (pending, current.drainSatisfiedWaiters())
            }
            for waiter in gateWaiters {
                waiter.resume()
            }
            for waiter in stateWaiters {
                waiter.resume()
            }
        }

        func openAllGatesNow() {
            let (gateWaiters, stateWaiters) = state.withLock { current -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Error>]) in
                current.allGatesOpen = true
                var pending: [CheckedContinuation<Void, Error>] = []
                for marker in Array(current.gatesByMarker.keys) {
                    var entry = current.gatesByMarker[marker] ?? GateEntry()
                    entry.isOpen = true
                    pending.append(contentsOf: entry.waiters.values)
                    entry.waiters.removeAll()
                    current.gatesByMarker[marker] = entry
                }
                return (pending, current.drainSatisfiedWaiters())
            }
            for waiter in gateWaiters {
                waiter.resume()
            }
            for waiter in stateWaiters {
                waiter.resume()
            }
        }

        func waitUntil(
            _ description: String,
            timeout: Duration = TokenAccountingActorTests.hangGuardTimeout,
            predicate: @escaping @Sendable (Snapshot) -> Bool
        ) async throws {
            let waiterID = UUID()
            let timeoutTask = Task {
                try? await Task.sleep(for: timeout)
                let waiter = self.state.withLock { $0.stateWaiters.removeValue(forKey: waiterID) }
                waiter?.continuation.resume(throwing: TestFailure.timedOut(description))
            }
            defer { timeoutTask.cancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let alreadySatisfied = state.withLock { current -> Bool in
                        if predicate(current.snapshot) {
                            return true
                        }
                        current.stateWaiters[waiterID] = (predicate: predicate, continuation: continuation)
                        return false
                    }
                    if alreadySatisfied {
                        continuation.resume()
                    }
                }
            } onCancel: {
                let waiter = state.withLock { $0.stateWaiters.removeValue(forKey: waiterID) }
                waiter?.continuation.resume(throwing: CancellationError())
            }
        }

        func makeCounter() -> @Sendable (String) async throws -> Int {
            { [self] text in
                let marker = Self.extractMarker(from: text)
                let observedPriority = Task.currentPriority
                recordEnter(marker: marker, priority: observedPriority)
                do {
                    try await awaitGate(forMarker: marker)
                    try Task.checkCancellation()
                    let count = TokenCalculationService.estimateTokens(for: text)
                    recordExit(marker: marker, completed: true, cancelled: false)
                    return count
                } catch is CancellationError {
                    recordExit(marker: marker, completed: false, cancelled: true)
                    throw CancellationError()
                } catch {
                    recordExit(marker: marker, completed: false, cancelled: false)
                    throw error
                }
            }
        }

        private func recordEnter(marker: String, priority: TaskPriority) {
            let waiters = state.withLock { current -> [CheckedContinuation<Void, Error>] in
                current.activeCount += 1
                current.invocationCount += 1
                current.enteredMarkers.append(marker)
                current.prioritiesByMarker[marker] = priority
                return current.drainSatisfiedWaiters()
            }
            for waiter in waiters {
                waiter.resume()
            }
        }

        private func recordExit(marker: String, completed: Bool, cancelled: Bool) {
            let waiters = state.withLock { current -> [CheckedContinuation<Void, Error>] in
                current.activeCount = max(0, current.activeCount - 1)
                if completed {
                    current.completedMarkers.insert(marker)
                }
                if cancelled {
                    current.cancelledMarkers.insert(marker)
                }
                return current.drainSatisfiedWaiters()
            }
            for waiter in waiters {
                waiter.resume()
            }
        }

        private func awaitGate(forMarker marker: String) async throws {
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    enum Decision {
                        case proceed
                        case cancel
                        case wait
                    }
                    let (decision, stateWaiters) = state.withLock { current -> (Decision, [CheckedContinuation<Void, Error>]) in
                        if Task.isCancelled {
                            current.cancelledMarkers.insert(marker)
                            return (.cancel, current.drainSatisfiedWaiters())
                        }
                        if current.allGatesOpen || current.gatesByMarker[marker]?.isOpen == true {
                            return (.proceed, [])
                        }
                        var entry = current.gatesByMarker[marker] ?? GateEntry()
                        entry.waiters[waiterID] = continuation
                        current.gatesByMarker[marker] = entry
                        return (.wait, [])
                    }
                    for waiter in stateWaiters {
                        waiter.resume()
                    }
                    switch decision {
                    case .proceed:
                        continuation.resume()
                    case .cancel:
                        continuation.resume(throwing: CancellationError())
                    case .wait:
                        break
                    }
                }
            } onCancel: {
                let (continuation, stateWaiters) = state.withLock { current -> (CheckedContinuation<Void, Error>?, [CheckedContinuation<Void, Error>]) in
                    current.cancelledMarkers.insert(marker)
                    let pending = current.gatesByMarker[marker]?.waiters.removeValue(forKey: waiterID)
                    return (pending, current.drainSatisfiedWaiters())
                }
                continuation?.resume(throwing: CancellationError())
                for waiter in stateWaiters {
                    waiter.resume()
                }
            }
            try Task.checkCancellation()
        }

        private static func extractMarker(from text: String) -> String {
            if let range = text.range(of: "// MARKER:") {
                let tail = text[range.upperBound...]
                let line = tail.prefix(while: { $0 != "\n" && $0 != "\r" })
                return line.trimmingCharacters(in: .whitespaces)
            }
            return "unknown"
        }
    }

    private func makeTemporaryDirectory(prefix: String) throws -> URL {
        let temporaryPath = try XCTUnwrap(FileManager.default.temporaryDirectory.path.withCString { pointer -> String? in
            guard let resolved = realpath(pointer, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        })
        let directory = URL(fileURLWithPath: temporaryPath, isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    private func writeFile(at rootURL: URL, relativePath: String, contents: String) throws {
        let fileURL = rootURL.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: fileURL)
    }

    /// (1) Gated background token counting runs off `WorkspaceFileContextStore` at `.utility`
    /// priority and must NOT block concurrent file reads or store-backed search.
    func testGatedTokenCountingDoesNotBlockStoreReadsOrSearch() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "TokenAccountingReadSearch")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let runtimeDir = baseDir.appendingPathComponent("runtime", isDirectory: true)
        let rootDir = baseDir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let alphaContents = """
        // MARKER:Alpha
        public struct AlphaTokenSample {
            public let payload = "ALPHA_TOKEN_SAMPLE_PAYLOAD"
        }
        """
        let betaContents = """
        // MARKER:Beta
        public struct BetaSearchSample {
            public let needle = "BETA_TOKEN_SEARCH_NEEDLE_4B1B"
        }
        """
        try writeFile(at: rootDir, relativePath: "Sources/Alpha.swift", contents: alphaContents)
        try writeFile(at: rootDir, relativePath: "Sources/Beta.swift", contents: betaContents)

        let controllableCounter = ControllableTokenCounter()
        defer { controllableCounter.openAllGatesNow() }

        let tokenActor = TokenAccountingActor(counter: controllableCounter.makeCounter())
        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            graphIndexBuildLaunchPolicy: .disabled,
            tokenAccountingActor: tokenActor
        )
        let store = env.store

        let root = try await store.loadRoot(path: rootDir.path)
        let alphaRecord = await store.file(rootID: root.id, relativePath: "Sources/Alpha.swift")
        let alphaFile = try XCTUnwrap(alphaRecord)

        let countTask = await store.scheduleBackgroundTokenCount(
            forFileID: alphaFile.id,
            content: alphaContents
        )
        let unwrappedCountTask = try XCTUnwrap(countTask)

        try await controllableCounter.waitUntil("Alpha token count entered gate") { snapshot in
            snapshot.enteredMarkers.contains("Alpha") && snapshot.activeCount == 1
        }

        let enteredSnapshot = controllableCounter.snapshot()
        XCTAssertEqual(enteredSnapshot.prioritiesByMarker["Alpha"], .utility)

        // While Alpha token counting is held at the gate, reads and search must succeed immediately.
        let readBeta = try await store.readContent(rootID: root.id, relativePath: "Sources/Beta.swift")
        XCTAssertEqual(readBeta, betaContents)

        let readAlpha = try await store.readContent(rootID: root.id, relativePath: "Sources/Alpha.swift")
        XCTAssertEqual(readAlpha, alphaContents)

        let searchResults = try await StoreBackedWorkspaceSearch.search(
            pattern: "BETA_TOKEN_SEARCH_NEEDLE_4B1B",
            mode: .content,
            rootScope: .allLoaded,
            store: store,
            workspaceManager: nil
        )
        let matches = try XCTUnwrap(searchResults.matches)
        XCTAssertEqual(matches.count, 1)
        XCTAssertTrue(matches.first?.filePath.hasSuffix("Sources/Beta.swift") == true)

        // Prove the token count was still blocked throughout the read and search operations.
        let stillBlocked = controllableCounter.snapshot()
        XCTAssertEqual(stillBlocked.activeCount, 1)
        XCTAssertFalse(stillBlocked.completedMarkers.contains("Alpha"))

        // Release the gate and confirm the exact token count is published.
        controllableCounter.openGate(forMarker: "Alpha")
        let disposition = await unwrappedCountTask.value
        guard case let .ready(result) = disposition else {
            return XCTFail("Expected .ready token count after gate opened, got \(disposition)")
        }
        XCTAssertEqual(result.tokenCount, TokenCalculationService.estimateTokens(for: alphaContents))
        XCTAssertFalse(result.cacheHit)

        await store.unloadRoot(id: root.id)
    }

    /// (2) An in-flight token count that races an invalidating file edit must be discarded as
    /// `.stale` (never cached), and a subsequent count must compute and cache the fresh content.
    func testStaleTokenCountAfterFileInvalidationIsDiscardedAndNotCached() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "TokenAccountingStaleInvalidation")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let runtimeDir = baseDir.appendingPathComponent("runtime", isDirectory: true)
        let rootDir = baseDir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let relativePath = "Sources/Target.swift"
        let v1Contents = "// MARKER:V1\npublic struct TargetV1 { public let x = 1 }\n"
        let v2Contents = """
        // MARKER:V2
        public struct TargetV2 {
            public let expandedPayload = "MUCH_LONGER_UPDATED_CONTENT_FOR_DISTINCT_TOKEN_COUNT"
            public let extraField = 42
        }
        """
        try writeFile(at: rootDir, relativePath: relativePath, contents: v1Contents)

        let controllableCounter = ControllableTokenCounter()
        defer { controllableCounter.openAllGatesNow() }

        let tokenActor = TokenAccountingActor(counter: controllableCounter.makeCounter())
        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            graphIndexBuildLaunchPolicy: .disabled,
            tokenAccountingActor: tokenActor
        )
        let store = env.store

        let root = try await store.loadRoot(path: rootDir.path)
        let v1Record = await store.file(rootID: root.id, relativePath: relativePath)
        let v1File = try XCTUnwrap(v1Record)

        let staleCountTask = Task {
            try await store.tokenCount(forFileID: v1File.id, content: v1Contents, priority: .demand)
        }

        try await controllableCounter.waitUntil("V1 token count entered gate") { snapshot in
            snapshot.enteredMarkers.contains("V1") && snapshot.activeCount == 1
        }

        // Edit and invalidate the file on the store while the V1 count is suspended mid-flight.
        _ = try await store.editFile(
            rootID: root.id,
            relativePath: relativePath,
            newContent: v2Contents
        )

        // Release V1 and assert it is discarded as `.stale` and NOT cached.
        controllableCounter.openGate(forMarker: "V1")
        let staleDisposition = try await staleCountTask.value
        XCTAssertEqual(staleDisposition, .stale)

        let cachedAfterStale = await store.cachedTokenCount(forFileID: v1File.id)
        XCTAssertNil(cachedAfterStale, "Stale token count must never be cached after invalidation")

        // Now allow V2 to proceed and assert the fresh count is computed and cached.
        controllableCounter.openGate(forMarker: "V2")
        let v2Record = await store.file(rootID: root.id, relativePath: relativePath)
        let v2File = try XCTUnwrap(v2Record)
        let freshDisposition = try await store.tokenCount(
            forFileID: v2File.id,
            content: v2Contents,
            priority: .demand
        )
        guard case let .ready(freshResult) = freshDisposition else {
            return XCTFail("Expected .ready token count for V2, got \(freshDisposition)")
        }
        let expectedV2Tokens = TokenCalculationService.estimateTokens(for: v2Contents)
        XCTAssertEqual(freshResult.tokenCount, expectedV2Tokens)
        XCTAssertFalse(freshResult.cacheHit)

        let cachedFresh = await store.cachedTokenCount(forFileID: v2File.id)
        XCTAssertEqual(cachedFresh?.tokenCount, expectedV2Tokens)
        XCTAssertEqual(cachedFresh?.contentHash, TokenAccountingContentHash.hash(of: v2Contents))

        await store.unloadRoot(id: root.id)
    }

    /// (3) Incremental cache keyed by `(fileIdentity, contentHash)` reuses cached results without
    /// recounting when unchanged, recomputes when content hash changes, and separates distinct files
    /// even when their contents match.
    func testIncrementalCacheKeyedByFileIdentityAndContentHash() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "TokenAccountingIncrementalCache")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let runtimeDir = baseDir.appendingPathComponent("runtime", isDirectory: true)
        let rootDir = baseDir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let v1Contents = "// MARKER:CacheV1\npublic struct CachedOne { public var a = 1 }\n"
        let v2Contents = "// MARKER:CacheV2\npublic struct CachedTwo { public var b = 2; public var c = 3 }\n"
        try writeFile(at: rootDir, relativePath: "Sources/First.swift", contents: v1Contents)
        try writeFile(at: rootDir, relativePath: "Sources/Second.swift", contents: v2Contents)

        let controllableCounter = ControllableTokenCounter()
        defer { controllableCounter.openAllGatesNow() }
        controllableCounter.openAllGatesNow()

        let tokenActor = TokenAccountingActor(counter: controllableCounter.makeCounter())
        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            graphIndexBuildLaunchPolicy: .disabled,
            tokenAccountingActor: tokenActor
        )
        let store = env.store

        let root = try await store.loadRoot(path: rootDir.path)
        let firstRecord = await store.file(rootID: root.id, relativePath: "Sources/First.swift")
        let secondRecord = await store.file(rootID: root.id, relativePath: "Sources/Second.swift")
        let firstFile = try XCTUnwrap(firstRecord)
        let secondFile = try XCTUnwrap(secondRecord)

        // First count populates the cache (miss).
        let firstPass = try await store.tokenCount(forFileID: firstFile.id, content: v1Contents)
        guard case let .ready(firstResult) = firstPass else {
            return XCTFail("Expected .ready on first count, got \(firstPass)")
        }
        XCTAssertFalse(firstResult.cacheHit)
        XCTAssertEqual(firstResult.tokenCount, TokenCalculationService.estimateTokens(for: v1Contents))
        XCTAssertEqual(controllableCounter.snapshot().invocationCount, 1)

        // Second count with identical (fileIdentity, contentHash) hits the cache without recounting.
        let secondPass = try await store.tokenCount(forFileID: firstFile.id, content: v1Contents)
        guard case let .ready(secondResult) = secondPass else {
            return XCTFail("Expected .ready on cached count, got \(secondPass)")
        }
        XCTAssertTrue(secondResult.cacheHit)
        XCTAssertEqual(secondResult.tokenCount, firstResult.tokenCount)
        XCTAssertEqual(secondResult.contentHash, firstResult.contentHash)
        XCTAssertEqual(controllableCounter.snapshot().invocationCount, 1)

        // Counting the same file with a different contentHash misses and updates the cache.
        let updatedPass = try await store.tokenCount(forFileID: firstFile.id, content: v2Contents)
        guard case let .ready(updatedResult) = updatedPass else {
            return XCTFail("Expected .ready on updated content count, got \(updatedPass)")
        }
        XCTAssertFalse(updatedResult.cacheHit)
        XCTAssertEqual(updatedResult.tokenCount, TokenCalculationService.estimateTokens(for: v2Contents))
        XCTAssertNotEqual(updatedResult.contentHash, firstResult.contentHash)
        XCTAssertEqual(controllableCounter.snapshot().invocationCount, 2)

        // Counting a distinct file with identical v2Contents still misses (keyed by fileIdentity + contentHash).
        let otherFilePass = try await store.tokenCount(forFileID: secondFile.id, content: v2Contents)
        guard case let .ready(otherFileResult) = otherFilePass else {
            return XCTFail("Expected .ready on second file count, got \(otherFilePass)")
        }
        XCTAssertFalse(otherFileResult.cacheHit)
        XCTAssertEqual(otherFileResult.tokenCount, updatedResult.tokenCount)
        XCTAssertEqual(controllableCounter.snapshot().invocationCount, 3)

        // Batch count hits cache for both files without additional counter invocations.
        let batchResults = try await store.tokenCounts(for: [
            (fileID: firstFile.id, content: v2Contents),
            (fileID: secondFile.id, content: v2Contents)
        ])
        guard case let .ready(batchFirst)? = batchResults[firstFile.id],
              case let .ready(batchSecond)? = batchResults[secondFile.id]
        else {
            return XCTFail("Expected ready batch results for both files, got \(batchResults)")
        }
        XCTAssertTrue(batchFirst.cacheHit)
        XCTAssertTrue(batchSecond.cacheHit)
        XCTAssertEqual(controllableCounter.snapshot().invocationCount, 3)

        await store.unloadRoot(id: root.id)
    }

    /// (4) Unloading root A evicts root A's cached counts and cancels root A's in-flight
    /// background token count without affecting root B's cached or in-flight work.
    func testRootUnloadInvalidatesAndCancelsTargetRootOnly() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "TokenAccountingRootUnload")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let runtimeDir = baseDir.appendingPathComponent("runtime", isDirectory: true)
        let rootADir = baseDir.appendingPathComponent("rootA", isDirectory: true)
        let rootBDir = baseDir.appendingPathComponent("rootB", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: rootADir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootBDir, withIntermediateDirectories: true)

        let aCachedContents = "// MARKER:ACached\npublic struct ACached {}\n"
        let aFlightContents = "// MARKER:AFlight\npublic struct AFlight { public var a = 1 }\n"
        let bCachedContents = "// MARKER:BCached\npublic struct BCached {}\n"
        let bFlightContents = "// MARKER:BFlight\npublic struct BFlight { public var b = 2 }\n"
        try writeFile(at: rootADir, relativePath: "ACached.swift", contents: aCachedContents)
        try writeFile(at: rootADir, relativePath: "AFlight.swift", contents: aFlightContents)
        try writeFile(at: rootBDir, relativePath: "BCached.swift", contents: bCachedContents)
        try writeFile(at: rootBDir, relativePath: "BFlight.swift", contents: bFlightContents)

        let controllableCounter = ControllableTokenCounter()
        defer { controllableCounter.openAllGatesNow() }
        controllableCounter.openGate(forMarker: "ACached")
        controllableCounter.openGate(forMarker: "BCached")

        let tokenActor = TokenAccountingActor(counter: controllableCounter.makeCounter())
        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            graphIndexBuildLaunchPolicy: .disabled,
            tokenAccountingActor: tokenActor
        )
        let store = env.store

        let rootA = try await store.loadRoot(path: rootADir.path)
        let rootB = try await store.loadRoot(path: rootBDir.path)
        let aCachedRecord = await store.file(rootID: rootA.id, relativePath: "ACached.swift")
        let aFlightRecord = await store.file(rootID: rootA.id, relativePath: "AFlight.swift")
        let bCachedRecord = await store.file(rootID: rootB.id, relativePath: "BCached.swift")
        let bFlightRecord = await store.file(rootID: rootB.id, relativePath: "BFlight.swift")
        let aCachedFile = try XCTUnwrap(aCachedRecord)
        let aFlightFile = try XCTUnwrap(aFlightRecord)
        let bCachedFile = try XCTUnwrap(bCachedRecord)
        let bFlightFile = try XCTUnwrap(bFlightRecord)

        // Warm cache for both roots.
        _ = try await store.tokenCount(forFileID: aCachedFile.id, content: aCachedContents)
        _ = try await store.tokenCount(forFileID: bCachedFile.id, content: bCachedContents)
        let initialDebugSnapshot = await tokenActor.debugSnapshot()
        XCTAssertEqual(initialDebugSnapshot.cachedEntryCount, 2)

        // Launch gated background counts on both roots.
        let aFlightTask = await store.scheduleBackgroundTokenCount(
            forFileID: aFlightFile.id,
            content: aFlightContents
        )
        let bFlightTask = await store.scheduleBackgroundTokenCount(
            forFileID: bFlightFile.id,
            content: bFlightContents
        )
        let unwrappedAFlight = try XCTUnwrap(aFlightTask)
        let unwrappedBFlight = try XCTUnwrap(bFlightTask)

        try await controllableCounter.waitUntil("both AFlight and BFlight active at gate") { snapshot in
            snapshot.enteredMarkers.contains("AFlight")
                && snapshot.enteredMarkers.contains("BFlight")
                && snapshot.activeCount == 2
        }

        // Unload ONLY root A.
        await store.unloadRoot(id: rootA.id)

        // Root A's in-flight background count must cancel and settle `.stale`; root B stays active.
        try await controllableCounter.waitUntil("AFlight cancelled while BFlight stays active") { snapshot in
            snapshot.cancelledMarkers.contains("AFlight") && snapshot.activeCount == 1
        }
        let aFlightResult = await unwrappedAFlight.value
        XCTAssertEqual(aFlightResult, .stale)

        // Root A's cached entry was evicted while root B's cached entry remains intact.
        let bCachedAfterUnload = await store.cachedTokenCount(forFileID: bCachedFile.id)
        XCTAssertEqual(bCachedAfterUnload?.tokenCount, TokenCalculationService.estimateTokens(for: bCachedContents))
        let midDebugSnapshot = await tokenActor.debugSnapshot()
        XCTAssertEqual(midDebugSnapshot.cachedEntryCount, 1)

        // Release root B's gate and verify it completes `.ready`.
        controllableCounter.openGate(forMarker: "BFlight")
        let bFlightResult = await unwrappedBFlight.value
        guard case let .ready(bReady) = bFlightResult else {
            return XCTFail("Expected BFlight to complete .ready, got \(bFlightResult)")
        }
        XCTAssertEqual(bReady.tokenCount, TokenCalculationService.estimateTokens(for: bFlightContents))

        await store.unloadRoot(id: rootB.id)
    }
}
