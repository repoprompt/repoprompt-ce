import Darwin
import Foundation
import RepoPromptFileSystem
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

    // MARK: - Slow retry

    func testStoppedRootRetriesOnceAtEachSlowIntervalAndThenRecovers() async throws {
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct A { let id: Int }\n", to: "A.swift")
        let recovered = CodemapLockedValues<Bool>()
        let harness = try StallHarness(
            name: #function,
            test: self,
            workspace: workspace,
            failsPages: { recovered.values.isEmpty }
        )
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)
        try await harness.slowRetry.waitForPending(1)
        let readsWhenStopped = harness.pageReadCount
        try await harness.waitForStatus(rootID: loaded.id) { $0.graphIndexNextRetryUptimeNanoseconds != nil }

        // Still broken: one page read, then stopped again until the next, longer interval.
        harness.slowRetry.fire()
        try await harness.slowRetry.waitForPending(1)
        XCTAssertEqual(harness.pageReadCount, readsWhenStopped + 1)
        XCTAssertEqual(harness.slowRetry.requestedMinutes, [1, 2])
        let stopped = await harness.store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(stopped?.unavailableReason, .retryExhausted)

        recovered.append(true)
        harness.slowRetry.fire()
        let root = try await harness.waitForPhase([.complete], rootID: loaded.id)
        XCTAssertEqual(root.progress.counts.contributedCount, 1)
        try await harness.waitForStatus(rootID: loaded.id) { $0.availability == .ready }
        XCTAssertEqual(harness.slowRetry.pendingCount, 0)
    }

    func testPausingOrUnloadingAStoppedRootLeavesNoTimer() async throws {
        for unloads in [false, true] {
            let workspace = try StallWorkspace(name: #function)
            try workspace.write("struct A { let id: Int }\n", to: "A.swift")
            let harness = try StallHarness(
                name: #function, test: self, workspace: workspace, failsPages: { true }
            )
            let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)
            try await harness.slowRetry.waitForPending(1)
            let reads = harness.pageReadCount

            if unloads {
                await harness.store.unloadRoot(id: loaded.id)
            } else {
                let result = await harness.store.setCodemapGenerationSuspended(rootID: loaded.id, suspended: true)
                XCTAssertEqual(result, .changed)
            }
            try await harness.slowRetry.waitForPending(0)
            let engine = try harness.fixture.runtime().bindingEngine()
            let timers = await engine.graphIndexSlowRetries.count
            XCTAssertEqual(timers, 0, "unloads=\(unloads)")
            XCTAssertEqual(harness.pageReadCount, reads, "unloads=\(unloads)")
        }
    }

    func testExcludedFileIsRecheckedOnTheSlowScheduleWithoutReindexingTheRoot() async throws {
        try XCTSkipIf(getuid() == 0, "Permission denial cannot be observed while running as root")
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct Good { let id: Int }\n", to: "Good.swift")
        try workspace.write("struct Locked { let id: Int }\n", to: "Locked.swift")
        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0), 0)
        let harness = try StallHarness(name: #function, test: self, workspace: workspace)
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)
        try await harness.slowRetry.waitForPending(1)
        let reads = harness.pageReadCount

        // Still unreadable: it stays excluded and the next recheck is further away.
        harness.slowRetry.fire()
        try await harness.slowRetry.waitForPending(1)
        XCTAssertEqual(harness.slowRetry.requestedMinutes, [1, 2])

        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0o644), 0)
        harness.slowRetry.fire()
        try await harness.waitForStatus(rootID: loaded.id) { $0.graphIndexExclusions.isEmpty }
        try await harness.waitForDefinition("Locked", rootID: loaded.id)
        XCTAssertEqual(harness.pageReadCount, reads, "Only the excluded file may be read again")
        XCTAssertEqual(harness.slowRetry.pendingCount, 0)
    }

    func testRecheckingSkippedFilesHonorsAdmissionAndPublicationLimits() async throws {
        try XCTSkipIf(getuid() == 0, "Permission denial cannot be observed while running as root")
        let workspace = try StallWorkspace(name: #function)
        let source = (0 ..< 320).map { "struct Recovered\($0) {}" }.joined(separator: "\n")
        try workspace.write("struct Good {}\n", to: "Good.swift")
        try workspace.write(source, to: "Locked.swift")
        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0), 0)
        let harness = try StallHarness(name: #function, test: self, workspace: workspace, maximumChangeBytes: 4096)
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)
        try await harness.slowRetry.waitForPending(1)
        let epochs = await harness.store.codemapRootEpochs()
        let epoch = try XCTUnwrap(epochs[loaded.id])
        let engine = try harness.fixture.runtime().bindingEngine()
        let hold = await engine.debugAcquireGraphIndexAdmissionHold(rootEpoch: epoch, expiresAfterMilliseconds: 60000)
        let holdID = try XCTUnwrap(hold?.holdID)
        addTeardownBlock { _ = await engine.debugReleaseGraphIndexAdmissionHold(holdID, rootEpoch: epoch) }
        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0o644), 0)
        harness.slowRetry.fire()
        try await AsyncTestWait.waitUntil("recheck waits for a batch slot", timeout: 30) {
            await engine.accounting().graphIndexRoots.first?.isQueuedForAdmission == true
        }
        XCTAssertFalse(harness.fixture.builtSourceTexts.values.contains(source))
        _ = await engine.debugReleaseGraphIndexAdmissionHold(holdID, rootEpoch: epoch)
        try await harness.waitForStatus(rootID: loaded.id) { $0.unavailableReason == .budgetLimited }
        let status = await harness.store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(status?.graphIndexBudget?.limit, 4096)
        XCTAssertGreaterThan(status?.graphIndexBudget?.attempted ?? 0, 4096)
        XCTAssertEqual(status?.graphIndexExclusions.excludedFileCount, 1)
        XCTAssertEqual(harness.slowRetry.pendingCount, 0)
        let aggregate = try await harness.structure(rootID: loaded.id)
        let stopped = try XCTUnwrap(aggregate.roots.first)
        XCTAssertEqual(stopped.executionStop?.reason, .budgetExhausted)
        XCTAssertEqual(stopped.nodes.count, 1)
        let issue = try XCTUnwrap(stopped.issues.first { $0.code == "files_excluded" })
        XCTAssertFalse(issue.message.contains("automatically"), issue.message)
    }

    func testCancelledRecheckDrainsBeforeReleasingItsBatchSlot() async throws {
        try XCTSkipIf(getuid() == 0, "Permission denial cannot be observed while running as root")
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct Locked {}\n", to: "Locked.swift")
        let path = workspace.url("Locked.swift").path
        XCTAssertEqual(chmod(path, 0), 0)
        let rechecking = CodemapLockedValues<Bool>()
        let fingerprintGate = TestReleaseFence(name: "excluded file fingerprint")
        defer { fingerprintGate.release() }
        let harness = try StallHarness(name: #function, test: self, workspace: workspace, afterSourceFingerprint: {
            if !rechecking.values.isEmpty { await fingerprintGate.enterAndWait() }
        })
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)
        try await harness.slowRetry.waitForPending(1)
        let epochs = await harness.store.codemapRootEpochs()
        let epoch = try XCTUnwrap(epochs[loaded.id])
        let engine = try harness.fixture.runtime().bindingEngine()
        XCTAssertEqual(chmod(path, 0o644), 0)
        rechecking.append(true)
        harness.slowRetry.fire()
        guard await fingerprintGate.waitUntilEntered(timeout: 30) else { return }
        let second = await engine.prioritizeGraphIndexNow(rootEpoch: epoch)
        XCTAssertEqual(second, .promoted)
        await engine.cancelGraphIndex(rootEpoch: epoch)
        let draining = await engine.accounting()
        XCTAssertEqual(draining.drainingGraphIndexTaskCount, 1)
        XCTAssertEqual(draining.activeGraphIndexBatchCount, 1)
        fingerprintGate.release()
        try await AsyncTestWait.waitUntil("cancelled recheck drains", timeout: 30) {
            let state = await engine.accounting()
            return state.drainingGraphIndexTaskCount == 0 && state.activeGraphIndexBatchCount == 0
        }
        let timers = await engine.graphIndexSlowRetries.count
        XCTAssertEqual(timers, 0)
        XCTAssertTrue(harness.fixture.builtSourceTexts.values.isEmpty)
    }

    func testFolderMetadataDoesNotStrandAnExcludedFile() async throws {
        try XCTSkipIf(getuid() == 0, "Permission denial cannot be observed while running as root")
        let workspace = try StallWorkspace(name: #function)
        try FileManager.default.createDirectory(at: workspace.url("Sources"), withIntermediateDirectories: true)
        try workspace.write("struct Recovered {}\n", to: "Sources/Locked.swift")
        let path = workspace.url("Sources/Locked.swift").path
        XCTAssertEqual(chmod(path, 0), 0)
        let harness = try StallHarness(name: #function, test: self, workspace: workspace)
        let store = harness.store
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        try await harness.slowRetry.waitForPending(1)
        let reads = harness.pageReadCount
        try await harness.waitForStatus(rootID: loaded.id) {
            $0.availability == .ready && $0.graphIndexExclusions.excludedFileCount == 1
        }
        let initial = await store.rootCatalogShardComparisonViewForTesting(rootID: loaded.id)
        let prior = try XCTUnwrap(initial)
        _ = try await store.replayFileSystemPublicationForInvalidationDiagnosticsForTesting(
            rootID: loaded.id, deltas: [.folderModified("Sources", Date(timeIntervalSince1970: 500))]
        )
        try FileManager.default.createDirectory(at: workspace.url("Empty"), withIntermediateDirectories: true)
        _ = try await store.replayFileSystemPublicationForInvalidationDiagnosticsForTesting(
            rootID: loaded.id, deltas: [.folderAdded("Empty")]
        )
        _ = await store.searchCatalogSnapshot(rootScope: .allLoaded)
        let updated = await store.rootCatalogShardComparisonViewForTesting(rootID: loaded.id)
        XCTAssertGreaterThan(try XCTUnwrap(updated).topologyGeneration, prior.topologyGeneration)
        XCTAssertGreaterThan(try XCTUnwrap(updated).appliedIndexGeneration, prior.appliedIndexGeneration)
        XCTAssertEqual(chmod(path, 0o644), 0)
        harness.slowRetry.fire()
        try await harness.waitForStatus(rootID: loaded.id) { $0.graphIndexExclusions.isEmpty }
        let engine = try harness.fixture.runtime().bindingEngine()
        let epochs = await store.codemapRootEpochs()
        let graph = try await engine.selectionGraph(rootEpoch: XCTUnwrap(epochs[loaded.id]))
        guard case let .ready(pinned) = try await XCTUnwrap(graph).latestSnapshot() else {
            return XCTFail("Clearing the exclusion must wait for the committed graph")
        }
        XCTAssertEqual(pinned.snapshot.definitionPostings["Recovered"]?.count, 1)
        XCTAssertEqual(harness.pageReadCount, reads)
    }

    func testExplicitRetryRechecksExcludedFilesOnACompleteRoot() async throws {
        try XCTSkipIf(getuid() == 0, "Permission denial cannot be observed while running as root")
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct Locked { let id: Int }\n", to: "Locked.swift")
        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0), 0)
        let harness = try StallHarness(name: #function, test: self, workspace: workspace)
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)
        try await harness.slowRetry.waitForPending(1)

        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0o644), 0)
        let retried = await harness.store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
        XCTAssertEqual(retried, .scheduled)
        try await harness.waitForStatus(rootID: loaded.id) { $0.graphIndexExclusions.isEmpty }
        try await harness.waitForDefinition("Locked", rootID: loaded.id)
        XCTAssertEqual(harness.slowRetry.pendingCount, 0, "The scheduled recheck is replaced, not kept")

        let nothingToRetry = await harness.store.prioritizeCodemapGraphIndexNow(rootID: loaded.id)
        XCTAssertEqual(nothingToRetry, .alreadyComplete)
    }

    func testExplicitRetryAndTimerCanRegisterAfterGitRecovers() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let rootURL = try repository.makeRepository(
            named: "root", files: ["A.swift": "struct A { let id: Int }\n"]
        )
        let recovered = CodemapLockedValues<Bool>()
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: recovered.values.isEmpty)
        let slowRetry = ManualSlowRetry()
        let store = fixture.makeStore(buildRetryPolicy: .init(
            maximumRetryCount: 1,
            initialBackoffNanoseconds: 0,
            maximumBackoffNanoseconds: 0,
            nowNanoseconds: { 1 },
            sleep: { _ in },
            slowRetry: slowRetry.schedule
        ))
        let loaded = try await store.loadRoot(path: rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            repository.cleanup()
        }
        try await slowRetry.waitForPending(1)
        let attempts = fixture.codeMapGitProcessAttempts.values.count
        XCTAssertGreaterThan(attempts, 0)

        // Retry before any file request has torn down the failed registration.
        let action = await store.retryCodemapIndexForAgent(rootID: loaded.id)
        XCTAssertEqual(action, .started)
        guard action == .started else { return }
        try await AsyncTestWait.waitUntil("failed explicit retry arms its own timer", timeout: 30) {
            slowRetry.requestedMinutes == [1, 1] && slowRetry.pendingCount == 1
        }
        XCTAssertGreaterThan(fixture.codeMapGitProcessAttempts.values.count, attempts)

        recovered.append(true)
        slowRetry.fire()
        try await AsyncTestWait.waitUntil("a fresh registration indexes the restored repository", timeout: 30) {
            let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
            return status?.availability == .ready && status?.coverage?.classifiedCount == 1
        }
        XCTAssertEqual(slowRetry.pendingCount, 0)
        XCTAssertTrue(fixture.builtSourceTexts.values.contains("struct A { let id: Int }\n"))
    }

    func testStoppedSetupRetriesOnTheSlowScheduleAndSurvivesAFileRequest() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let rootURL = try repository.makeRepository(
            named: "root", files: ["A.swift": "struct A { let id: Int }\n"]
        )
        // Git cannot run, so registration keeps failing after eligibility passed.
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let slowRetry = ManualSlowRetry()
        let store = fixture.makeStore(buildRetryPolicy: .init(
            maximumRetryCount: 1,
            initialBackoffNanoseconds: 0,
            maximumBackoffNanoseconds: 0,
            nowNanoseconds: { 1 },
            sleep: { _ in },
            slowRetry: slowRetry.schedule
        ))
        let loaded = try await store.loadRoot(path: rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            repository.cleanup()
        }
        try await slowRetry.waitForPending(1)
        XCTAssertEqual(slowRetry.requestedMinutes, [1])

        // Reading a file retires the failed session. The root must keep its way back.
        let files = await store.files(inRoot: loaded.id)
        _ = try await store.requestCodemapArtifact(forFileID: XCTUnwrap(files.first).id)
        try await slowRetry.waitForPending(1)
        let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(status?.unavailableReason, .retryExhausted)
        XCTAssertNotNil(status?.graphIndexNextRetryUptimeNanoseconds)

        // One attempt per interval, then the next interval.
        slowRetry.fire()
        try await slowRetry.waitForRequested(minutes: 2)
        try await slowRetry.waitForPending(1)

        await store.unloadRoot(id: loaded.id)
        try await slowRetry.waitForPending(0)
    }

    /// A replaced root directory whose scan keeps failing heals itself once the scan can succeed.
    func testStoppedCatalogRecoveryRetriesOnTheSlowSchedule() async throws {
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct Before { let id: Int }\n", to: "A.swift")
        let harness = try StallHarness(
            name: #function,
            test: self,
            workspace: workspace,
            makeStore: { fixture, slowRetry in
                fixture.makeProductionStore(buildRetryPolicy: .init(
                    maximumRetryCount: 1,
                    initialBackoffNanoseconds: 0,
                    maximumBackoffNanoseconds: 0,
                    nowNanoseconds: { 1 },
                    sleep: { _ in },
                    slowRetry: slowRetry.schedule
                ))
            }
        )
        let store = harness.store
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        try await harness.waitForDefinition("Before", rootID: loaded.id)
        let committed = try await harness.structure(rootID: loaded.id)

        let maybeService = await store.fileSystemServiceForTesting(rootID: loaded.id)
        let service = try XCTUnwrap(maybeService)
        await service.setFolderScanFailureCountForTesting(1000, folder: "")
        try workspace.replaceRoot(with: "struct After { let id: Int }\n", at: "B.swift")
        // Revalidating against the replaced directory is what reports the lost authority.
        _ = await store.revalidateCodemapStructureGraphs(committed)

        try await harness.slowRetry.waitForPending(1)
        let stopped = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(stopped?.unavailableReason, .retryExhausted)
        XCTAssertEqual(stopped?.graphIndexFailure?.cause, .catalogReconciliationFailed)
        XCTAssertEqual(stopped?.graphIndexNextRetryUptimeNanoseconds, 60_000_000_001)

        await service.setFolderScanFailureCountForTesting(0, folder: "")
        harness.slowRetry.fire()
        try await harness.waitForDefinition("After", rootID: loaded.id)
        try await harness.waitForStatus(rootID: loaded.id) { $0.unavailableReason == nil }
        XCTAssertEqual(harness.slowRetry.pendingCount, 0)
    }

    /// A root that is read more often than its retry interval must still get its retry.
    func testRepeatedFileRequestsDoNotPostponeAStoppedSetupsRetry() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let rootURL = try repository.makeRepository(
            named: "root", files: ["A.swift": "struct A { let id: Int }\n"]
        )
        let fixture = try CodemapStoreFixture(name: #function, forbidCodeMapGitProcesses: true)
        let slowRetry = ManualSlowRetry()
        let elapsedSeconds = CodemapLockedValues<Bool>()
        let store = fixture.makeStore(buildRetryPolicy: .init(
            maximumRetryCount: 0,
            initialBackoffNanoseconds: 0,
            maximumBackoffNanoseconds: 0,
            nowNanoseconds: { UInt64(elapsedSeconds.values.count) * 1_000_000_000 },
            sleep: { _ in },
            slowRetry: slowRetry.schedule
        ))
        let loaded = try await store.loadRoot(path: rootURL.path)
        addTeardownBlock {
            await store.unloadRoot(id: loaded.id)
            await fixture.shutdown()
            repository.cleanup()
        }
        try await slowRetry.waitForPending(1)
        let deadline = await store.codemapRootStatusSnapshot(rootID: loaded.id)?.graphIndexNextRetryUptimeNanoseconds
        XCTAssertEqual(deadline, 60_000_000_000)
        let files = await store.files(inRoot: loaded.id)
        let fileID = try XCTUnwrap(files.first).id

        // Requests alternate between setting up afresh and retiring the failure, so keep asking,
        // one second apart, until the timer has been carried over twice.
        try await AsyncTestWait.waitUntil("timer carried over twice", timeout: 30) {
            guard slowRetry.requestedSeconds.count < 3 else { return true }
            elapsedSeconds.append(true)
            _ = await store.requestCodemapArtifact(forFileID: fileID)
            await store.awaitCodemapCleanupFlights(rootIDs: [loaded.id])
            return false
        }
        let carriedOver = slowRetry.requestedSeconds
        XCTAssertLessThan(carriedOver[1], 60)
        XCTAssertLessThan(carriedOver[2], carriedOver[1])
        let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
        XCTAssertEqual(status?.graphIndexNextRetryUptimeNanoseconds, deadline)
    }

    // MARK: - Agent retry

    func testAgentRetryActsOnlyOnStoppedRootsAndAtMostOnceAMinute() async throws {
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct A { let id: Int }\n", to: "A.swift")
        let recovered = CodemapLockedValues<Bool>()
        let now = CodemapLockedValues<UInt64>()
        now.append(1)
        let harness = try StallHarness(
            name: #function,
            test: self,
            workspace: workspace,
            failsPages: { recovered.values.isEmpty },
            makeStore: { fixture, _ in
                fixture.makeProductionStore(buildRetryPolicy: .init(
                    maximumRetryCount: 1,
                    initialBackoffNanoseconds: 0,
                    maximumBackoffNanoseconds: 0,
                    nowNanoseconds: { now.values.last ?? 0 },
                    sleep: { _ in }
                ))
            }
        )
        let store = harness.store
        let loaded = try await store.loadRoot(path: workspace.rootURL.path)
        try await harness.waitForStatus(rootID: loaded.id) { $0.unavailableReason == .retryExhausted }
        let reads = harness.pageReadCount

        let withoutParameter = try await harness.indexRetries(rootID: loaded.id, asking: false)
        XCTAssertNil(withoutParameter)
        XCTAssertEqual(harness.pageReadCount, reads, "Reading a stopped root must not restart it")

        let first = try await harness.indexRetries(rootID: loaded.id)
        XCTAssertEqual(first, [.started])
        try await AsyncTestWait.waitUntil("the retry reads pages and stops again", timeout: 30) {
            let status = await store.codemapRootStatusSnapshot(rootID: loaded.id)
            return harness.pageReadCount > reads && status?.unavailableReason == .retryExhausted
        }

        now.append(20_000_000_001)
        let tooSoon = try await harness.indexRetries(rootID: loaded.id)
        XCTAssertEqual(tooSoon, [.rateLimited(retryAfterMilliseconds: 40000)])

        let suspended = await store.setCodemapGenerationSuspended(rootID: loaded.id, suspended: true)
        XCTAssertEqual(suspended, .changed)
        let paused = try await harness.indexRetries(rootID: loaded.id)
        XCTAssertEqual(paused, [.paused])
        let stillPaused = await store.codemapRootStatusSnapshot(rootID: loaded.id)?.isGenerationSuspended
        XCTAssertEqual(stillPaused, true)
        _ = await store.setCodemapGenerationSuspended(rootID: loaded.id, suspended: false)
        try await harness.waitForStatus(rootID: loaded.id) { $0.unavailableReason == .retryExhausted }

        recovered.append(true)
        now.append(60_000_000_001)
        let second = try await harness.indexRetries(rootID: loaded.id)
        XCTAssertEqual(second, [.started])
        try await harness.waitForStatus(rootID: loaded.id) { $0.availability == .ready }
        now.append(180_000_000_001)
        let healthy = try await harness.indexRetries(rootID: loaded.id)
        XCTAssertEqual(healthy, [.notStopped])
    }

    func testAgentRetryRechecksACompleteRootThatLeftFilesOut() async throws {
        try XCTSkipIf(getuid() == 0, "Permission denial cannot be observed while running as root")
        let workspace = try StallWorkspace(name: #function)
        try workspace.write("struct Locked { let id: Int }\n", to: "Locked.swift")
        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0), 0)
        let harness = try StallHarness(name: #function, test: self, workspace: workspace)
        let loaded = try await harness.store.loadRoot(path: workspace.rootURL.path)
        try await harness.waitForStatus(rootID: loaded.id) {
            $0.availability == .ready && !$0.graphIndexExclusions.isEmpty
        }

        XCTAssertEqual(chmod(workspace.url("Locked.swift").path, 0o644), 0)
        let retried = try await harness.indexRetries(rootID: loaded.id)
        XCTAssertEqual(retried, [.started])
        try await harness.waitForStatus(rootID: loaded.id) { $0.graphIndexExclusions.isEmpty }
        try await harness.waitForDefinition("Locked", rootID: loaded.id)
    }
}

/// A slow-retry schedule whose timers fire only when the test says so.
final class ManualSlowRetry: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var cancelledEarly: Set<UUID> = []
    private var requested: [UInt64] = []

    var schedule: WorkspaceCodemapSlowRetrySchedule {
        let production = WorkspaceCodemapSlowRetrySchedule.production
        return WorkspaceCodemapSlowRetrySchedule(
            delaysNanoseconds: production.delaysNanoseconds,
            jitter: { 0 },
            sleep: { [self] in try await sleep($0) }
        )
    }

    var pendingCount: Int {
        lock.withLock { pending.count }
    }

    var requestedMinutes: [UInt64] {
        lock.withLock { requested.map { $0 / 60_000_000_000 } }
    }

    var requestedSeconds: [UInt64] {
        lock.withLock { requested.map { $0 / 1_000_000_000 } }
    }

    func fire() {
        let continuations = lock.withLock {
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        for continuation in continuations {
            continuation.resume()
        }
    }

    func waitForPending(_ count: Int) async throws {
        try await AsyncTestWait.waitUntil("\(count) pending slow retries", timeout: 30) { [self] in
            pendingCount == count
        }
    }

    func waitForRequested(minutes: UInt64) async throws {
        try await AsyncTestWait.waitUntil("a \(minutes) minute slow retry", timeout: 30) { [self] in
            requestedMinutes.contains(minutes)
        }
    }

    private func sleep(_ nanoseconds: UInt64) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = lock.withLock {
                    requested.append(nanoseconds)
                    if cancelledEarly.remove(id) != nil { return true }
                    pending[id] = continuation
                    return false
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let continuation = lock.withLock {
                let continuation = pending.removeValue(forKey: id)
                if continuation == nil { cancelledEarly.insert(id) }
                return continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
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

    /// Puts a different physical directory at the loaded path, which is a real binding change.
    func replaceRoot(with contents: String, at relativePath: String) throws {
        let replacement = sandbox.appendingPathComponent("replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
        try contents.write(
            to: replacement.appendingPathComponent(relativePath), atomically: true, encoding: .utf8
        )
        try FileManager.default.moveItem(at: rootURL, to: sandbox.appendingPathComponent("retired"))
        try FileManager.default.moveItem(at: replacement, to: rootURL)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: sandbox)
    }
}

/// Real store and engine over real files, with retry delays short enough to exhaust immediately.
final class StallHarness: Sendable {
    let fixture: CodemapStoreFixture
    let store: WorkspaceFileContextStore
    let slowRetry = ManualSlowRetry()
    private let events: CodemapLockedValues<WorkspaceCodemapBindingEngineHookEvent>
    private let pageReads: CodemapLockedValues<Bool>

    var pageReadCount: Int {
        pageReads.values.count
    }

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
        failsPages: @escaping @Sendable () -> Bool = { false },
        afterSourceFingerprint: @escaping @Sendable () async -> Void = {},
        maximumChangeBytes: UInt64 = WorkspaceCodemapBindingEnginePolicy.default.maximumGraphIndexChangeByteCount,
        makeStore: (CodemapStoreFixture, ManualSlowRetry) -> WorkspaceFileContextStore = { fixture, _ in
            fixture.makeProductionStore()
        }
    ) throws {
        let events = CodemapLockedValues<WorkspaceCodemapBindingEngineHookEvent>()
        self.events = events
        let pageReads = CodemapLockedValues<Bool>()
        self.pageReads = pageReads
        let fixture = try CodemapStoreFixture(
            name: name,
            capabilityHooks: .init(afterSourcePathFingerprintCapture: afterSourceFingerprint),
            enginePolicy: .init(
                maximumGraphIndexChangeByteCount: maximumChangeBytes,
                graphIndexRetryInitialMilliseconds: 1,
                graphIndexRetryMaximumMilliseconds: 1,
                graphIndexRetryJitterPercent: 0
            ),
            engineHooks: .init(event: { events.append($0) }),
            catalogTransform: { client in
                WorkspaceCodemapBindingCatalogClient(
                    client.resolveManifestBinding,
                    readGraphIndexCatalogPage: { request in
                        pageReads.append(true)
                        if failsPages() { return .unavailable(.catalogUnavailable) }
                        let page = await client.readGraphIndexCatalogPage(request)
                        beforePageRead()
                        return page
                    },
                    revalidateGraphIndexCatalogToken: client.revalidateGraphIndexCatalogToken,
                    publishMarkerReadiness: client.publishMarkerReadiness,
                    reportRootAuthorityInvalidated: client.reportRootAuthorityInvalidated
                )
            },
            slowRetrySchedule: slowRetry.schedule,
            forbidCodeMapGitProcesses: true
        )
        self.fixture = fixture
        let store = makeStore(fixture, slowRetry)
        self.store = store
        test.addTeardownBlock {
            for root in await store.codemapRootEpochs().keys {
                await store.unloadRoot(id: root)
            }
            await fixture.shutdown()
            workspace.cleanup()
        }
    }

    func waitForStatus(
        rootID: UUID,
        _ matches: @escaping @Sendable (WorkspaceCodemapRootStatusSnapshot) -> Bool
    ) async throws {
        try await AsyncTestWait.waitUntil("root status matches", timeout: 30) { [store] in
            await store.codemapRootStatusSnapshot(rootID: rootID).map(matches) ?? false
        }
    }

    func waitForDefinition(_ name: String, rootID: UUID) async throws {
        let engine = try fixture.runtime().bindingEngine()
        let epochs = await store.codemapRootEpochs()
        let rootEpoch = try XCTUnwrap(epochs[rootID])
        try await AsyncTestWait.waitUntil("graph defines \(name)", timeout: 30) {
            guard let graph = await engine.selectionGraph(rootEpoch: rootEpoch),
                  case let .ready(snapshot) = await graph.latestSnapshot()
            else { return false }
            return snapshot.snapshot.definitionPostings[name]?.isEmpty == false
        }
    }

    /// Runs the reply path `get_code_structure` uses and returns what it says about retries.
    func indexRetries(rootID: UUID, asking: Bool = true) async throws -> [WorkspaceCodemapIndexRetryOutcome]? {
        let result = try await WorkspaceCodemapStructureQueryExecutor(store: store).execute(
            files: store.files(inRoot: rootID),
            request: WorkspaceCodemapStructureRequest(
                direction: nil,
                maximumDepth: 0,
                includesSignatures: false,
                size: .small,
                budget: Self.budget,
                retriesIndexing: asking
            ),
            includePathNotFoundIssue: true,
            rootScope: .allLoaded,
            boundLogicalNames: [:],
            presentationWillStart: {},
            phaseDidChange: { _ in }
        )
        guard case let .completed(_, _, _, indexRetries) = result else {
            XCTFail("Expected a completed structure reply")
            return nil
        }
        return indexRetries?.map(\.outcome)
    }

    private static let budget = WorkspaceCodemapGraphQueryBudget(
        maximumTokenCount: 100_000,
        maximumNodeCount: 64,
        maximumEdgeCount: 256,
        maximumGraphByteCount: 1 << 20,
        graphEvidenceTokenCount: 0,
        renderTokenCount: 0
    )

    func structure(rootID: UUID) async throws -> WorkspaceCodemapStructureAggregateResult {
        try await store.queryCodemapStructureGraphs(
            seedFileIDs: store.files(inRoot: rootID).map(\.id),
            direction: nil,
            maximumDepth: 1,
            budget: Self.budget,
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
