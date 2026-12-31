import Foundation
import os
import RepoPromptCodeMapCore
import RepoPromptFileSystem
import RepoPromptPersistence
@testable import RepoPromptWorkspaceContext
@testable import RepoPromptWorkspaceContextTestSupport
import XCTest

final class CodeMapWorkerIsolationTests: XCTestCase {
    private static let hangGuardTimeout: Duration = .seconds(30)

    private enum TestFailure: Error, CustomStringConvertible {
        case timedOut(String)
        case unexpectedResult(String)

        var description: String {
            switch self {
            case let .timedOut(detail): "Timed out waiting for: \(detail)"
            case let .unexpectedResult(detail): "Unexpected result: \(detail)"
            }
        }
    }

    private struct BuildObservation {
        let marker: String
        let taskPriority: TaskPriority
    }

    /// Lock-backed deterministic gate whose `open()` can be invoked synchronously from `defer`.
    private final class DeterministicGate: Sendable {
        private struct State {
            var entered = false
            var isOpen = false
            var enteredWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
            var gateWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func enterAndWait() async {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let (enteredToResume, resumeImmediately) = state.withLock { current in
                        current.entered = true
                        let enteredToResume = Array(current.enteredWaiters.values)
                        current.enteredWaiters.removeAll()
                        let resumeImmediately = current.isOpen || Task.isCancelled
                        if !resumeImmediately {
                            current.gateWaiters[waiterID] = continuation
                        }
                        return (enteredToResume, resumeImmediately)
                    }
                    for waiter in enteredToResume {
                        waiter.resume()
                    }
                    if resumeImmediately {
                        continuation.resume()
                    }
                }
            } onCancel: {
                let continuation = state.withLock { $0.gateWaiters.removeValue(forKey: waiterID) }
                continuation?.resume()
            }
        }

        func waitUntilEntered(
            _ description: String,
            timeout: Duration = CodeMapWorkerIsolationTests.hangGuardTimeout
        ) async throws {
            let waiterID = UUID()
            let timeoutTask = Task {
                try? await Task.sleep(for: timeout)
                let continuation = self.state.withLock { $0.enteredWaiters.removeValue(forKey: waiterID) }
                continuation?.resume(throwing: TestFailure.timedOut(description))
            }
            defer { timeoutTask.cancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let alreadyEntered = state.withLock { current -> Bool in
                        if current.entered {
                            return true
                        }
                        current.enteredWaiters[waiterID] = continuation
                        return false
                    }
                    if alreadyEntered {
                        continuation.resume()
                    }
                }
            } onCancel: {
                let continuation = state.withLock { $0.enteredWaiters.removeValue(forKey: waiterID) }
                continuation?.resume(throwing: CancellationError())
            }
        }

        func open() {
            let waiters = state.withLock { current -> [CheckedContinuation<Void, Never>] in
                current.isOpen = true
                let pending = Array(current.gateWaiters.values)
                current.gateWaiters.removeAll()
                return pending
            }
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    /// Event-driven observer wired to `CodeMapArtifactBuildCoordinatorHooks` (zero polling).
    private final class CoordinatorEventObserver: Sendable {
        struct Snapshot {
            let buildEnqueuedCount: Int
            let buildAdmittedCount: Int
            let flightCancelledCount: Int
            let flightFailedCount: Int
            let flightCompletedCount: Int
        }

        private struct State {
            var buildEnqueuedCount = 0
            var buildAdmittedCount = 0
            var flightCancelledCount = 0
            var flightFailedCount = 0
            var flightCompletedCount = 0
            var waiters: [UUID: (predicate: @Sendable (Snapshot) -> Bool, continuation: CheckedContinuation<Void, Error>)] = [:]

            var snapshot: Snapshot {
                Snapshot(
                    buildEnqueuedCount: buildEnqueuedCount,
                    buildAdmittedCount: buildAdmittedCount,
                    flightCancelledCount: flightCancelledCount,
                    flightFailedCount: flightFailedCount,
                    flightCompletedCount: flightCompletedCount
                )
            }
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func makeHooks() -> CodeMapArtifactBuildCoordinatorHooks {
            CodeMapArtifactBuildCoordinatorHooks { [self] event in
                record(event)
            }
        }

        private func record(_ event: CodeMapArtifactBuildCoordinatorHookEvent) {
            let satisfied = state.withLock { current -> [CheckedContinuation<Void, Error>] in
                switch event.kind {
                case .buildEnqueued:
                    current.buildEnqueuedCount += 1
                case .buildAdmitted:
                    current.buildAdmittedCount += 1
                case .flightCancelled:
                    current.flightCancelledCount += 1
                case .flightFailed:
                    current.flightFailedCount += 1
                case .flightCompleted:
                    current.flightCompletedCount += 1
                case .flightCreated, .flightJoined, .phaseChanged, .buildExecutionStarted,
                     .buildExecutionReturned, .casPersistenceStarting, .casPersistenceFinished,
                     .locatorPublicationStarting, .locatorPublicationFinished:
                    break
                }
                let snap = current.snapshot
                var matched: [CheckedContinuation<Void, Error>] = []
                for (id, waiter) in current.waiters where waiter.predicate(snap) {
                    matched.append(waiter.continuation)
                    current.waiters.removeValue(forKey: id)
                }
                return matched
            }
            for waiter in satisfied {
                waiter.resume()
            }
        }

        func waitUntil(
            _ description: String,
            timeout: Duration = CodeMapWorkerIsolationTests.hangGuardTimeout,
            predicate: @escaping @Sendable (Snapshot) -> Bool
        ) async throws {
            let waiterID = UUID()
            let timeoutTask = Task {
                try? await Task.sleep(for: timeout)
                let waiter = self.state.withLock { $0.waiters.removeValue(forKey: waiterID) }
                waiter?.continuation.resume(throwing: TestFailure.timedOut(description))
            }
            defer { timeoutTask.cancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let alreadySatisfied = state.withLock { current -> Bool in
                        if predicate(current.snapshot) {
                            return true
                        }
                        current.waiters[waiterID] = (predicate: predicate, continuation: continuation)
                        return false
                    }
                    if alreadySatisfied {
                        continuation.resume()
                    }
                }
            } onCancel: {
                let waiter = state.withLock { $0.waiters.removeValue(forKey: waiterID) }
                waiter?.continuation.resume(throwing: CancellationError())
            }
        }
    }

    /// Lock-backed deterministic per-file build gate that tracks active concurrency, task priority,
    /// and cancellation, with synchronous `openAllGatesNow()` for safe `defer` cleanup.
    private final class ControllableCodeMapBuilder: Sendable {
        struct Snapshot {
            let enteredMarkers: [String]
            let observationsByMarker: [String: BuildObservation]
            let cancelledMarkers: Set<String>
            let completedMarkers: Set<String>
            let activeCount: Int
            let maxObservedActiveCount: Int
        }

        private struct GateEntry {
            var isOpen = false
            var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        }

        private struct State {
            var gatesByMarker: [String: GateEntry] = [:]
            var allGatesOpen = false
            var enteredMarkers: [String] = []
            var observationsByMarker: [String: BuildObservation] = [:]
            var cancelledMarkers: Set<String> = []
            var completedMarkers: Set<String> = []
            var activeCount = 0
            var maxObservedActiveCount = 0
            var stateWaiters: [UUID: (predicate: @Sendable (Snapshot) -> Bool, continuation: CheckedContinuation<Void, Error>)] = [:]

            var snapshot: Snapshot {
                Snapshot(
                    enteredMarkers: enteredMarkers,
                    observationsByMarker: observationsByMarker,
                    cancelledMarkers: cancelledMarkers,
                    completedMarkers: completedMarkers,
                    activeCount: activeCount,
                    maxObservedActiveCount: maxObservedActiveCount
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
            timeout: Duration = CodeMapWorkerIsolationTests.hangGuardTimeout,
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

        private func recordEnter(marker: String, priority: TaskPriority) {
            let waiters = state.withLock { current -> [CheckedContinuation<Void, Error>] in
                current.activeCount += 1
                current.maxObservedActiveCount = max(current.maxObservedActiveCount, current.activeCount)
                current.enteredMarkers.append(marker)
                current.observationsByMarker[marker] = BuildObservation(marker: marker, taskPriority: priority)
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

        func makeClient() -> CodeMapArtifactBuilderClient {
            CodeMapArtifactBuilderClient(build: { [self] input, _, _ in
                let marker = Self.extractMarker(from: input.source)
                let observedPriority = Task.currentPriority
                recordEnter(marker: marker, priority: observedPriority)
                do {
                    try await awaitGate(forMarker: marker)
                    let outcome = try CodeMapSyntaxArtifactBuilder.build(
                        source: input.source.coreSnapshot,
                        language: input.language
                    )
                    try Task.checkCancellation()
                    recordExit(marker: marker, completed: true, cancelled: false)
                    return outcome
                } catch is CancellationError {
                    recordExit(marker: marker, completed: false, cancelled: true)
                    throw CancellationError()
                } catch {
                    recordExit(marker: marker, completed: false, cancelled: false)
                    throw error
                }
            })
        }

        private static func extractMarker(from source: CodeMapSourceSnapshot) -> String {
            let text = String(decoding: source.rawBytes, as: UTF8.self)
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

    /// (a) A slow/gated CodeMap build for a root must NOT block concurrent file reads or search on
    /// `WorkspaceFileContextStore`, and background CodeMap builds execute at `TaskPriority.utility`.
    func testSlowGatedCodeMapBuildDoesNotBlockReadFileOrSearch() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "CodeMapIsolationReadSearch")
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
        public struct AlphaWidget {
            public let alphaNeedle = "ALPHA_CONTENT_TOKEN"
        }
        """
        let betaContents = """
        // MARKER:Beta
        public struct BetaSearchable {
            public let betaNeedle = "BETA_SEARCH_UNIQUE_NEEDLE_4B1"
        }
        """
        try writeFile(at: rootDir, relativePath: "Sources/Alpha.swift", contents: alphaContents)
        try writeFile(at: rootDir, relativePath: "Sources/Beta.swift", contents: betaContents)

        let builder = ControllableCodeMapBuilder()
        defer { builder.openAllGatesNow() }

        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            builder: builder.makeClient(),
            graphIndexBuildLaunchPolicy: .disabled
        )
        let store = env.store

        let root = try await store.loadRoot(path: rootDir.path)
        let alphaRecord = await store.file(rootID: root.id, relativePath: "Sources/Alpha.swift")
        let alphaFile = try XCTUnwrap(alphaRecord)

        let demandResult = await store.requestCodemapArtifact(
            forFileID: alphaFile.id,
            priority: .background
        )
        guard case let .pending(ticket) = demandResult else {
            return XCTFail("Expected pending codemap demand for Alpha.swift, got \(demandResult)")
        }

        // Wait deterministically until the CodeMap build is actively paused inside the builder gate.
        try await builder.waitUntil("Alpha build entered gate") { snapshot in
            snapshot.enteredMarkers.contains("Alpha") && snapshot.activeCount == 1
        }

        // Verify the background CodeMap build runs at utility priority.
        let enteredSnapshot = builder.snapshot()
        XCTAssertEqual(enteredSnapshot.observationsByMarker["Alpha"]?.taskPriority, .utility)

        // While Alpha's CodeMap build is blocked at the gate, read_file and store search must complete
        // without contending on or stalling behind the CodeMap work.
        let readBeta = try await store.readContent(rootID: root.id, relativePath: "Sources/Beta.swift")
        XCTAssertEqual(readBeta, betaContents)

        let readAlpha = try await store.readContent(rootID: root.id, relativePath: "Sources/Alpha.swift")
        XCTAssertEqual(readAlpha, alphaContents)

        let searchResults = try await StoreBackedWorkspaceSearch.search(
            pattern: "BETA_SEARCH_UNIQUE_NEEDLE_4B1",
            mode: .content,
            rootScope: .allLoaded,
            store: store,
            workspaceManager: nil
        )
        let matches = try XCTUnwrap(searchResults.matches)
        XCTAssertEqual(matches.count, 1)
        XCTAssertTrue(
            matches.first?.filePath.hasSuffix("Sources/Beta.swift") == true,
            "Expected search to find Beta.swift while CodeMap build is gated"
        )

        // Prove the CodeMap build was genuinely still blocked throughout the read and search operations.
        let stillBlockedSnapshot = builder.snapshot()
        XCTAssertEqual(stillBlockedSnapshot.activeCount, 1)
        XCTAssertFalse(stillBlockedSnapshot.completedMarkers.contains("Alpha"))

        // Release the gate and confirm the CodeMap artifact completes cleanly and renders off-actor.
        builder.openGate(forMarker: "Alpha")
        let finalDemand = await store.waitForCodemapArtifactDemandCompletionForTesting(ticket)
        guard case let .ready(ready) = finalDemand else {
            return XCTFail("Expected Alpha codemap demand to settle ready, got \(finalDemand)")
        }
        let logicalPath = try XCTUnwrap(WorkspaceCodemapLogicalPresentationPath(
            rootDisplayName: root.name,
            standardizedRelativePath: "Sources/Alpha.swift"
        ))
        let freezeDisposition = await store.freezeCodemapPresentation([
            WorkspaceCodemapPresentationRequest(ticket: ready.ticket, logicalPath: logicalPath)
        ])
        guard case let .ready(bundle) = freezeDisposition else {
            return XCTFail("Expected presentation bundle freeze to succeed, got \(freezeDisposition)")
        }
        let renderDisposition = try await store.renderCodemapPresentation(bundle)
        guard case let .ready(renderedEntries) = renderDisposition else {
            return XCTFail("Expected off-actor presentation render to succeed, got \(renderDisposition)")
        }
        XCTAssertEqual(renderedEntries.count, 1)
        XCTAssertTrue(renderedEntries[0].text.contains("AlphaWidget"))

        await store.unloadRoot(id: root.id)
    }

    /// (b) Per-root cancellation (suspending root A) immediately detaches root A's in-flight
    /// waiters and cancels root A's queued builds so they never execute, while root B's active and
    /// queued builds continue uninterrupted and complete cleanly.
    func testPerRootCancellationStopsTargetRootBuildWithoutInterruptingOtherRoot() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "CodeMapIsolationPerRootCancel")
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

        try writeFile(
            at: rootADir,
            relativePath: "RootA1.swift",
            contents: "// MARKER:RootA1\npublic struct RootA1Type { public var a = 1 }\n"
        )
        try writeFile(
            at: rootADir,
            relativePath: "RootA2.swift",
            contents: "// MARKER:RootA2\npublic struct RootA2Type { public var a = 2 }\n"
        )
        try writeFile(
            at: rootBDir,
            relativePath: "RootB1.swift",
            contents: "// MARKER:RootB1\npublic struct RootB1Type { public var b = 1 }\n"
        )
        try writeFile(
            at: rootBDir,
            relativePath: "RootB2.swift",
            contents: "// MARKER:RootB2\npublic struct RootB2Type { public var b = 2 }\n"
        )

        let builder = ControllableCodeMapBuilder()
        defer { builder.openAllGatesNow() }

        let coordinatorEvents = CoordinatorEventObserver()
        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            builder: builder.makeClient(),
            coordinatorPolicy: CodeMapArtifactBuildCoordinatorPolicy(
                maximumQueuedBuildCount: 8,
                maximumConcurrentBuildCount: 2
            ),
            coordinatorHooks: coordinatorEvents.makeHooks(),
            graphIndexBuildLaunchPolicy: .disabled
        )
        let store = env.store
        let coordinator = env.runtime.coordinator

        let rootA = try await store.loadRoot(path: rootADir.path)
        let rootB = try await store.loadRoot(path: rootBDir.path)
        let fileA1Record = await store.file(rootID: rootA.id, relativePath: "RootA1.swift")
        let fileA2Record = await store.file(rootID: rootA.id, relativePath: "RootA2.swift")
        let fileB1Record = await store.file(rootID: rootB.id, relativePath: "RootB1.swift")
        let fileB2Record = await store.file(rootID: rootB.id, relativePath: "RootB2.swift")
        let fileA1 = try XCTUnwrap(fileA1Record)
        let fileA2 = try XCTUnwrap(fileA2Record)
        let fileB1 = try XCTUnwrap(fileB1Record)
        let fileB2 = try XCTUnwrap(fileB2Record)

        // Saturate both active build slots (one per root), then enqueue one follow-up file per root.
        let demandA1 = await store.requestCodemapArtifact(forFileID: fileA1.id, priority: .background)
        let demandB1 = await store.requestCodemapArtifact(forFileID: fileB1.id, priority: .background)
        guard case let .pending(ticketA1) = demandA1,
              case let .pending(ticketB1) = demandB1
        else {
            return XCTFail("Expected pending active demands, got A1=\(demandA1), B1=\(demandB1)")
        }

        try await builder.waitUntil("RootA1 and RootB1 occupy both active build slots") { snapshot in
            snapshot.enteredMarkers.contains("RootA1")
                && snapshot.enteredMarkers.contains("RootB1")
                && snapshot.activeCount == 2
        }

        let demandA2 = await store.requestCodemapArtifact(forFileID: fileA2.id, priority: .background)
        let demandB2 = await store.requestCodemapArtifact(forFileID: fileB2.id, priority: .background)
        guard case let .pending(ticketA2) = demandA2,
              case let .pending(ticketB2) = demandB2
        else {
            return XCTFail("Expected pending queued demands, got A2=\(demandA2), B2=\(demandB2)")
        }

        // Wait via event-driven coordinator hooks for both follow-up builds to be enqueued.
        try await coordinatorEvents.waitUntil("RootA2 and RootB2 enqueued") { snapshot in
            snapshot.buildEnqueuedCount == 4 && snapshot.buildAdmittedCount == 2
        }
        let preCancelAccounting = await coordinator.accounting()
        XCTAssertEqual(preCancelAccounting.activeBuildCount, 2)
        XCTAssertEqual(preCancelAccounting.queuedBuildCount, 2)

        // Cancel/suspend ONLY root A and join its detached cleanup flight so all Root A owners have
        // been cancelled on the binding engine and build coordinator before asserting accounting.
        let suspendResult = await store.setCodemapGenerationSuspended(rootID: rootA.id, suspended: true)
        XCTAssertEqual(suspendResult, .changed)
        await store.awaitCodemapCleanupFlights(rootIDs: [rootA.id])

        // Wait via event-driven hook for Root A's queued build (RootA2) to be cancelled out of the queue,
        // and verify both Root A demands settle as unavailable immediately while Root B stays pending.
        try await coordinatorEvents.waitUntil("RootA2 cancelled out of coordinator queue") { snapshot in
            snapshot.flightCancelledCount == 1
        }
        for ticket in [ticketA1, ticketA2] {
            let status = await store.waitForCodemapArtifactDemandCompletionForTesting(ticket)
            guard case .unavailable = status else {
                return XCTFail("Expected RootA demand to be unavailable after suspension, got \(status)")
            }
        }

        // Removing the queued flight resumes a throwing continuation. Each waiter
        // increments its counter only when resolve() runs again on the actor.
        // Keep both build gates shut until both cancellations have been observed.
        let deadline = ContinuousClock.now + Self.hangGuardTimeout
        var postCancelAccounting = await coordinator.accounting()
        while postCancelAccounting.counters.waiterCancellations < 2, ContinuousClock.now < deadline {
            try Task.checkCancellation()
            await Task.yield()
            postCancelAccounting = await coordinator.accounting()
        }
        XCTAssertEqual(postCancelAccounting.queuedBuildCount, 1)
        XCTAssertEqual(postCancelAccounting.waiterCount, 2, "Only Root B may retain waiters")
        XCTAssertEqual(postCancelAccounting.counters.waiterCancellations, 2)

        for ticket in [ticketB1, ticketB2] {
            let status = await store.codemapArtifactDemandStatus(ticket)
            guard case .pending = status else {
                return XCTFail("Expected RootB demand to remain pending after RootA suspension, got \(status)")
            }
        }

        // Release remaining gates: Root B's active and queued builds must both finish ready, and
        // Root A's cancelled queued build (RootA2) must never enter the builder.
        builder.openAllGatesNow()
        let finalB1 = await store.waitForCodemapArtifactDemandCompletionForTesting(ticketB1)
        let finalB2 = await store.waitForCodemapArtifactDemandCompletionForTesting(ticketB2)
        guard case .ready = finalB1, case .ready = finalB2 else {
            return XCTFail("Expected both RootB demands to complete ready, got B1=\(finalB1), B2=\(finalB2)")
        }

        let finalSnapshot = builder.snapshot()
        XCTAssertTrue(finalSnapshot.completedMarkers.contains("RootB1"))
        XCTAssertTrue(finalSnapshot.completedMarkers.contains("RootB2"))
        XCTAssertFalse(
            finalSnapshot.enteredMarkers.contains("RootA2"),
            "Cancelled queued work for RootA must never be admitted to the builder"
        )

        await store.unloadRoots(ids: [rootA.id, rootB.id])
    }

    /// (c) Bounded parallelism and backpressure are enforced when concurrent CodeMap builds exceed
    /// the configured worker concurrency and queue limits, while reads remain unblocked.
    func testBoundedParallelismAndBackpressureAcrossConcurrentCodeMapBuilds() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "CodeMapIsolationBoundedParallelism")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let runtimeDir = baseDir.appendingPathComponent("runtime", isDirectory: true)
        let rootDir = baseDir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let totalFiles = 6
        for index in 0 ..< totalFiles {
            try writeFile(
                at: rootDir,
                relativePath: "Sources/File\(index).swift",
                contents: "// MARKER:File\(index)\npublic struct BoundedType\(index) { public let id = \(index) }\n"
            )
        }

        let maxConcurrentBuilds = 2
        let maxQueuedBuilds = 2
        let expectedBusyCount = totalFiles - maxConcurrentBuilds - maxQueuedBuilds
        let builder = ControllableCodeMapBuilder()
        defer { builder.openAllGatesNow() }

        let coordinatorEvents = CoordinatorEventObserver()
        let coordinatorPolicy = CodeMapArtifactBuildCoordinatorPolicy(
            maximumQueuedBuildCount: maxQueuedBuilds,
            maximumConcurrentBuildCount: maxConcurrentBuilds
        )
        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            builder: builder.makeClient(),
            coordinatorPolicy: coordinatorPolicy,
            coordinatorHooks: coordinatorEvents.makeHooks(),
            graphIndexBuildLaunchPolicy: .disabled
        )
        let store = env.store
        let coordinator = env.runtime.coordinator

        let root = try await store.loadRoot(path: rootDir.path)
        var tickets: [WorkspaceCodemapArtifactDemandTicket] = []
        for index in 0 ..< totalFiles {
            let fileRecord = await store.file(rootID: root.id, relativePath: "Sources/File\(index).swift")
            let file = try XCTUnwrap(fileRecord)
            let result = await store.requestCodemapArtifact(forFileID: file.id, priority: .background)
            guard case let .pending(ticket) = result else {
                return XCTFail("Expected pending demand for File\(index).swift, got \(result)")
            }
            tickets.append(ticket)
        }

        // Wait via event-driven signals until 2 builds are active, 2 are queued, and 2 hit .busy.
        try await builder.waitUntil("parallelism cap saturated") { snapshot in
            snapshot.activeCount == maxConcurrentBuilds
        }
        try await coordinatorEvents.waitUntil("all excess requests queued or backpressured") { snapshot in
            snapshot.buildAdmittedCount == maxConcurrentBuilds
                && snapshot.buildEnqueuedCount == maxConcurrentBuilds + maxQueuedBuilds
                && snapshot.flightFailedCount == expectedBusyCount
        }

        let saturatedAccounting = await coordinator.accounting()
        XCTAssertEqual(saturatedAccounting.activeBuildCount, maxConcurrentBuilds)
        XCTAssertEqual(saturatedAccounting.queuedBuildCount, maxQueuedBuilds)
        XCTAssertGreaterThanOrEqual(
            saturatedAccounting.counters.busyRejections,
            UInt64(expectedBusyCount),
            "Requests beyond active + queue capacity must experience .busy backpressure"
        )

        let saturatedSnapshot = builder.snapshot()
        XCTAssertEqual(saturatedSnapshot.maxObservedActiveCount, maxConcurrentBuilds)

        // Store reads remain unblocked even while the CodeMap worker pool is completely saturated.
        let readWhileSaturated = try await store.readContent(rootID: root.id, relativePath: "Sources/File0.swift")
        XCTAssertTrue(readWhileSaturated?.contains("BoundedType0") == true)

        // Release the first active wave and verify the queued wave enters without exceeding the cap.
        let firstWave = saturatedSnapshot.enteredMarkers
        for marker in firstWave {
            builder.openGate(forMarker: marker)
        }
        try await builder.waitUntil("second wave entered under bounded parallelism") { snapshot in
            snapshot.completedMarkers.count == maxConcurrentBuilds && snapshot.activeCount == maxConcurrentBuilds
        }

        let secondWaveSnapshot = builder.snapshot()
        XCTAssertEqual(
            secondWaveSnapshot.maxObservedActiveCount,
            maxConcurrentBuilds,
            "Active CodeMap builds must never exceed maximumConcurrentBuildCount"
        )

        // Release remaining gates and verify final outcomes (admitted builds ready, excess busy).
        builder.openAllGatesNow()
        var readyCount = 0
        var busyCount = 0
        for ticket in tickets {
            let settled = await store.waitForCodemapArtifactDemandCompletionForTesting(ticket)
            switch settled {
            case .ready:
                readyCount += 1
            case .unavailable(.busy):
                busyCount += 1
            default:
                XCTFail("Expected .ready or .unavailable(.busy), got \(settled)")
            }
        }
        XCTAssertEqual(readyCount, maxConcurrentBuilds + maxQueuedBuilds)
        XCTAssertEqual(busyCount, expectedBusyCount)

        let finalSnapshot = builder.snapshot()
        XCTAssertEqual(finalSnapshot.maxObservedActiveCount, maxConcurrentBuilds)

        await store.unloadRoot(id: root.id)
    }

    /// (d) An off-actor `renderCodemapPresentation` that races an invalidating file edit must NOT
    /// return the stale rendered presentation after revalidation on the store actor, and a
    /// subsequent request must produce the fresh rendered content.
    func testStaleOffActorRenderAfterInvalidationIsDiscardedAndFreshRenderReflectsNewContent() async throws {
        let baseDir = try makeTemporaryDirectory(prefix: "CodeMapIsolationStaleRender")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let runtimeDir = baseDir.appendingPathComponent("runtime", isDirectory: true)
        let rootDir = baseDir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let relativePath = "Sources/RenderTarget.swift"
        let v1Contents = """
        // MARKER:RenderV1
        public struct RenderTargetV1 {
            public let version = 1
        }
        """
        let v2Contents = """
        // MARKER:RenderV2
        public struct RenderTargetV2 {
            public let version = 2
        }
        """
        try writeFile(at: rootDir, relativePath: relativePath, contents: v1Contents)

        let builder = ControllableCodeMapBuilder()
        defer { builder.openAllGatesNow() }
        builder.openAllGatesNow()

        let env = try IsolatedCodemapTestEnvironment.make(
            runtimeRootURL: runtimeDir,
            builder: builder.makeClient(),
            graphIndexBuildLaunchPolicy: .disabled
        )
        let store = env.store

        let root = try await store.loadRoot(path: rootDir.path)
        let fileV1Record = await store.file(rootID: root.id, relativePath: relativePath)
        let fileV1 = try XCTUnwrap(fileV1Record)

        let demandV1 = await store.requestCodemapArtifact(forFileID: fileV1.id, priority: .demand)
        guard case let .pending(ticketV1) = demandV1 else {
            return XCTFail("Expected pending demand for v1, got \(demandV1)")
        }
        let settledV1 = await store.waitForCodemapArtifactDemandCompletionForTesting(ticketV1)
        guard case let .ready(readyV1) = settledV1 else {
            return XCTFail("Expected ready demand for v1, got \(settledV1)")
        }

        let logicalPath = try XCTUnwrap(WorkspaceCodemapLogicalPresentationPath(
            rootDisplayName: root.name,
            standardizedRelativePath: relativePath
        ))
        let freezeV1 = await store.freezeCodemapPresentation([
            WorkspaceCodemapPresentationRequest(ticket: readyV1.ticket, logicalPath: logicalPath)
        ])
        guard case let .ready(bundleV1) = freezeV1 else {
            return XCTFail("Expected v1 presentation bundle freeze to succeed, got \(freezeV1)")
        }

        // Gate the off-actor render right after it computes the v1 text, before actor revalidation.
        let renderGate = DeterministicGate()
        defer { renderGate.open() }
        await store.setCodemapPresentationRenderHookForTesting { _ in
            await renderGate.enterAndWait()
        }

        let staleRenderTask = Task {
            try await store.renderCodemapPresentation(bundleV1)
        }
        try await renderGate.waitUntilEntered("off-actor render reached post-render hook")

        // While the off-actor render is suspended mid-flight, edit and invalidate the file on the store.
        // This also proves `renderCodemapPresentation` does not hold the store mailbox while rendering.
        _ = try await store.editFile(
            rootID: root.id,
            relativePath: relativePath,
            newContent: v2Contents
        )

        // Release the render gate and assert that store-side revalidation discards the stale v1 render.
        renderGate.open()
        let staleDisposition = try await staleRenderTask.value
        guard case .unavailable = staleDisposition else {
            return XCTFail("Stale off-actor render must be discarded after invalidation, got \(staleDisposition)")
        }

        // Wait for the edit's path invalidation flight to settle, clear the hook, and verify a fresh
        // request renders the new v2 content.
        await store.setCodemapPresentationRenderHookForTesting(nil)
        let rootEpoch = bundleV1.rootEpoch
        _ = await store.waitForCodemapPathQuiescenceIfNeeded(rootEpoch: rootEpoch)

        let fileV2Record = await store.file(rootID: root.id, relativePath: relativePath)
        let fileV2 = try XCTUnwrap(fileV2Record)
        let demandV2 = await store.requestCodemapArtifact(forFileID: fileV2.id, priority: .demand)
        let readyV2: WorkspaceCodemapArtifactDemandReady
        switch demandV2 {
        case let .ready(ready):
            readyV2 = ready
        case let .pending(ticketV2):
            let settledV2 = await store.waitForCodemapArtifactDemandCompletionForTesting(ticketV2)
            guard case let .ready(ready) = settledV2 else {
                return XCTFail("Expected ready demand for v2, got \(settledV2)")
            }
            readyV2 = ready
        case let .unavailable(reason):
            return XCTFail("Expected v2 demand to succeed after invalidation quiescence, got unavailable(\(reason))")
        }

        let freezeV2 = await store.freezeCodemapPresentation([
            WorkspaceCodemapPresentationRequest(ticket: readyV2.ticket, logicalPath: logicalPath)
        ])
        guard case let .ready(bundleV2) = freezeV2 else {
            return XCTFail("Expected v2 presentation bundle freeze to succeed, got \(freezeV2)")
        }
        let freshDisposition = try await store.renderCodemapPresentation(bundleV2)
        guard case let .ready(renderedV2) = freshDisposition else {
            return XCTFail("Expected fresh v2 render to succeed, got \(freshDisposition)")
        }
        XCTAssertEqual(renderedV2.count, 1)
        XCTAssertTrue(renderedV2[0].text.contains("RenderTargetV2"))
        XCTAssertFalse(renderedV2[0].text.contains("RenderTargetV1"))

        await store.unloadRoot(id: root.id)
    }
}
