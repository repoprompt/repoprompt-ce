import Foundation
import os
import RepoPromptFileSystem
@testable import RepoPromptWorkspaceContext
@testable import RepoPromptWorkspaceContextTestSupport
import XCTest

final class WorkspaceCatalogActorTests: XCTestCase {
    private static let hangGuardTimeout: Duration = .seconds(30)

    private enum TestFailure: Error, CustomStringConvertible {
        case timedOut(String)

        var description: String {
            switch self {
            case let .timedOut(detail): "Timed out waiting for: \(detail)"
            }
        }
    }

    /// Lock-backed deterministic debounce gate keyed by debounce sequence with synchronous
    /// `openAllNow()` for safe `defer` cleanup and zero sleeps/polling.
    private final class ControllableDebounceGate: Sendable {
        struct Snapshot {
            let enteredSequences: [UInt64]
            let cancelledSequences: Set<UInt64>
            let completedSequences: Set<UInt64>
            let prioritiesBySequence: [UInt64: TaskPriority]
        }

        private struct GateEntry {
            var isOpen = false
            var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        }

        private struct State {
            var gatesBySequence: [UInt64: GateEntry] = [:]
            var allOpen = false
            var enteredSequences: [UInt64] = []
            var cancelledSequences: Set<UInt64> = []
            var completedSequences: Set<UInt64> = []
            var prioritiesBySequence: [UInt64: TaskPriority] = [:]
            var stateWaiters: [UUID: (predicate: @Sendable (Snapshot) -> Bool, continuation: CheckedContinuation<Void, Error>)] = [:]

            var snapshot: Snapshot {
                Snapshot(
                    enteredSequences: enteredSequences,
                    cancelledSequences: cancelledSequences,
                    completedSequences: completedSequences,
                    prioritiesBySequence: prioritiesBySequence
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

        func open(sequence: UInt64) {
            let (gateWaiters, stateWaiters) = state.withLock { current -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Error>]) in
                var entry = current.gatesBySequence[sequence] ?? GateEntry()
                entry.isOpen = true
                let pending = Array(entry.waiters.values)
                entry.waiters.removeAll()
                current.gatesBySequence[sequence] = entry
                return (pending, current.drainSatisfiedWaiters())
            }
            for waiter in gateWaiters {
                waiter.resume()
            }
            for waiter in stateWaiters {
                waiter.resume()
            }
        }

        func openAllNow() {
            let (gateWaiters, stateWaiters) = state.withLock { current -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Error>]) in
                current.allOpen = true
                var pending: [CheckedContinuation<Void, Error>] = []
                for seq in Array(current.gatesBySequence.keys) {
                    var entry = current.gatesBySequence[seq] ?? GateEntry()
                    entry.isOpen = true
                    pending.append(contentsOf: entry.waiters.values)
                    entry.waiters.removeAll()
                    current.gatesBySequence[seq] = entry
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
            timeout: Duration = WorkspaceCatalogActorTests.hangGuardTimeout,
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
                let waiter = self.state.withLock { $0.stateWaiters.removeValue(forKey: waiterID) }
                waiter?.continuation.resume(throwing: CancellationError())
            }
        }

        func makeWaiter() -> WorkspaceCatalogActor.DebounceWaiter {
            { [self] _, sequence in
                let enteredWaiters = state.withLock { current -> [CheckedContinuation<Void, Error>] in
                    current.enteredSequences.append(sequence)
                    current.prioritiesBySequence[sequence] = Task.currentPriority
                    return current.drainSatisfiedWaiters()
                }
                for waiter in enteredWaiters {
                    waiter.resume()
                }

                let waiterID = UUID()
                do {
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                            let decision = self.state.withLock { current -> Bool in
                                if current.allOpen || current.gatesBySequence[sequence]?.isOpen == true {
                                    return true
                                }
                                var entry = current.gatesBySequence[sequence] ?? GateEntry()
                                entry.waiters[waiterID] = continuation
                                current.gatesBySequence[sequence] = entry
                                return false
                            }
                            if decision {
                                continuation.resume()
                            }
                        }
                    } onCancel: {
                        let (cancelledWaiter, stateWaiters) = self.state.withLock {
                            current -> (CheckedContinuation<Void, Error>?, [CheckedContinuation<Void, Error>]) in
                            current.cancelledSequences.insert(sequence)
                            let removed = current.gatesBySequence[sequence]?.waiters.removeValue(forKey: waiterID)
                            return (removed, current.drainSatisfiedWaiters())
                        }
                        cancelledWaiter?.resume(throwing: CancellationError())
                        for waiter in stateWaiters {
                            waiter.resume()
                        }
                    }
                } catch is CancellationError {
                    let stateWaiters = state.withLock { current -> [CheckedContinuation<Void, Error>] in
                        current.cancelledSequences.insert(sequence)
                        return current.drainSatisfiedWaiters()
                    }
                    for waiter in stateWaiters {
                        waiter.resume()
                    }
                    throw CancellationError()
                }

                let completedWaiters = state.withLock { current -> [CheckedContinuation<Void, Error>] in
                    current.completedSequences.insert(sequence)
                    return current.drainSatisfiedWaiters()
                }
                for waiter in completedWaiters {
                    waiter.resume()
                }
            }
        }
    }

    /// Lock-backed deterministic folder-scan gate keyed by 1-based invocation index.
    private final class ControllableScanGate: Sendable {
        struct Snapshot {
            let enteredInvocations: [Int]
            let activeCount: Int
            let completedInvocations: Set<Int>
        }

        private struct GateEntry {
            var isOpen = false
            var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        }

        private struct State {
            var nextInvocation = 0
            var gatedInvocations: Set<Int>
            var gatesByInvocation: [Int: GateEntry] = [:]
            var allOpen = false
            var enteredInvocations: [Int] = []
            var activeCount = 0
            var completedInvocations: Set<Int> = []
            var stateWaiters: [UUID: (predicate: @Sendable (Snapshot) -> Bool, continuation: CheckedContinuation<Void, Error>)] = [:]

            var snapshot: Snapshot {
                Snapshot(
                    enteredInvocations: enteredInvocations,
                    activeCount: activeCount,
                    completedInvocations: completedInvocations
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

        private let state: OSAllocatedUnfairLock<State>

        init(gatedInvocations: Set<Int>) {
            state = OSAllocatedUnfairLock(initialState: State(gatedInvocations: gatedInvocations))
        }

        func snapshot() -> Snapshot {
            state.withLock { $0.snapshot }
        }

        func open(invocation: Int) {
            let (gateWaiters, stateWaiters) = state.withLock { current -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Error>]) in
                var entry = current.gatesByInvocation[invocation] ?? GateEntry()
                entry.isOpen = true
                let pending = Array(entry.waiters.values)
                entry.waiters.removeAll()
                current.gatesByInvocation[invocation] = entry
                return (pending, current.drainSatisfiedWaiters())
            }
            for waiter in gateWaiters {
                waiter.resume()
            }
            for waiter in stateWaiters {
                waiter.resume()
            }
        }

        func openAllNow() {
            let (gateWaiters, stateWaiters) = state.withLock { current -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Error>]) in
                current.allOpen = true
                var pending: [CheckedContinuation<Void, Error>] = []
                for invocation in Array(current.gatesByInvocation.keys) {
                    var entry = current.gatesByInvocation[invocation] ?? GateEntry()
                    entry.isOpen = true
                    pending.append(contentsOf: entry.waiters.values)
                    entry.waiters.removeAll()
                    current.gatesByInvocation[invocation] = entry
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
            timeout: Duration = WorkspaceCatalogActorTests.hangGuardTimeout,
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
                let waiter = self.state.withLock { $0.stateWaiters.removeValue(forKey: waiterID) }
                waiter?.continuation.resume(throwing: CancellationError())
            }
        }

        func makeExecutor(
            customResult: (@Sendable (Int, FileSystemService, [String]) async throws -> CatalogFolderScanBatch)? = nil
        ) -> WorkspaceCatalogActor.FolderScanExecutor {
            { [self] service, folders in
                let (invocation, shouldGate, enteredWaiters) = state.withLock {
                    current -> (Int, Bool, [CheckedContinuation<Void, Error>]) in
                    current.nextInvocation += 1
                    let id = current.nextInvocation
                    current.enteredInvocations.append(id)
                    current.activeCount += 1
                    let shouldGate = current.gatedInvocations.contains(id) && !current.allOpen
                    return (id, shouldGate, current.drainSatisfiedWaiters())
                }
                for waiter in enteredWaiters {
                    waiter.resume()
                }
                defer {
                    let exitWaiters = self.state.withLock { current -> [CheckedContinuation<Void, Error>] in
                        current.activeCount -= 1
                        current.completedInvocations.insert(invocation)
                        return current.drainSatisfiedWaiters()
                    }
                    for waiter in exitWaiters {
                        waiter.resume()
                    }
                }

                if shouldGate {
                    let waiterID = UUID()
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                            let alreadyOpen = self.state.withLock { current -> Bool in
                                if current.allOpen || current.gatesByInvocation[invocation]?.isOpen == true {
                                    return true
                                }
                                var entry = current.gatesByInvocation[invocation] ?? GateEntry()
                                entry.waiters[waiterID] = continuation
                                current.gatesByInvocation[invocation] = entry
                                return false
                            }
                            if alreadyOpen {
                                continuation.resume()
                            }
                        }
                    } onCancel: {
                        let removed = self.state.withLock {
                            $0.gatesByInvocation[invocation]?.waiters.removeValue(forKey: waiterID)
                        }
                        removed?.resume(throwing: CancellationError())
                    }
                }

                if let customResult {
                    return try await customResult(invocation, service, folders)
                }
                let result = try await service.scanFoldersInParallel(folders)
                return CatalogFolderScanBatch(deltas: result.deltas, scannedFolders: result.scannedFolders)
            }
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

    private func nextSnapshot(
        from stream: AsyncStream<CatalogSnapshot>,
        description: String
    ) async throws -> CatalogSnapshot {
        try await withThrowingTaskGroup(of: CatalogSnapshot.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                guard let snapshot = await iterator.next() else {
                    throw TestFailure.timedOut(description)
                }
                return snapshot
            }
            group.addTask {
                try await Task.sleep(for: Self.hangGuardTimeout)
                throw TestFailure.timedOut(description)
            }
            guard let first = try await group.next() else {
                throw TestFailure.timedOut(description)
            }
            group.cancelAll()
            return first
        }
    }

    /// (1) A rapid FSEvents/delta burst cancels prior trailing-edge debounce timers and coalesces
    /// into a single generation-numbered `CatalogSnapshot` consumed by `WorkspaceFileContextStore`.
    func testDebounceBurstCoalescesIntoSingleCatalogSnapshot() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "CatalogDebounceBurst")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let runtimeDir = baseDir.appendingPathComponent("runtime", isDirectory: true)
        let rootDir = baseDir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try writeFile(at: rootDir, relativePath: "Sources/Alpha.swift", contents: "public let alpha = 1\n")

        let debounceGate = ControllableDebounceGate()
        defer { debounceGate.openAllNow() }

        let catalogActor = WorkspaceCatalogActor(debounceWaiter: debounceGate.makeWaiter())
        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            graphIndexBuildLaunchPolicy: .disabled,
            catalogActor: catalogActor
        )
        let store = env.store

        let root = try await store.loadRoot(path: rootDir.path)
        let initialSnapshot = await catalogActor.latestSnapshot(forRootID: root.id)
        let unwrappedInitial = try XCTUnwrap(initialSnapshot)
        XCTAssertEqual(unwrappedInitial.generation, 1)
        XCTAssertEqual(unwrappedInitial.source, .initialLoad)
        XCTAssertEqual(unwrappedInitial.relativeFilePaths, ["Sources/Alpha.swift"])

        let stream = await catalogActor.snapshots(forRootID: root.id)

        try writeFile(at: rootDir, relativePath: "Sources/Beta.swift", contents: "public let beta = 2\n")
        try writeFile(at: rootDir, relativePath: "Sources/Gamma.swift", contents: "public let gamma = 3\n")

        let seq1 = await store.enqueueCatalogFileSystemEvents(
            [.fileAdded("Sources/Beta.swift")],
            forRootID: root.id
        )
        XCTAssertEqual(seq1, 1)
        try await debounceGate.waitUntil("debounce sequence 1 entered") { $0.enteredSequences.contains(1) }

        let seq2 = await store.enqueueCatalogFileSystemEvents(
            [.fileModified("Sources/Beta.swift", nil), .fileAdded("Sources/Temp.swift")],
            forRootID: root.id
        )
        XCTAssertEqual(seq2, 2)
        try await debounceGate.waitUntil("debounce sequence 1 cancelled and 2 entered") {
            $0.cancelledSequences.contains(1) && $0.enteredSequences.contains(2)
        }

        let seq3 = await store.enqueueCatalogFileSystemEvents(
            [.fileRemoved("Sources/Temp.swift"), .fileAdded("Sources/Gamma.swift")],
            forRootID: root.id
        )
        XCTAssertEqual(seq3, 3)
        try await debounceGate.waitUntil("debounce sequence 2 cancelled and 3 entered") {
            $0.cancelledSequences.contains(2) && $0.enteredSequences.contains(3)
        }

        // Background debounce tasks must run at `.utility` priority and must not have published yet.
        let gateState = debounceGate.snapshot()
        XCTAssertEqual(gateState.prioritiesBySequence[3], .utility)
        let preFlushDebug = await catalogActor.debugSnapshot(forRootID: root.id)
        XCTAssertEqual(preFlushDebug.publishedSnapshotCount, 1)
        XCTAssertEqual(preFlushDebug.debounceFlushCount, 0)
        XCTAssertEqual(preFlushDebug.debounceCancellationCount, 2)

        // Release only the final debounce sequence; the entire 3-event burst coalesces into ONE snapshot.
        debounceGate.open(sequence: 3)
        let coalescedSnapshot = try await nextSnapshot(from: stream, description: "coalesced snapshot")
        XCTAssertEqual(coalescedSnapshot.generation, 2)
        XCTAssertEqual(coalescedSnapshot.source, .debouncedEvents)
        XCTAssertEqual(
            coalescedSnapshot.relativeFilePaths,
            ["Sources/Alpha.swift", "Sources/Beta.swift", "Sources/Gamma.swift"]
        )
        XCTAssertFalse(coalescedSnapshot.relativeFilePaths.contains("Sources/Temp.swift"))

        let postFlushDebug = await catalogActor.debugSnapshot(forRootID: root.id)
        XCTAssertEqual(postFlushDebug.publishedSnapshotCount, 2)
        XCTAssertEqual(postFlushDebug.debounceFlushCount, 1)
        XCTAssertEqual(postFlushDebug.pendingDebouncedEventCount, 0)

        let applied = await store.consumeCatalogSnapshot(coalescedSnapshot)
        XCTAssertTrue(applied)
        let storeFiles = await store.files(inRoot: root.id).map(\.standardizedRelativePath)
        XCTAssertEqual(storeFiles, ["Sources/Alpha.swift", "Sources/Beta.swift", "Sources/Gamma.swift"])
    }

    /// (2) While a catalog disk rescan is gated mid-flight inside `WorkspaceCatalogActor`,
    /// `WorkspaceFileContextStore` file reads, catalog snapshots, and store-backed search remain unblocked.
    func testGatedCatalogRescanDoesNotBlockStoreReadsOrSearch() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "CatalogRescanNonBlocking")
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
        public struct CatalogIsolationAlpha {
            public let sentinel = "CATALOG_RESCAN_ISOLATION_NEEDLE_4B1C"
        }
        """
        try writeFile(at: rootDir, relativePath: "Sources/Alpha.swift", contents: alphaContents)

        let scanGate = ControllableScanGate(gatedInvocations: [1])
        defer { scanGate.openAllNow() }

        let catalogActor = WorkspaceCatalogActor(folderScanExecutor: scanGate.makeExecutor())
        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            graphIndexBuildLaunchPolicy: .disabled,
            catalogActor: catalogActor
        )
        let store = env.store

        let root = try await store.loadRoot(path: rootDir.path)

        // Add a new file on disk that the rescan will discover once ungated.
        try writeFile(
            at: rootDir,
            relativePath: "Sources/DiscoveredByRescan.swift",
            contents: "public let discovered = true\n"
        )

        let rescanTask = Task {
            await store.reconcileLoadedRootCatalogWithDisk(rootID: root.id)
        }

        try await scanGate.waitUntil("catalog rescan entered scan gate") {
            $0.enteredInvocations.contains(1) && $0.activeCount == 1
        }

        // While the rescan is gated, reads, catalog snapshots, search, and actor queries must not block.
        let readAlpha = try await store.readContent(rootID: root.id, relativePath: "Sources/Alpha.swift")
        XCTAssertEqual(readAlpha, alphaContents)

        let filesDuringScan = await store.files(inRoot: root.id).map(\.standardizedRelativePath)
        XCTAssertEqual(filesDuringScan, ["Sources/Alpha.swift"])

        let searchSnapshotDuringScan = await store.searchCatalogSnapshot(rootScope: .allLoaded)
        XCTAssertEqual(searchSnapshotDuringScan.files.map(\.standardizedRelativePath), ["Sources/Alpha.swift"])

        let searchResults = try await StoreBackedWorkspaceSearch.search(
            pattern: "CATALOG_RESCAN_ISOLATION_NEEDLE_4B1C",
            mode: .content,
            rootScope: .allLoaded,
            store: store,
            workspaceManager: nil
        )
        let matches = try XCTUnwrap(searchResults.matches)
        XCTAssertEqual(matches.count, 1)
        XCTAssertTrue(matches.first?.filePath.hasSuffix("Sources/Alpha.swift") == true)

        let snapshotDuringScan = await catalogActor.latestSnapshot(forRootID: root.id)
        XCTAssertEqual(snapshotDuringScan?.generation, 1)

        // Confirm the rescan remained blocked throughout the read and search calls.
        let stillBlocked = scanGate.snapshot()
        XCTAssertEqual(stillBlocked.activeCount, 1)
        XCTAssertFalse(stillBlocked.completedInvocations.contains(1))

        // Release the rescan gate and verify the new file is published and consumed by the store.
        scanGate.open(invocation: 1)
        let rescanDeltas = await rescanTask.value
        XCTAssertTrue(rescanDeltas.contains {
            if case let .fileAdded(path) = $0 { return path == "Sources/DiscoveredByRescan.swift" }
            return false
        })

        let finalSnapshot = await catalogActor.latestSnapshot(forRootID: root.id)
        let unwrappedFinal = try XCTUnwrap(finalSnapshot)
        XCTAssertEqual(unwrappedFinal.generation, 2)
        XCTAssertEqual(unwrappedFinal.source, .diskReconciliation)
        XCTAssertTrue(unwrappedFinal.relativeFilePaths.contains("Sources/DiscoveredByRescan.swift"))

        let storeFilesAfter = await store.files(inRoot: root.id).map(\.standardizedRelativePath)
        XCTAssertEqual(storeFilesAfter, ["Sources/Alpha.swift", "Sources/DiscoveredByRescan.swift"])
    }

    /// (3) A stale rescan or out-of-order `CatalogSnapshot` is superseded by generation and never
    /// regresses `WorkspaceCatalogActor` or mutates `WorkspaceFileContextStore`.
    func testStaleCatalogSnapshotSupersededByGeneration() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "CatalogStaleGeneration")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let runtimeDir = baseDir.appendingPathComponent("runtime", isDirectory: true)
        let rootDir = baseDir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try writeFile(at: rootDir, relativePath: "Sources/Alpha.swift", contents: "public let alpha = 1\n")

        // Gate only invocation #1; invocation #2 executes immediately and commits ahead of #1.
        let scanGate = ControllableScanGate(gatedInvocations: [1])
        defer { scanGate.openAllNow() }

        let catalogActor = WorkspaceCatalogActor(
            folderScanExecutor: scanGate.makeExecutor { invocation, _, folders in
                if invocation == 1 {
                    return CatalogFolderScanBatch(
                        deltas: [.fileAdded("Sources/StaleFromFirstScan.swift")],
                        scannedFolders: Set(folders)
                    )
                }
                return CatalogFolderScanBatch(
                    deltas: [.fileAdded("Sources/NewerFromSecondScan.swift")],
                    scannedFolders: Set(folders)
                )
            }
        )
        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            graphIndexBuildLaunchPolicy: .disabled,
            catalogActor: catalogActor
        )
        let store = env.store

        let root = try await store.loadRoot(path: rootDir.path)
        let rawInitialSnapshot = await catalogActor.latestSnapshot(forRootID: root.id)
        let initialSnapshot = try XCTUnwrap(rawInitialSnapshot)
        let lifetimeID = initialSnapshot.rootLifetimeID

        try writeFile(at: rootDir, relativePath: "Sources/NewerFromSecondScan.swift", contents: "public let newer = 2\n")

        // Part A: Start overlapping rescan #1 (gated) and let rescan #2 finish first.
        let firstRescanTask = Task {
            await catalogActor.reconcileRootWithDisk(
                rootID: root.id,
                expectedLifetimeID: lifetimeID,
                priority: .demand
            )
        }
        try await scanGate.waitUntil("first rescan entered gate") {
            $0.enteredInvocations.contains(1) && $0.activeCount == 1
        }

        let secondOutcome = await catalogActor.reconcileRootWithDisk(
            rootID: root.id,
            expectedLifetimeID: lifetimeID,
            priority: .demand
        )
        guard case let .published(gen2Snapshot, _) = secondOutcome else {
            return XCTFail("Expected second rescan to publish generation 2, got \(secondOutcome)")
        }
        XCTAssertEqual(gen2Snapshot.generation, 2)
        let appliedGen2 = await store.consumeCatalogSnapshot(gen2Snapshot)
        XCTAssertTrue(appliedGen2)

        // Release rescan #1; it must be superseded and return `.stale` without touching `latestSnapshot`.
        scanGate.open(invocation: 1)
        let firstOutcome = await firstRescanTask.value
        XCTAssertEqual(firstOutcome, .stale)

        let debugAfterSuperseded = await catalogActor.debugSnapshot(forRootID: root.id)
        XCTAssertEqual(debugAfterSuperseded.supersededRescanCount, 1)
        XCTAssertEqual(debugAfterSuperseded.generation, 2)
        let rawLatestAfterSuperseded = await catalogActor.latestSnapshot(forRootID: root.id)
        let latestAfterSuperseded = try XCTUnwrap(rawLatestAfterSuperseded)
        XCTAssertEqual(latestAfterSuperseded.generation, 2)
        XCTAssertFalse(latestAfterSuperseded.relativeFilePaths.contains("Sources/StaleFromFirstScan.swift"))

        // Part B: Advance store to generation 3 via a newer snapshot, then attempt out-of-order delivery
        // of a generation-2 snapshot carrying a destructive removal delta.
        try writeFile(at: rootDir, relativePath: "Sources/Third.swift", contents: "public let third = 3\n")
        _ = await store.enqueueCatalogFileSystemEvents([.fileAdded("Sources/Third.swift")], forRootID: root.id)
        let rawGen3Snapshot = await store.flushDebouncedCatalogEvents(forRootID: root.id)
        let gen3Snapshot = try XCTUnwrap(rawGen3Snapshot)
        XCTAssertEqual(gen3Snapshot.generation, 3)

        let staleOutOfOrderSnapshot = CatalogSnapshot(
            rootID: root.id,
            rootLifetimeID: lifetimeID,
            generation: 2,
            root: root,
            ignoreSettings: gen2Snapshot.ignoreSettings,
            relativeFolderPaths: gen2Snapshot.relativeFolderPaths,
            relativeFilePaths: ["Sources/Alpha.swift"],
            deltas: [.fileRemoved("Sources/NewerFromSecondScan.swift")],
            requiresFullResync: false,
            source: .diskReconciliation
        )
        let appliedStale = await store.consumeCatalogSnapshot(staleOutOfOrderSnapshot)
        XCTAssertFalse(appliedStale)

        let rejectedCount = await store.rejectedStaleCatalogSnapshotCountForTesting
        XCTAssertGreaterThanOrEqual(rejectedCount, 1)

        let storeFiles = await store.files(inRoot: root.id).map(\.standardizedRelativePath)
        XCTAssertEqual(
            storeFiles,
            ["Sources/Alpha.swift", "Sources/NewerFromSecondScan.swift", "Sources/Third.swift"]
        )
    }

    /// (4) Unloading a root cancels pending debounce work on `WorkspaceCatalogActor`, drops its
    /// catalog entry, and ensures any stale snapshot from the retired lifetime is rejected.
    func testRootUnloadCancelsPendingDebounceAndRejectsStaleSnapshots() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "CatalogUnloadCleanup")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let runtimeDir = baseDir.appendingPathComponent("runtime", isDirectory: true)
        let rootDir = baseDir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try writeFile(at: rootDir, relativePath: "Sources/Alpha.swift", contents: "public let alpha = 1\n")

        let debounceGate = ControllableDebounceGate()
        defer { debounceGate.openAllNow() }

        let catalogActor = WorkspaceCatalogActor(debounceWaiter: debounceGate.makeWaiter())
        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            graphIndexBuildLaunchPolicy: .disabled,
            catalogActor: catalogActor
        )
        let store = env.store

        let root = try await store.loadRoot(path: rootDir.path)
        let rawInitialSnapshot = await catalogActor.latestSnapshot(forRootID: root.id)
        let initialSnapshot = try XCTUnwrap(rawInitialSnapshot)

        _ = await store.enqueueCatalogFileSystemEvents([.fileAdded("Sources/Pending.swift")], forRootID: root.id)
        try await debounceGate.waitUntil("pending debounce entered") { $0.enteredSequences.contains(1) }

        await store.unloadRoot(id: root.id)
        try await debounceGate.waitUntil("pending debounce cancelled on unload") { $0.cancelledSequences.contains(1) }

        let snapshotAfterUnload = await catalogActor.latestSnapshot(forRootID: root.id)
        XCTAssertNil(snapshotAfterUnload)

        let staleSnapshotFromRetiredLifetime = CatalogSnapshot(
            rootID: root.id,
            rootLifetimeID: initialSnapshot.rootLifetimeID,
            generation: 2,
            root: root,
            ignoreSettings: initialSnapshot.ignoreSettings,
            relativeFolderPaths: initialSnapshot.relativeFolderPaths,
            relativeFilePaths: ["Sources/Alpha.swift", "Sources/Pending.swift"],
            deltas: [.fileAdded("Sources/Pending.swift")],
            requiresFullResync: false,
            source: .debouncedEvents
        )
        let appliedAfterUnload = await store.consumeCatalogSnapshot(staleSnapshotFromRetiredLifetime)
        XCTAssertFalse(appliedAfterUnload)
    }
}
