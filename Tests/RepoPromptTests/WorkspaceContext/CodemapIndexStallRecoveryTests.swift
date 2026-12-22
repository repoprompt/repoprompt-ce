import Darwin
import Foundation
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import XCTest

/// Code Map indexing must not let one unusable file, or one passing fault, stop a whole root.
final class CodemapIndexStallRecoveryTests: XCTestCase {
    /// Setup knows why it failed; exhausting its retries must not discard that.
    func testSetupRetryExhaustionReportsItsCause() async throws {
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct A {}\n", to: "A.swift")
        let fixture = try CodemapStoreFixture(name: #function)
        let store = fixture.makeStore(
            gitEligibilityProbe: .init { _ in .transientUnavailable(.gitProcessUnavailable) },
            buildRetryPolicy: .init(
                maximumRetryCount: 2,
                initialBackoffNanoseconds: 0,
                maximumBackoffNanoseconds: 0,
                nowNanoseconds: { 1 },
                sleep: { _ in }
            )
        )
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            workspace.cleanup()
        }
        try await AsyncTestWait.waitUntil("setup retries exhaust", timeout: 30) {
            await store.codemapRootStatusSnapshot(rootID: loaded.id)?.unavailableReason == .retryExhausted
        }
        let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(status?.graphIndexFailure?.cause, .gitUnavailable)
    }

    func testUnreadableFileIsExcludedAndTheRestOfTheRootCompletes() async throws {
        try XCTSkipIf(getuid() == 0, "Permission denial cannot be observed while running as root")
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct Good { let id: Int }\n", to: "Good.swift")
        try workspace.write("struct Locked {}\n", to: "Locked.swift")
        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0), 0)
        let harness = try StallHarness(name: #function, test: self, workspace: workspace)
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)

        let root = try await harness.waitForPhase([.complete, .retryExhausted], rootID: loaded.id)
        XCTAssertEqual(root.phase, .complete)
        XCTAssertEqual(root.progress.counts.contributedCount, 1)
        XCTAssertEqual(root.progress.counts.terminalExcludedCount, 1)
        // Two retries for the file, then the third failure leaves it out.
        XCTAssertEqual(harness.retryAttempts, [1, 2])
    }

    /// A root that left files out finished indexing, but nothing may present it as fully indexed.
    func testExcludedFilesAreReportedWithCountAndReason() async throws {
        try XCTSkipIf(getuid() == 0, "Permission denial cannot be observed while running as root")
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct Good { let id: Int }\n", to: "Good.swift")
        try workspace.write("struct Locked {}\n", to: "Locked.swift")
        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0), 0)
        let harness = try StallHarness(name: #function, test: self, workspace: workspace)
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)
        try await AsyncTestWait.waitUntil("exclusion reaches status", timeout: 30) {
            let status = await harness.store.codemapRootStatusSnapshot(rootID: loaded.id)
            return status?.availability == .ready && status?.graphIndexExclusions.isEmpty == false
        }
        let status = await harness.store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(status?.graphIndexExclusions, [.init(fault: .unreadable, count: 1)])

        let result = try await harness.structure(rootID: loaded.id)
        let root = try XCTUnwrap(result.roots.first)
        XCTAssertEqual(root.status, .partial)
        XCTAssertEqual(root.exclusions, [.init(fault: .unreadable, count: 1)])
        let issue = try XCTUnwrap(root.issues.first { $0.code == "files_excluded" })
        XCTAssertFalse(issue.retryable)
        XCTAssertTrue(issue.message.contains("1 file could not be indexed: 1 unreadable"), issue.message)
    }

    /// The file is fine; its state just cannot be verified. That must stop the root, not hide the file.
    func testFailuresThatAreNotTheFilesFaultNeverExcludeIt() async throws {
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct Busy {}\n", to: "Busy.swift")
        let harness = try StallHarness(
            name: #function,
            test: self,
            workspace: workspace,
            afterSourceFingerprint: { try? workspace.write("struct Busy {}\n", to: "Busy.swift") }
        )
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)

        let root = try await harness.waitForPhase([.complete, .retryExhausted], rootID: loaded.id)
        XCTAssertEqual(root.phase, .retryExhausted)
        XCTAssertEqual(root.progress.counts.terminalExcludedCount, 0)
        try await AsyncTestWait.waitUntil("stop reaches status", timeout: 30) {
            await harness.store.codemapRootStatusSnapshot(rootID: loaded.id)?.graphIndexFailure != nil
        }
        let status = await harness.store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(status?.graphIndexFailure?.cause, .sourceAuthorityUnavailable)
        XCTAssertEqual(status?.graphIndexFailure?.standardizedRelativePath, "Busy.swift")
        XCTAssertEqual(status?.graphIndexExclusions, [])
    }

    func testCatalogedFileMissingFromDiskIsExcludedAndTheRestOfTheRootCompletes() async throws {
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct Good { let id: Int }\n", to: "Good.swift")
        try workspace.write("struct Gone {}\n", to: "Gone.swift")
        let harness = try StallHarness(
            name: #function,
            test: self,
            workspace: workspace,
            // The catalog still lists the file; only the disk has moved on.
            beforePageRead: { try? FileManager.default.removeItem(at: workspace.url("Gone.swift")) }
        )
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)

        let root = try await harness.waitForPhase([.complete, .retryExhausted], rootID: loaded.id)
        XCTAssertEqual(root.phase, .complete)
        XCTAssertEqual(root.progress.counts.contributedCount, 1)
        XCTAssertEqual(root.progress.counts.terminalExcludedCount, 1)
    }
}

/// One plain, non-Git root on disk.
final class StallWorkspace: Sendable {
    let rootURL: URL
    private let sandbox: URL

    init(name: String) throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("StallWorkspace-\(name)-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        rootURL = sandbox.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    func url(_ relativePath: String) -> URL {
        rootURL.appendingPathComponent(relativePath)
    }

    func write(_ contents: String, to relativePath: String) throws {
        try contents.write(to: url(relativePath), atomically: true, encoding: .utf8)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: sandbox)
    }
}

/// Real store and engine over real files, with retry delays short enough to exhaust immediately.
final class StallHarness: Sendable {
    let fixture: CodemapStoreFixture
    let store: WorkspaceFileContextStore
    private let events: CodemapLockedValues<WorkspaceCodemapBindingEngineHookEvent>

    var retryAttempts: [UInt64] {
        events.values.compactMap {
            $0.kind == .graphIndexRetry && $0.graphIndexPhase == .suspendedBusy ? $0.numericValue : nil
        }
    }

    init(
        name: String,
        test: XCTestCase,
        workspace: StallWorkspace,
        beforePageRead: @escaping @Sendable () -> Void = {},
        afterSourceFingerprint: @escaping @Sendable () async -> Void = {}
    ) throws {
        let events = CodemapLockedValues<WorkspaceCodemapBindingEngineHookEvent>()
        self.events = events
        let fixture = try CodemapStoreFixture(
            name: name,
            capabilityHooks: .init(afterSourcePathFingerprintCapture: afterSourceFingerprint),
            enginePolicy: .init(
                graphIndexRetryInitialMilliseconds: 1,
                graphIndexRetryMaximumMilliseconds: 1,
                graphIndexRetryJitterPercent: 0
            ),
            engineHooks: .init(event: { events.append($0) }),
            catalogTransform: { client in
                WorkspaceCodemapBindingCatalogClient(
                    client.resolveManifestBinding,
                    readGraphIndexCatalogPage: { request in
                        let page = await client.readGraphIndexCatalogPage(request)
                        beforePageRead()
                        return page
                    },
                    revalidateGraphIndexCatalogToken: client.revalidateGraphIndexCatalogToken,
                    publishMarkerReadiness: client.publishMarkerReadiness,
                    reportRootAuthorityInvalidated: client.reportRootAuthorityInvalidated
                )
            },
            forbidCodeMapGitProcesses: true
        )
        self.fixture = fixture
        let store = fixture.makeProductionStore()
        self.store = store
        test.addTeardownBlock {
            for root in await store.codemapRootEpochs().keys {
                await store.unloadRoot(id: root)
            }
            await fixture.shutdown()
            workspace.cleanup()
        }
    }

    func structure(rootID: UUID) async throws -> WorkspaceCodemapStructureAggregateResult {
        try await store.queryCodemapStructureGraphs(
            seedFileIDs: store.files(inRoot: rootID).map(\.id),
            direction: nil,
            maximumDepth: 1,
            budget: WorkspaceCodemapGraphQueryBudget(
                maximumTokenCount: 100_000,
                maximumNodeCount: 64,
                maximumEdgeCount: 256,
                maximumGraphByteCount: 1 << 20,
                graphEvidenceTokenCount: 0,
                renderTokenCount: 0
            ),
            rootScope: .allLoaded
        )
    }

    func waitForPhase(
        _ phases: Set<WorkspaceCodemapGraphIndexPhase>,
        rootID: UUID
    ) async throws -> WorkspaceCodemapBindingEngineGraphIndexRootAccounting {
        let engine = try fixture.runtime().bindingEngine()
        let matched = CodemapLockedValues<WorkspaceCodemapBindingEngineGraphIndexRootAccounting>()
        try await AsyncTestWait.waitUntil("graph index reaches \(phases)", timeout: 30) {
            guard let root = await engine.accounting().graphIndexRoots
                .first(where: { $0.rootEpoch.rootID == rootID }), phases.contains(root.phase)
            else { return false }
            matched.append(root)
            return true
        }
        return try XCTUnwrap(matched.values.last)
    }
}
