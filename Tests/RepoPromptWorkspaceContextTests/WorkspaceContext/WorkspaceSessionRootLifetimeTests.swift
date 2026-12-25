import Dispatch
import Foundation
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

final class WorkspaceSessionRootLifetimeTests: XCTestCase {
    private func makeRoot(name: String, marker: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceSessionRootLifetime-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try marker.write(
            to: directory.appendingPathComponent("Witness.swift"),
            atomically: true,
            encoding: .utf8
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func validatedScope(
        canonical: [WorkspaceRootRef] = [],
        physical: [WorkspaceRootRef]
    ) -> WorkspaceLookupRootScope {
        .validatedSessionBoundWorkspace(
            canonicalRoots: Set(canonical),
            physicalRoots: Set(physical)
        )
    }

    private func rootRef(_ record: WorkspaceRootRecord) -> WorkspaceRootRef {
        WorkspaceRootRef(id: record.id, name: record.name, fullPath: record.standardizedFullPath)
    }

    func testPerRootRevocationIsolatesSiblingLoadsUnloadsMultiRootAndAliases() async throws {
        let store = WorkspaceFileContextStore()
        let urlA = try makeRoot(name: "A", marker: "A")
        let urlB = try makeRoot(name: "B", marker: "B")
        let urlC = try makeRoot(name: "C", marker: "C")

        let rootA = try await store.loadRoot(path: urlA.path, kind: .sessionWorktree)
        let refA = rootRef(rootA)
        let snapshotAValue = await store.sessionBoundRootScopeValidationSnapshot(
            validatedScope(physical: [refA]),
            expectedPhysicalRoots: [refA]
        )
        let snapshotA = try XCTUnwrap(snapshotAValue)
        XCTAssertTrue(snapshotA.isGenerationCurrent())
        let asyncInitialA = await snapshotA.isCurrent()
        XCTAssertTrue(asyncInitialA)

        // Fully load sibling B and confirm A remains current.
        let rootB = try await store.loadRoot(path: urlB.path, kind: .sessionWorktree)
        let refB = rootRef(rootB)
        XCTAssertTrue(snapshotA.isGenerationCurrent())
        let asyncAfterLoadB = await snapshotA.isCurrent()
        XCTAssertTrue(asyncAfterLoadB)

        let snapshotBValue = await store.sessionBoundRootScopeValidationSnapshot(
            .sessionBoundWorkspace(
                canonicalRootPaths: [],
                physicalRootPaths: [refB.standardizedFullPath]
            ),
            expectedPhysicalRoots: [refB]
        )
        let snapshotB = try XCTUnwrap(snapshotBValue)
        XCTAssertTrue(snapshotB.isGenerationCurrent())

        // Unload B: A passes async + sync and runs closure once per attempt; B fails and runs 0x.
        await store.unloadRoot(id: rootB.id)
        XCTAssertTrue(snapshotA.isGenerationCurrent())
        let asyncAfterUnloadB = await snapshotA.isCurrent()
        XCTAssertTrue(asyncAfterUnloadB)

        var aExecutions = 0
        XCTAssertTrue(snapshotA.performIfGenerationCurrent { aExecutions += 1 })
        XCTAssertEqual(aExecutions, 1)
        XCTAssertTrue(snapshotA.performIfGenerationCurrent { aExecutions += 1 })
        XCTAssertEqual(aExecutions, 2)

        XCTAssertFalse(snapshotB.isGenerationCurrent())
        let asyncRetiredB = await snapshotB.isCurrent()
        XCTAssertFalse(asyncRetiredB)
        var bExecutions = 0
        XCTAssertFalse(snapshotB.performIfGenerationCurrent { bExecutions += 1 })
        XCTAssertEqual(bExecutions, 0)

        // Repeat with two captured roots, reversed input order, and shared aliases.
        let rootC = try await store.loadRoot(path: urlC.path, kind: .sessionWorktree)
        let refC = rootRef(rootC)
        let refAAlias = WorkspaceRootRef(id: refA.id, name: "alias-A", fullPath: refA.fullPath)
        let forwardTwoValue = await store.sessionBoundRootScopeValidationSnapshot(
            validatedScope(physical: [refA, refC]),
            expectedPhysicalRoots: [refA, refAAlias, refC]
        )
        let reversedTwoValue = await store.sessionBoundRootScopeValidationSnapshot(
            validatedScope(physical: [refC, refA]),
            expectedPhysicalRoots: [refC, refA, refAAlias]
        )
        let forwardTwo = try XCTUnwrap(forwardTwoValue)
        let reversedTwo = try XCTUnwrap(reversedTwoValue)
        XCTAssertTrue(forwardTwo.isGenerationCurrent())
        XCTAssertTrue(reversedTwo.isGenerationCurrent())
        var forwardCount = 0
        var reversedCount = 0
        XCTAssertTrue(forwardTwo.performIfGenerationCurrent { forwardCount += 1 })
        XCTAssertTrue(reversedTwo.performIfGenerationCurrent { reversedCount += 1 })
        XCTAssertEqual(forwardCount, 1)
        XCTAssertEqual(reversedCount, 1)

        // Unloading C revokes both two-root snapshots while single-root A stays current.
        await store.unloadRoot(id: rootC.id)
        XCTAssertFalse(forwardTwo.isGenerationCurrent())
        XCTAssertFalse(reversedTwo.isGenerationCurrent())
        XCTAssertFalse(forwardTwo.performIfGenerationCurrent { forwardCount += 1 })
        XCTAssertFalse(reversedTwo.performIfGenerationCurrent { reversedCount += 1 })
        XCTAssertEqual(forwardCount, 1)
        XCTAssertEqual(reversedCount, 1)
        XCTAssertTrue(snapshotA.isGenerationCurrent())

        await store.unloadRoot(id: rootA.id)
        XCTAssertFalse(snapshotA.isGenerationCurrent())
    }

    func testSynchronousClosureSerializesAgainstUnloadingEachCapturedRoot() async throws {
        for rootIndexToUnload in [0, 1] {
            let store = WorkspaceFileContextStore()
            let url1 = try makeRoot(name: "Hold1-\(rootIndexToUnload)", marker: "1")
            let url2 = try makeRoot(name: "Hold2-\(rootIndexToUnload)", marker: "2")
            let root1 = try await store.loadRoot(path: url1.path, kind: .sessionWorktree)
            let root2 = try await store.loadRoot(path: url2.path, kind: .sessionWorktree)
            let ref1 = rootRef(root1)
            let ref2 = rootRef(root2)
            let snapshotValue = await store.sessionBoundRootScopeValidationSnapshot(
                validatedScope(physical: [ref1, ref2]),
                expectedPhysicalRoots: [ref2, ref1]
            )
            let snapshot = try XCTUnwrap(snapshotValue)
            let targetRootID = rootIndexToUnload == 0 ? root1.id : root2.id

            let closureEntered = DispatchSemaphore(value: 0)
            let releaseClosure = DispatchSemaphore(value: 0)
            let revocationEntered = DispatchSemaphore(value: 0)
            let unloadFinished = DispatchSemaphore(value: 0)
            let statePresentAtRevocation = LockedBox<Bool?>(nil)
            let closureRuns = LockedBox<Int>(0)

            await store.setRootLifetimeTokenWillRevokeHandlerForTesting { revokedID, rootStateStillPresent in
                guard revokedID == targetRootID else { return }
                statePresentAtRevocation.set(rootStateStillPresent)
                revocationEntered.signal()
            }

            let closureQueue = DispatchQueue(label: "WorkspaceSessionRootLifetimeTests.closure.\(rootIndexToUnload)")
            let closureDone = DispatchSemaphore(value: 0)
            let closureReturned = LockedBox<Bool?>(nil)
            closureQueue.async {
                let ran = snapshot.performIfGenerationCurrent {
                    closureRuns.mutate { $0 += 1 }
                    closureEntered.signal()
                    _ = releaseClosure.wait(timeout: .now() + .seconds(5))
                }
                closureReturned.set(ran)
                closureDone.signal()
            }

            XCTAssertEqual(closureEntered.wait(timeout: .now() + .seconds(5)), .success)

            let unloadTask = Task.detached {
                await store.unloadRoot(id: targetRootID)
                unloadFinished.signal()
            }

            // Revocation enters while rootStatesByID still holds the root, then blocks on the token lock.
            XCTAssertEqual(revocationEntered.wait(timeout: .now() + .seconds(5)), .success)
            XCTAssertEqual(statePresentAtRevocation.get(), true)
            XCTAssertEqual(unloadFinished.wait(timeout: .now() + .milliseconds(150)), .timedOut)

            releaseClosure.signal()
            XCTAssertEqual(closureDone.wait(timeout: .now() + .seconds(5)), .success)
            XCTAssertEqual(closureReturned.get(), true)
            XCTAssertEqual(unloadFinished.wait(timeout: .now() + .seconds(5)), .success)
            await unloadTask.value
            await store.setRootLifetimeTokenWillRevokeHandlerForTesting(nil)

            XCTAssertEqual(closureRuns.get(), 1)
            XCTAssertFalse(snapshot.isGenerationCurrent())
            XCTAssertFalse(snapshot.performIfGenerationCurrent {
                closureRuns.mutate { $0 += 1 }
            })
            XCTAssertEqual(closureRuns.get(), 1)
            await store.unloadRoots(ids: [root1.id, root2.id])
        }
    }

    func testSameIDReplacementSamePathReloadTeardownAndMissingDirectoryInvalidateSnapshot() async throws {
        // 1. Same-ID replacement permanently invalidates old snapshot.
        do {
            let store = WorkspaceFileContextStore()
            let url = try makeRoot(name: "Replace", marker: "R")
            let root = try await store.loadRoot(path: url.path, kind: .sessionWorktree)
            let ref = rootRef(root)
            let snapshotValue = await store.sessionBoundRootScopeValidationSnapshot(
                validatedScope(physical: [ref]),
                expectedPhysicalRoots: [ref]
            )
            let snapshot = try XCTUnwrap(snapshotValue)
            try await store.replaceRootLifetimeForTesting(rootID: root.id)
            XCTAssertFalse(snapshot.isGenerationCurrent())
            let isCurrent = await snapshot.isCurrent()
            XCTAssertFalse(isCurrent)
            await store.unloadRoot(id: root.id)
        }

        // 2. Same-path reload cannot revive an old snapshot.
        do {
            let store = WorkspaceFileContextStore()
            let url = try makeRoot(name: "Reload", marker: "RL")
            let first = try await store.loadRoot(path: url.path, kind: .sessionWorktree)
            let ref = rootRef(first)
            let oldSnapshotValue = await store.sessionBoundRootScopeValidationSnapshot(
                validatedScope(physical: [ref]),
                expectedPhysicalRoots: [ref]
            )
            let oldSnapshot = try XCTUnwrap(oldSnapshotValue)
            await store.unloadRoot(id: first.id)
            XCTAssertFalse(oldSnapshot.isGenerationCurrent())
            let second = try await store.loadRoot(path: url.path, kind: .sessionWorktree)
            XCTAssertNotEqual(first.id, second.id)
            XCTAssertFalse(oldSnapshot.isGenerationCurrent())
            let oldAsync = await oldSnapshot.isCurrent()
            XCTAssertFalse(oldAsync)
            let freshRef = rootRef(second)
            let freshSnapshotValue = await store.sessionBoundRootScopeValidationSnapshot(
                validatedScope(physical: [freshRef]),
                expectedPhysicalRoots: [freshRef]
            )
            let freshSnapshot = try XCTUnwrap(freshSnapshotValue)
            XCTAssertTrue(freshSnapshot.isGenerationCurrent())
            await store.unloadRoot(id: second.id)
        }

        // 3. Store teardown permanently invalidates snapshot without retaining the store.
        do {
            let url = try makeRoot(name: "Teardown", marker: "TD")
            var store: WorkspaceFileContextStore? = WorkspaceFileContextStore(
                codemapGraphIndexBuildLaunchPolicyForTesting: .disabled
            )
            let storeReleased = { [weak store] in store == nil }
            let (cleanupTasks, continuation) = AsyncStream<Task<Void, Never>>.makeStream(
                bufferingPolicy: .bufferingNewest(1)
            )
            await store?.setRootLoadCleanupTaskDidLaunchHandlerForTesting { continuation.yield($0) }
            let rootValue = try await store?.loadRoot(path: url.path, kind: .sessionWorktree)
            let root = try XCTUnwrap(rootValue)
            // loadRoot publishes the task synchronously before returning. Close the
            // stream first so a missing hook fails the test instead of hanging it.
            await store?.setRootLoadCleanupTaskDidLaunchHandlerForTesting(nil)
            continuation.finish()
            var iterator = cleanupTasks.makeAsyncIterator()
            let launched = await iterator.next()
            let cleanupTask = try XCTUnwrap(launched)
            await cleanupTask.value
            let ref = rootRef(root)
            let snapshotValue = await store?.sessionBoundRootScopeValidationSnapshot(
                validatedScope(physical: [ref]),
                expectedPhysicalRoots: [ref]
            )
            let snapshot = try XCTUnwrap(snapshotValue)
            XCTAssertTrue(snapshot.isGenerationCurrent())
            store = nil
            XCTAssertTrue(storeReleased())
            XCTAssertFalse(snapshot.isGenerationCurrent())
            let asyncAfterTeardown = await snapshot.isCurrent()
            XCTAssertFalse(asyncAfterTeardown)
        }

        // 4. Missing directory fails async even while token is still live.
        do {
            let store = WorkspaceFileContextStore()
            let url = try makeRoot(name: "MissingDir", marker: "MD")
            let root = try await store.loadRoot(path: url.path, kind: .sessionWorktree)
            let ref = rootRef(root)
            let snapshotValue = await store.sessionBoundRootScopeValidationSnapshot(
                validatedScope(physical: [ref]),
                expectedPhysicalRoots: [ref]
            )
            let snapshot = try XCTUnwrap(snapshotValue)
            try FileManager.default.removeItem(at: url)
            XCTAssertTrue(snapshot.isGenerationCurrent())
            let asyncMissing = await snapshot.isCurrent()
            XCTAssertFalse(asyncMissing)
            await store.unloadRoot(id: root.id)
        }
    }

    func testCaptureRejectsInvalidKindsSelectorsMissingRootsAndConflictingAliases() async throws {
        let store = WorkspaceFileContextStore()
        let primaryURL = try makeRoot(name: "Primary", marker: "P")
        let sessionURL = try makeRoot(name: "Session", marker: "S")
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Missing-\(UUID().uuidString)", isDirectory: true)

        let primary = try await store.loadRoot(path: primaryURL.path, kind: .primaryWorkspace)
        let session = try await store.loadRoot(path: sessionURL.path, kind: .sessionWorktree)
        let primaryRef = rootRef(primary)
        let sessionRef = rootRef(session)
        let missingRef = WorkspaceRootRef(id: UUID(), name: "Missing", fullPath: missingURL.path)

        // Empty expected roots.
        let emptyResult = await store.sessionBoundRootScopeValidationSnapshot(
            validatedScope(physical: [sessionRef]),
            expectedPhysicalRoots: []
        )
        XCTAssertNil(emptyResult)

        // Wrong kind (primaryWorkspace passed as physical root).
        let wrongKindResult = await store.sessionBoundRootScopeValidationSnapshot(
            validatedScope(physical: [primaryRef]),
            expectedPhysicalRoots: [primaryRef]
        )
        XCTAssertNil(wrongKindResult)

        // Non-session-bound selector forms.
        let visibleResult = await store.sessionBoundRootScopeValidationSnapshot(
            .visibleWorkspace,
            expectedPhysicalRoots: [sessionRef]
        )
        XCTAssertNil(visibleResult)

        // Selector mismatch.
        let mismatchResult = await store.sessionBoundRootScopeValidationSnapshot(
            .sessionBoundWorkspace(canonicalRootPaths: [], physicalRootPaths: [primaryRef.standardizedFullPath]),
            expectedPhysicalRoots: [sessionRef]
        )
        XCTAssertNil(mismatchResult)

        // Missing root.
        let missingResult = await store.sessionBoundRootScopeValidationSnapshot(
            validatedScope(physical: [missingRef]),
            expectedPhysicalRoots: [missingRef]
        )
        XCTAssertNil(missingResult)

        // Conflicting alias: same ID, different path.
        let conflictingPathAlias = WorkspaceRootRef(
            id: sessionRef.id,
            name: "ConflictPath",
            fullPath: primaryRef.fullPath
        )
        let conflictingPathResult = await store.sessionBoundRootScopeValidationSnapshot(
            validatedScope(physical: [sessionRef]),
            expectedPhysicalRoots: [sessionRef, conflictingPathAlias]
        )
        XCTAssertNil(conflictingPathResult)

        // Conflicting alias: same path, different ID.
        let conflictingIDAlias = WorkspaceRootRef(
            id: UUID(),
            name: "ConflictID",
            fullPath: sessionRef.fullPath
        )
        let conflictingIDResult = await store.sessionBoundRootScopeValidationSnapshot(
            .sessionBoundWorkspace(canonicalRootPaths: [], physicalRootPaths: [sessionRef.standardizedFullPath]),
            expectedPhysicalRoots: [sessionRef, conflictingIDAlias]
        )
        XCTAssertNil(conflictingIDResult)

        await store.unloadRoots(ids: [primary.id, session.id])
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ value: Value) {
        lock.lock()
        storage = value
        lock.unlock()
    }

    func mutate(_ transform: (inout Value) -> Void) {
        lock.lock()
        transform(&storage)
        lock.unlock()
    }
}
