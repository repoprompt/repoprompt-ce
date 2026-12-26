import Darwin
import Foundation
import MCP
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFileSystem
@testable import RepoPromptMCPServer
import RepoPromptSecureStorage
import RepoPromptTestSupport
import RepoPromptVCS
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

final class MCPReadMutationPathContractTests: XCTestCase {
    func testApplyEditsMissingTargetPolicyFailsClosedAcrossProjectedNamespace() {
        let addressedRoot = WorkspaceRootRef(
            id: UUID(),
            name: "Addressed",
            fullPath: "/tmp/addressed"
        )
        let peerRoot = WorkspaceRootRef(
            id: UUID(),
            name: "Peer",
            fullPath: "/tmp/peer"
        )
        let unavailablePhysicalRoot = WorkspaceRootRef(
            id: UUID(),
            name: "Projected",
            fullPath: "/tmp/missing-worktree"
        )
        let namespace = WorkspaceExactFileNamespace(rootBindings: [
            .init(
                lookupRoot: unavailablePhysicalRoot,
                lookupRole: .projectedPhysical,
                clientRoots: [addressedRoot],
                preferredClientRoot: addressedRoot
            ),
            .init(
                lookupRoot: peerRoot,
                lookupRole: .canonical,
                clientRoots: [peerRoot],
                preferredClientRoot: peerRoot
            )
        ])
        let displayAlias = ClientPathFormatter.nonAbsoluteRootAlias(
            root: addressedRoot,
            visibleRoots: namespace.clientRoots
        )

        let cases: [(label: String, input: WorkspaceExactFileInput, expected: Bool)] = [
            ("absolute", .absolute("/tmp/addressed/New.swift"), false),
            ("explicit root", .explicitRoot(alias: displayAlias, relativePath: "New.swift"), true),
            ("projected display alias", .relative("\(displayAlias)/New.swift"), true),
            ("bare relative", .relative("New.swift"), false),
            ("literal subdirectory", .relative("unknown/New.swift"), false)
        ]

        for testCase in cases {
            XCTAssertEqual(
                MCPApplyEditsMissingTargetPolicy.requiresExistingFile(
                    testCase.input,
                    namespace: namespace
                ),
                testCase.expected,
                testCase.label
            )
        }
    }

    func testApplyEditsMissingTargetPolicyBlocksQualifiedDiskCreationAndAllowsComposedAbsoluteAndBareCreate() async throws {
        let parent = try makeTemporaryDirectory(name: "ApplyEditsMissingTargetDiskPolicy")
        let physicalRootURL = parent.appendingPathComponent("Physical", isDirectory: true)
        let logicalRootURL = parent.appendingPathComponent("Logical", isDirectory: true)
        try FileManager.default.createDirectory(at: physicalRootURL, withIntermediateDirectories: true)

        let store = WorkspaceFileContextStore()
        let physicalRootRecord = try await store.loadRoot(path: physicalRootURL.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let physicalRoot = try XCTUnwrap(roots.first(where: { $0.id == physicalRootRecord.id }))
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Logical", fullPath: logicalRootURL.path)
        let binding = AgentSessionWorktreeBinding(
            id: "binding-absolute-create",
            repositoryID: "repo-absolute-create",
            repoKey: "repo-key",
            logicalRootPath: logicalRoot.fullPath,
            logicalRootName: logicalRoot.name,
            worktreeID: "worktree-absolute-create",
            worktreeRootPath: physicalRoot.fullPath,
            source: "test"
        )
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [.init(logicalRoot: logicalRoot, physicalRoot: physicalRoot, binding: binding)],
            visibleLogicalRoots: [logicalRoot]
        )
        let lookupContext = WorkspaceLookupContext(
            rootScope: projection.lookupRootScope,
            bindingProjection: projection
        )
        let namespace = WorkspaceExactFileNamespace(rootBindings: [
            .init(
                lookupRoot: physicalRoot,
                lookupRole: .projectedPhysical,
                clientRoots: [logicalRoot],
                preferredClientRoot: logicalRoot
            )
        ])
        let origin = logicalRootURL.appendingPathComponent("Source.swift").path
        var selected = [origin]
        let creation = WorkspaceFileEditHost.CreationSelection(selected, lookup: lookupContext)
        selected.removeAll()
        XCTAssertEqual(creation.physicalPaths(for: "Bare.swift"), [physicalRootURL.appendingPathComponent("Source.swift").path])
        XCTAssertTrue(creation.physicalPaths(for: origin).isEmpty)

        let displayAlias = ClientPathFormatter.nonAbsoluteRootAlias(
            root: logicalRoot,
            visibleRoots: namespace.clientRoots
        )
        let qualifiedInputs: [WorkspaceExactFileInput] = [
            .explicitRoot(alias: displayAlias, relativePath: "Qualified.swift"),
            .relative("\(displayAlias)/Qualified.swift")
        ]
        for input in qualifiedInputs {
            XCTAssertTrue(MCPApplyEditsMissingTargetPolicy.requiresExistingFile(input, namespace: namespace))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: physicalRootURL.appendingPathComponent("Qualified.swift").path))

        let logicalAbsoluteTargetURL = logicalRootURL.appendingPathComponent("AbsoluteCreated.swift")
        let physicalAbsoluteTargetURL = physicalRootURL.appendingPathComponent("AbsoluteCreated.swift")
        let absoluteInput = WorkspaceExactFileInput.absolute(logicalAbsoluteTargetURL.path)
        XCTAssertFalse(MCPApplyEditsMissingTargetPolicy.requiresExistingFile(absoluteInput, namespace: namespace))
        let translatedAbsolutePath = lookupContext.translateInputPath(logicalAbsoluteTargetURL.path)
        XCTAssertEqual(translatedAbsolutePath, physicalAbsoluteTargetURL.path)
        let absoluteHost = WorkspaceFileEditHost(
            store: store,
            target: .create(path: translatedAbsolutePath),
            lookupRootScope: .visibleWorkspace,
            createPathResolutionPolicy: .canonicalAliasFirst
        )
        let absoluteResult = try await ApplyEditsService(engine: .default, host: absoluteHost).run(
            ApplyEditsRequest(
                path: logicalAbsoluteTargetURL.path,
                mode: .rewrite(newText: "absolute created\n", onMissing: .create),
                verbose: false
            )
        )
        XCTAssertEqual(absoluteResult.status, .success)
        XCTAssertEqual(
            try String(contentsOf: physicalAbsoluteTargetURL, encoding: .utf8),
            "absolute created\n"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: logicalAbsoluteTargetURL.path))

        let bareInput = WorkspaceExactFileInput.relative("Created.swift")
        XCTAssertFalse(MCPApplyEditsMissingTargetPolicy.requiresExistingFile(bareInput, namespace: namespace))
        let host = WorkspaceFileEditHost(
            store: store,
            target: .create(path: "Created.swift"),
            lookupRootScope: .visibleWorkspace,
            createPathResolutionPolicy: .canonicalAliasFirst
        )
        let result = try await ApplyEditsService(engine: .default, host: host).run(
            ApplyEditsRequest(
                path: "Created.swift",
                mode: .rewrite(newText: "created\n", onMissing: .create),
                verbose: false
            )
        )
        XCTAssertEqual(result.status, .success)
        XCTAssertEqual(
            try String(contentsOf: physicalRootURL.appendingPathComponent("Created.swift"), encoding: .utf8),
            "created\n"
        )
    }

    func testApplyEditsComposedAbsoluteCreateRejectsOutsidePhysicalRootWithoutDiskWrite() async throws {
        let parent = try makeTemporaryDirectory(name: "ApplyEditsOutsideAbsoluteCreate")
        let physicalRootURL = parent.appendingPathComponent("Physical", isDirectory: true)
        let logicalRootURL = parent.appendingPathComponent("Logical", isDirectory: true)
        try FileManager.default.createDirectory(at: physicalRootURL, withIntermediateDirectories: true)

        let store = WorkspaceFileContextStore()
        let physicalRootRecord = try await store.loadRoot(path: physicalRootURL.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let physicalRoot = try XCTUnwrap(roots.first { $0.id == physicalRootRecord.id })
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Logical", fullPath: logicalRootURL.path)
        let binding = AgentSessionWorktreeBinding(
            id: "binding-outside-absolute-create",
            repositoryID: "repo-outside-absolute-create",
            repoKey: "repo-key",
            logicalRootPath: logicalRoot.fullPath,
            logicalRootName: logicalRoot.name,
            worktreeID: "worktree-outside-absolute-create",
            worktreeRootPath: physicalRoot.fullPath,
            source: "test"
        )
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [.init(logicalRoot: logicalRoot, physicalRoot: physicalRoot, binding: binding)],
            visibleLogicalRoots: [logicalRoot]
        )
        let lookupContext = WorkspaceLookupContext(
            rootScope: projection.lookupRootScope,
            bindingProjection: projection
        )
        let outsideAbsoluteURL = parent.appendingPathComponent("Outside.swift")
        let translatedOutsidePath = lookupContext.translateInputPath(outsideAbsoluteURL.path)
        XCTAssertEqual(translatedOutsidePath, outsideAbsoluteURL.path)

        let host = WorkspaceFileEditHost(
            store: store,
            target: .create(path: translatedOutsidePath),
            lookupRootScope: .visibleWorkspace,
            createPathResolutionPolicy: .canonicalAliasFirst
        )
        do {
            _ = try await ApplyEditsService(engine: .default, host: host).run(
                ApplyEditsRequest(
                    path: outsideAbsoluteURL.path,
                    mode: .rewrite(newText: "outside\n", onMissing: .create),
                    verbose: false
                )
            )
            XCTFail("Expected an outside-root absolute create to fail closed")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("Could not resolve a destination within the current workspace"),
                "Unexpected outside-root rejection: \(error)"
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideAbsoluteURL.path))
    }

    #if DEBUG
        @MainActor
        func testMissingUncataloguedReadBypassesDeletionConvergence() async throws {
            let rootURL = try makeTemporaryDirectory(name: "MissingReadDeletionFence")
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let alias = try XCTUnwrap(ClientPathFormatter.exactRootAliases(visibleRoots: roots)[root.id])
            let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
            let readableService = WorkspaceReadableFileService(store: store)
            let relativePath = "Missing.swift"
            let target = rootURL.appendingPathComponent(relativePath)

            for path in [target.path, "\(alias)//\(relativePath)", relativePath] {
                let before = await store.file(rootID: root.id, relativePath: relativePath)
                XCTAssertNil(before, path)
                XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), path)
                let deletion = MCPPathContractReleaseGate(name: "missing read deletion")
                let progress = MCPPathContractReleaseGate(name: "missing read progress")
                progress.release()
                let entries = ExactResolutionPeerProbe()
                let completed = ExactResolutionPeerProbe()
                await store.setExactFileSuspensionGateForTesting(
                    point: .missingFilePruneFence,
                    rootID: root.id
                ) {
                    await entries.record()
                    await progress.enterAndWait()
                    await deletion.enterAndWait()
                }
                let task = Task {
                    do {
                        let result = try await MCPWorkspaceFileRead.resolveReadFileRequestAfterFreshness(
                            WorkspaceExactFileInput.parse(path),
                            readableService: readableService,
                            rootScope: .visibleWorkspace,
                            rootRefs: roots,
                            namespace: namespace
                        )
                        await completed.record()
                        await progress.enterAndWait()
                        return result
                    } catch {
                        await completed.record()
                        await progress.enterAndWait()
                        throw error
                    }
                }
                addTeardownBlock {
                    deletion.release()
                    _ = await task.result
                    await store.clearExactFileCandidateProbeGateForTesting()
                }
                let progressed = await progress.waitUntilEntered()
                let entryCount = await entries.count
                let completionCount = await completed.count
                let heldFences = await store.codemapPathFenceCountForTesting(rootID: root.id, relativePath: relativePath)
                XCTAssertTrue(progressed, path)
                XCTAssertEqual(entryCount, 0, path)
                XCTAssertEqual(completionCount, 1, path)
                XCTAssertEqual(heldFences, 0, path)
                deletion.release()
                let result = try await task.value
                guard case .noCandidate = result else {
                    XCTFail("Expected normal missing result for \(path), got \(result)")
                    continue
                }
                await store.clearExactFileCandidateProbeGateForTesting()
                let after = await store.file(rootID: root.id, relativePath: relativePath)
                XCTAssertNil(after, path)
                XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), path)
            }
        }

        @MainActor
        func testPublicMCPCreateBypassesMissingCandidateDeletionConvergence() async throws {
            let rootURL = try makeTemporaryDirectory(name: "PublicCreateDeletionFence")
            let relativePath = "New.swift"
            let destination = rootURL.appendingPathComponent(relativePath)
            let content = "created through public MCP\n"
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let loadedService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(loadedService)
            let (server, connectionID) = try makeInProcessMCPFileActionsServer(store: store, root: rootURL)
            let tool = try await inProcessFileActionsTool(from: server, connectionID: connectionID)
            let deletion = MCPPathContractReleaseGate(name: "public create deletion")
            let progress = MCPPathContractReleaseGate(name: "public create progress")
            progress.release()
            let entries = ExactResolutionPeerProbe()
            let completed = ExactResolutionPeerProbe()
            let prepared = ExactResolutionPeerProbe()
            await store.setExactFileSuspensionGateForTesting(
                point: .missingFilePruneFence,
                rootID: root.id
            ) {
                await entries.record()
                await progress.enterAndWait()
                await deletion.enterAndWait()
            }
            await service.setCreateFileDataPreparationForTesting { value in
                let fences = await store.codemapPathFenceCountForTesting(rootID: root.id, relativePath: relativePath)
                XCTAssertGreaterThan(fences, 0, "Creation must retain its legitimate mutation fence")
                await prepared.record()
                return Data(value.utf8)
            }
            let task = Task {
                do {
                    let result = try await tool(fileActionArguments(path: destination.path, content: content, ifExists: "error"))
                    await completed.record()
                    await progress.enterAndWait()
                    return result
                } catch {
                    await completed.record()
                    await progress.enterAndWait()
                    throw error
                }
            }
            addTeardownBlock {
                deletion.release()
                _ = await task.result
                await store.clearExactFileCandidateProbeGateForTesting()
                await service.setCreateFileDataPreparationForTesting(nil)
            }
            let progressed = await progress.waitUntilEntered()
            let entryCount = await entries.count
            let completionCount = await completed.count
            let preparationCount = await prepared.count
            let heldFences = await store.codemapPathFenceCountForTesting(rootID: root.id, relativePath: relativePath)
            XCTAssertTrue(progressed)
            XCTAssertEqual(entryCount, 0)
            XCTAssertEqual(completionCount, 1)
            XCTAssertEqual(preparationCount, 1, "Public create must reach physical admission and data preparation")
            XCTAssertEqual(heldFences, 0)
            deletion.release()
            let result = try await task.value
            await store.clearExactFileCandidateProbeGateForTesting()
            await service.setCreateFileDataPreparationForTesting(nil)
            let reply = try XCTUnwrap(result.decode(ToolResultDTOs.FileActionReply.self))
            XCTAssertEqual(reply.status, "ok")
            XCTAssertEqual(reply.mutationState, "applied")
            XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), content)
            let record = await store.file(rootID: root.id, relativePath: relativePath)
            XCTAssertEqual(record?.standardizedFullPath, StandardizedPath.absolute(destination.path))
            let remaining = await store.codemapPathFenceCountForTesting(rootID: root.id, relativePath: relativePath)
            XCTAssertEqual(remaining, 0)
        }

        func testStaleCatalogFileWaitsForDeletionConvergenceBeforePruning() async throws {
            let rootURL = try makeTemporaryDirectory(name: "StaleRecordDeletionFence")
            let target = rootURL.appendingPathComponent("Target.swift")
            try write("stale\n", to: target)
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let original = await store.file(rootID: root.id, relativePath: "Target.swift")
            let record = try XCTUnwrap(original)
            let namespace = await WorkspaceExactFileNamespace.identity(roots: store.rootRefs(scope: .visibleWorkspace))
            let watcher = MCPPathContractReleaseGate(name: "stale record watcher")
            let deletion = MCPPathContractReleaseGate(name: "stale record deletion")
            let completion = MCPPathContractReleaseGate(name: "stale record completion")
            completion.release()
            let completed = ExactResolutionPeerProbe()
            await store.setWatcherSinkWillApplyHandler { rootID in
                if rootID == root.id { await watcher.enterAndWait() }
            }
            await store.setExactFileSuspensionGateForTesting(point: .missingFilePruneFence, rootID: root.id) {
                await deletion.enterAndWait()
            }
            addTeardownBlock {
                deletion.release()
                watcher.release()
                await store.setWatcherSinkWillApplyHandler(nil)
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            try FileManager.default.removeItem(at: target)
            let before = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertEqual(before?.id, record.id)
            let task = Task {
                do {
                    let result = try await store.resolveExactExistingWorkspaceFile(.absolute(target.path), namespace: namespace)
                    await completed.record()
                    await completion.enterAndWait()
                    return result
                } catch {
                    await completed.record()
                    await completion.enterAndWait()
                    throw error
                }
            }
            addTeardownBlock {
                deletion.release()
                watcher.release()
                _ = await task.result
            }
            let entered = await deletion.waitUntilEntered()
            let held = await store.file(rootID: root.id, relativePath: "Target.swift")
            let fenceCount = await store.codemapPathFenceCountForTesting(rootID: root.id, relativePath: "Target.swift")
            let completionCount = await completed.count
            XCTAssertTrue(entered)
            XCTAssertEqual(held?.id, record.id)
            XCTAssertEqual(fenceCount, 1)
            XCTAssertEqual(completionCount, 0)
            deletion.release()
            let finished = await completion.waitUntilEntered()
            if !finished { watcher.release() }
            let result = await task.result
            let after = await store.file(rootID: root.id, relativePath: "Target.swift")
            let remaining = await store.codemapPathFenceCountForTesting(rootID: root.id, relativePath: "Target.swift")
            await store.setWatcherSinkWillApplyHandler(nil)
            watcher.release()
            await store.clearExactFileCandidateProbeGateForTesting()
            guard case .claimedMissing = try result.get() else {
                return XCTFail("Expected stale record to resolve as missing")
            }
            XCTAssertNil(after)
            XCTAssertEqual(remaining, 0)
        }

        func testUncataloguedMissingCandidateRechecksDisk() async throws {
            let rootURL = try makeTemporaryDirectory(name: "MissingCandidateDiskRecheck")
            let target = rootURL.appendingPathComponent("Target.swift")
            let content = "appeared after eligibility\n"
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let namespace = await WorkspaceExactFileNamespace.identity(roots: store.rootRefs(scope: .visibleWorkspace))
            let watcher = MCPPathContractReleaseGate(name: "disk recheck watcher")
            let eligibility = MCPPathContractReleaseGate(name: "disk recheck eligibility")
            let completion = MCPPathContractReleaseGate(name: "disk recheck completion")
            completion.release()
            await store.setWatcherSinkWillApplyHandler { rootID in
                if rootID == root.id { await watcher.enterAndWait() }
            }
            await store.setExactFileSuspensionGateForTesting(point: .candidateEligibility, rootID: root.id) {
                await eligibility.enterAndWait()
            }
            let task = Task {
                do {
                    let result = try await store.resolveExactExistingWorkspaceFile(.absolute(target.path), namespace: namespace)
                    await completion.enterAndWait()
                    return result
                } catch {
                    await completion.enterAndWait()
                    throw error
                }
            }
            addTeardownBlock {
                eligibility.release()
                watcher.release()
                await store.setWatcherSinkWillApplyHandler(nil)
                _ = await task.result
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            guard await eligibility.waitUntilEntered() else {
                eligibility.release()
                watcher.release()
                _ = await task.result
                return
            }
            do {
                try write(content, to: target)
            } catch {
                eligibility.release()
                watcher.release()
                _ = await task.result
                throw error
            }
            let before = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNil(before)
            eligibility.release()
            let finished = await completion.waitUntilEntered()
            if !finished { watcher.release() }
            let result = await task.result
            await store.setWatcherSinkWillApplyHandler(nil)
            watcher.release()
            await store.clearExactFileCandidateProbeGateForTesting()
            guard case let .issue(.unresolved(input)) = try result.get() else {
                return XCTFail("Reappearing bytes must invalidate the missing observation")
            }
            XCTAssertEqual(input, target.path)
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), content)
        }

        func testCancelledStaleFilePruneReleasesFenceWithoutPruning() async throws {
            let rootURL = try makeTemporaryDirectory(name: "CancelledStaleDeletion")
            let target = rootURL.appendingPathComponent("Target.swift")
            try write("stale\n", to: target)
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let original = await store.file(rootID: root.id, relativePath: "Target.swift")
            let record = try XCTUnwrap(original)
            let namespace = await WorkspaceExactFileNamespace.identity(roots: store.rootRefs(scope: .visibleWorkspace))
            let watcher = MCPPathContractReleaseGate(name: "cancelled prune watcher")
            let deletion = MCPPathContractReleaseGate(name: "cancelled prune deletion")
            let completion = MCPPathContractReleaseGate(name: "cancelled prune completion")
            completion.release()
            await store.setWatcherSinkWillApplyHandler { rootID in
                if rootID == root.id { await watcher.enterAndWait() }
            }
            await store.setExactFileSuspensionGateForTesting(point: .missingFilePruneFence, rootID: root.id) {
                await deletion.enterAndWaitIgnoringCancellationUntilRelease()
            }
            addTeardownBlock {
                deletion.release()
                watcher.release()
                await store.setWatcherSinkWillApplyHandler(nil)
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            try FileManager.default.removeItem(at: target)
            let before = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertEqual(before?.id, record.id)
            let task = Task {
                do {
                    let result = try await store.resolveExactExistingWorkspaceFile(.absolute(target.path), namespace: namespace)
                    await completion.enterAndWait()
                    return result
                } catch {
                    await completion.enterAndWait()
                    throw error
                }
            }
            addTeardownBlock {
                deletion.release()
                watcher.release()
                _ = await task.result
            }
            let entered = await deletion.waitUntilEntered()
            XCTAssertTrue(entered)
            let heldFences = await store.codemapPathFenceCountForTesting(rootID: root.id, relativePath: "Target.swift")
            XCTAssertEqual(heldFences, 1)
            task.cancel()
            deletion.release()
            let finished = await completion.waitUntilEntered()
            if !finished { watcher.release() }
            let result = await task.result
            let after = await store.file(rootID: root.id, relativePath: "Target.swift")
            let remaining = await store.codemapPathFenceCountForTesting(rootID: root.id, relativePath: "Target.swift")
            await store.setWatcherSinkWillApplyHandler(nil)
            watcher.release()
            await store.clearExactFileCandidateProbeGateForTesting()
            guard case let .failure(error) = result, error is CancellationError else {
                return XCTFail("Expected cancellation instead of stale-record pruning")
            }
            XCTAssertEqual(after?.id, record.id)
            XCTAssertEqual(remaining, 0)
        }

        func testQualifiedResolutionSkipsPeerProbeWhileBareRelativeClassifiesNamespace() async throws {
            let parent = try makeTemporaryDirectory(name: "QualifiedPeerIsolation")
            let addressedRootURL = parent.appendingPathComponent("Addressed", isDirectory: true)
            let peerRootURL = parent.appendingPathComponent("Peer", isDirectory: true)
            let addressedFile = addressedRootURL.appendingPathComponent("Target.swift")
            try write("addressed\n", to: addressedFile)
            try write("peer\n", to: peerRootURL.appendingPathComponent("Peer.swift"))

            let store = WorkspaceFileContextStore()
            let addressedRoot = try await store.loadRoot(path: addressedRootURL.path)
            let peerRoot = try await store.loadRoot(path: peerRootURL.path)
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
            let peerSerialPosition = try XCTUnwrap(namespace.rootBindings.firstIndex {
                $0.lookupRoot.id == peerRoot.id
            })
            let probe = ExactResolutionPeerProbe()
            addTeardownBlock {
                await store.clearExactFileCandidateProbeGateForTesting()
            }

            await store.setExactFileCandidateProbeGateForTesting(
                purpose: .canonicalCompaction,
                rootID: peerRoot.id,
                serialPosition: peerSerialPosition
            ) {
                await probe.record()
            }
            let qualifiedResolution = try await store.resolveExactExistingWorkspaceFile(
                WorkspaceExactFileInput.parse(addressedFile.path),
                namespace: namespace
            )
            guard case let .matched(qualifiedMatch) = qualifiedResolution else {
                return XCTFail("Expected the qualified target")
            }
            XCTAssertEqual(qualifiedMatch.file.rootID, addressedRoot.id)
            let qualifiedPeerProbeCount = await probe.count
            XCTAssertEqual(qualifiedPeerProbeCount, 0)

            await store.setExactFileCandidateProbeGateForTesting(
                purpose: .bareRelativeNamespaceClassification,
                rootID: peerRoot.id,
                serialPosition: peerSerialPosition
            ) {
                await probe.record()
            }
            let relativeResolution = try await store.resolveExactExistingWorkspaceFile(
                WorkspaceExactFileInput.parse("Target.swift"),
                namespace: namespace
            )
            guard case let .matched(relativeMatch) = relativeResolution else {
                return XCTFail("Expected the unique relative target")
            }
            XCTAssertEqual(relativeMatch.file.id, qualifiedMatch.file.id)
            let relativePeerProbeCount = await probe.count
            XCTAssertEqual(relativePeerProbeCount, 1)
        }

        func testReadProviderQualifiedReplayCompletesWhilePeerIngressIsHeld() async throws {
            let fixture = try await makeQualifiedReplayFixture(name: "ReadProviderHeldPeer")
            let heldPeer = try await MCPPathContractHeldPeerIngress.start(
                store: fixture.store,
                peerRoot: fixture.peerRoot
            )
            let completion = MCPPathContractReleaseGate(name: "qualified replay read completion")
            let readTask = Task { @MainActor in
                let readableService = WorkspaceReadableFileService(store: fixture.store)
                let resolution = try await MCPWorkspaceFileRead.resolveReadFileRequestAfterFreshness(
                    WorkspaceExactFileInput.parse(fixture.match.canonicalPath),
                    readableService: readableService,
                    rootScope: .visibleWorkspace,
                    rootRefs: fixture.roots,
                    namespace: fixture.namespace,
                    timeout: .seconds(2)
                )
                guard case let .workspace(match) = resolution else {
                    throw MCPPathContractTestError.unexpectedResolution(String(describing: resolution))
                }
                guard let snapshot = try await MCPWorkspaceFileRead.workspaceContentLoadForTesting(
                    store: fixture.store,
                    file: match.file
                ) else {
                    throw MCPPathContractTestError.missingContent
                }
                let content = snapshot.preparedContent.linesWithEndings.joined()
                await completion.enterAndWait()
                return (match.file.id, content)
            }
            addTeardownBlock {
                completion.release()
                readTask.cancel()
                await heldPeer.settle(store: fixture.store)
                _ = try? await readTask.value
            }

            let didComplete = await completion.waitUntilEntered()
            XCTAssertTrue(didComplete)
            let activeBarrierCount = await fixture.store.scopedIngressBarrierFlightCountForTesting()
            XCTAssertGreaterThan(activeBarrierCount, 0)
            completion.release()
            let (fileID, content) = try await readTask.value
            XCTAssertEqual(fileID, fixture.match.file.id)
            XCTAssertEqual(content, "addressed token\n")
            await heldPeer.settle(store: fixture.store)
        }

        func testApplyEditsProviderQualifiedReplayCompletesWhilePeerIngressIsHeld() async throws {
            let fixture = try await makeQualifiedReplayFixture(name: "ApplyEditsProviderHeldPeer")
            let heldPeer = try await MCPPathContractHeldPeerIngress.start(
                store: fixture.store,
                peerRoot: fixture.peerRoot
            )
            let completion = MCPPathContractReleaseGate(name: "qualified replay apply_edits completion")
            let applyTask = Task { @MainActor in
                let resolution = try await MCPApplyEditsToolProvider.resolveMutationTargetAfterFreshness(
                    WorkspaceExactFileInput.parse(fixture.match.canonicalPath),
                    namespace: fixture.namespace,
                    store: fixture.store,
                    timeout: .seconds(2)
                )
                guard case let .matched(match) = resolution else {
                    throw MCPPathContractTestError.unexpectedResolution(String(describing: resolution))
                }
                let host = WorkspaceFileEditHost(
                    store: fixture.store,
                    target: .existing(match.file)
                )
                let result = try await ApplyEditsService(engine: .default, host: host).run(
                    ApplyEditsRequest(
                        path: fixture.match.canonicalPath,
                        mode: .single(search: "addressed", replace: "edited", replaceAll: false),
                        verbose: false
                    )
                )
                await completion.enterAndWait()
                return result.status
            }
            addTeardownBlock {
                completion.release()
                applyTask.cancel()
                await heldPeer.settle(store: fixture.store)
                _ = try? await applyTask.value
            }

            let didComplete = await completion.waitUntilEntered()
            XCTAssertTrue(didComplete)
            let activeBarrierCount = await fixture.store.scopedIngressBarrierFlightCountForTesting()
            XCTAssertGreaterThan(activeBarrierCount, 0)
            XCTAssertEqual(try String(contentsOf: fixture.addressedFileURL, encoding: .utf8), "edited token\n")
            XCTAssertEqual(try String(contentsOf: fixture.peerFileURL, encoding: .utf8), "peer token\n")
            completion.release()
            let status = try await applyTask.value
            XCTAssertEqual(status, .success)
            await heldPeer.settle(store: fixture.store)
        }

        func testReadProviderBareRelativeFreshnessWaitsForHeldPeerIngress() async throws {
            let fixture = try await makeQualifiedReplayFixture(name: "BareRelativeHeldPeer")
            let heldPeer = try await MCPPathContractHeldPeerIngress.start(
                store: fixture.store,
                peerRoot: fixture.peerRoot
            )
            let completion = MCPPathContractReleaseGate(name: "bare relative read completion")
            let readTask = Task { @MainActor in
                let resolution = try await MCPWorkspaceFileRead.resolveReadFileRequestAfterFreshness(
                    .relative("Target.swift"),
                    readableService: WorkspaceReadableFileService(store: fixture.store),
                    rootScope: .visibleWorkspace,
                    rootRefs: fixture.roots,
                    namespace: fixture.namespace
                )
                await completion.enterAndWait()
                return resolution
            }
            addTeardownBlock {
                completion.release()
                readTask.cancel()
                await heldPeer.settle(store: fixture.store)
                _ = try? await readTask.value
            }

            try await MCPPathContractAsyncWait.waitUntil("bare relative peer ingress join", timeout: 10) {
                await fixture.store.scopedIngressBarrierStatsForTesting(rootID: fixture.peerRoot.id).joinCount > 0
            }
            await heldPeer.settle(store: fixture.store)
            let didComplete = await completion.waitUntilEntered()
            XCTAssertTrue(didComplete)
            completion.release()
            guard case let .workspace(match) = try await readTask.value else {
                return XCTFail("Expected the bare relative path to resolve after the peer settled")
            }
            XCTAssertEqual(match.file.id, fixture.match.file.id)
        }

        func testReadProviderUnresolvedQualifiedInputFailsClosedWithoutWaitingForPeer() async throws {
            let fixture = try await makeQualifiedReplayFixture(name: "UnresolvedQualifiedHeldPeer")
            let heldPeer = try await MCPPathContractHeldPeerIngress.start(
                store: fixture.store,
                peerRoot: fixture.peerRoot
            )
            let completion = MCPPathContractReleaseGate(name: "unresolved qualified read completion")
            let readTask = Task { @MainActor in
                let resolution = try await MCPWorkspaceFileRead.resolveReadFileRequestAfterFreshness(
                    .explicitRoot(alias: "MissingBinding", relativePath: "Target.swift"),
                    readableService: WorkspaceReadableFileService(store: fixture.store),
                    rootScope: .visibleWorkspace,
                    rootRefs: fixture.roots,
                    namespace: fixture.namespace,
                    timeout: .seconds(2)
                )
                await completion.enterAndWait()
                return resolution
            }
            addTeardownBlock {
                completion.release()
                readTask.cancel()
                await heldPeer.settle(store: fixture.store)
                _ = try? await readTask.value
            }

            let didComplete = await completion.waitUntilEntered()
            XCTAssertTrue(didComplete)
            let peerStats = await fixture.store.scopedIngressBarrierStatsForTesting(rootID: fixture.peerRoot.id)
            XCTAssertEqual(peerStats.joinCount, 0)
            completion.release()
            let resolution = try await readTask.value
            guard case let .issue(.unresolved(input)) = resolution else {
                return XCTFail("Expected unresolved qualified input to fail closed")
            }
            XCTAssertEqual(input, "MissingBinding")
            await heldPeer.settle(store: fixture.store)
        }

        func testCanonicalCompactionRevalidatesEarlierPeerBeforeReturningBareToken() async throws {
            let parent = try makeTemporaryDirectory(name: "CanonicalCompactionPeerDrift")
            let earlierRootURL = parent.appendingPathComponent("Earlier", isDirectory: true)
            let addressedRootURL = parent.appendingPathComponent("Addressed", isDirectory: true)
            let laterRootURL = parent.appendingPathComponent("Later", isDirectory: true)
            let relativePath = "Target.swift"
            let addressedFileURL = addressedRootURL.appendingPathComponent(relativePath)
            let earlierFileURL = earlierRootURL.appendingPathComponent(relativePath)
            try write("earlier sentinel\n", to: earlierRootURL.appendingPathComponent("Earlier.swift"))
            try write("addressed\n", to: addressedFileURL)
            try write("later sentinel\n", to: laterRootURL.appendingPathComponent("Later.swift"))

            let store = WorkspaceFileContextStore()
            let earlierRoot = try await store.loadRoot(path: earlierRootURL.path)
            let addressedRoot = try await store.loadRoot(path: addressedRootURL.path)
            let laterRoot = try await store.loadRoot(path: laterRootURL.path)
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let earlierRootRef = try XCTUnwrap(roots.first(where: { $0.id == earlierRoot.id }))
            let addressedRootRef = try XCTUnwrap(roots.first(where: { $0.id == addressedRoot.id }))
            let laterRootRef = try XCTUnwrap(roots.first(where: { $0.id == laterRoot.id }))
            let namespace = WorkspaceExactFileNamespace.identity(roots: [
                earlierRootRef,
                addressedRootRef,
                laterRootRef
            ])
            let laterSerialPosition = try XCTUnwrap(namespace.rootBindings.firstIndex {
                $0.lookupRoot.id == laterRoot.id
            })
            let gate = MCPPathContractReleaseGate(name: "later canonical compaction peer")
            addTeardownBlock {
                gate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileCandidateProbeGateForTesting(
                purpose: .canonicalCompaction,
                rootID: laterRoot.id,
                serialPosition: laterSerialPosition
            ) {
                await gate.enterAndWait()
            }

            let resolutionTask = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(relativePath),
                    namespace: namespace
                )
            }
            let compactionEntered = await gate.waitUntilEntered()
            XCTAssertTrue(compactionEntered)
            try write("peer duplicate\n", to: earlierFileURL)
            gate.release()

            let resolution = try await resolutionTask.value
            guard case let .matched(match) = resolution else {
                return XCTFail("Expected the addressed record with an explicit replay token, got \(resolution)")
            }
            XCTAssertEqual(match.file.rootID, addressedRoot.id)
            XCTAssertNotEqual(match.canonicalPath, relativePath)
            guard case .explicitRoot = try WorkspaceExactFileInput.parse(match.canonicalPath) else {
                return XCTFail("Expected binding-explicit canonical path, got \(match.canonicalPath)")
            }

            let explicitReplay = try await store.resolveExactExistingWorkspaceFile(
                WorkspaceExactFileInput.parse(match.canonicalPath),
                namespace: namespace
            )
            guard case let .matched(replayedMatch) = explicitReplay else {
                return XCTFail("Expected the explicit replay token to remain resolvable")
            }
            XCTAssertEqual(replayedMatch.file.id, match.file.id)

            let bareReplay = try await store.resolveExactExistingWorkspaceFile(
                WorkspaceExactFileInput.parse(relativePath),
                namespace: namespace
            )
            guard case .issue(.ambiguousRootMatch) = bareReplay else {
                return XCTFail("Expected the drifted bare token to fail closed, got \(bareReplay)")
            }
        }

        @MainActor
        func testExactResolutionLifecycleDiagnosticsRemainPathFreeAcrossQualifiedAndBareFlows() async throws {
            let parent = try makeTemporaryDirectory(name: "ExactResolutionDiagnosticsPrivacy")
            let addressedRootURL = parent.appendingPathComponent("SensitiveAddressedRoot", isDirectory: true)
            let peerRootURL = parent.appendingPathComponent("SensitivePeerRoot", isDirectory: true)
            let existingFilename = "ExistingSecret.swift"
            let materializedFilename = "MaterializedSecret.swift"
            let sensitiveContent = "private diagnostic payload"
            let existingURL = addressedRootURL.appendingPathComponent(existingFilename)
            let materializedURL = addressedRootURL.appendingPathComponent(materializedFilename)
            try write("\(materializedFilename)\n", to: addressedRootURL.appendingPathComponent(".gitignore"))
            try write(sensitiveContent, to: existingURL)
            try write(sensitiveContent, to: materializedURL)
            try write("peer diagnostic payload", to: peerRootURL.appendingPathComponent("PeerSecret.swift"))

            let store = WorkspaceFileContextStore()
            let addressedRoot = try await store.loadRoot(path: addressedRootURL.path)
            let peerRoot = try await store.loadRoot(path: peerRootURL.path)
            addTeardownBlock {
                await store.unloadRoot(id: addressedRoot.id)
                await store.unloadRoot(id: peerRoot.id)
            }
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            let materializedBeforeResolution = await store.file(
                rootID: addressedRoot.id,
                relativePath: materializedFilename
            )
            XCTAssertNil(materializedBeforeResolution)

            EditFlowPerf.resetDebugCaptureForTesting()
            switch EditFlowPerf.beginDebugCapture(label: "exact-resolution-privacy", maxSamples: 200) {
            case .started:
                break
            case .busy:
                return XCTFail("Exact-resolution diagnostics capture should start")
            }
            var didFinishCapture = false
            defer {
                if !didFinishCapture {
                    _ = EditFlowPerf.debugCaptureSnapshot(finish: true)
                }
            }
            let correlation = try XCTUnwrap(EditFlowPerf.makeLifecycleCorrelationIfActive())
            try await EditFlowPerf.currentLifecycleCorrelationTaskLocal.withValue(correlation) {
                let inputs = try [
                    WorkspaceExactFileInput.parse(existingURL.path),
                    WorkspaceExactFileInput.parse(materializedURL.path),
                    WorkspaceExactFileInput.parse(existingFilename)
                ]
                for input in inputs {
                    let resolution = try await store.resolveExactExistingWorkspaceFile(
                        input,
                        namespace: namespace
                    )
                    guard case .matched = resolution else {
                        XCTFail("Expected exact resolution for \(input.renderedPath), got \(resolution)")
                        continue
                    }
                }
            }

            let events = EditFlowPerf.debugCaptureSnapshot(finish: true).lifecycleEvents.filter {
                $0.eventName == "WorkspaceExactResolution.Checkpoint"
            }
            didFinishCapture = true
            XCTAssertFalse(events.isEmpty)
            for purpose in [
                "qualifiedTargetValidation",
                "explicitMaterialization",
                "bareRelativeNamespaceClassification",
                "canonicalCompaction"
            ] {
                XCTAssertTrue(events.contains {
                    $0.sanitizedDimensions.contains("purpose=\(purpose)")
                }, "Missing exact-resolution diagnostics for \(purpose)")
            }

            let forbiddenFragments = [
                addressedRootURL.path,
                peerRootURL.path,
                existingFilename,
                materializedFilename,
                sensitiveContent,
                "SensitiveAddressedRoot",
                "SensitivePeerRoot",
                "diagnostic",
                "payload"
            ]
            for event in events {
                XCTAssertFalse(event.sanitizedDimensions.contains("/"), event.sanitizedDimensions)
                for fragment in forbiddenFragments {
                    XCTAssertFalse(event.sanitizedDimensions.contains(fragment), event.sanitizedDimensions)
                }
            }
        }

        func testUnloadReloadDuringCatalogValidationCannotReturnStaleRecord() async throws {
            let rootURL = try makeTemporaryDirectory(name: "CatalogValidationLifetime")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            try write("original\n", to: targetURL)

            let store = WorkspaceFileContextStore()
            let originalRoot = try await store.loadRoot(path: rootURL.path)
            let originalFile = await store.file(rootID: originalRoot.id, relativePath: "Target.swift")
            let staleFile = try XCTUnwrap(originalFile)
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            let gate = MCPPathContractReleaseGate(name: "exact catalog validation")
            addTeardownBlock {
                gate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(
                point: .catalogValidation,
                rootID: originalRoot.id
            ) {
                await gate.enterAndWait()
            }

            let resolutionTask = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(targetURL.path),
                    namespace: namespace
                )
            }
            let entered = await gate.waitUntilEntered()
            XCTAssertTrue(entered)
            await store.unloadRoot(id: originalRoot.id)
            let replacementRoot = try await store.loadRoot(path: rootURL.path)
            gate.release()

            let resolution = try await resolutionTask.value
            guard case .issue(.unresolved) = resolution else {
                return XCTFail("Expected unavailable binding after root replacement, got \(resolution)")
            }
            XCTAssertNotEqual(replacementRoot.id, originalRoot.id)
            let staleCatalogRecord = await store.file(
                rootID: originalRoot.id,
                relativePath: staleFile.standardizedRelativePath
            )
            XCTAssertNil(staleCatalogRecord)
        }

        @MainActor
        func testSameRootIDReplacementAfterCatalogValidationFailsClosed() async throws {
            let rootURL = try makeTemporaryDirectory(name: "CatalogValidationSameRootReplacement")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            try write("original\n", to: targetURL)

            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let loadedRecord = await store.file(rootID: root.id, relativePath: "Target.swift")
            let originalRecord = try XCTUnwrap(loadedRecord)
            let replacementService = try await FileSystemService(path: rootURL.path)
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            let gate = MCPPathContractReleaseGate(name: "validated catalog result")
            addTeardownBlock {
                gate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(
                point: .catalogValidationResult,
                rootID: root.id
            ) {
                await gate.enterAndWait()
            }

            EditFlowPerf.resetDebugCaptureForTesting()
            switch EditFlowPerf.beginDebugCapture(label: "catalog-validation-replacement", maxSamples: 40) {
            case .started:
                break
            case .busy:
                return XCTFail("Catalog validation diagnostics capture should start")
            }
            var didFinishCapture = false
            defer {
                if !didFinishCapture {
                    _ = EditFlowPerf.debugCaptureSnapshot(finish: true)
                }
            }
            let correlation = try XCTUnwrap(EditFlowPerf.makeLifecycleCorrelationIfActive())
            let resolutionTask = Task {
                try await EditFlowPerf.currentLifecycleCorrelationTaskLocal.withValue(correlation) {
                    try await store.resolveExactExistingWorkspaceFile(
                        WorkspaceExactFileInput.parse(targetURL.path),
                        namespace: namespace
                    )
                }
            }
            let validationResultEntered = await gate.waitUntilEntered()
            XCTAssertTrue(validationResultEntered)
            let replacementLifetimeID = await store.replaceRootLifetimeAndServiceKeepingCatalogForTesting(
                rootID: root.id,
                service: replacementService
            )
            XCTAssertNotNil(replacementLifetimeID)
            gate.release()

            let resolution = try await resolutionTask.value
            guard case .issue(.unresolved) = resolution else {
                return XCTFail("Expected same-root-ID epoch replacement to invalidate the validated record")
            }
            let preservedRecord = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertEqual(preservedRecord?.id, originalRecord.id)

            let probeEvents = EditFlowPerf.debugCaptureSnapshot(finish: true).lifecycleEvents.filter {
                $0.eventName == "WorkspaceExactResolution.Checkpoint"
                    && $0.sanitizedDimensions.contains("purpose=qualifiedTargetValidation")
                    && (
                        $0.sanitizedDimensions.contains("status=bindingProbeBegan")
                            || $0.sanitizedDimensions.contains("status=bindingProbeEnded")
                    )
            }
            didFinishCapture = true
            XCTAssertEqual(probeEvents.count(where: {
                $0.sanitizedDimensions.contains("status=bindingProbeBegan")
            }), 1)
            let terminalEvents = probeEvents.filter {
                $0.sanitizedDimensions.contains("status=bindingProbeEnded")
            }
            XCTAssertEqual(terminalEvents.count, 1)
            XCTAssertTrue(terminalEvents.allSatisfy {
                $0.sanitizedDimensions.contains("outcome=unavailable")
            })
        }

        @MainActor
        func testCancellationAfterEligibilityBalancesBindingProbeDiagnostics() async throws {
            let rootURL = try makeTemporaryDirectory(name: "CancelledEligibilityDiagnostics")
            let targetURL = rootURL.appendingPathComponent("Missing.swift")
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            let gate = MCPPathContractReleaseGate(name: "cancelled exact eligibility")
            addTeardownBlock {
                gate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(
                point: .candidateEligibility,
                rootID: root.id
            ) {
                await gate.enterAndWaitIgnoringCancellationUntilRelease()
            }

            EditFlowPerf.resetDebugCaptureForTesting()
            switch EditFlowPerf.beginDebugCapture(label: "cancelled-eligibility-diagnostics", maxSamples: 40) {
            case .started:
                break
            case .busy:
                return XCTFail("Cancellation diagnostics capture should start")
            }
            var didFinishCapture = false
            defer {
                if !didFinishCapture {
                    _ = EditFlowPerf.debugCaptureSnapshot(finish: true)
                }
            }
            let correlation = try XCTUnwrap(EditFlowPerf.makeLifecycleCorrelationIfActive())
            let resolutionTask = Task {
                try await EditFlowPerf.currentLifecycleCorrelationTaskLocal.withValue(correlation) {
                    try await store.resolveExactExistingWorkspaceFile(
                        WorkspaceExactFileInput.parse(targetURL.path),
                        namespace: namespace
                    )
                }
            }
            let eligibilityEntered = await gate.waitUntilEntered()
            XCTAssertTrue(eligibilityEntered)
            resolutionTask.cancel()
            gate.release()

            do {
                _ = try await resolutionTask.value
                XCTFail("Expected exact resolution cancellation")
            } catch is CancellationError {}

            let probeEvents = EditFlowPerf.debugCaptureSnapshot(finish: true).lifecycleEvents.filter {
                $0.eventName == "WorkspaceExactResolution.Checkpoint"
                    && $0.sanitizedDimensions.contains("purpose=qualifiedTargetValidation")
                    && (
                        $0.sanitizedDimensions.contains("status=bindingProbeBegan")
                            || $0.sanitizedDimensions.contains("status=bindingProbeEnded")
                    )
            }
            didFinishCapture = true
            let beganEvents = probeEvents.filter {
                $0.sanitizedDimensions.contains("status=bindingProbeBegan")
            }
            let endedEvents = probeEvents.filter {
                $0.sanitizedDimensions.contains("status=bindingProbeEnded")
            }
            XCTAssertEqual(beganEvents.count, 1)
            XCTAssertEqual(endedEvents.count, beganEvents.count)
            XCTAssertTrue(endedEvents.allSatisfy {
                $0.sanitizedDimensions.contains("outcome=cancelled")
            })
        }

        func testUnloadReloadDuringEligibilityCannotMaterializeReplacementLifetime() async throws {
            let rootURL = try makeTemporaryDirectory(name: "EligibilityLifetime")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            let store = WorkspaceFileContextStore()
            let originalRoot = try await store.loadRoot(path: rootURL.path)
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            try write("replacement lifetime\n", to: targetURL)
            let gate = MCPPathContractReleaseGate(name: "exact candidate eligibility")
            addTeardownBlock {
                gate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(
                point: .candidateEligibility,
                rootID: originalRoot.id
            ) {
                await gate.enterAndWait()
            }

            let resolutionTask = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(targetURL.path),
                    namespace: namespace
                )
            }
            let entered = await gate.waitUntilEntered()
            XCTAssertTrue(entered)
            await store.unloadRoot(id: originalRoot.id)
            let replacementRoot = try await store.loadRoot(path: rootURL.path)
            gate.release()

            let resolution = try await resolutionTask.value
            guard case .issue(.unresolved) = resolution else {
                return XCTFail("Expected unavailable binding after eligibility raced replacement, got \(resolution)")
            }
            XCTAssertNotEqual(replacementRoot.id, originalRoot.id)
            let replacementFile = await store.file(rootID: replacementRoot.id, relativePath: "Target.swift")
            XCTAssertEqual(replacementFile?.rootID, replacementRoot.id)
        }

        func testRootDisappearanceDuringMissingFileCleanupFailsClosed() async throws {
            let rootURL = try makeTemporaryDirectory(name: "MissingCleanupLifetime")
            let targetURL = rootURL.appendingPathComponent("Missing.swift")
            let store = WorkspaceFileContextStore()
            let originalRoot = try await store.loadRoot(path: rootURL.path)
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            let gate = MCPPathContractReleaseGate(name: "exact missing-file cleanup")
            addTeardownBlock {
                gate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(
                point: .candidateMissingFilePrune,
                rootID: originalRoot.id
            ) {
                await gate.enterAndWait()
            }

            let resolutionTask = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(targetURL.path),
                    namespace: namespace
                )
            }
            let entered = await gate.waitUntilEntered()
            XCTAssertTrue(entered)
            await store.unloadRoot(id: originalRoot.id)
            gate.release()

            let resolution = try await resolutionTask.value
            guard case .issue(.unresolved) = resolution else {
                return XCTFail("Expected unavailable binding after root disappearance, got \(resolution)")
            }
            let staleCatalogRecord = await store.file(rootID: originalRoot.id, relativePath: "Missing.swift")
            XCTAssertNil(staleCatalogRecord)
        }

        func testCancellationDuringIgnoredExplicitRegistrationRollsBackAndRetryConverges() async throws {
            let rootURL = try makeTemporaryDirectory(name: "CancelledIgnoredExactMaterialization")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            try write("Target.swift\n", to: rootURL.appendingPathComponent(".gitignore"))
            try write("late ignored target\n", to: targetURL)

            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            let loadedService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(loadedService)
            let initialRecord = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNil(initialRecord)
            let initialRegistration = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(initialRegistration.pendingOwnerCount, 0)
            XCTAssertFalse(initialRegistration.hasCommittedOwner)
            XCTAssertNil(initialRegistration.visitedItem)
            XCTAssertFalse(initialRegistration.isVisited)
            XCTAssertFalse(initialRegistration.isRegistered)
            XCTAssertFalse(initialRegistration.watcherExemptsPath)

            let gate = MCPPathContractReleaseGate(name: "ignored explicit managed registration")
            addTeardownBlock {
                gate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(
                point: .explicitManagedRegistration,
                rootID: root.id
            ) {
                await gate.enterAndWaitIgnoringCancellationUntilRelease()
            }

            let resolutionTask = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(targetURL.path),
                    namespace: namespace
                )
            }
            let gateEntered = await gate.waitUntilEntered()
            XCTAssertTrue(gateEntered)
            let pendingRegistration = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(pendingRegistration.pendingOwnerCount, 1)
            XCTAssertFalse(pendingRegistration.hasCommittedOwner)
            XCTAssertEqual(pendingRegistration.visitedItem, false)
            XCTAssertTrue(pendingRegistration.isRegistered)
            XCTAssertTrue(pendingRegistration.watcherExemptsPath)
            let watcherFilteredWhilePending = await service.watcherFiltersIgnoredRegularFileEventForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertFalse(watcherFilteredWhilePending)

            resolutionTask.cancel()
            gate.release()

            do {
                _ = try await resolutionTask.value
                XCTFail("Expected exact materialization cancellation")
            } catch is CancellationError {}

            let publishedRecord = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNil(publishedRecord)
            let rolledBackRegistration = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(rolledBackRegistration.pendingOwnerCount, 0)
            XCTAssertFalse(rolledBackRegistration.hasCommittedOwner)
            XCTAssertNil(rolledBackRegistration.visitedItem)
            XCTAssertFalse(rolledBackRegistration.isVisited)
            XCTAssertFalse(rolledBackRegistration.isRegistered)
            XCTAssertFalse(rolledBackRegistration.watcherExemptsPath)
            let watcherFilteredAfterRollback = await service.watcherFiltersIgnoredRegularFileEventForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertTrue(watcherFilteredAfterRollback)

            _ = try await service.scanOneLevelAndDiff(relativeFolderPath: "")
            let reconciledRegistration = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertNil(reconciledRegistration.visitedItem)
            XCTAssertFalse(reconciledRegistration.isVisited)
            XCTAssertFalse(reconciledRegistration.isRegistered)
            XCTAssertFalse(reconciledRegistration.watcherExemptsPath)

            await store.clearExactFileCandidateProbeGateForTesting()
            let retryResolution = try await store.resolveExactExistingWorkspaceFile(
                WorkspaceExactFileInput.parse(targetURL.path),
                namespace: namespace
            )
            guard case let .matched(retryMatch) = retryResolution else {
                return XCTFail("Expected ignored target materialization retry, got \(retryResolution)")
            }
            XCTAssertEqual(retryMatch.file.standardizedFullPath, StandardizedPath.absolute(targetURL.path))
            let committedRegistration = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(committedRegistration.pendingOwnerCount, 0)
            XCTAssertTrue(committedRegistration.hasCommittedOwner)
            XCTAssertEqual(committedRegistration.visitedItem, false)
            XCTAssertTrue(committedRegistration.isVisited)
            XCTAssertTrue(committedRegistration.isRegistered)
            XCTAssertTrue(committedRegistration.watcherExemptsPath)
            let watcherFilteredAfterCommit = await service.watcherFiltersIgnoredRegularFileEventForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertFalse(watcherFilteredAfterCommit)
        }

        func testIgnoredExplicitRegistrationPreservesConcurrentCommittedOwner() async throws {
            let rootURL = try makeTemporaryDirectory(name: "ConcurrentIgnoredRegistration")
            try write("Target.swift\n", to: rootURL.appendingPathComponent(".gitignore"))
            try write("ignored target\n", to: rootURL.appendingPathComponent("Target.swift"))

            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let loadedService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(loadedService)
            let firstRegistration = await service.beginExplicitlyManagedRegularFileRegistration(
                relativePath: "Target.swift"
            )
            let secondRegistration = await service.beginExplicitlyManagedRegularFileRegistration(
                relativePath: "Target.swift"
            )
            let firstToken = try XCTUnwrap(firstRegistration.token)
            let secondToken = try XCTUnwrap(secondRegistration.token)
            XCTAssertNotEqual(firstToken, secondToken)

            let pendingSnapshot = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(pendingSnapshot.pendingOwnerCount, 2)
            XCTAssertFalse(pendingSnapshot.hasCommittedOwner)

            let firstCommitSucceeded = await service.commitExplicitlyManagedRegularFileRegistration(firstToken)
            let repeatedFirstRollbackSucceeded = await service.rollbackExplicitlyManagedRegularFileRegistration(firstToken)
            let secondRollbackSucceeded = await service.rollbackExplicitlyManagedRegularFileRegistration(secondToken)
            let repeatedSecondCommitSucceeded = await service.commitExplicitlyManagedRegularFileRegistration(secondToken)
            XCTAssertTrue(firstCommitSucceeded)
            XCTAssertFalse(repeatedFirstRollbackSucceeded)
            XCTAssertTrue(secondRollbackSucceeded)
            XCTAssertFalse(repeatedSecondCommitSucceeded)

            let settledSnapshot = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(settledSnapshot.pendingOwnerCount, 0)
            XCTAssertTrue(settledSnapshot.hasCommittedOwner)
            XCTAssertEqual(settledSnapshot.visitedItem, false)
            XCTAssertTrue(settledSnapshot.isRegistered)
            XCTAssertTrue(settledSnapshot.watcherExemptsPath)
        }

        func testPostWriteFailedEligibleSupersessionRestoresOlderIgnoredBaseline() async throws {
            let rootURL = try makeTemporaryDirectory(name: "FailedPostWriteEligibleRegistrationOverlap")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            let ignoreURL = rootURL.appendingPathComponent(".gitignore")
            try write("Target.swift\n", to: ignoreURL)
            try write("eligible after drift\n", to: targetURL)

            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let loadedService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(loadedService)

            let ignoredRegistration = await service.beginExplicitlyManagedRegularFileRegistration(
                relativePath: "Target.swift"
            )
            let ignoredToken = try XCTUnwrap(ignoredRegistration.token)
            guard case .ineligible(.ignored) = ignoredRegistration.eligibility else {
                return XCTFail("Expected the older registration to be ignored")
            }

            try FileManager.default.removeItem(at: ignoreURL)
            try await service.refreshIgnoreRules()
            let gate = MCPPathContractReleaseGate(name: "post-write eligible registration")
            addTeardownBlock {
                gate.release()
                await store.setPostWriteCatalogRegistrationDidBeginHandler(nil)
            }
            await store.setPostWriteCatalogRegistrationDidBeginHandler { gatedRootID, relativePath in
                guard gatedRootID == root.id, relativePath == "Target.swift" else { return }
                await gate.enterAndWait()
            }

            let failedMaterializationTask = Task {
                try await store.materializeCatalogFileAfterDiskWrite(
                    rootID: root.id,
                    relativePath: "Target.swift"
                )
            }
            let gateEntered = await gate.waitUntilEntered()
            XCTAssertTrue(gateEntered)

            let overlapping = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(overlapping.pendingOwnerCount, 2)
            XCTAssertFalse(overlapping.hasCommittedOwner)
            XCTAssertEqual(overlapping.visitedItem, false)
            XCTAssertTrue(overlapping.isVisited)
            XCTAssertTrue(overlapping.isRegistered)
            XCTAssertTrue(overlapping.watcherExemptsPath)

            await store.unloadRoot(id: root.id)
            gate.release()
            do {
                _ = try await failedMaterializationTask.value
                XCTFail("Expected stale post-write catalog materialization to fail")
            } catch let error as WorkspaceFileContextStoreError {
                XCTAssertEqual(error, .rootNotLoaded(root.id))
            }

            let afterEligibleRollback = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(afterEligibleRollback.pendingOwnerCount, 1)
            XCTAssertFalse(afterEligibleRollback.hasCommittedOwner)

            let ignoredRollbackSucceeded = await service.rollbackExplicitlyManagedRegularFileRegistration(
                ignoredToken
            )
            XCTAssertTrue(ignoredRollbackSucceeded)

            let settled = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(settled.pendingOwnerCount, 0)
            XCTAssertFalse(settled.hasCommittedOwner)
            XCTAssertNil(settled.visitedItem)
            XCTAssertFalse(settled.isVisited)
            XCTAssertFalse(settled.isRegistered)
            XCTAssertFalse(settled.watcherExemptsPath)
            let catalogRecord = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNil(catalogRecord)
        }

        func testPublishedGitArtifactCancellationAfterRegistrationRollsBackIgnoredState() async throws {
            let rootURL = try makeTemporaryDirectory(name: "CancelledPublishedGitArtifactRegistration")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            try write("Target.swift\n", to: rootURL.appendingPathComponent(".gitignore"))
            try write("ignored artifact\n", to: targetURL)

            let store = WorkspaceFileContextStore()
            let loadedRoot = try await store.loadRoot(path: rootURL.path, kind: .workspaceGitData)
            let loadedRootRef = await store.exactRootRef(path: rootURL.path, kind: .workspaceGitData)
            let root = try XCTUnwrap(loadedRootRef)
            let loadedService = await store.fileSystemServiceForTesting(rootID: loadedRoot.id)
            let service = try XCTUnwrap(loadedService)
            let artifact = GitDiffPublishedArtifact(
                kind: .map,
                absolutePath: targetURL.path,
                gitDataRelativePath: "Target.swift",
                clientAlias: nil,
                selectionDisposition: .primaryAutoSelect
            )
            let gate = MCPPathContractReleaseGate(name: "published Git artifact registration")
            addTeardownBlock {
                gate.release()
                await store.setPublishedGitArtifactIngressDidRegisterHandler(nil)
            }
            await store.setPublishedGitArtifactIngressDidRegisterHandler { gatedRootID, relativePath in
                guard gatedRootID == root.id, relativePath == "Target.swift" else { return }
                await gate.enterAndWaitIgnoringCancellationUntilRelease()
            }

            let ingressTask = Task {
                await store.ingressPublishedGitArtifacts(
                    WorkspacePublishedGitArtifactIngressRequest(root: root, artifacts: [artifact])
                )
            }
            let registrationDidBegin = await gate.waitUntilEntered()
            XCTAssertTrue(registrationDidBegin)
            let pending = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(pending.pendingOwnerCount, 1)
            XCTAssertFalse(pending.hasCommittedOwner)
            XCTAssertTrue(pending.isVisited)
            XCTAssertTrue(pending.isRegistered)
            XCTAssertTrue(pending.watcherExemptsPath)

            ingressTask.cancel()
            gate.release()

            let result = await ingressTask.value
            XCTAssertEqual(result.outcomes.map(\.status), [.staleRoot])
            let publishedRecord = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNil(publishedRecord)
            let settled = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(settled.pendingOwnerCount, 0)
            XCTAssertFalse(settled.hasCommittedOwner)
            XCTAssertNil(settled.visitedItem)
            XCTAssertFalse(settled.isVisited)
            XCTAssertFalse(settled.isRegistered)
            XCTAssertFalse(settled.watcherExemptsPath)
            let watcherFilteredAfterCancellation = await service.watcherFiltersIgnoredRegularFileEventForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertTrue(watcherFilteredAfterCancellation)
        }

        func testContextBuilderRegistrationRejectsSameRootIDLifetimeReplacement() async throws {
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            addTeardownBlock { fixture.cleanup() }
            let rootURL = try fixture.makeRepository(
                named: "repo",
                files: [
                    ".gitignore": "Target.swift\n",
                    "Target.swift": "ignored candidate\n"
                ]
            )
            let store = WorkspaceFileContextStore()
            let ownerID = UUID()
            addTeardownBlock { await store.releaseSessionWorktreeOwnership(ownerID: ownerID) }
            let preparation = try await store.prepareSessionWorktreeOwnership(
                ownerID: ownerID,
                bindingFingerprint: "context-builder-registration-replacement",
                physicalRootPaths: [rootURL.path]
            )
            let ownedRoots = try await store.commitSessionWorktreeOwnership(preparation)
            let ownedRoot = try XCTUnwrap(ownedRoots.first)
            let loadedRootRef = await store.exactRootRef(path: rootURL.path, kind: .sessionWorktree)
            let root = try XCTUnwrap(loadedRootRef)
            XCTAssertEqual(root.id, ownedRoot.rootID)
            let loadedOldService = await store.fileSystemServiceForTesting(rootID: root.id)
            let oldService = try XCTUnwrap(loadedOldService)
            let authorization = WorkspaceSessionRootAuthorization(
                sessionID: ownerID,
                ownershipGeneration: preparation.token.generation,
                root: root,
                lifetimeID: ownedRoot.lifetimeID
            )
            let gate = MCPPathContractReleaseGate(name: "Context Builder managed registration")
            addTeardownBlock {
                gate.release()
                await store.setContextBuilderSelectionCandidateDidRegisterHandler(nil)
            }
            await store.setContextBuilderSelectionCandidateDidRegisterHandler { gatedRootID, relativePath in
                guard gatedRootID == root.id, relativePath == "Target.swift" else { return }
                await gate.enterAndWait()
            }

            let resolutionTask = Task {
                try await store.resolveContextBuilderSelectionCandidate(
                    path: rootURL.appendingPathComponent("Target.swift").path,
                    authorization: authorization,
                    folderPolicy: .filesOnly
                )
            }
            let registrationDidBegin = await gate.waitUntilEntered()
            XCTAssertTrue(registrationDidBegin)
            let pending = await oldService.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(pending.pendingOwnerCount, 1)
            XCTAssertTrue(pending.isRegistered)
            XCTAssertTrue(pending.watcherExemptsPath)

            let replacementService = try await FileSystemService(path: rootURL.path)
            let replacementLifetimeID = await store.replaceRootLifetimeAndServiceKeepingCatalogForTesting(
                rootID: root.id,
                service: replacementService
            )
            XCTAssertNotNil(replacementLifetimeID)
            gate.release()

            let resolution = try await resolutionTask.value
            XCTAssertEqual(resolution, .staleAuthority(.lifetime))
            let publishedRecord = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNil(publishedRecord)
            let oldSettled = await oldService.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(oldSettled.pendingOwnerCount, 0)
            XCTAssertFalse(oldSettled.hasCommittedOwner)
            XCTAssertNil(oldSettled.visitedItem)
            XCTAssertFalse(oldSettled.isVisited)
            XCTAssertFalse(oldSettled.isRegistered)
            XCTAssertFalse(oldSettled.watcherExemptsPath)
            let oldWatcherFiltered = await oldService.watcherFiltersIgnoredRegularFileEventForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertTrue(oldWatcherFiltered)
            let replacementSettled = await replacementService.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(replacementSettled.pendingOwnerCount, 0)
            XCTAssertFalse(replacementSettled.hasCommittedOwner)
            XCTAssertNil(replacementSettled.visitedItem)
            XCTAssertFalse(replacementSettled.isVisited)
            XCTAssertFalse(replacementSettled.isRegistered)
            XCTAssertFalse(replacementSettled.watcherExemptsPath)
            let replacementWatcherFiltered = await replacementService.watcherFiltersIgnoredRegularFileEventForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertTrue(replacementWatcherFiltered)
        }

        func testIgnoredRegistrationRollbackPreservesNewerEligibleMaterializationAfterPolicyDrift() async throws {
            let rootURL = try makeTemporaryDirectory(name: "IgnoredEligibleRegistrationOverlap")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            let ignoreURL = rootURL.appendingPathComponent(".gitignore")
            try write("Target.swift\n", to: ignoreURL)
            try write("eligible after drift\n", to: targetURL)

            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            let loadedService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(loadedService)
            let gate = MCPPathContractReleaseGate(name: "ignored registration policy drift")
            addTeardownBlock {
                gate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(
                point: .explicitManagedRegistration,
                rootID: root.id
            ) {
                await gate.enterAndWaitIgnoringCancellationUntilRelease()
            }

            let staleResolutionTask = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(targetURL.path),
                    namespace: namespace
                )
            }
            let gateEntered = await gate.waitUntilEntered()
            XCTAssertTrue(gateEntered)
            let pendingIgnored = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(pendingIgnored.pendingOwnerCount, 1)
            let recordWhileIgnoredRegistrationIsPending = await store.file(
                rootID: root.id,
                relativePath: "Target.swift"
            )
            XCTAssertNil(recordWhileIgnoredRegistrationIsPending)

            await store.clearExactFileCandidateProbeGateForTesting()
            try FileManager.default.removeItem(at: ignoreURL)
            try await service.refreshIgnoreRules()
            let eligibleMaterialization = try await store.materializeCatalogFileAfterDiskWrite(
                rootID: root.id,
                relativePath: "Target.swift"
            )
            guard case let .materialized(eligibleFile) = eligibleMaterialization else {
                return XCTFail("Expected the newer eligible registration to materialize, got \(eligibleMaterialization)")
            }
            XCTAssertEqual(eligibleFile.standardizedFullPath, StandardizedPath.absolute(targetURL.path))

            staleResolutionTask.cancel()
            gate.release()
            do {
                _ = try await staleResolutionTask.value
                XCTFail("Expected the stale ignored registration to cancel")
            } catch is CancellationError {}

            let recordAfterStaleRollback = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertEqual(recordAfterStaleRollback?.id, eligibleFile.id)
            let settled = await service.explicitlyManagedIgnoredRegistrationSnapshotForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertEqual(settled.pendingOwnerCount, 0)
            XCTAssertEqual(settled.visitedItem, false)
            XCTAssertFalse(settled.isRegistered)
            XCTAssertFalse(settled.watcherExemptsPath)
            let watcherFilteredAfterPolicyDrift = await service.watcherFiltersIgnoredRegularFileEventForTesting(
                relativePath: "Target.swift"
            )
            XCTAssertFalse(watcherFilteredAfterPolicyDrift)

            try FileManager.default.removeItem(at: targetURL)
            let deletionDeltas = await store.reconcileLoadedRootCatalogWithDisk(rootID: root.id)
            XCTAssertTrue(deletionDeltas.contains(.fileRemoved("Target.swift")))
            let recordAfterDeletion = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNil(recordAfterDeletion)

            try write("retry after deletion\n", to: targetURL)
            let retryResolution = try await store.resolveExactExistingWorkspaceFile(
                WorkspaceExactFileInput.parse(targetURL.path),
                namespace: namespace
            )
            guard case let .matched(retryMatch) = retryResolution else {
                return XCTFail("Expected recreation to materialize after deletion, got \(retryResolution)")
            }
            XCTAssertEqual(retryMatch.file.standardizedFullPath, StandardizedPath.absolute(targetURL.path))
        }

        func testDirectoryClassificationReflectsPostPrunePathState() async throws {
            let rootURL = try makeTemporaryDirectory(name: "PostPruneDirectoryClassification")
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
            let createdDirectoryURL = rootURL.appendingPathComponent("CreatedDirectory", isDirectory: true)
            let removedDirectoryURL = rootURL.appendingPathComponent("RemovedDirectory", isDirectory: true)
            let creationGate = MCPPathContractReleaseGate(name: "missing path becomes directory")
            let removalGate = MCPPathContractReleaseGate(name: "directory becomes missing")
            addTeardownBlock {
                creationGate.release()
                removalGate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }

            await store.setExactFileSuspensionGateForTesting(
                point: .candidateMissingFilePrune,
                rootID: root.id
            ) {
                await creationGate.enterAndWait()
            }
            let creationResolutionTask = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(createdDirectoryURL.path),
                    namespace: namespace
                )
            }
            let creationProbeEntered = await creationGate.waitUntilEntered()
            XCTAssertTrue(creationProbeEntered)
            try FileManager.default.createDirectory(at: createdDirectoryURL, withIntermediateDirectories: true)
            creationGate.release()
            let creationResolution = try await creationResolutionTask.value
            guard case let .directory(match) = creationResolution else {
                return XCTFail("Expected the post-classification directory, got \(creationResolution)")
            }
            XCTAssertEqual(match.relativePath, "CreatedDirectory")

            await store.clearExactFileCandidateProbeGateForTesting()
            try FileManager.default.createDirectory(at: removedDirectoryURL, withIntermediateDirectories: true)
            await store.setExactFileSuspensionGateForTesting(
                point: .candidateMissingFilePrune,
                rootID: root.id
            ) {
                await removalGate.enterAndWait()
            }
            let removalResolutionTask = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(removedDirectoryURL.path),
                    namespace: namespace
                )
            }
            let removalProbeEntered = await removalGate.waitUntilEntered()
            XCTAssertTrue(removalProbeEntered)
            try FileManager.default.removeItem(at: removedDirectoryURL)
            removalGate.release()
            let removalResolution = try await removalResolutionTask.value
            guard case .claimedMissing = removalResolution else {
                return XCTFail("Expected the removed post-classification directory to be missing, got \(removalResolution)")
            }
        }

        func testRecreatedFileDuringMissingPruneRetainsCurrentCatalogRecord() async throws {
            let rootURL = try makeTemporaryDirectory(name: "RecreatedFileDuringPrune")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            try write("original\n", to: targetURL)

            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let originalRecord = await store.file(rootID: root.id, relativePath: "Target.swift")
            let expectedRecord = try XCTUnwrap(originalRecord)
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            try FileManager.default.removeItem(at: targetURL)
            let gate = MCPPathContractReleaseGate(name: "missing-file prune fence")
            addTeardownBlock {
                gate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(
                point: .missingFilePruneFence,
                rootID: root.id
            ) {
                await gate.enterAndWait()
            }

            let resolutionTask = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(targetURL.path),
                    namespace: namespace
                )
            }
            let entered = await gate.waitUntilEntered()
            XCTAssertTrue(entered)
            try write("recreated\n", to: targetURL)
            gate.release()

            let resolution = try await resolutionTask.value
            guard case .issue(.unresolved) = resolution else {
                return XCTFail("Expected recreated target to invalidate the stale missing classification")
            }
            let currentRecord = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertEqual(currentRecord?.id, expectedRecord.id)
            XCTAssertEqual(try String(contentsOf: targetURL, encoding: .utf8), "recreated\n")
        }

        func testExactMaterializationWaitsForSuccessorCleanupBeforePublishing() async throws {
            let rootURL = try makeTemporaryDirectory(name: "ChainedCodemapCleanup")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            try write("Target.swift\n", to: rootURL.appendingPathComponent(".repo_ignore"))
            try write("target\n", to: targetURL)
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            let first = MCPPathContractReleaseGate(name: "first CodeMap cleanup")
            let successor = MCPPathContractReleaseGate(name: "successor CodeMap cleanup")
            addTeardownBlock {
                first.release()
                successor.release()
            }
            let installedFirst = await store.installCodemapCleanupFlightForTesting(rootID: root.id) {
                await first.enterAndWait()
            }
            XCTAssertTrue(installedFirst)
            let task = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(targetURL.path), namespace: namespace
                )
            }
            defer { task.cancel() }
            try await MCPPathContractAsyncWait.waitUntil("first cleanup waiter registration", timeout: 10) {
                await store.codemapCleanupWaiterCountForTesting(rootID: root.id) == 1
            }
            let installedSuccessor = await store.installCodemapCleanupFlightForTesting(
                rootID: root.id, chainAfterExisting: true
            ) {
                await successor.enterAndWait()
            }
            XCTAssertTrue(installedSuccessor)
            first.release()
            try await MCPPathContractAsyncWait.waitUntil("successor cleanup waiter registration", timeout: 10) {
                await store.codemapCleanupWaiterCountForTesting(rootID: root.id) == 1
            }
            let before = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNil(before)
            successor.release()
            guard case let .matched(match) = try await task.value else {
                return XCTFail("Expected exact resolution after both cleanup flights drained")
            }
            XCTAssertEqual(match.file.standardizedFullPath, StandardizedPath.absolute(targetURL.path))
        }

        func testCancellationDuringCodemapCleanupSettlesAndAllowsSubsequentMaterialization() async throws {
            let rootURL = try makeTemporaryDirectory(name: "CancelledCodemapCleanup")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            let followupURL = rootURL.appendingPathComponent("Followup.swift")
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let namespace = await WorkspaceExactFileNamespace.identity(
                roots: store.rootRefs(scope: .visibleWorkspace)
            )
            try write("target\n", to: targetURL)
            let cleanupWaitGate = MCPPathContractReleaseGate(name: "exact cleanup wait boundary")
            let cleanupGate = MCPPathContractReleaseGate(name: "store-owned codemap cleanup")
            let cancellationCompletion = MCPPathContractReleaseGate(name: "cancelled materialization completion")
            let followupCompletion = MCPPathContractReleaseGate(name: "followup materialization completion")
            addTeardownBlock {
                cleanupWaitGate.release()
                cleanupGate.release()
                cancellationCompletion.release()
                followupCompletion.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(
                point: .codemapCleanupWait,
                rootID: root.id
            ) {
                await cleanupWaitGate.enterAndWaitIgnoringCancellationUntilRelease()
            }

            let resolutionTask = Task {
                try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(targetURL.path),
                    namespace: namespace
                )
            }
            let cleanupWaitEntered = await cleanupWaitGate.waitUntilEntered()
            XCTAssertTrue(cleanupWaitEntered)
            let installedCleanupFlight = await store.installCodemapCleanupFlightForTesting(
                rootID: root.id
            ) {
                await cleanupGate.enterAndWait()
            }
            XCTAssertTrue(installedCleanupFlight)
            let cleanupFlightEntered = await cleanupGate.waitUntilEntered()
            XCTAssertTrue(cleanupFlightEntered)
            cleanupWaitGate.release()
            try await MCPPathContractAsyncWait.waitUntil("exact cleanup waiter registration", timeout: 10) {
                await store.codemapCleanupWaiterCountForTesting(rootID: root.id) == 1
            }
            let eventsBeforeCancellation = await store.codemapGraphIndexBuildStoreEventsForTesting(
                rootID: root.id
            )
            let lastEventOrdinalBeforeCancellation = eventsBeforeCancellation.map(\.ordinal).max() ?? 0
            resolutionTask.cancel()
            let cancellationObserver = Task {
                let wasCancelled: Bool
                do {
                    _ = try await resolutionTask.value
                    wasCancelled = false
                } catch is CancellationError {
                    wasCancelled = true
                } catch {
                    XCTFail("Expected cancellation, got \(error)")
                    wasCancelled = false
                }
                await cancellationCompletion.enterAndWait()
                return wasCancelled
            }
            let cancellationSettled = await cancellationCompletion.waitUntilEntered()
            XCTAssertTrue(cancellationSettled)
            if !cancellationSettled {
                cleanupGate.release()
            }
            cancellationCompletion.release()
            let wasCancelled = await cancellationObserver.value
            XCTAssertTrue(wasCancelled)
            let retainedCleanupWaiterCount = await store.codemapCleanupWaiterCountForTesting(rootID: root.id)
            XCTAssertEqual(retainedCleanupWaiterCount, 0)
            let firstMaterializedRecord = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNotNil(firstMaterializedRecord)

            let eventsBeforeCleanupSettlement = await store.codemapGraphIndexBuildStoreEventsForTesting(
                rootID: root.id
            )
            let lastEventOrdinalBeforeCleanupSettlement = eventsBeforeCleanupSettlement.map(\.ordinal).max() ?? 0
            cleanupGate.release()
            XCTAssertGreaterThanOrEqual(lastEventOrdinalBeforeCleanupSettlement, lastEventOrdinalBeforeCancellation)
            try await MCPPathContractAsyncWait.waitUntil("cancelled materialization codemap reschedule", timeout: 10) {
                let events = await store.codemapGraphIndexBuildStoreEventsForTesting(rootID: root.id)
                return events.contains {
                    $0.ordinal > lastEventOrdinalBeforeCleanupSettlement && $0.kind == .scheduled
                }
            }
            try write("followup\n", to: followupURL)
            let followupTask = Task {
                let resolution = try await store.resolveExactExistingWorkspaceFile(
                    WorkspaceExactFileInput.parse(followupURL.path),
                    namespace: namespace
                )
                await followupCompletion.enterAndWait()
                return resolution
            }
            let followupSettled = await followupCompletion.waitUntilEntered()
            XCTAssertTrue(followupSettled)
            followupCompletion.release()
            let followupResolution = try await followupTask.value
            guard case let .matched(match) = followupResolution else {
                return XCTFail("Expected a subsequent materialization after cancellation settlement")
            }
            XCTAssertEqual(match.file.standardizedFullPath, StandardizedPath.absolute(followupURL.path))
        }

        func testApplyEditsResolveMutationTargetTimesOutWithoutCallerCancellationDuringCleanupWait() async throws {
            let rootURL = try makeTemporaryDirectory(name: "ApplyEditsResolveTimeoutDuringCleanupWait")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            try write("Target.swift\n", to: rootURL.appendingPathComponent(".repo_ignore"))
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let fileSystemService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(fileSystemService)
            try await service.updateRespectRepoIgnore(true)
            try await service.refreshIgnoreRules()
            try write("let value = 1\n", to: targetURL)
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
            let before = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNil(before)
            let clock = MCPExportWatchdogManualClock()
            let call = MCPDomainMutationCall(
                invocationID: UUID(),
                toolName: MCPWindowToolName.applyEdits,
                watchdogEnvironment: clock.environment
            )
            let cleanupWaitGate = MCPPathContractReleaseGate(name: "post-commit cleanup wait timeout gate")
            let cleanupGate = MCPPathContractReleaseGate(name: "gated cleanup flight during timeout")
            let targetTimeout: Duration = .seconds(5)
            addTeardownBlock {
                cleanupWaitGate.release()
                cleanupGate.release()
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(
                point: .codemapCleanupWait,
                rootID: root.id
            ) {
                await cleanupWaitGate.enterAndWaitIgnoringCancellationUntilRelease()
            }

            let resolutionTask = Task {
                try await MCPDomainMutationCall.$current.withValue(call) {
                    try await MCPApplyEditsToolProvider.resolveMutationTargetAfterFreshness(
                        WorkspaceExactFileInput.parse(targetURL.path),
                        namespace: namespace,
                        store: store,
                        timeout: targetTimeout
                    )
                }
            }
            let cleanupWaitEntered = await cleanupWaitGate.waitUntilEntered()
            XCTAssertTrue(cleanupWaitEntered)
            let installedCleanupFlight = await store.installCodemapCleanupFlightForTesting(rootID: root.id) {
                await cleanupGate.enterAndWaitIgnoringCancellationUntilRelease()
            }
            XCTAssertTrue(installedCleanupFlight)
            let cleanupFlightEntered = await cleanupGate.waitUntilEntered()
            XCTAssertTrue(cleanupFlightEntered)
            cleanupWaitGate.release()
            try await MCPPathContractAsyncWait.waitUntil("exact cleanup waiter registration", timeout: 10) {
                await store.codemapCleanupWaiterCountForTesting(rootID: root.id) == 1
            }
            try await clock.waitForSleeper(expected: targetTimeout)
            try await clock.advanceSleeper(expected: targetTimeout)

            do {
                _ = try await resolutionTask.value
                XCTFail("Expected WorkspaceSeededAuthorityWaitTimeout when cleanup stalls past timeout")
            } catch is WorkspaceSeededAuthorityWaitTimeout {
                // Expected retryable pre-write timeout.
            } catch {
                XCTFail("Expected WorkspaceSeededAuthorityWaitTimeout, got \(error)")
            }

            let waiterCountAfterTimeout = await store.codemapCleanupWaiterCountForTesting(rootID: root.id)
            XCTAssertEqual(waiterCountAfterTimeout, 0)
            let cleanupStillPending = await store.codemapCleanupIsPendingForTesting(rootID: root.id)
            XCTAssertTrue(cleanupStillPending)

            cleanupGate.release()
            try await MCPPathContractAsyncWait.waitUntil("cleanup drains after timeout", timeout: 10) {
                await !store.codemapCleanupIsPendingForTesting(rootID: root.id)
            }
            let retry = try await MCPApplyEditsToolProvider.resolveMutationTargetAfterFreshness(
                WorkspaceExactFileInput.parse(targetURL.path),
                namespace: namespace,
                store: store,
                timeout: .seconds(5)
            )
            guard case let .matched(match) = retry else {
                return XCTFail("Expected retry after cleanup drain to match, got \(retry)")
            }
            XCTAssertEqual(match.file.standardizedFullPath, StandardizedPath.absolute(targetURL.path))
        }

        func testApplyEditsRejectsTargetResolvedAfterDeadlineWhileTimerSleeps() async throws {
            let rootURL = try makeTemporaryDirectory(name: "ApplyEditsResolveAfterDeadline")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            try write("let value = 1\n", to: targetURL)
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
            let clock = MCPExportWatchdogManualClock()
            let call = MCPDomainMutationCall(
                invocationID: UUID(),
                toolName: MCPWindowToolName.applyEdits,
                watchdogEnvironment: clock.environment
            )
            let validationGate = MCPPathContractReleaseGate(name: "tracked target validation")
            defer { validationGate.release() }
            addTeardownBlock {
                await store.clearExactFileCandidateProbeGateForTesting()
            }
            await store.setExactFileSuspensionGateForTesting(point: .catalogValidationResult, rootID: root.id) {
                await validationGate.enterAndWaitIgnoringCancellationUntilRelease()
            }

            let targetTimeout: Duration = .seconds(5)
            let resolutionTask = Task {
                try await MCPDomainMutationCall.$current.withValue(call) {
                    try await MCPApplyEditsToolProvider.resolveMutationTargetAfterFreshness(
                        WorkspaceExactFileInput.parse(targetURL.path),
                        namespace: namespace,
                        store: store,
                        timeout: targetTimeout
                    )
                }
            }
            guard await validationGate.waitUntilEntered() else {
                resolutionTask.cancel()
                return XCTFail("Expected tracked target validation before advancing the clock")
            }
            try await clock.waitForSleeper(expected: targetTimeout)
            try await clock.advanceWithoutWakingSleepers(by: targetTimeout)
            validationGate.release()

            do {
                let result = try await resolutionTask.value
                XCTFail("Expected WorkspaceSeededAuthorityWaitTimeout, got \(result)")
            } catch is WorkspaceSeededAuthorityWaitTimeout {
                // Expected even when the timer is still asleep at resolver completion.
            } catch {
                XCTFail("Expected WorkspaceSeededAuthorityWaitTimeout, got \(error)")
            }
        }

        func testApplyEditsResolveMutationTargetDistinguishesCallerCancellationFromTimeout() async throws {
            let rootURL = try makeTemporaryDirectory(name: "ApplyEditsResolveCancelVsTimeout")
            let targetURL = rootURL.appendingPathComponent("Target.swift")
            try write("Target.swift\n", to: rootURL.appendingPathComponent(".repo_ignore"))
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let fileSystemService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(fileSystemService)
            try await service.updateRespectRepoIgnore(true)
            try await service.refreshIgnoreRules()
            try write("let value = 1\n", to: targetURL)
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
            let before = await store.file(rootID: root.id, relativePath: "Target.swift")
            XCTAssertNil(before)
            let clock = MCPExportWatchdogManualClock()
            let call = MCPDomainMutationCall(
                invocationID: UUID(),
                toolName: MCPWindowToolName.applyEdits,
                watchdogEnvironment: clock.environment
            )
            let cleanupGate = MCPPathContractReleaseGate(name: "gated cleanup flight during caller cancel")
            addTeardownBlock {
                cleanupGate.release()
            }
            let installed = await store.installCodemapCleanupFlightForTesting(rootID: root.id) {
                await cleanupGate.enterAndWaitIgnoringCancellationUntilRelease()
            }
            XCTAssertTrue(installed)
            let cleanupEntered = await cleanupGate.waitUntilEntered()
            XCTAssertTrue(cleanupEntered)

            let resolutionTask = Task {
                try await MCPDomainMutationCall.$current.withValue(call) {
                    try await MCPApplyEditsToolProvider.resolveMutationTargetAfterFreshness(
                        WorkspaceExactFileInput.parse(targetURL.path),
                        namespace: namespace,
                        store: store,
                        timeout: .seconds(30)
                    )
                }
            }
            try await MCPPathContractAsyncWait.waitUntil("cleanup waiter registration", timeout: 10) {
                await store.codemapCleanupWaiterCountForTesting(rootID: root.id) == 1
            }
            resolutionTask.cancel()
            do {
                _ = try await resolutionTask.value
                XCTFail("Expected CancellationError")
            } catch is CancellationError {
                // Expected cancellation, not timeout.
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }
            let fenceHeld = await store.codemapRootMutationFenceIsHeldForTesting(rootID: root.id)
            XCTAssertFalse(fenceHeld)
            let waiterCount = await store.codemapCleanupWaiterCountForTesting(rootID: root.id)
            XCTAssertEqual(waiterCount, 0)
            cleanupGate.release()
        }

        func testMissingFilePruneFenceCancelsWhileCodemapPathInvalidationIsGated() async throws {
            let rootURL = try makeTemporaryDirectory(name: "MissingFilePruneFenceCancellation")
            let targetURL = rootURL.appendingPathComponent("Deleted.swift")
            try write("let gone = 1\n", to: targetURL)
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: rootURL.path)
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
            let initial = try await store.resolveExactExistingWorkspaceFile(
                WorkspaceExactFileInput.parse(targetURL.path),
                namespace: namespace
            )
            guard case .matched = initial else {
                return XCTFail("Expected initial file to be cataloged, got \(initial)")
            }
            try FileManager.default.removeItem(at: targetURL)

            let stageGate = MCPPathContractReleaseGate(name: "gated codemap path invalidation flight")
            addTeardownBlock {
                stageGate.release()
                await store.setCodemapPathInvalidationStageHandlerForTesting(nil)
            }
            await store.setCodemapPathInvalidationStageHandlerForTesting { _, _, stage in
                guard stage == .rootMutationFence else { return }
                await stageGate.enterAndWaitIgnoringCancellationUntilRelease()
            }

            let pruneTask = Task {
                try await store.fenceAndPruneCatalogFileMissingOnDisk(
                    rootID: root.id,
                    relativePath: "Deleted.swift",
                    publishDelta: true
                )
            }
            let stageEntered = await stageGate.waitUntilEntered()
            XCTAssertTrue(stageEntered)
            try await MCPPathContractAsyncWait.waitUntil("path invalidation waiter registration", timeout: 10) {
                await store.codemapPathInvalidationWaiterCountForTesting(rootID: root.id) == 1
            }

            pruneTask.cancel()
            do {
                _ = try await pruneTask.value
                XCTFail("Expected CancellationError while path invalidation flight is gated")
            } catch is CancellationError {
                // Expected immediate cancellation unwind before stageGate is released.
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }

            let fenceCountAfterCancel = await store.codemapPathFenceCountForTesting(
                rootID: root.id,
                relativePath: "Deleted.swift"
            )
            XCTAssertEqual(fenceCountAfterCancel, 0)
            let waiterCountAfterCancel = await store.codemapPathInvalidationWaiterCountForTesting(rootID: root.id)
            XCTAssertEqual(waiterCountAfterCancel, 0)

            stageGate.release()
        }
    #endif

    func testQualifiedMultiRootTokensReplayOnlyToAddressedRecordAndFailClosedAcrossRootLifetime() async throws {
        let parent = try makeTemporaryDirectory(name: "QualifiedReplayIdentity")
        let rootA = parent.appendingPathComponent("A", isDirectory: true)
        let rootB = parent.appendingPathComponent("B", isDirectory: true)
        let fileA = rootA.appendingPathComponent("Target.swift")
        let fileB = rootB.appendingPathComponent("Target.swift")
        try write("addressed token\n", to: fileA)
        try write("peer token\n", to: fileB)

        let store = WorkspaceFileContextStore()
        let recordA = try await store.loadRoot(path: rootA.path)
        _ = try await store.loadRoot(path: rootB.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)

        let absoluteResolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(fileA.path),
            namespace: namespace
        )
        guard case let .matched(absoluteMatch) = absoluteResolution else {
            return XCTFail("Expected the absolute target")
        }
        guard case let .explicitRoot(alias, relativePath) = try WorkspaceExactFileInput.parse(
            absoluteMatch.canonicalPath
        ) else {
            return XCTFail("Expected a binding-explicit canonical token")
        }
        XCTAssertEqual(relativePath, "Target.swift")

        let explicitResolution = try await store.resolveExactExistingWorkspaceFile(
            .explicitRoot(alias: alias, relativePath: relativePath),
            namespace: namespace
        )
        guard case let .matched(explicitMatch) = explicitResolution else {
            return XCTFail("Expected the explicit token to replay")
        }
        XCTAssertEqual(explicitMatch.file.id, absoluteMatch.file.id)
        XCTAssertEqual(explicitMatch.canonicalPath, absoluteMatch.canonicalPath)

        let host = WorkspaceFileEditHost(store: store, target: .existing(explicitMatch.file))
        _ = try await ApplyEditsService(engine: .default, host: host).run(
            ApplyEditsRequest(
                path: absoluteMatch.canonicalPath,
                mode: .single(search: "addressed", replace: "edited", replaceAll: false),
                verbose: true
            )
        )
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "edited token\n")
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), "peer token\n")

        await store.unloadRoot(id: recordA.id)
        let unloadedNamespace = await WorkspaceExactFileNamespace.identity(
            roots: store.rootRefs(scope: .visibleWorkspace)
        )
        let unloadedReplay = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(absoluteMatch.canonicalPath),
            namespace: unloadedNamespace
        )
        if case let .matched(unloadedMatch) = unloadedReplay {
            XCTFail("An unloaded qualified token selected record \(unloadedMatch.file.id)")
        }

        let replacementA = try await store.loadRoot(path: rootA.path)
        XCTAssertNotEqual(replacementA.id, recordA.id)
        let replacementNamespace = await WorkspaceExactFileNamespace.identity(
            roots: store.rootRefs(scope: .visibleWorkspace)
        )
        let staleReplay = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(absoluteMatch.canonicalPath),
            namespace: replacementNamespace
        )
        if case let .matched(staleMatch) = staleReplay {
            XCTFail("A stale qualified token selected record \(staleMatch.file.id)")
        }
    }

    func testQualifiedSingleBindingAliasLookingPathUsesExplicitToken() async throws {
        let parent = try makeTemporaryDirectory(name: "QualifiedAliasLookingPath")
        let root = parent.appendingPathComponent("mimic", isDirectory: true)
        let nested = root.appendingPathComponent("mimic/session.py")
        try write("nested token\n", to: nested)

        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        let resolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(nested.path),
            namespace: namespace
        )
        guard case let .matched(match) = resolution else {
            return XCTFail("Expected the qualified nested target")
        }
        guard case .explicitRoot = try WorkspaceExactFileInput.parse(match.canonicalPath) else {
            return XCTFail("Expected an explicit token for an alias-looking relative component")
        }
        let replay = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(match.canonicalPath),
            namespace: namespace
        )
        guard case let .matched(replayMatch) = replay else {
            return XCTFail("Expected the alias-looking token to replay")
        }
        XCTAssertEqual(replayMatch.file.id, match.file.id)
    }

    func testReadDisplayPathAppliesEditsAcrossLiteralAndRootCollisionFiles() async throws {
        let cases: [(
            label: String,
            requestPath: String,
            expectedExactCanonical: String?,
            expectedCanonicalSuffix: String?,
            searchToken: String,
            expectedRootContent: String,
            expectedNestedContent: String
        )] = [
            (
                label: "literal nested collision file",
                requestPath: "mimic/session.py",
                expectedExactCanonical: nil,
                expectedCanonicalSuffix: "//mimic/session.py",
                searchToken: "nested",
                expectedRootContent: "root token\n",
                expectedNestedContent: "edited token\n"
            ),
            (
                label: "root file beside literal collision",
                requestPath: "session.py",
                expectedExactCanonical: "session.py",
                expectedCanonicalSuffix: nil,
                searchToken: "root",
                expectedRootContent: "edited token\n",
                expectedNestedContent: "nested token\n"
            )
        ]

        for scenario in cases {
            let parent = try makeTemporaryDirectory(name: "LiteralCollision")
            let root = parent.appendingPathComponent("mimic", isDirectory: true)
            let rootFile = root.appendingPathComponent("session.py")
            let nestedFile = root.appendingPathComponent("mimic/session.py")
            try write("root token\n", to: rootFile)
            try write("nested token\n", to: nestedFile)

            let store = WorkspaceFileContextStore()
            _ = try await store.loadRoot(path: root.path)
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let namespace = WorkspaceLookupContext.visibleWorkspace.exactFileNamespace(storeRoots: roots)
            let readableService = WorkspaceReadableFileService(store: store)

            let resolution = try await readableService.resolveReadFileRequest(
                WorkspaceExactFileInput.parse(scenario.requestPath),
                rootScope: .visibleWorkspace,
                rootRefs: roots,
                namespace: namespace
            )
            guard case let .workspace(match) = resolution else {
                XCTFail("Expected workspace match (\(scenario.label))")
                continue
            }
            if let expectedExact = scenario.expectedExactCanonical {
                XCTAssertEqual(match.canonicalPath, expectedExact, scenario.label)
            }
            if let expectedSuffix = scenario.expectedCanonicalSuffix {
                XCTAssertTrue(match.canonicalPath.hasSuffix(expectedSuffix), scenario.label)
            }
            let applyResolution = try await store.resolveExactExistingWorkspaceFile(
                WorkspaceExactFileInput.parse(match.canonicalPath),
                namespace: namespace
            )
            guard case let .matched(applyMatch) = applyResolution else {
                XCTFail("Expected the read path to resolve for apply_edits (\(scenario.label))")
                continue
            }
            XCTAssertEqual(applyMatch.file.id, match.file.id, scenario.label)

            let host = WorkspaceFileEditHost(
                store: store,
                target: .existing(applyMatch.file),
                lookupRootScope: .visibleWorkspace,
                createPathResolutionPolicy: .canonicalAliasFirst
            )
            let result = try await ApplyEditsService(engine: .default, host: host).run(
                ApplyEditsRequest(
                    path: match.canonicalPath,
                    mode: .single(search: scenario.searchToken, replace: "edited", replaceAll: false),
                    verbose: true
                )
            )

            XCTAssertEqual(result.status, .success, scenario.label)
            XCTAssertEqual(try String(contentsOf: rootFile, encoding: .utf8), scenario.expectedRootContent, scenario.label)
            XCTAssertEqual(try String(contentsOf: nestedFile, encoding: .utf8), scenario.expectedNestedContent, scenario.label)
        }
    }

    func testIgnoredLiteralCollisionDoesNotFallThroughToAlias() async throws {
        let parent = try makeTemporaryDirectory(name: "IgnoredLiteralCollision")
        let root = parent.appendingPathComponent("mimic", isDirectory: true)
        let rootFile = root.appendingPathComponent("session.py")
        let ignoredLiteral = root.appendingPathComponent("mimic/session.py")
        try write("mimic/session.py\n", to: root.appendingPathComponent(".gitignore"))
        try write("alias target\n", to: rootFile)
        try write("literal target\n", to: ignoredLiteral)

        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        let resolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse("mimic/session.py"),
            namespace: namespace
        )
        guard case let .matched(match) = resolution else {
            return XCTFail("Expected the ignored literal file")
        }
        XCTAssertEqual(match.file.standardizedFullPath, StandardizedPath.absolute(ignoredLiteral.path))
        XCTAssertTrue(match.canonicalPath.hasSuffix("//mimic/session.py"))

        let applyResolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(match.canonicalPath),
            namespace: namespace
        )
        guard case let .matched(applyMatch) = applyResolution else {
            return XCTFail("Expected the ignored read path to resolve for apply_edits")
        }
        XCTAssertEqual(applyMatch.file.id, match.file.id)

        try FileManager.default.removeItem(at: ignoredLiteral)
        let missingResolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(match.canonicalPath),
            namespace: namespace
        )
        XCTAssertEqual(missingResolution, .claimedMissing)
        XCTAssertEqual(try String(contentsOf: rootFile, encoding: .utf8), "alias target\n")
    }

    func testLiteralDirectoryDoesNotFallThroughToAliasFile() async throws {
        let parent = try makeTemporaryDirectory(name: "LiteralDirectoryCollision")
        let root = parent.appendingPathComponent("mimic", isDirectory: true)
        let rootFile = root.appendingPathComponent("session.py")
        let literalDirectory = root.appendingPathComponent("mimic/session.py", isDirectory: true)
        try write("alias target\n", to: rootFile)
        try FileManager.default.createDirectory(at: literalDirectory, withIntermediateDirectories: true)

        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        let readable = try await WorkspaceReadableFileService(store: store).resolveReadFileRequest(
            WorkspaceExactFileInput.parse("mimic/session.py"),
            rootScope: .visibleWorkspace,
            rootRefs: roots,
            namespace: namespace
        )
        guard case .folder = readable else {
            return XCTFail("Expected the literal directory to terminate alias lookup")
        }

        do {
            _ = try await WorkspaceFileMutationService(store: store).resolveExactExistingFileForMutation(
                "mimic/session.py",
                rootScope: .visibleWorkspace
            )
            XCTFail("Expected apply resolution to reject the literal directory")
        } catch {
            XCTAssertEqual(try String(contentsOf: rootFile, encoding: .utf8), "alias target\n")
        }
    }

    func testExplicitCanonicalAliasRoundTripsAcrossDisplayAliasCollisions() async throws {
        let parent = try makeTemporaryDirectory(name: "ExactAliasCollision")
        let rootURLs = ["lookup-a", "lookup-b", "lookup-c"].map {
            parent.appendingPathComponent($0, isDirectory: true)
        }
        for (index, rootURL) in rootURLs.enumerated() {
            try write("root \(index)\n", to: rootURL.appendingPathComponent("shared.txt"))
        }

        let store = WorkspaceFileContextStore()
        for rootURL in rootURLs {
            _ = try await store.loadRoot(path: rootURL.path)
        }
        let lookupRoots = await store.rootRefs(scope: .visibleWorkspace)
            .sorted { $0.standardizedFullPath < $1.standardizedFullPath }
        let clientRoots = [
            WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/Docs"),
            WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/tmp/Project"),
            WorkspaceRootRef(id: UUID(), name: "Docs", fullPath: "/else/Docs")
        ]
        let namespace = WorkspaceExactFileNamespace(
            rootBindings: zip(lookupRoots, clientRoots).map { lookupRoot, clientRoot in
                WorkspaceExactFileNamespace.RootBinding(
                    lookupRoot: lookupRoot,
                    lookupRole: .projectedPhysical,
                    clientRoots: [clientRoot],
                    preferredClientRoot: clientRoot
                )
            }
        )
        let firstFile = rootURLs.sorted { $0.path < $1.path }[0].appendingPathComponent("shared.txt")
        let resolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(firstFile.path),
            namespace: namespace
        )
        guard case let .matched(match) = resolution else {
            return XCTFail("Expected the first colliding root file")
        }
        XCTAssertTrue(match.canonicalPath.hasSuffix("//shared.txt"))

        let roundTrip = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(match.canonicalPath),
            namespace: namespace
        )
        guard case let .matched(roundTripMatch) = roundTrip else {
            return XCTFail("Expected the namespace-owned alias to round-trip")
        }
        XCTAssertEqual(roundTripMatch.file.id, match.file.id)
    }

    func testHiddenDuplicateRequiresExplicitCanonicalPath() async throws {
        let parent = try makeTemporaryDirectory(name: "HiddenDuplicate")
        let firstRoot = parent.appendingPathComponent("alpha", isDirectory: true)
        let secondRoot = parent.appendingPathComponent("beta", isDirectory: true)
        let firstFile = firstRoot.appendingPathComponent("shared.txt")
        let secondFile = secondRoot.appendingPathComponent("shared.txt")
        try write("first\n", to: firstFile)
        try write("shared.txt\n", to: secondRoot.appendingPathComponent(".gitignore"))
        try write("second\n", to: secondFile)

        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: firstRoot.path)
        _ = try await store.loadRoot(path: secondRoot.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        let resolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(firstFile.path),
            namespace: namespace
        )
        guard case let .matched(match) = resolution else {
            return XCTFail("Expected the first duplicate")
        }
        XCTAssertTrue(match.canonicalPath.hasSuffix("//shared.txt"))

        let roundTrip = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(match.canonicalPath),
            namespace: namespace
        )
        guard case let .matched(roundTripMatch) = roundTrip else {
            return XCTFail("Expected the explicit canonical path to round-trip")
        }
        XCTAssertEqual(roundTripMatch.file.id, match.file.id)
    }

    func testNestedUnavailableWorktreeDoesNotResolveCanonicalAncestorFile() async throws {
        let parent = try makeTemporaryDirectory(name: "NestedUnavailableWorktree")
        let canonicalRootURL = parent.appendingPathComponent("repo", isDirectory: true)
        let logicalRootURL = canonicalRootURL.appendingPathComponent("project", isDirectory: true)
        let unavailablePhysicalURL = parent.appendingPathComponent("missing-worktree", isDirectory: true)
        let logicalFile = logicalRootURL.appendingPathComponent("Sources/App.swift")
        try write("base token\n", to: logicalFile)

        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: canonicalRootURL.path)
        let loadedRoots = await store.rootRefs(scope: .allLoaded)
        let canonicalRoot = try XCTUnwrap(loadedRoots.first)
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: logicalRootURL.path)
        let unavailablePhysical = WorkspaceRootRef(
            id: UUID(),
            name: "Project",
            fullPath: unavailablePhysicalURL.path
        )
        let binding = AgentSessionWorktreeBinding(
            id: "binding-unavailable",
            repositoryID: "repo-unavailable",
            repoKey: "repo-key",
            logicalRootPath: logicalRoot.fullPath,
            logicalRootName: logicalRoot.name,
            worktreeID: "worktree-unavailable",
            worktreeRootPath: unavailablePhysical.fullPath,
            source: "test"
        )
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [
                .init(logicalRoot: logicalRoot, physicalRoot: unavailablePhysical, binding: binding)
            ],
            visibleLogicalRoots: [canonicalRoot, logicalRoot]
        )
        let lookupContext = WorkspaceLookupContext(
            rootScope: projection.lookupRootScope,
            bindingProjection: projection
        )
        let namespace = lookupContext.exactFileNamespace(storeRoots: [canonicalRoot])
        let resolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(logicalFile.path),
            namespace: namespace
        )

        XCTAssertEqual(resolution, .issue(.unresolved(input: logicalFile.path)))
        let readableService = WorkspaceReadableFileService(store: store, homeDirectoryURL: canonicalRootURL)
        let folderResolution = try await readableService.resolveReadFileRequest(
            WorkspaceExactFileInput.parse(logicalRootURL.appendingPathComponent("Sources").path),
            rootScope: lookupContext.rootScope,
            rootRefs: [canonicalRoot],
            namespace: namespace
        )
        guard case let .issue(.unresolved(input)) = folderResolution else {
            return XCTFail("Expected unavailable projected folder to fail closed")
        }
        XCTAssertEqual(input, logicalRootURL.appendingPathComponent("Sources").path)
        let fileResolution = try await readableService.resolveReadFileRequest(
            WorkspaceExactFileInput.parse(logicalFile.path),
            rootScope: lookupContext.rootScope,
            rootRefs: [canonicalRoot],
            namespace: namespace
        )
        guard case let .issue(.unresolved(input)) = fileResolution else {
            return XCTFail("Expected unavailable projected file to avoid external fallback")
        }
        XCTAssertEqual(input, logicalFile.path)
        XCTAssertEqual(try String(contentsOf: logicalFile, encoding: .utf8), "base token\n")
    }

    func testUnavailableWorktreeBlocksRelativeUniquenessBesideAvailableMatch() async throws {
        let parent = try makeTemporaryDirectory(name: "UnavailableWorktreeRelativeCollision")
        let canonicalRootURL = parent.appendingPathComponent("repo", isDirectory: true)
        let unavailablePhysicalURL = parent.appendingPathComponent("missing-worktree", isDirectory: true)
        let canonicalFile = canonicalRootURL.appendingPathComponent("Sources/App.swift")
        try write("base token\n", to: canonicalFile)

        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: canonicalRootURL.path)
        let loadedRoots = await store.rootRefs(scope: .allLoaded)
        let canonicalRoot = try XCTUnwrap(loadedRoots.first)
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: "/logical/project")
        let unavailablePhysical = WorkspaceRootRef(
            id: UUID(),
            name: "Project",
            fullPath: unavailablePhysicalURL.path
        )
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [
                .init(
                    logicalRoot: logicalRoot,
                    physicalRoot: unavailablePhysical,
                    binding: AgentSessionWorktreeBinding(
                        id: "binding-unavailable-collision",
                        repositoryID: "repo-unavailable-collision",
                        repoKey: "repo-key",
                        logicalRootPath: logicalRoot.fullPath,
                        logicalRootName: logicalRoot.name,
                        worktreeID: "worktree-unavailable-collision",
                        worktreeRootPath: unavailablePhysical.fullPath,
                        source: "test"
                    )
                )
            ],
            visibleLogicalRoots: [canonicalRoot, logicalRoot]
        )
        let namespace = WorkspaceLookupContext(
            rootScope: projection.lookupRootScope,
            bindingProjection: projection
        ).exactFileNamespace(storeRoots: [canonicalRoot])

        let relativeResolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse("Sources/App.swift"),
            namespace: namespace
        )
        XCTAssertEqual(relativeResolution, .issue(.unresolved(input: "Sources/App.swift")))

        let absoluteResolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(canonicalFile.path),
            namespace: namespace
        )
        guard case let .matched(match) = absoluteResolution else {
            return XCTFail("Expected the absolute canonical file to remain addressable")
        }
        XCTAssertTrue(match.canonicalPath.hasSuffix("//Sources/App.swift"))
    }

    func testNestedBoundLogicalAbsolutePathResolvesWorktree() async throws {
        let parent = try makeTemporaryDirectory(name: "NestedBoundLogicalRoot")
        let canonicalRootURL = parent.appendingPathComponent("repo", isDirectory: true)
        let logicalRootURL = canonicalRootURL.appendingPathComponent("project", isDirectory: true)
        let physicalRootURL = parent.appendingPathComponent("worktree", isDirectory: true)
        let logicalFile = logicalRootURL.appendingPathComponent("Sources/App.swift")
        let physicalFile = physicalRootURL.appendingPathComponent("Sources/App.swift")
        try write("base token\n", to: logicalFile)
        try write("worktree token\n", to: physicalFile)

        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: canonicalRootURL.path)
        _ = try await store.loadRoot(path: physicalRootURL.path)
        let loadedRoots = await store.rootRefs(scope: .allLoaded)
        let canonicalRoot = try XCTUnwrap(loadedRoots.first {
            $0.standardizedFullPath == StandardizedPath.absolute(canonicalRootURL.path)
        })
        let physicalRoot = try XCTUnwrap(loadedRoots.first {
            $0.standardizedFullPath == StandardizedPath.absolute(physicalRootURL.path)
        })
        let logicalRoot = WorkspaceRootRef(id: UUID(), name: "Project", fullPath: logicalRootURL.path)
        let binding = AgentSessionWorktreeBinding(
            id: "binding-nested",
            repositoryID: "repo-nested",
            repoKey: "repo-key",
            logicalRootPath: logicalRoot.fullPath,
            logicalRootName: logicalRoot.name,
            worktreeID: "worktree-nested",
            worktreeRootPath: physicalRoot.fullPath,
            source: "test"
        )
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: [.init(logicalRoot: logicalRoot, physicalRoot: physicalRoot, binding: binding)],
            visibleLogicalRoots: [canonicalRoot, logicalRoot]
        )
        let lookupContext = WorkspaceLookupContext(
            rootScope: projection.lookupRootScope,
            bindingProjection: projection
        )
        let namespace = lookupContext.exactFileNamespace(storeRoots: loadedRoots)
        let folderResolution = try await WorkspaceReadableFileService(store: store).resolveReadFileRequest(
            WorkspaceExactFileInput.parse(logicalRootURL.appendingPathComponent("Sources").path),
            rootScope: lookupContext.rootScope,
            rootRefs: loadedRoots,
            namespace: namespace
        )
        guard case .folder = folderResolution else {
            return XCTFail("Expected the logical folder to resolve through the physical worktree")
        }
        let resolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(logicalFile.path),
            namespace: namespace
        )
        guard case let .matched(match) = resolution else {
            return XCTFail("Expected the nested logical path to resolve into the worktree")
        }
        XCTAssertEqual(match.file.standardizedFullPath, StandardizedPath.absolute(physicalFile.path))

        let roundTrip = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(match.canonicalPath),
            namespace: namespace
        )
        guard case let .matched(roundTripMatch) = roundTrip else {
            return XCTFail("Expected the worktree read path to resolve for apply_edits")
        }
        XCTAssertEqual(roundTripMatch.file.id, match.file.id)
        let host = WorkspaceFileEditHost(store: store, target: .existing(roundTripMatch.file))
        _ = try await ApplyEditsService(engine: .default, host: host).run(
            ApplyEditsRequest(
                path: match.canonicalPath,
                mode: .single(search: "worktree", replace: "edited", replaceAll: false),
                verbose: true
            )
        )
        XCTAssertEqual(try String(contentsOf: logicalFile, encoding: .utf8), "base token\n")
        XCTAssertEqual(try String(contentsOf: physicalFile, encoding: .utf8), "edited token\n")
    }

    func testCanonicalPathRoundTripsLeadingWhitespaceRelativePath() async throws {
        let root = try makeTemporaryDirectory(name: "LeadingWhitespaceRelativePath")
        let fileURL = root.appendingPathComponent(" Target.swift")
        try write("whitespace token\n", to: fileURL)
        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        let resolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(fileURL.path),
            namespace: namespace
        )
        guard case let .matched(match) = resolution else {
            return XCTFail("Expected the whitespace-leading workspace file, got \(resolution)")
        }
        XCTAssertEqual(match.canonicalPath, " Target.swift")

        let roundTrip = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse(match.canonicalPath),
            namespace: namespace
        )
        guard case let .matched(roundTripMatch) = roundTrip else {
            return XCTFail("Expected the whitespace-leading canonical path to round-trip")
        }
        XCTAssertEqual(roundTripMatch.file.id, match.file.id)
    }

    func testAbsoluteWorkspaceRootResolvesAsFolder() async throws {
        let root = try makeTemporaryDirectory(name: "AbsoluteWorkspaceRootFolder")
        try write("content\n", to: root.appendingPathComponent("Target.swift"))
        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        let resolution = try await WorkspaceReadableFileService(store: store).resolveReadFileRequest(
            WorkspaceExactFileInput.parse(root.path),
            rootScope: .visibleWorkspace,
            rootRefs: roots,
            namespace: namespace
        )
        guard case .folder = resolution else {
            return XCTFail("Expected the loaded root path to resolve as a folder, got \(resolution)")
        }
    }

    func testMalformedMutationInputsUseFileManagerErrorBoundary() async throws {
        let store = WorkspaceFileContextStore()
        let mutationService = WorkspaceFileMutationService(store: store)
        for input in ["", " \n ", "../Target.swift", "root///Target.swift", "bad\0path"] {
            do {
                _ = try await mutationService.resolveExactExistingFileForMutation(input)
                XCTFail("Expected malformed input to fail: \(input)")
            } catch is FileManagerError {
                continue
            } catch {
                XCTFail("Expected FileManagerError for \(input), got \(error)")
            }
        }
    }

    func testApprovedWriteRejectsReplacementAfterPreview() async throws {
        let root = try makeTemporaryDirectory(name: "ApprovedWriteReplacement")
        let fileURL = root.appendingPathComponent("Target.swift")
        try write("reviewed token\n", to: fileURL)
        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        let resolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse("Target.swift"),
            namespace: namespace
        )
        guard case let .matched(match) = resolution else {
            return XCTFail("Expected the target file")
        }
        let host = WorkspaceFileEditHost(store: store, target: .existing(match.file))
        let preview = try await ApplyEditsService(engine: .default, host: host).preview(
            ApplyEditsRequest(
                path: match.canonicalPath,
                mode: .single(search: "reviewed", replace: "approved", replaceAll: false),
                verbose: true
            )
        )
        let originalText = try XCTUnwrap(preview.originalText)
        try write("replacement content\n", to: fileURL)

        do {
            try await host.writeTextIfUnchanged(
                path: match.canonicalPath,
                content: preview.result.updatedText,
                expectedOriginalText: originalText
            )
            XCTFail("Expected the approved write to reject replacement content")
        } catch FileSystemError.fileContentChanged {
            XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "replacement content\n")
        } catch {
            XCTFail("Expected fileContentChanged, got \(error)")
        }

        try await host.writeTextIfUnchanged(
            path: match.canonicalPath,
            content: "accepted replacement\n",
            expectedOriginalText: "replacement content\n"
        )
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "accepted replacement\n")
    }

    func testApprovedWriteUsesStreamedPreviewEncodingAtCommit() async throws {
        let root = try makeTemporaryDirectory(name: "ApprovedWriteStreamedEncoding")
        let fileURL = root.appendingPathComponent("Large.swift")
        let fileBody = String(repeating: "a", count: 1_100_000) + " reviewed token\n"
        let reviewedText = "\u{FEFF}" + fileBody
        var originalData = Data([0xFF, 0xFE])
        try originalData.append(XCTUnwrap(fileBody.data(using: .utf16LittleEndian)))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try originalData.write(to: fileURL)

        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        let resolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse("Large.swift"),
            namespace: namespace
        )
        guard case let .matched(match) = resolution else {
            return XCTFail("Expected the streamed target file")
        }
        let host = WorkspaceFileEditHost(store: store, target: .existing(match.file))
        let preview = try await ApplyEditsService(engine: .default, host: host).preview(
            ApplyEditsRequest(
                path: match.canonicalPath,
                mode: .single(search: "reviewed", replace: "approved", replaceAll: false),
                verbose: false
            )
        )
        let previewOriginalText = try XCTUnwrap(preview.originalText)
        XCTAssertEqual(previewOriginalText, reviewedText)

        try await host.writeTextIfUnchanged(
            path: match.canonicalPath,
            content: preview.result.updatedText,
            expectedOriginalText: previewOriginalText
        )
        XCTAssertEqual(
            try String(contentsOf: fileURL, encoding: .utf16LittleEndian),
            "\u{FEFF}" + String(repeating: "a", count: 1_100_000) + " approved token\n"
        )
    }

    /// Exercises the shared WorkspaceFileEditHost create path. The data-preparation gate leaves
    /// the real filesystem commit pending while an external creator claims the destination.
    func testWorkspaceFileEditHostCreateLosingCreatorReturnsFileAlreadyExistsWithoutClobberingWinner() async throws {
        try await assertWorkspaceFileEditHostCreatePreservesCompetingWinner(
            fixtureName: "AtomicCreateCompetingCreator",
            forcedRenameError: nil
        )
    }

    /// Forces the supported-filesystem fallback so the regression exercises O_EXCL directly,
    /// rather than only observing RENAME_EXCL returning EEXIST.
    func testWorkspaceFileEditHostCreateOEXCLFallbackPreservesCompetingWinner() async throws {
        try await assertWorkspaceFileEditHostCreatePreservesCompetingWinner(
            fixtureName: "AtomicCreateOEXCLFallback",
            forcedRenameError: ENOTSUP
        )
    }

    func testWorkspaceFileEditHostCreatePublishesNewFileAcrossNativeAndOEXCLFallback() async throws {
        let cases: [(
            label: String,
            dirName: String,
            content: String,
            useFallback: Bool
        )] = [
            (
                label: "native RENAME_EXCL",
                dirName: "AtomicCreateNativeRenameExclSuccess",
                content: "native RENAME_EXCL publication succeeds\n",
                useFallback: false
            ),
            (
                label: "O_EXCL fallback on ENOTSUP",
                dirName: "AtomicCreateOEXCLFallbackSuccess",
                content: "fallback publication succeeds\n",
                useFallback: true
            )
        ]

        for scenario in cases {
            let root = try makeTemporaryDirectory(name: scenario.dirName)
            let destination = root.appendingPathComponent("nested/NewFile.swift")
            let store = WorkspaceFileContextStore()
            let rootRecord = try await store.loadRoot(path: root.path)
            let resolvedService = await store.fileSystemServiceForTesting(rootID: rootRecord.id)
            let service = try XCTUnwrap(resolvedService, scenario.label)
            let probe = Issue859ExclusiveRenameProbe()
            await service.setCreateFileExclusiveRenameForTesting { source, destination in
                if scenario.useFallback {
                    probe.recordInvocation()
                    return ENOTSUP
                }
                let result = renamex_np(source, destination, UInt32(RENAME_EXCL))
                if result == 0 {
                    probe.recordInvocation()
                    return 0
                }
                return errno
            }

            let host = WorkspaceFileEditHost(
                store: store,
                target: .create(path: destination.path),
                lookupRootScope: .visibleWorkspace
            )
            do {
                try await host.writeText(
                    path: destination.path,
                    content: scenario.content,
                    overwrite: false
                )
            } catch {
                await service.setCreateFileExclusiveRenameForTesting(nil)
                throw error
            }
            await service.setCreateFileExclusiveRenameForTesting(nil)

            XCTAssertTrue(probe.wasInvoked, scenario.label)
            XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), scenario.content, scenario.label)
        }
    }

    func testWorkspaceFileEditHostCreateCleansOwnedTempAfterPostOpenFailure() async throws {
        let root = try makeTemporaryDirectory(name: "AtomicCreateOwnedTempCleanup")
        let destination = root.appendingPathComponent("nested/NewFile.swift")
        let store = WorkspaceFileContextStore()
        let rootRecord = try await store.loadRoot(path: root.path)
        guard let service = await store.fileSystemServiceForTesting(rootID: rootRecord.id) else {
            return XCTFail("The isolated root must expose its filesystem service")
        }
        await service.setCreateFilePOSIXFailureAfterOpenForTesting(EIO)

        let host = WorkspaceFileEditHost(
            store: store,
            target: .create(path: destination.path),
            lookupRootScope: .visibleWorkspace
        )
        do {
            try await host.writeText(
                path: destination.path,
                content: "the owned temporary file must be removed\n",
                overwrite: false
            )
            XCTFail("Expected the injected post-open write failure")
        } catch FileSystemError.failedToCreateFile {
            // The detached reconciler preserves the failed-create classification.
        } catch {
            XCTFail("Expected failedToCreateFile, got \(error)")
        }
        await service.setCreateFilePOSIXFailureAfterOpenForTesting(nil)

        let contents = try FileManager.default.contentsOfDirectory(
            at: destination.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        )
        XCTAssertFalse(contents.contains { $0.lastPathComponent.hasPrefix(".repoprompt.create.") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testWorkspaceFileEditHostCreateFallbackPostOpenFailurePreservesCompetingReplacement() async throws {
        let root = try makeTemporaryDirectory(name: "AtomicCreateOEXCLFallbackPostOpenFailure")
        let destination = root.appendingPathComponent("nested/NewFile.swift")
        let winnerContent = "replacement after exclusive claim must survive\n"
        let store = WorkspaceFileContextStore()
        let rootRecord = try await store.loadRoot(path: root.path)
        guard let service = await store.fileSystemServiceForTesting(rootID: rootRecord.id) else {
            return XCTFail("The isolated root must expose its filesystem service")
        }
        let renameProbe = Issue859ExclusiveRenameProbe()
        await service.setCreateFileExclusiveRenameForTesting { _, _ in
            renameProbe.recordInvocation()
            return ENOTSUP
        }
        await service.setCreateFileFallbackPOSIXFailureAfterOpenForTesting { path in
            try? winnerContent.write(toFile: path, atomically: true, encoding: .utf8)
            return EIO
        }

        let host = WorkspaceFileEditHost(
            store: store,
            target: .create(path: destination.path),
            lookupRootScope: .visibleWorkspace
        )
        do {
            try await host.writeText(
                path: destination.path,
                content: "incomplete bytes must not be retried blindly\n",
                overwrite: false
            )
            XCTFail("Expected the injected fallback post-open failure")
        } catch let error as FileSystemError {
            guard case .incompleteFileCreation = error else {
                return XCTFail("Expected incompleteFileCreation, got \(error)")
            }
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("incomplete output may remain"), message)
            XCTAssertTrue(message.contains("do not blindly retry"), message)
        } catch {
            XCTFail("Expected incompleteFileCreation, got \(error)")
        }
        await service.setCreateFileExclusiveRenameForTesting(nil)
        await service.setCreateFileFallbackPOSIXFailureAfterOpenForTesting(nil)

        XCTAssertTrue(renameProbe.wasInvoked)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), winnerContent)
        let contents = try FileManager.default.contentsOfDirectory(
            at: destination.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        )
        XCTAssertFalse(contents.contains { $0.lastPathComponent.hasPrefix(".repoprompt.create.") })
    }

    @MainActor
    func testCodeStructureSettlementNoticeTombstoneRejectsDelayedPresentationAndOldClear() async throws {
        let root = try makeTemporaryDirectory(name: "CodeStructureSettlementNoticeTombstone")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let (server, _) = try makeInProcessMCPFileActionsServer(store: store, root: root)

        server.clearCodeStructureSettlementLimitNotice(generation: 41)
        server.presentCodeStructureSettlementLimitNotice(generation: 41)
        XCTAssertNil(server.codeStructureSettlementLimitNotice)

        server.presentCodeStructureSettlementLimitNotice(generation: 42)
        XCTAssertEqual(server.codeStructureSettlementLimitNotice?.generation, 42)
        server.clearCodeStructureSettlementLimitNotice(generation: 41)
        XCTAssertEqual(server.codeStructureSettlementLimitNotice?.generation, 42)

        server.clearCodeStructureSettlementLimitNotice(generation: 42)
        XCTAssertNil(server.codeStructureSettlementLimitNotice)
    }

    @MainActor
    func testRelativePromptExportRetainsDestinationWhenCatalogCannotMaterializeTheWrite() async throws {
        let peer = try makeTemporaryDirectory(name: "Peer")
        let owner = try makeTemporaryDirectory(name: "Owner")
        try write("seed", to: owner.appendingPathComponent("reports/seed.txt"))
        let store = WorkspaceFileContextStore()
        let peerRoot = try await store.loadRoot(path: peer.path)
        let root = try await store.loadRoot(path: owner.path)
        let rootIDs: Set<UUID> = [peerRoot.id, root.id]
        addTeardownBlock {
            await store.setCreateFilePostDiskWriteHandlerForTesting(nil)
            await store.unloadRoot(id: root.id)
            await store.unloadRoot(id: peerRoot.id)
        }
        // This direct write uses the two manually loaded roots and needs no workspace activation.
        let (server, _) = try makeInProcessMCPFileActionsServer(store: store, root: nil)
        let relativePath = "reports/export.md"
        let target = owner.appendingPathComponent(relativePath)
        let saved = peer.appendingPathComponent("saved.md")
        await store.setCreateFilePostDiskWriteHandlerForTesting { writtenRootID, _ in
            let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
            XCTAssertEqual(Set(visibleRoots.map(\.id)), rootIDs)
            XCTAssertEqual(writtenRootID, root.id)
            // Drain accepted filesystem events before moving the regular file and reconciling its removal.
            await store.stopWatchingRoot(id: writtenRootID)
            let ingress = await store.publisherIngressDebugSnapshotForTesting(rootID: writtenRootID)
            await store.waitUntilPublisherIngressAppliedForTesting(
                rootID: writtenRootID, servicePublicationSequence: ingress.acceptedServicePublicationSequence
            )
            try FileManager.default.moveItem(at: target, to: saved)
            await store.reconcileLoadedRootCatalogWithDisk(rootID: writtenRootID)
            // The replacement points outside the admitted root and cannot be cataloged there.
            try FileManager.default.createSymbolicLink(at: target, withDestinationURL: saved)
        }
        let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertEqual(Set(visibleRoots.map(\.id)), rootIDs)
        let destination = try await server.writePromptExportFile(path: relativePath, content: "export", mutationRootMappings: [])
        XCTAssertEqual(destination.rootID, root.id)
        XCTAssertEqual(destination.absolutePath, target.standardizedFileURL.path)
        XCTAssertEqual(destination.relativePath, relativePath)
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "export")
        let file = await store.file(rootID: root.id, relativePath: relativePath)
        XCTAssertNil(file)
        let watcherIsActive = try await store.rootWatcherIsActiveForTesting(rootID: root.id)
        XCTAssertFalse(watcherIsActive)
    }

    @MainActor
    func testPublicMCPFileActionsCollisionReturnsExistingPathError() async throws {
        let root = try makeTemporaryDirectory(name: "PublicMCPCreateCompetingCreator")
        let destination = root.appendingPathComponent("nested/NewFile.swift")
        let winnerContent = "public winner bytes must survive\n"
        let loserContent = "public loser bytes must never replace\n"
        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let (server, connectionID) = try makeInProcessMCPFileActionsServer(store: store, root: root)
        guard let rootID = await store.rootRefs(scope: .visibleWorkspace).first?.id,
              let service = await store.fileSystemServiceForTesting(rootID: rootID)
        else {
            return XCTFail("The isolated root must expose its filesystem service")
        }
        let tool = try await inProcessFileActionsTool(from: server, connectionID: connectionID)
        let gate = Issue859CreateGate()
        await service.setCreateFileDataPreparationForTesting { content in
            await gate.wait()
            return Data(content.utf8)
        }
        let createTask = Task {
            try await tool(fileActionArguments(
                path: destination.path,
                content: loserContent,
                ifExists: "error"
            ))
        }
        addTeardownBlock {
            await gate.open()
            _ = await createTask.result
            await service.setCreateFileDataPreparationForTesting(nil)
        }

        guard await gate.waitUntilEntered() else {
            await gate.open()
            switch await createTask.result {
            case .success:
                XCTFail("The public losing create did not reach the data-preparation gate before the bounded observation expired")
            case let .failure(error):
                XCTFail("The public losing create failed before reaching the data-preparation gate: \(error)")
            }
            return
        }
        do {
            try write(winnerContent, to: destination)
        } catch {
            await gate.open()
            switch await createTask.result {
            case .success:
                XCTFail("The public losing create unexpectedly succeeded while recovering from the winner-write failure")
            case let .failure(taskError):
                guard let mcpError = taskError as? MCPError,
                      String(describing: mcpError).contains("path already exists")
                else {
                    XCTFail("Unexpected public losing create failure while recovering from the winner-write failure: \(taskError)")
                    throw taskError
                }
            }
            throw error
        }
        await gate.open()

        do {
            _ = try await createTask.value
            XCTFail("The public losing create must fail")
        } catch let error as MCPError {
            let message = String(describing: error)
            XCTAssertTrue(message.contains("path already exists"), message)
        } catch {
            XCTFail("Expected a public MCP existing-path error, got \(error)")
        }
        await service.setCreateFileDataPreparationForTesting(nil)

        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), winnerContent)
    }

    @MainActor
    func testPublicMCPFileActionsOverwriteReplacesRacedMissingDestination() async throws {
        let root = try makeTemporaryDirectory(name: "PublicMCPCreateOverwriteRace")
        let destination = root.appendingPathComponent("nested/NewFile.swift")
        let winnerContent = "raced winner must be replaced\n"
        let overwriteContent = "explicit overwrite content\n"
        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let (server, connectionID) = try makeInProcessMCPFileActionsServer(store: store, root: root)
        guard let rootID = await store.rootRefs(scope: .visibleWorkspace).first?.id,
              let service = await store.fileSystemServiceForTesting(rootID: rootID)
        else {
            return XCTFail("The isolated root must expose its filesystem service")
        }
        let tool = try await inProcessFileActionsTool(from: server, connectionID: connectionID)
        let gate = Issue859CreateGate()
        await service.setCreateFileDataPreparationForTesting { content in
            await gate.wait()
            return Data(content.utf8)
        }
        let createTask = Task {
            try await tool(fileActionArguments(
                path: destination.path,
                content: overwriteContent,
                ifExists: "overwrite"
            ))
        }
        addTeardownBlock {
            await gate.open()
            _ = await createTask.result
            await service.setCreateFileDataPreparationForTesting(nil)
        }

        guard await gate.waitUntilEntered() else {
            await gate.open()
            switch await createTask.result {
            case .success:
                XCTFail("The public overwrite create did not reach the data-preparation gate before the bounded observation expired")
            case let .failure(error):
                XCTFail("The public overwrite create failed before reaching the data-preparation gate: \(error)")
            }
            return
        }
        do {
            try write(winnerContent, to: destination)
        } catch {
            await gate.open()
            switch await createTask.result {
            case .success:
                break
            case let .failure(taskError):
                XCTFail("The public overwrite create failed while recovering from the winner-write failure: \(taskError)")
            }
            throw error
        }
        await gate.open()

        let result = try await createTask.value
        await service.setCreateFileDataPreparationForTesting(nil)
        let reply = try XCTUnwrap(result.decode(ToolResultDTOs.FileActionReply.self))
        XCTAssertEqual(reply.status, "ok")
        XCTAssertEqual(reply.mutationState, "applied")
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), overwriteContent)
    }

    @MainActor
    func testPublicMCPFileActionsOverwritePreservesRacedDirectory() async throws {
        let root = try makeTemporaryDirectory(name: "PublicMCPCreateOverwriteRacedDirectory")
        let destination = root.appendingPathComponent("nested/NewFile.swift")
        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let (server, connectionID) = try makeInProcessMCPFileActionsServer(store: store, root: root)
        guard let rootID = await store.rootRefs(scope: .visibleWorkspace).first?.id,
              let service = await store.fileSystemServiceForTesting(rootID: rootID)
        else {
            return XCTFail("The isolated root must expose its filesystem service")
        }
        let tool = try await inProcessFileActionsTool(from: server, connectionID: connectionID)
        await service.setCreateFileDataPreparationForTesting { content in
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            return Data(content.utf8)
        }
        addTeardownBlock {
            await service.setCreateFileDataPreparationForTesting(nil)
        }

        do {
            _ = try await tool(fileActionArguments(
                path: destination.path,
                content: "directory must survive explicit overwrite\n",
                ifExists: "overwrite"
            ))
            XCTFail("Expected explicit overwrite of a raced directory to fail")
        } catch let error as MCPError {
            let message = String(describing: error)
            XCTAssertTrue(message.contains("directory"), message)
        } catch {
            XCTFail("Expected a public MCP directory error, got \(error)")
        }
        await service.setCreateFileDataPreparationForTesting(nil)

        var isDirectory = ObjCBool(false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    private func assertWorkspaceFileEditHostCreatePreservesCompetingWinner(
        fixtureName: String,
        forcedRenameError: Int32?
    ) async throws {
        let root = try makeTemporaryDirectory(name: fixtureName)
        let destination = root.appendingPathComponent("nested/NewFile.swift")
        let winnerContent = "winner bytes must survive\n"
        let loserContent = "loser bytes must never replace\n"
        let store = WorkspaceFileContextStore()
        let rootRecord = try await store.loadRoot(path: root.path)
        guard let service = await store.fileSystemServiceForTesting(rootID: rootRecord.id) else {
            return XCTFail("The isolated root must expose its filesystem service")
        }
        let gate = Issue859CreateGate()
        let renameProbe = Issue859ExclusiveRenameProbe()
        let mutationService = WorkspaceFileMutationService(store: store)
        let target: WorkspaceFileEditHost.Target = if let existing = await mutationService.exactExistingFile(
            destination.path,
            rootScope: .visibleWorkspace
        ) {
            .existing(existing)
        } else {
            .create(path: destination.path)
        }
        guard case .create = target else {
            return XCTFail("The isolated destination must be missing before the competing create")
        }
        let host = WorkspaceFileEditHost(
            store: store,
            target: target,
            lookupRootScope: .visibleWorkspace
        )
        if let forcedRenameError {
            await service.setCreateFileExclusiveRenameForTesting { _, _ in
                renameProbe.recordInvocation()
                return forcedRenameError
            }
        }
        await service.setCreateFileDataPreparationForTesting { content in
            await gate.wait()
            return Data(content.utf8)
        }
        let createTask = Task {
            try await host.writeText(
                path: destination.path,
                content: loserContent,
                overwrite: false
            )
        }
        addTeardownBlock {
            await gate.open()
            _ = await createTask.result
            await service.setCreateFileDataPreparationForTesting(nil)
            await service.setCreateFileExclusiveRenameForTesting(nil)
        }

        guard await gate.waitUntilEntered() else {
            await gate.open()
            switch await createTask.result {
            case .success:
                XCTFail("The losing create did not reach the data-preparation gate before the bounded observation expired")
            case let .failure(error):
                XCTFail("The losing create failed before reaching the data-preparation gate: \(error)")
            }
            return
        }
        do {
            try write(winnerContent, to: destination)
        } catch {
            await gate.open()
            switch await createTask.result {
            case .success:
                XCTFail("The losing create unexpectedly succeeded while recovering from the winner-write failure")
            case let .failure(taskError):
                guard let filesystemError = taskError as? FileSystemError,
                      case .fileAlreadyExists = filesystemError
                else {
                    XCTFail("Unexpected losing create failure while recovering from the winner-write failure: \(taskError)")
                    throw taskError
                }
            }
            throw error
        }
        await gate.open()

        do {
            try await createTask.value
            XCTFail("The losing create must fail with fileAlreadyExists")
        } catch FileSystemError.fileAlreadyExists {
            // The exclusive commit reported the expected typed outcome.
        } catch {
            XCTFail("Expected fileAlreadyExists, got \(error)")
        }
        await service.setCreateFileDataPreparationForTesting(nil)
        await service.setCreateFileExclusiveRenameForTesting(nil)
        if forcedRenameError != nil {
            XCTAssertTrue(
                renameProbe.wasInvoked,
                "The fallback regression must invoke the exclusive-rename seam"
            )
        }
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), winnerContent)
    }

    @MainActor
    private func makeInProcessMCPFileActionsServer(
        store: WorkspaceFileContextStore,
        root: URL?
    ) throws -> (server: MCPServerViewModel, connectionID: UUID) {
        let fileManager = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let aiQueriesService = AIQueriesService(keyManager: keyManager)
        let apiSettings = APISettingsViewModel(
            aiQueriesService: aiQueriesService,
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        let settingsManager = WindowSettingsManager(windowID: -859)
        let prompt = PromptViewModel(
            fileManager: fileManager,
            aiQueriesService: aiQueriesService,
            apiSettingsViewModel: apiSettings,
            windowID: -859,
            settingsManager: settingsManager
        )
        let workspaceManager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = root.map { WorkspaceModel(name: "Issue 859", repoPaths: [$0.path]) }
        if let workspace {
            workspaceManager.workspaces = [workspace]
            workspaceManager.activeWorkspace = workspace
        }
        let oracle = OracleViewModel(
            aiQueriesService: aiQueriesService,
            promptViewModel: prompt,
            workspaceManager: workspaceManager,
            chatData: ChatDataService()
        )
        let service = MCPService(
            hostBootstrapOperation: {},
            controllerStartOperation: {},
            controllerFullShutdownOperation: {}
        )
        let server = MCPServerViewModel(
            service: service,
            promptVM: prompt,
            oracleVM: oracle,
            workspaceManager: workspaceManager,
            windowID: -859,
            workspaceSearch: { _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                throw MCPError.internalError("search is not used by the file_actions regression")
            },
            ensureGitDataRootLoaded: { _, _ in
                throw MCPError.internalError("Git-data loading is not used by the file_actions regression")
            }
        )
        let connectionID = UUID()
        guard let workspace else { return (server, connectionID) }
        try server.bindTabForConnection(
            route: server.routeResources,
            connectionID: connectionID,
            clientName: nil,
            tabID: XCTUnwrap(workspace.activeComposeTabID),
            workspaceID: workspace.id,
            windowID: -859
        )
        server.setRequestMetadataOverrideForTesting(
            MCPServerViewModel.RequestMetadata(
                connectionID: connectionID,
                clientName: nil,
                windowID: -859
            )
        )
        return (server, connectionID)
    }

    @MainActor
    private func inProcessFileActionsTool(
        from server: MCPServerViewModel,
        connectionID: UUID
    ) async throws -> RepoPromptApp.Tool {
        let tools = await server.windowMCPTools
        let tool = try XCTUnwrap(tools.first { $0.name == MCPWindowToolName.fileActions })
        return RepoPromptApp.Tool(
            name: tool.name,
            description: tool.description,
            inputSchema: tool.inputSchema,
            annotations: tool.annotations,
            isEnabledByDefault: tool.isEnabledByDefault,
            returnsValue: { arguments in
                let context = ToolInvocationContext.trustedLocal(
                    toolName: tool.name,
                    metadata: MCPRequestMetadata(
                        connectionID: connectionID,
                        clientName: nil,
                        windowID: -859
                    )
                )
                return try await MCPInvocationContextBridge.withInvocation(context) {
                    try await tool(arguments)
                }
            }
        )
    }

    private func fileActionArguments(
        path: String,
        content: String,
        ifExists: String
    ) -> [String: Value] {
        [
            "action": .string("create"),
            "path": .string(path),
            "content": .string(content),
            "if_exists": .string(ifExists)
        ]
    }

    func testMissingResolvedTargetFailsInsteadOfReadingEmptyContent() async throws {
        let root = try makeTemporaryDirectory(name: "MissingResolvedTarget")
        let fileURL = root.appendingPathComponent("Target.swift")
        try write("content\n", to: fileURL)
        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: root.path)
        let roots = await store.rootRefs(scope: .visibleWorkspace)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        let resolution = try await store.resolveExactExistingWorkspaceFile(
            WorkspaceExactFileInput.parse("Target.swift"),
            namespace: namespace
        )
        guard case let .matched(match) = resolution else {
            return XCTFail("Expected the target file")
        }
        let host = WorkspaceFileEditHost(store: store, target: .existing(match.file))
        try FileManager.default.removeItem(at: fileURL)

        do {
            _ = try await host.readText(path: match.canonicalPath)
            XCTFail("Expected a missing resolved target to fail")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        }
    }

    #if DEBUG
        private func makeQualifiedReplayFixture(
            name: String
        ) async throws -> MCPPathContractQualifiedReplayFixture {
            let parent = try makeTemporaryDirectory(name: name)
            let addressedRootURL = parent.appendingPathComponent("Addressed", isDirectory: true)
            let peerRootURL = parent.appendingPathComponent("Peer", isDirectory: true)
            let addressedFileURL = addressedRootURL.appendingPathComponent("Target.swift")
            let peerFileURL = peerRootURL.appendingPathComponent("Peer.swift")
            try write("addressed token\n", to: addressedFileURL)
            try write("peer token\n", to: peerFileURL)

            let store = WorkspaceFileContextStore()
            let addressedRecord = try await store.loadRoot(path: addressedRootURL.path)
            let peerRecord = try await store.loadRoot(path: peerRootURL.path)
            let roots = await store.rootRefs(scope: .visibleWorkspace)
            let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
            let resolution = try await store.resolveExactExistingWorkspaceFile(
                WorkspaceExactFileInput.parse(addressedFileURL.path),
                namespace: namespace
            )
            guard case let .matched(match) = resolution,
                  case .explicitRoot = try WorkspaceExactFileInput.parse(match.canonicalPath),
                  let peerRoot = roots.first(where: { $0.id == peerRecord.id })
            else {
                throw MCPPathContractTestError.unexpectedResolution(String(describing: resolution))
            }
            guard match.file.rootID == addressedRecord.id else {
                throw MCPPathContractTestError.unexpectedResolution(String(describing: resolution))
            }
            return MCPPathContractQualifiedReplayFixture(
                store: store,
                roots: roots,
                peerRoot: peerRoot,
                namespace: namespace,
                match: match,
                addressedFileURL: addressedFileURL,
                peerFileURL: peerFileURL
            )
        }
    #endif

    private func makeTemporaryDirectory(name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoPromptTests", isDirectory: true)
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func write(_ content: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }
}

#if DEBUG
    private enum MCPPathContractTestError: Error {
        case missingContent
        case unexpectedResolution(String)
    }

    private struct MCPPathContractQualifiedReplayFixture {
        let store: WorkspaceFileContextStore
        let roots: [WorkspaceRootRef]
        let peerRoot: WorkspaceRootRef
        let namespace: WorkspaceExactFileNamespace
        let match: WorkspaceExactExistingFileMatch
        let addressedFileURL: URL
        let peerFileURL: URL
    }

    private struct MCPPathContractHeldPeerIngress {
        let gate: MCPPathContractReleaseGate
        let task: Task<[WorkspaceIngressBarrierSample], Never>

        static func start(
            store: WorkspaceFileContextStore,
            peerRoot: WorkspaceRootRef
        ) async throws -> MCPPathContractHeldPeerIngress {
            await store.resetScopedIngressBarrierDiagnosticsForTesting(rootID: peerRoot.id)
            let gate = MCPPathContractReleaseGate(name: "peer-only ingress flush")
            await store.setScopedIngressBarrierWillFlushHandler { rootID in
                guard rootID == peerRoot.id else { return }
                await gate.enterAndWaitIgnoringCancellationUntilRelease()
            }
            let task = Task {
                await store.awaitAppliedIngress(rootRefs: [peerRoot])
            }
            guard await gate.waitUntilEntered() else {
                await store.setScopedIngressBarrierWillFlushHandler(nil)
                gate.release()
                _ = await task.value
                throw MCPPathContractAsyncWait.Timeout(
                    description: "peer-only ingress flush entry",
                    seconds: 10
                )
            }
            return MCPPathContractHeldPeerIngress(gate: gate, task: task)
        }

        func settle(store: WorkspaceFileContextStore) async {
            await store.setScopedIngressBarrierWillFlushHandler(nil)
            gate.release()
            _ = await task.value
        }
    }

    private actor ExactResolutionPeerProbe {
        private(set) var count = 0

        func record() {
            count += 1
        }
    }

    private enum MCPPathContractAsyncWait {
        struct Timeout: Error, LocalizedError {
            let description: String
            let seconds: TimeInterval

            var errorDescription: String? {
                "Timed out after \(seconds)s waiting for \(description)"
            }
        }

        static func waitUntil(
            _ description: String,
            timeout: TimeInterval,
            condition: @escaping () async -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(max(0, timeout)))

            while await !condition() {
                try Task.checkCancellation()
                guard clock.now < deadline else {
                    throw Timeout(description: description, seconds: timeout)
                }
                await Task.yield()
            }
        }
    }

    private final class MCPPathContractReleaseGate: @unchecked Sendable {
        private let name: String
        private let lock = NSLock()
        private var entered = false
        private var released = false
        private var releaseWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        private var cancelledReleaseWaiters = Set<UUID>()
        private var timedOutReleaseWaiters = Set<UUID>()
        private var entryWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
        private var cancelledEntryWaiters = Set<UUID>()
        private var timedOutEntryWaiters = Set<UUID>()

        init(name: String) {
            self.name = name
        }

        func enterAndWait() async {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    registerReleaseWaiter(continuation, id: waiterID, ignoresCancellation: false)
                }
            } onCancel: {
                cancelReleaseWaiter(id: waiterID)
            }
        }

        func enterAndWaitIgnoringCancellationUntilRelease(timeout: TimeInterval = 30) async {
            let waiterID = UUID()
            let timeoutTask = Task.detached { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, timeout)))
                guard !Task.isCancelled else { return }
                self?.timeoutReleaseWaiter(id: waiterID, seconds: timeout)
            }
            await withCheckedContinuation { continuation in
                registerReleaseWaiter(continuation, id: waiterID, ignoresCancellation: true)
            }
            timeoutTask.cancel()
            await timeoutTask.value
        }

        @discardableResult
        func waitUntilEntered(timeout: TimeInterval = 10) async -> Bool {
            let waiterID = UUID()
            let timeoutTask = Task.detached { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, timeout)))
                guard !Task.isCancelled else { return }
                self?.timeoutEntryWaiter(id: waiterID, seconds: timeout)
            }
            let didEnter = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    registerEntryWaiter(continuation, id: waiterID)
                }
            } onCancel: {
                cancelEntryWaiter(id: waiterID)
            }
            timeoutTask.cancel()
            await timeoutTask.value
            return didEnter
        }

        func release() {
            lock.lock()
            released = true
            let pending = Array(releaseWaiters.values)
            releaseWaiters.removeAll()
            cancelledReleaseWaiters.removeAll()
            timedOutReleaseWaiters.removeAll()
            lock.unlock()
            pending.forEach { $0.resume() }
        }

        private func registerReleaseWaiter(
            _ continuation: CheckedContinuation<Void, Never>,
            id: UUID,
            ignoresCancellation: Bool
        ) {
            lock.lock()
            entered = true
            let enteredWaiters = Array(entryWaiters.values)
            entryWaiters.removeAll()
            cancelledEntryWaiters.removeAll()
            timedOutEntryWaiters.removeAll()
            let shouldResume = released
                || timedOutReleaseWaiters.remove(id) != nil
                || (!ignoresCancellation && (Task.isCancelled || cancelledReleaseWaiters.remove(id) != nil))
            if !shouldResume {
                releaseWaiters[id] = continuation
            }
            lock.unlock()

            enteredWaiters.forEach { $0.resume(returning: true) }
            if shouldResume {
                continuation.resume()
            }
        }

        private func registerEntryWaiter(_ continuation: CheckedContinuation<Bool, Never>, id: UUID) {
            lock.lock()
            let didEnter: Bool?
            if entered {
                didEnter = true
            } else if Task.isCancelled
                || cancelledEntryWaiters.remove(id) != nil
                || timedOutEntryWaiters.remove(id) != nil
            {
                didEnter = false
            } else {
                entryWaiters[id] = continuation
                didEnter = nil
            }
            lock.unlock()

            if let didEnter {
                continuation.resume(returning: didEnter)
            }
        }

        private func cancelReleaseWaiter(id: UUID) {
            lock.lock()
            let continuation = releaseWaiters.removeValue(forKey: id)
            if continuation == nil, !released {
                cancelledReleaseWaiters.insert(id)
            }
            lock.unlock()
            continuation?.resume()
        }

        private func timeoutReleaseWaiter(id: UUID, seconds: TimeInterval) {
            lock.lock()
            let continuation = releaseWaiters.removeValue(forKey: id)
            let shouldFail = continuation != nil || !released
            if continuation == nil, !released {
                timedOutReleaseWaiters.insert(id)
            }
            lock.unlock()

            guard shouldFail else { return }
            XCTFail("Timed out waiting for \(name) release after \(seconds)s")
            continuation?.resume()
        }

        private func cancelEntryWaiter(id: UUID) {
            lock.lock()
            let continuation = entryWaiters.removeValue(forKey: id)
            if continuation == nil, !entered {
                cancelledEntryWaiters.insert(id)
            }
            lock.unlock()
            continuation?.resume(returning: false)
        }

        private func timeoutEntryWaiter(id: UUID, seconds: TimeInterval) {
            lock.lock()
            let continuation = entryWaiters.removeValue(forKey: id)
            let shouldFail = continuation != nil || !entered
            if continuation == nil, !entered {
                timedOutEntryWaiters.insert(id)
            }
            lock.unlock()

            guard shouldFail else { return }
            XCTFail("Timed out waiting for \(name) to enter after \(seconds)s")
            continuation?.resume(returning: false)
        }
    }
#endif

private final class Issue859ExclusiveRenameProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var invocationCount = 0

    func recordInvocation() {
        lock.lock()
        invocationCount += 1
        lock.unlock()
    }

    var wasInvoked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invocationCount > 0
    }
}

private actor Issue859CreateGate {
    private enum EntryObservation: Equatable {
        case entered
        case timedOut
    }

    private static let entryObservationTimeoutNanoseconds: UInt64 = 1_000_000_000

    private var enteredContinuation: CheckedContinuation<EntryObservation, Never>?
    private var openContinuation: CheckedContinuation<Void, Never>?
    private var hasEntered = false
    private var isOpen = false
    private var entryWaitCancelled = false

    func wait() async {
        if !hasEntered {
            hasEntered = true
            enteredContinuation?.resume(returning: .entered)
            enteredContinuation = nil
        }
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            if isOpen {
                continuation.resume()
            } else {
                openContinuation = continuation
            }
        }
    }

    func waitUntilEntered() async -> Bool {
        guard !hasEntered else { return true }
        return await withTaskCancellationHandler(operation: {
            await withTaskGroup(of: EntryObservation.self) { group in
                group.addTask {
                    await self.waitForEntry()
                }
                group.addTask {
                    do {
                        try await Task.sleep(nanoseconds: Self.entryObservationTimeoutNanoseconds)
                    } catch {
                        // Cancellation only ends the timer; entry remains event-driven.
                    }
                    return .timedOut
                }
                let observation = await group.next() ?? .timedOut
                if observation == .timedOut {
                    await self.cancelEntryWaiter()
                }
                group.cancelAll()
                return observation == .entered
            }
        }, onCancel: {
            Task { await self.cancelEntryWaiter() }
        })
    }

    private func waitForEntry() async -> EntryObservation {
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                if hasEntered {
                    continuation.resume(returning: .entered)
                } else if entryWaitCancelled {
                    continuation.resume(returning: .timedOut)
                } else {
                    enteredContinuation = continuation
                }
            }
        }, onCancel: {
            Task { await self.cancelEntryWaiter() }
        })
    }

    private func cancelEntryWaiter() {
        entryWaitCancelled = true
        enteredContinuation?.resume(returning: .timedOut)
        enteredContinuation = nil
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        openContinuation?.resume()
        openContinuation = nil
    }
}
