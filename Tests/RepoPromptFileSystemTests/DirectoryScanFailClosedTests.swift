import Combine
import CoreServices
import Darwin
import Foundation
import os
@testable import RepoPromptFileSystem
import XCTest

/// Incremental scans and authoritative full-tree recovery may remove tracked paths only on
/// definitive evidence. Ambiguous `readdir` and `stat` failures must fail closed without leaking
/// partial inventory/cache mutations or overwriting concurrent service mutations.
final class DirectoryScanFailClosedTests: XCTestCase {
    private var root: URL!
    private var lockedPaths: [String] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("DirectoryScanFailClosed-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for path in lockedPaths {
            _ = chmod(path, 0o755)
        }
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - readdir

    func testMidScanReaddirFailureThrowsInsteadOfReturningPartialListing() throws {
        let folder = root.appendingPathComponent("target")
        try writeFiles(["target/a.txt", "target/b.txt", "target/c.txt", "target/d.txt"])

        // Calls 0-2 succeed (including "." / ".."), so the failure lands mid-listing.
        XCTAssertThrowsError(try FileSystemService.$readdirFaultForTesting.withValue({ _, callIndex in
            callIndex == 3 ? EIO : nil
        }) {
            try FileSystemService.listDirectoryWithIgnoreDetection(folder.path)
        }) { error in
            XCTAssertEqual(error as? DirectoryListingError, .readFailed(folder.path, posixCode: EIO))
        }

        let complete = try FileSystemService.listDirectoryWithIgnoreDetection(folder.path)
        XCTAssertEqual(Set(complete.entries.map(\.name)), ["a.txt", "b.txt", "c.txt", "d.txt"])
    }

    func testMidScanReaddirFailureLeavesInventoryAndPathCacheIntact() async throws {
        try writeFiles([
            "target/a.txt", "target/b.txt", "target/c.txt", "target/d.txt",
            "other1/e.txt", "other2/f.txt"
        ])
        let service = try await makeLoadedService()
        try writeFiles(["other1/serial-new.txt"])
        let baseline = await captureState(service)
        XCTAssertTrue(baseline.visitedPaths.contains("target/d.txt"))
        XCTAssertFalse(baseline.cachedPathKeys.isEmpty)

        let fault: @Sendable (String, Int) -> Int32? = { path, callIndex in
            path.hasSuffix("/target") && callIndex == 3 ? EIO : nil
        }

        do {
            _ = try await FileSystemService.$readdirFaultForTesting.withValue(fault) {
                try await service.scanOneLevelAndDiff("target")
            }
            XCTFail("A mid-scan readdir failure must not return a partial diff")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .readFailed(absolutePath("target"), posixCode: EIO))
        }
        await assertStateUnchanged(service, baseline)

        // Three existing folders plus a missing folder take the bounded parallel enumeration path.
        // Write `other1/parallel-new.txt` AFTER loading `parallelService`, and coordinate ordering
        // so `other1` finishes enumerating before `target` runs and fails mid-scan.
        try writeFiles(["gone/g.txt"])
        let parallelService = try await makeLoadedService()
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone"))
        try writeFiles(["other1/parallel-new.txt"])
        let parallelBaseline = await captureState(parallelService)
        XCTAssertTrue(parallelBaseline.visitedPaths.contains("gone/g.txt"))
        XCTAssertFalse(parallelBaseline.visitedPaths.contains("other1/parallel-new.txt"))

        let siblingGate = AsyncSignalGate()
        await parallelService.setParallelFolderEnumerationHookForTesting { folder in
            if folder == "other1" {
                await siblingGate.signal()
            } else if folder == "target" {
                await siblingGate.wait()
            }
        }

        do {
            _ = try await FileSystemService.$readdirFaultForTesting.withValue(fault) {
                try await parallelService.scanFoldersInParallel(["gone", "other1", "other2", "target"])
            }
            XCTFail("A mid-scan readdir failure must fail the whole batch")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .readFailed(absolutePath("target"), posixCode: EIO))
        }
        await assertStateUnchanged(parallelService, parallelBaseline)
    }

    func testRecursiveNewFolderReaddirFailurePreservesRecoveryUntilFaultClears() async throws {
        try writeFiles(["parent/existing.txt"])
        let retryGate = AsyncStepGate()
        let service = try await makeLoadedService(recoveryScanSleep: { _ in
            await retryGate.pause()
        })

        let publishedPublications = OSAllocatedUnfairLock(initialState: [FileSystemDeltaPublication]())
        let cancellable = await service.changePublisher.sink { publication in
            publishedPublications.withLock { $0.append(publication) }
        }
        defer { cancellable.cancel() }

        // Add a brand-new directory with descendants; only the parent receives a watcher event.
        try writeFiles([
            "parent/new-sub/a.txt",
            "parent/new-sub/b.txt",
            "parent/new-sub/c.txt",
            "parent/new-sub/d.txt"
        ])
        let baseline = await captureState(service)
        XCTAssertFalse(baseline.visitedPaths.contains("parent/new-sub"))

        let faultEnabled = OSAllocatedUnfairLock(initialState: true)
        let fault: @Sendable (String, Int) -> Int32? = { path, callIndex in
            guard faultEnabled.withLock({ $0 }) else { return nil }
            return path.hasSuffix("/parent/new-sub") && callIndex == 3 ? EIO : nil
        }

        try await FileSystemService.$readdirFaultForTesting.withValue(fault) {
            // Standalone `scanOneLevelAndDiff` failing mid-discovery must leave inventory and path cache intact.
            do {
                _ = try await service.scanOneLevelAndDiff("parent")
                XCTFail("Recursive readdir failure during scanOneLevelAndDiff must throw")
            } catch {
                XCTAssertEqual(error as? DirectoryListingError, .readFailed(absolutePath("parent/new-sub"), posixCode: EIO))
            }
            await assertStateUnchanged(service, baseline)

            let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated)
            let acceptedWatermark = await service.acceptWatcherPayloadForTesting(
                [(absolutePath: absolutePath("parent/new-sub"), flags: flags, eventId: 10)],
                scheduleDrain: false
            )
            let watermark = try XCTUnwrap(acceptedWatermark)
            await service.drainAcceptedWatcherIngressMailbox()
            await service.scheduledCoalescingDelayDidFinish()

            // Attempt 1 (initial batch + immediate serial fallback) fails on `parent/new-sub`.
            await retryGate.waitUntilPaused(count: 1)

            await assertInventoryUnchanged(service, baseline)
            let pathKeysAfterFirst = await service.cachedPathComponentsKeysForTesting()
            XCTAssertFalse(pathKeysAfterFirst.contains("parent/new-sub"))
            let watcherAfterFirst = await service.watcherStateForTesting()
            XCTAssertTrue(watcherAfterFirst.dirtyRecoveryScanTargets.contains("parent"))
            XCTAssertNotNil(watcherAfterFirst.pendingScanTargets["parent"])
            XCTAssertNil(watcherAfterFirst.lastScannedEventIdByFolder["parent"])
            XCTAssertEqual(watcherAfterFirst.recoveryScanFailureCountByFolder["parent"], 1)
            let pubAfterFirst = await service.publicationStateForTesting()
            XCTAssertLessThan(pubAfterFirst.lastPublishedWatcherAcceptedWatermark, watermark)
            XCTAssertTrue(publishedPublications.withLock(\.isEmpty))

            // Attempt 2 while fault persists: `parent/new-sub` must NOT have leaked into `oldSet`,
            // so the retry fails again instead of falsely clearing recovery.
            await retryGate.releaseNext()
            await retryGate.waitUntilPaused(count: 2)

            await assertInventoryUnchanged(service, baseline)
            let pathKeysAfterSecond = await service.cachedPathComponentsKeysForTesting()
            XCTAssertFalse(pathKeysAfterSecond.contains("parent/new-sub"))
            let watcherAfterSecond = await service.watcherStateForTesting()
            XCTAssertTrue(watcherAfterSecond.dirtyRecoveryScanTargets.contains("parent"))
            XCTAssertNotNil(watcherAfterSecond.pendingScanTargets["parent"])
            XCTAssertNil(watcherAfterSecond.lastScannedEventIdByFolder["parent"])
            XCTAssertEqual(watcherAfterSecond.recoveryScanFailureCountByFolder["parent"], 2)
            let pubAfterSecond = await service.publicationStateForTesting()
            XCTAssertLessThan(pubAfterSecond.lastPublishedWatcherAcceptedWatermark, watermark)
            XCTAssertTrue(publishedPublications.withLock(\.isEmpty))

            // Attempt 3 after clearing the fault: retry discovers the subtree, publishes deltas,
            // clears recovery state, and advances the accepted watermark.
            faultEnabled.withLock { $0 = false }
            await retryGate.releaseNext()
            try await waitUntil("watcher recovery completes and publishes accepted watermark") {
                let pub = await service.publicationStateForTesting()
                let watcher = await service.watcherStateForTesting()
                return pub.lastPublishedWatcherAcceptedWatermark >= watermark
                    && watcher.dirtyRecoveryScanTargets.isEmpty
            }

            let recoveredState = await service.getTestState()
            XCTAssertTrue(recoveredState.visitedPaths.contains("parent/new-sub"))
            XCTAssertTrue(recoveredState.visitedPaths.contains("parent/new-sub/a.txt"))
            XCTAssertTrue(recoveredState.visitedPaths.contains("parent/new-sub/d.txt"))
            let watcherAfterRecovery = await service.watcherStateForTesting()
            XCTAssertNil(watcherAfterRecovery.pendingScanTargets["parent"])
            XCTAssertEqual(watcherAfterRecovery.lastScannedEventIdByFolder["parent"], 10)
            let allPublishedDeltas = publishedPublications.withLock { $0.flatMap(\.deltas) }
            let addedPaths = Set(allPublishedDeltas.compactMap { delta -> String? in
                switch delta {
                case let .folderAdded(path), let .fileAdded(path): path
                default: nil
                }
            })
            XCTAssertTrue(addedPaths.contains("parent/new-sub"))
            XCTAssertTrue(addedPaths.contains("parent/new-sub/a.txt"))
            XCTAssertTrue(addedPaths.contains("parent/new-sub/d.txt"))
        }
    }

    func testFailedParallelBatchPreservesConcurrentUnrelatedFileDeletion() async throws {
        try writeFiles([
            "gone/g.txt",
            "other1/e.txt",
            "other2/f.txt",
            "target/a.txt", "target/b.txt", "target/c.txt", "target/d.txt",
            "unrelated/keep.txt"
        ])
        let service = try await makeLoadedService()
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone"))
        try writeFiles(["other1/new-from-scan.txt"])

        let initialPathKeys = await service.cachedPathComponentsKeysForTesting()
        let deletionDone = AsyncSignalGate()
        await service.setParallelFolderEnumerationHookForTesting { folder in
            if folder == "other1" {
                try await service.deleteFile(atRelativePath: "unrelated/keep.txt")
                await deletionDone.signal()
            } else if folder == "target" {
                await deletionDone.wait()
            }
        }

        let fault: @Sendable (String, Int) -> Int32? = { path, callIndex in
            path.hasSuffix("/target") && callIndex == 3 ? EIO : nil
        }

        do {
            _ = try await FileSystemService.$readdirFaultForTesting.withValue(fault) {
                try await service.scanFoldersInParallel(["gone", "other1", "other2", "target"])
            }
            XCTFail("Mid-scan readdir failure must abort the batch")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .readFailed(absolutePath("target"), posixCode: EIO))
        }

        let state = await service.getTestState()
        // Scan-owned changes did not commit:
        XCTAssertTrue(state.visitedPaths.contains("gone/g.txt"))
        XCTAssertFalse(state.visitedPaths.contains("other1/new-from-scan.txt"))
        let currentPathKeys = await service.cachedPathComponentsKeysForTesting()
        XCTAssertTrue(currentPathKeys.isSuperset(of: initialPathKeys))
        XCTAssertFalse(currentPathKeys.contains("other1/new-from-scan.txt"))
        XCTAssertFalse(currentPathKeys.contains("target/a.txt"))
        // Concurrent unrelated deletion MUST NOT be resurrected:
        XCTAssertFalse(state.visitedPaths.contains("unrelated/keep.txt"))
        XCTAssertNil(state.visitedItems["unrelated/keep.txt"])
    }

    // MARK: - stat precheck & identity probe

    func testDirectoryPresenceAndIdentityProbeClassifySymlinksAndPosixErrors() throws {
        try writeFiles(["real-dir/a.txt", "real-file.txt"])

        let dirLink = root.appendingPathComponent("link-to-dir")
        let fileLink = root.appendingPathComponent("link-to-file")
        let danglingLink = root.appendingPathComponent("dangling-link")
        let loopA = root.appendingPathComponent("loop-a")
        let loopB = root.appendingPathComponent("loop-b")
        try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: root.appendingPathComponent("real-dir"))
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: root.appendingPathComponent("real-file.txt"))
        try FileManager.default.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: "does-not-exist")
        try FileManager.default.createSymbolicLink(atPath: loopA.path, withDestinationPath: "loop-b")
        try FileManager.default.createSymbolicLink(atPath: loopB.path, withDestinationPath: "loop-a")

        XCTAssertEqual(try FileSystemService.directoryPresence(atPath: dirLink.path), .directory)
        XCTAssertEqual(try FileSystemService.directoryPresence(atPath: fileLink.path), .absent)
        XCTAssertEqual(try FileSystemService.directoryPresence(atPath: danglingLink.path), .absent)
        // ENOTDIR: ancestor component is a regular file
        XCTAssertEqual(
            try FileSystemService.directoryPresence(atPath: absolutePath("real-file.txt/child")),
            .absent
        )
        // ELOOP: non-ENOENT/ENOTDIR stat error must fail closed even when process bypasses DAC permissions
        XCTAssertThrowsError(try FileSystemService.directoryPresence(atPath: loopA.path)) { error in
            XCTAssertEqual(error as? DirectoryListingError, .statFailed(loopA.path, posixCode: ELOOP))
        }

        // Authoritative directory identity probe:
        XCTAssertNotNil(try FileSystemService.directoryIDIfPresent(followingSymlinksAtPath: dirLink.path, isSymbolicLink: true))
        XCTAssertNil(try FileSystemService.directoryIDIfPresent(followingSymlinksAtPath: danglingLink.path, isSymbolicLink: true))
        XCTAssertNil(try FileSystemService.directoryIDIfPresent(followingSymlinksAtPath: absolutePath("real-file.txt/child")))
        // Symlink loop on a symlink entry is treated as a cycle skip; on a non-symlink it fails closed.
        XCTAssertNil(try FileSystemService.directoryIDIfPresent(followingSymlinksAtPath: loopA.path, isSymbolicLink: true))
        XCTAssertThrowsError(try FileSystemService.directoryIDIfPresent(followingSymlinksAtPath: loopA.path, isSymbolicLink: false)) { error in
            XCTAssertEqual(error as? DirectoryListingError, .statFailed(loopA.path, posixCode: ELOOP))
        }
    }

    func testUnreadableAncestorThrowsInsteadOfRemovingSubtree() async throws {
        try writeFiles(["locked/sub/f.txt", "keep.txt"])
        let service = try await makeLoadedService()
        let baseline = await captureState(service)
        XCTAssertTrue(baseline.visitedPaths.contains("locked/sub/f.txt"))
        try lockPermissions("locked", mode: 0, probing: "locked/sub")

        do {
            _ = try await service.scanOneLevelAndDiff("locked/sub")
            XCTFail("An EACCES precheck must not be treated as a deleted folder")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .statFailed(absolutePath("locked/sub"), posixCode: EACCES))
        }
        await assertStateUnchanged(service, baseline)
    }

    func testWatcherBatchRetainsDirtyRecoveryAndRecoversForUnreadableAncestor() async throws {
        try writeFiles(["locked/sub/f.txt", "keep.txt"])
        let retryGate = AsyncStepGate()
        let service = try await makeLoadedService(recoveryScanSleep: { _ in
            await retryGate.pause()
        })

        let publishedPublications = OSAllocatedUnfairLock(initialState: [FileSystemDeltaPublication]())
        let cancellable = await service.changePublisher.sink { publication in
            publishedPublications.withLock { $0.append(publication) }
        }
        defer { cancellable.cancel() }

        try lockPermissions("locked", mode: 0, probing: "locked/sub")

        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified)
        let acceptedWatermark = await service.acceptWatcherPayloadForTesting(
            [(absolutePath: absolutePath("locked/sub"), flags: flags, eventId: 10)],
            scheduleDrain: false
        )
        let watermark = try XCTUnwrap(acceptedWatermark)
        await service.drainAcceptedWatcherIngressMailbox()
        await service.scheduledCoalescingDelayDidFinish()

        await retryGate.waitUntilPaused(count: 1)

        XCTAssertEqual(Self.removedPaths(publishedPublications.withLock { $0.flatMap(\.deltas) }), [])
        let stateDuringLock = await service.getTestState()
        XCTAssertTrue(stateDuringLock.visitedPaths.contains("locked/sub/f.txt"))
        let watcherDuringLock = await service.watcherStateForTesting()
        XCTAssertTrue(watcherDuringLock.dirtyRecoveryScanTargets.contains("locked/sub"))
        XCTAssertGreaterThanOrEqual(watcherDuringLock.recoveryScanFailureCountByFolder["locked/sub"] ?? 0, 1)
        XCTAssertNotNil(watcherDuringLock.pendingScanTargets["locked/sub"])
        XCTAssertNil(watcherDuringLock.lastScannedEventIdByFolder["locked/sub"])
        let pubDuringLock = await service.publicationStateForTesting()
        XCTAssertLessThan(pubDuringLock.lastPublishedWatcherAcceptedWatermark, watermark)

        // Restore permissions, write a new child file, and release the retry gate.
        XCTAssertEqual(chmod(absolutePath("locked"), 0o755), 0)
        try writeFiles(["locked/sub/restored.txt"])
        await retryGate.releaseNext()

        try await waitUntil("watcher recovers unreadable ancestor after permissions restore") {
            let pub = await service.publicationStateForTesting()
            let watcher = await service.watcherStateForTesting()
            return pub.lastPublishedWatcherAcceptedWatermark >= watermark
                && watcher.dirtyRecoveryScanTargets.isEmpty
        }

        let stateAfterRecovery = await service.getTestState()
        XCTAssertTrue(stateAfterRecovery.visitedPaths.contains("locked/sub/f.txt"))
        XCTAssertTrue(stateAfterRecovery.visitedPaths.contains("locked/sub/restored.txt"))
        let watcherAfterRecovery = await service.watcherStateForTesting()
        XCTAssertEqual(watcherAfterRecovery.lastScannedEventIdByFolder["locked/sub"], 10)
        XCTAssertEqual(Self.removedPaths(publishedPublications.withLock { $0.flatMap(\.deltas) }), [])
    }

    func testBatchWithMissingAndUnreadableFoldersLeavesInventoryIntact() async throws {
        try writeFiles(["gone/a.txt", "gone/nested/b.txt", "locked/sub/f.txt"])
        let service = try await makeLoadedService()
        let baseline = await captureState(service)
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone"))
        try lockPermissions("locked", mode: 0, probing: "locked/sub")

        // The missing folder is classified first; its removal must not leak when the next one throws.
        do {
            _ = try await service.scanFoldersInParallel(["gone", "locked/sub"])
            XCTFail("An ambiguous precheck must fail the whole batch")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .statFailed(absolutePath("locked/sub"), posixCode: EACCES))
        }
        await assertStateUnchanged(service, baseline)
    }

    func testBatchWithMissingAndSymlinkLoopFoldersLeavesInventoryIntact() async throws {
        // Unconditional non-permission stat failure test (never skips even under root).
        try writeFiles(["gone/a.txt", "loop-a/file.txt"])
        let service = try await makeLoadedService()
        let baseline = await captureState(service)

        try FileManager.default.removeItem(at: root.appendingPathComponent("gone"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("loop-a"))
        try FileManager.default.createSymbolicLink(atPath: absolutePath("loop-a"), withDestinationPath: "loop-b")
        try FileManager.default.createSymbolicLink(atPath: absolutePath("loop-b"), withDestinationPath: "loop-a")

        do {
            _ = try await service.scanFoldersInParallel(["gone", "loop-a"])
            XCTFail("ELOOP precheck must fail the whole batch without mutating earlier missing folders")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .statFailed(absolutePath("loop-a"), posixCode: ELOOP))
        }
        await assertStateUnchanged(service, baseline)
    }

    func testFullTreeRecoveryWithSymlinksEnabledFailsClosedOnIdentityStatError() async throws {
        try writeFiles(["parent/sub/file.txt", "keep.txt", "cycle-container/anchor.txt"])
        // Keep the ancestor cycle outside the locked directory so only `parent/sub` fails stat.
        try FileManager.default.createSymbolicLink(atPath: absolutePath("cycle-container/cycle"), withDestinationPath: "..")
        let service = try await makeLoadedService(skipSymlinks: false)
        let baseline = await captureState(service)
        XCTAssertTrue(baseline.visitedPaths.contains("parent/sub/file.txt"))

        // Mode 0444 allows opendir/readdir on `parent` (emitting DT_DIR for `sub`), while
        // stat("parent/sub") fails with EACCES because `parent` lacks execute (+x) permission.
        try lockPermissions("parent", mode: 0o444, probing: "parent/sub")

        do {
            _ = try await service.reconcileEntireTreeAfterRecoveryFailure()
            XCTFail("Full-tree recovery with skipSymlinks == false must fail closed on child identity stat EACCES")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, .statFailed(absolutePath("parent/sub"), posixCode: EACCES))
        }
        await assertStateUnchanged(service, baseline)

        // Restoring execute permission allows full-tree recovery to succeed and keep descendants.
        XCTAssertEqual(chmod(absolutePath("parent"), 0o755), 0)
        let deltas = try await service.reconcileEntireTreeAfterRecoveryFailure()
        XCTAssertEqual(Self.removedPaths(deltas), [])
        let recovered = await service.getTestState()
        XCTAssertTrue(recovered.visitedPaths.contains("parent/sub/file.txt"))
        XCTAssertTrue(recovered.visitedPaths.contains("cycle-container/cycle"))
        XCTAssertFalse(recovered.visitedPaths.contains("cycle-container/cycle/keep.txt"))
    }

    func testDirectorySymlinkTargetStatFailurePreservesTrackedSubtree() async throws {
        // Keep the target outside normal traversal so only the symlink exposes the stat failure.
        try writeFiles([".git/locked/target/file.txt", "keep.txt"])
        try FileManager.default.createSymbolicLink(
            atPath: absolutePath("linked"),
            withDestinationPath: ".git/locked/target"
        )
        let following = try await makeLoadedService(skipSymlinks: false)
        let baseline = await captureState(following)
        XCTAssertTrue(baseline.visitedPaths.contains("linked/file.txt"))
        try lockPermissions(".git/locked", mode: 0o000, probing: "linked")
        let expectedError = DirectoryListingError.statFailed(absolutePath("linked"), posixCode: EACCES)

        do {
            _ = try await following.scanOneLevelAndDiff("")
            XCTFail("The incremental scan accepted an unverified symlink type")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, expectedError)
        }
        await assertStateUnchanged(following, baseline)

        do {
            _ = try await following.reconcileEntireTreeAfterRecoveryFailure()
            XCTFail("Full-tree recovery accepted an unverified symlink type")
        } catch {
            XCTAssertEqual(error as? DirectoryListingError, expectedError)
        }
        await assertStateUnchanged(following, baseline)

        let skipping = try await makeLoadedService()
        let skippedDeltas = try await skipping.reconcileEntireTreeAfterRecoveryFailure()
        XCTAssertTrue(Self.removedPaths(skippedDeltas).isEmpty)
        let skipped = await skipping.getTestState()
        XCTAssertEqual(skipped.visitedPaths, ["keep.txt"])
    }

    func testParentAndDeletedChildInSameBatchEmitsNoDuplicateRemovals() async throws {
        for batchOrder in [["parent", "parent/child"], ["parent/child", "parent"]] {
            let subRoot = root.appendingPathComponent("order-\(UUID())")
            try FileManager.default.createDirectory(at: subRoot, withIntermediateDirectories: true)
            let parentURL = subRoot.appendingPathComponent("parent")
            let childURL = parentURL.appendingPathComponent("child")
            try FileManager.default.createDirectory(at: childURL, withIntermediateDirectories: true)
            try Data("stay\n".utf8).write(to: parentURL.appendingPathComponent("stay.txt"))
            try Data("nested\n".utf8).write(to: childURL.appendingPathComponent("nested.txt"))

            let manager = IgnoreRulesManager(
                globalIgnoreProvider: { "" },
                ignorePolicyResolver: { _ in .nonGitRoot },
                repositoryRootValidator: { _ in false }
            )
            let service = try await FileSystemService(path: subRoot.path, ignoreRulesManager: manager)
            _ = try await service.scanOneLevelAndDiff("")

            try FileManager.default.removeItem(at: childURL)

            let result = try await service.scanFoldersInParallel(batchOrder)
            let removedList = result.deltas.compactMap { delta -> String? in
                switch delta {
                case let .fileRemoved(path), let .folderRemoved(path): path
                default: nil
                }
            }
            XCTAssertEqual(removedList.count, Set(removedList).count, "Duplicate removals for order \(batchOrder): \(removedList)")
            XCTAssertEqual(Set(removedList), ["parent/child", "parent/child/nested.txt"])
            let state = await service.getTestState()
            XCTAssertEqual(state.visitedPaths, ["parent", "parent/stay.txt"])
        }
    }

    func testSerialBatchSkipsConfirmedAbsentStagedAdditionsOnMidBatchDeletion() async throws {
        // Case 1: untracked child "A/B" deleted after "A" is prepared and before "A/B"'s iteration.
        do {
            let subRoot = root.appendingPathComponent("case1-\(UUID())")
            try FileManager.default.createDirectory(at: subRoot.appendingPathComponent("A"), withIntermediateDirectories: true)
            try Data("keep\n".utf8).write(to: subRoot.appendingPathComponent("A/keep.txt"))

            let manager = IgnoreRulesManager(
                globalIgnoreProvider: { "" },
                ignorePolicyResolver: { _ in .nonGitRoot },
                repositoryRootValidator: { _ in false }
            )
            let service = try await FileSystemService(path: subRoot.path, ignoreRulesManager: manager)
            _ = try await service.scanOneLevelAndDiff("")

            // Create untracked "A/B" (also in the batch) and an untracked sibling "A/trigger"
            // containing "A/trigger/gone" (also in the batch — Wait: 3 folders would enter the
            // parallel path, so test direct child "A/B" in this 2-folder serial batch and nested
            // "A/sub/gone" in a separate 2-folder serial batch below).
            let bURL = subRoot.appendingPathComponent("A/B")
            let triggerURL = subRoot.appendingPathComponent("A/trigger")
            try FileManager.default.createDirectory(at: bURL, withIntermediateDirectories: true)
            try Data("ghost\n".utf8).write(to: bURL.appendingPathComponent("file.txt"))
            try FileManager.default.createDirectory(at: triggerURL, withIntermediateDirectories: true)
            try Data("t\n".utf8).write(to: triggerURL.appendingPathComponent("t.txt"))

            let deletedChild = OSAllocatedUnfairLock(initialState: false)
            let result = try await FileSystemService.$readdirFaultForTesting.withValue({ path, callIndex in
                if path.hasSuffix("/A/trigger"), callIndex == 3 {
                    let shouldDelete = deletedChild.withLock { alreadyDeleted -> Bool in
                        guard !alreadyDeleted else { return false }
                        alreadyDeleted = true
                        return true
                    }
                    if shouldDelete {
                        try? FileManager.default.removeItem(at: bURL)
                    }
                }
                return nil
            }) {
                try await service.scanFoldersInParallel(["A", "A/B"])
            }

            XCTAssertTrue(deletedChild.withLock { $0 })
            let state = await service.getTestState()
            XCTAssertFalse(state.visitedPaths.contains("A/B"))
            XCTAssertFalse(state.visitedPaths.contains { $0.hasPrefix("A/B/") })
            XCTAssertNil(state.visitedItems["A/B"])
            XCTAssertTrue(state.visitedPaths.contains("A/trigger"))
            XCTAssertTrue(state.visitedPaths.contains("A/trigger/t.txt"))
            let added = Self.addedPaths(result.deltas)
            XCTAssertFalse(added.contains("A/B"))
            XCTAssertFalse(added.contains { $0.hasPrefix("A/B/") })
        }

        // Case 1b: nested untracked "A/sub/gone" gathered under "A/sub", then deleted before "A/sub/gone"'s iteration.
        do {
            let subRoot = root.appendingPathComponent("case1b-\(UUID())")
            try FileManager.default.createDirectory(at: subRoot.appendingPathComponent("A"), withIntermediateDirectories: true)
            try Data("keep\n".utf8).write(to: subRoot.appendingPathComponent("A/keep.txt"))

            let manager = IgnoreRulesManager(
                globalIgnoreProvider: { "" },
                ignorePolicyResolver: { _ in .nonGitRoot },
                repositoryRootValidator: { _ in false }
            )
            let service = try await FileSystemService(path: subRoot.path, ignoreRulesManager: manager)
            _ = try await service.scanOneLevelAndDiff("")

            let subURL = subRoot.appendingPathComponent("A/sub")
            let goneURL = subURL.appendingPathComponent("gone")
            try FileManager.default.createDirectory(at: goneURL, withIntermediateDirectories: true)
            try Data("stay\n".utf8).write(to: subURL.appendingPathComponent("stay.txt"))
            try Data("ghost\n".utf8).write(to: goneURL.appendingPathComponent("ghost.txt"))

            let deletedNested = OSAllocatedUnfairLock(initialState: false)
            let result = try await FileSystemService.$readdirFaultForTesting.withValue({ path, callIndex in
                if path.hasSuffix("/A/sub/gone"), callIndex == 3 {
                    let shouldDelete = deletedNested.withLock { alreadyDeleted -> Bool in
                        guard !alreadyDeleted else { return false }
                        alreadyDeleted = true
                        return true
                    }
                    if shouldDelete {
                        try? FileManager.default.removeItem(at: goneURL)
                    }
                }
                return nil
            }) {
                try await service.scanFoldersInParallel(["A", "A/sub/gone"])
            }

            XCTAssertTrue(deletedNested.withLock { $0 })
            let state = await service.getTestState()
            XCTAssertTrue(state.visitedPaths.contains("A/sub"))
            XCTAssertTrue(state.visitedPaths.contains("A/sub/stay.txt"))
            XCTAssertFalse(state.visitedPaths.contains("A/sub/gone"))
            XCTAssertFalse(state.visitedPaths.contains { $0.hasPrefix("A/sub/gone/") })
            let added = Self.addedPaths(result.deltas)
            XCTAssertTrue(added.contains("A/sub"))
            XCTAssertTrue(added.contains("A/sub/stay.txt"))
            XCTAssertFalse(added.contains("A/sub/gone"))
            XCTAssertFalse(added.contains { $0.hasPrefix("A/sub/gone/") })
        }

        // Case 2: "A/B" prepared first with untracked additions, then ancestor "A" deleted before "A"'s iteration.
        do {
            let subRoot = root.appendingPathComponent("case2-\(UUID())")
            let aURL = subRoot.appendingPathComponent("A")
            let bURL = aURL.appendingPathComponent("B")
            try FileManager.default.createDirectory(at: bURL, withIntermediateDirectories: true)
            try Data("old\n".utf8).write(to: bURL.appendingPathComponent("old.txt"))

            let manager = IgnoreRulesManager(
                globalIgnoreProvider: { "" },
                ignorePolicyResolver: { _ in .nonGitRoot },
                repositoryRootValidator: { _ in false }
            )
            let service = try await FileSystemService(path: subRoot.path, ignoreRulesManager: manager)
            _ = try await service.scanOneLevelAndDiff("")

            // Add untracked file and untracked subdir inside "A/B"; delete "A" right after
            // "A/B/trigger" finishes reading its entries and before "A"'s serial iteration runs.
            try Data("ghost\n".utf8).write(to: bURL.appendingPathComponent("ghost.txt"))
            let triggerURL = bURL.appendingPathComponent("trigger")
            try FileManager.default.createDirectory(at: triggerURL, withIntermediateDirectories: true)
            try Data("t\n".utf8).write(to: triggerURL.appendingPathComponent("t.txt"))

            let deletedAncestor = OSAllocatedUnfairLock(initialState: false)
            let result = try await FileSystemService.$readdirFaultForTesting.withValue({ path, callIndex in
                if path.hasSuffix("/A/B/trigger"), callIndex == 3 {
                    let shouldDelete = deletedAncestor.withLock { alreadyDeleted -> Bool in
                        guard !alreadyDeleted else { return false }
                        alreadyDeleted = true
                        return true
                    }
                    if shouldDelete {
                        try? FileManager.default.removeItem(at: aURL)
                    }
                }
                return nil
            }) {
                try await service.scanFoldersInParallel(["A/B", "A"])
            }

            XCTAssertTrue(deletedAncestor.withLock { $0 })
            let state = await service.getTestState()
            XCTAssertFalse(state.visitedPaths.contains("A"))
            XCTAssertFalse(state.visitedPaths.contains { $0.hasPrefix("A/") })
            XCTAssertFalse(state.visitedItems.keys.contains { $0 == "A" || $0.hasPrefix("A/") })
            let added = Self.addedPaths(result.deltas)
            XCTAssertFalse(added.contains { $0 == "A" || $0.hasPrefix("A/") })
            XCTAssertEqual(Self.removedPaths(result.deltas), ["A", "A/B", "A/B/old.txt"])
        }
    }

    func testDeletedAndReplacedFoldersStillEmitRemovalDeltas() async throws {
        try writeFiles([
            "gone/a.txt", "gone/nested/b.txt", "replaced/c.txt", "stay/d.txt", "solo/e.txt"
        ])
        let service = try await makeLoadedService()
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("replaced"))
        try writeFiles(["replaced"])
        try FileManager.default.removeItem(at: root.appendingPathComponent("solo"))

        let batch = try await service.scanFoldersInParallel(["gone", "replaced", "stay"])
        XCTAssertEqual(
            Self.removedPaths(batch.deltas),
            ["gone", "gone/a.txt", "gone/nested", "gone/nested/b.txt", "replaced", "replaced/c.txt"]
        )
        XCTAssertEqual(batch.scannedFolders, ["gone", "replaced", "stay"])

        let solo = try await service.scanOneLevelAndDiff("solo")
        XCTAssertEqual(Self.removedPaths(solo), ["solo", "solo/e.txt"])

        let state = await service.getTestState()
        XCTAssertEqual(state.visitedPaths, ["stay", "stay/d.txt"])
    }

    func testVirtualFileSystemOverridePreservesExistenceAndBatchAtomicity() async throws {
        let virtualRoot = "/virtual-rpce-\(UUID().uuidString)"
        let stub = VirtualFileSystemStub(
            directories: [
                virtualRoot,
                "\(virtualRoot)/live",
                "\(virtualRoot)/failing"
            ],
            files: [
                "\(virtualRoot)/live/a.txt",
                "\(virtualRoot)/live/added.txt"
            ],
            failingDirectories: ["\(virtualRoot)/failing"]
        )
        let manager = IgnoreRulesManager(
            globalIgnoreProvider: { "" },
            ignorePolicyResolver: { _ in .nonGitRoot },
            repositoryRootValidator: { _ in false }
        )
        let initialItems: [String: Bool] = [
            "live": true,
            "live/a.txt": false,
            "gone": true,
            "gone/old.txt": false,
            "failing": true,
            "failing/kept.txt": false
        ]
        let service = try await FileSystemService(
            path: virtualRoot,
            enableHierarchicalIgnores: false,
            testVisitedPaths: Set(initialItems.keys),
            testVisitedItems: initialItems,
            testIgnoreRules: IgnoreRules(policy: .nonGitRoot),
            isTestMode: true,
            fileManagerOverride: stub,
            ignoreRulesManager: manager
        )
        let baseline = await captureState(service)

        // Virtual batch containing a missing folder + failing folder must leave inventory and cache intact.
        do {
            _ = try await service.scanFoldersInParallel(["gone", "live", "failing"])
            XCTFail("Injected virtual listing error must abort the batch")
        } catch {
            XCTAssertTrue(error is VirtualFileSystemStub.InjectedError)
        }
        await assertStateUnchanged(service, baseline)

        // Healthy virtual batch must use the injected provider rather than POSIX stat/opendir.
        let batch = try await service.scanFoldersInParallel(["gone", "live"])
        XCTAssertEqual(Self.removedPaths(batch.deltas), ["gone", "gone/old.txt"])
        XCTAssertTrue(batch.deltas.contains(.fileAdded("live/added.txt")))
        let updated = await service.getTestState()
        XCTAssertEqual(updated.visitedPaths, ["live", "live/a.txt", "live/added.txt", "failing", "failing/kept.txt"])
    }

    // MARK: - Helpers

    private struct CapturedServiceState {
        let visitedPaths: Set<String>
        let visitedItems: [String: Bool]
        let cachedPathKeys: Set<String>
    }

    private func makeLoadedService(
        skipSymlinks: Bool = true,
        recoveryScanSleep: (@Sendable (UInt64) async -> Void)? = nil
    ) async throws -> FileSystemService {
        let manager = IgnoreRulesManager(
            globalIgnoreProvider: { "" },
            ignorePolicyResolver: { _ in .nonGitRoot },
            repositoryRootValidator: { _ in false }
        )
        let service: FileSystemService = if let recoveryScanSleep {
            try await FileSystemService(
                path: root.path,
                skipSymlinks: skipSymlinks,
                recoveryScanSleep: recoveryScanSleep,
                ignoreRulesManager: manager
            )
        } else {
            try await FileSystemService(
                path: root.path,
                skipSymlinks: skipSymlinks,
                ignoreRulesManager: manager
            )
        }
        _ = try await service.scanOneLevelAndDiff("")
        return service
    }

    private func captureState(_ service: FileSystemService) async -> CapturedServiceState {
        let state = await service.getTestState()
        let cachedPathKeys = await service.cachedPathComponentsKeysForTesting()
        return CapturedServiceState(
            visitedPaths: state.visitedPaths,
            visitedItems: state.visitedItems,
            cachedPathKeys: cachedPathKeys
        )
    }

    private func assertInventoryUnchanged(
        _ service: FileSystemService,
        _ baseline: CapturedServiceState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let current = await service.getTestState()
        XCTAssertEqual(current.visitedPaths, baseline.visitedPaths, file: file, line: line)
        XCTAssertEqual(current.visitedItems, baseline.visitedItems, file: file, line: line)
    }

    private func assertStateUnchanged(
        _ service: FileSystemService,
        _ baseline: CapturedServiceState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let current = await captureState(service)
        XCTAssertEqual(current.visitedPaths, baseline.visitedPaths, file: file, line: line)
        XCTAssertEqual(current.visitedItems, baseline.visitedItems, file: file, line: line)
        XCTAssertEqual(current.cachedPathKeys, baseline.cachedPathKeys, file: file, line: line)
    }

    private func writeFiles(_ relativePaths: [String]) throws {
        for relativePath in relativePaths {
            let url = root.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("fixture\n".utf8).write(to: url)
        }
    }

    private func absolutePath(_ relativePath: String) -> String {
        root.path + "/" + relativePath
    }

    /// Applies `mode` to `relativeFolder` and verifies `stat` on `probe` fails with `EACCES`
    /// (skips when the process can bypass DAC permissions, e.g. running as root).
    private func lockPermissions(_ relativeFolder: String, mode: mode_t, probing probe: String) throws {
        let folder = absolutePath(relativeFolder)
        lockedPaths.append(folder)
        XCTAssertEqual(chmod(folder, mode), 0)
        var status = stat()
        let result = stat(absolutePath(probe), &status)
        let code = errno
        try XCTSkipIf(result == 0, "Process can traverse mode-\(String(mode, radix: 8)) directory; EACCES cannot be simulated")
        XCTAssertEqual(code, EACCES)
    }

    private func waitUntil(
        _ description: String,
        timeoutSeconds: TimeInterval = 5,
        condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for: \(description)")
    }

    private static func addedPaths(_ deltas: [FileSystemDelta]) -> Set<String> {
        Set(deltas.compactMap { delta in
            switch delta {
            case let .fileAdded(path), let .folderAdded(path): path
            default: nil
            }
        })
    }

    private static func removedPaths(_ deltas: [FileSystemDelta]) -> Set<String> {
        Set(deltas.compactMap { delta in
            switch delta {
            case let .fileRemoved(path), let .folderRemoved(path): path
            default: nil
            }
        })
    }
}

private actor AsyncSignalGate {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        guard !signaled else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private actor AsyncStepGate {
    private var pauseCount = 0
    private var pausedWaiters: [CheckedContinuation<Void, Never>] = []
    private var targetWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func pause() async {
        pauseCount += 1
        let remaining = targetWaiters.filter { $0.target > pauseCount }
        let ready = targetWaiters.filter { $0.target <= pauseCount }
        targetWaiters = remaining
        for item in ready {
            item.continuation.resume()
        }
        await withCheckedContinuation { continuation in
            pausedWaiters.append(continuation)
        }
    }

    func waitUntilPaused(count: Int) async {
        guard pauseCount < count else { return }
        await withCheckedContinuation { continuation in
            targetWaiters.append((count, continuation))
        }
    }

    func releaseNext() {
        guard !pausedWaiters.isEmpty else { return }
        pausedWaiters.removeFirst().resume()
    }
}

private final class VirtualFileSystemStub: FileSystemProviding {
    struct InjectedError: Error {}

    let directories: Set<String>
    let files: Set<String>
    let failingDirectories: Set<String>

    init(directories: Set<String>, files: Set<String>, failingDirectories: Set<String> = []) {
        self.directories = directories
        self.files = files
        self.failingDirectories = failingDirectories
    }

    func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        if directories.contains(path) {
            isDirectory?.pointee = true
            return true
        }
        if files.contains(path) {
            isDirectory?.pointee = false
            return true
        }
        isDirectory?.pointee = false
        return false
    }

    func contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys _: [URLResourceKey]?,
        options _: FileManager.DirectoryEnumerationOptions
    ) throws -> [URL] {
        let dirPath = url.path
        if failingDirectories.contains(dirPath) {
            throw InjectedError()
        }
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        let allPaths = directories.union(files)
        return allPaths.compactMap { candidate -> URL? in
            guard candidate.hasPrefix(prefix) else { return nil }
            let remainder = candidate.dropFirst(prefix.count)
            guard !remainder.isEmpty, !remainder.contains("/") else { return nil }
            return URL(fileURLWithPath: candidate)
        }.sorted { $0.path < $1.path }
    }

    func attributesOfItem(atPath _: String) throws -> [FileAttributeKey: Any] {
        [:]
    }

    func createDirectory(atPath _: String, withIntermediateDirectories _: Bool, attributes _: [FileAttributeKey: Any]?) throws {}
    func createDirectory(at _: URL, withIntermediateDirectories _: Bool, attributes _: [FileAttributeKey: Any]?) throws {}
    func removeItem(at _: URL) throws {}
    func moveItemToTrash(at _: URL) throws -> URL? {
        nil
    }

    func isWritableFile(atPath _: String) -> Bool {
        true
    }

    func enumerator(
        at _: URL,
        includingPropertiesForKeys _: [URLResourceKey]?,
        options _: FileManager.DirectoryEnumerationOptions,
        errorHandler _: ((URL, Error) -> Bool)?
    ) -> FileManager.DirectoryEnumerator? {
        nil
    }

    func contents(atPath _: String) -> Data? {
        nil
    }
}
